unit Puybox.Registry;

// Pulls images from Docker Hub without an account (OCI Distribution Specification) into
// ROOT/blobs/sha256/HEX, and remembers the manifest of each reference in ROOT/refs/.

interface

uses
  System.JSON,
  System.SysUtils;

type
  TReference = record
    Repository: string;
    // `latest` or `sha256:...`
    Tag: string;
    class function Parse(const Text: string): TReference; static;
    function ToString: string;
  end;

  TImage = record
    // The SHA-256 of the configuration in hexadecimal: the name of the image on the disk
    Id: string;
    Layers: TArray<string>;
    LayerTypes: TArray<string>;
    DiffIds: TArray<string>;
    Entrypoint, Cmd, Env: TArray<string>;
    User, WorkingDir: string;
    // What `puybox build` has put over the layers, the topmost last: names below ROOT/layers
    Overlays: TArray<string>;
    // The directories of the root file system below ROOT, the topmost first
    function Lowers: TArray<string>;
  end;

  TRegistry = class(TRefObject)
  private
    FRoot: string;
    FServer: string;
    FAuthorization: string;
    procedure Authenticate(const Challenge: string);
    procedure Download(const Path, Accept, FileName: string);
    function RefFile(const Reference: TReference): string;
    procedure FetchBlob(const Reference: TReference; const Digest: string);
    function FetchManifest(const Reference: TReference; const Tag: string): string;
  public
    constructor Create(const Root: string; const Server: string = 'https://registry-1.docker.io');
    // Always asks the registry; the blobs that are there already are not fetched again
    procedure Pull(const Name: string);
    // The image of the last pull, pulled now when there was none
    function Get(const Name: string): TImage;
    function BlobFile(const Digest: string): string;
    // Gives a built image a name
    procedure Tag(const Name: string; const Image: TImage);
  end;

// The name of this computer's CPU in an image index
function Architecture: string;

implementation

uses
  Puy.Json,
  Puy.Net.Http,
  Puy.Net.HttpClient,
  Puybox.Base,
  System.Classes,
  System.Hash,
  System.IOUtils;

const
  IndexTypes = 'application/vnd.oci.image.index.v1+json, ' +
      'application/vnd.docker.distribution.manifest.list.v2+json';
  ManifestTypes = 'application/vnd.oci.image.manifest.v1+json, ' +
      'application/vnd.docker.distribution.manifest.v2+json';

function Architecture: string;
begin
  case TOSVersion.Architecture of
    TOSVersion.TArchitecture.arIntelX64: Result := 'amd64';
    TOSVersion.TArchitecture.arARM64: Result := 'arm64';
  else
    raise EPuybox.Create('only x64 and arm64 are supported');
  end;
end;

function IsNameText(const Text, Special: string): Boolean;
begin
  Result := Text <> '';
  for var C in Text do
    if not (((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
        ((C >= '0') and (C <= '9')) or (Special.IndexOf(C) >= 0)) then
      Exit(False);
end;

procedure CheckDigest(const Digest: string);
begin
  // It becomes a file name
  if not Digest.StartsWith('sha256:') or (Length(Digest) <> 71) or
      not IsNameText(Digest.Substring(7), '') then
    raise EPuybox.CreateFmt('unsupported digest: %s', [Digest]);
end;

{ TReference }

class function TReference.Parse(const Text: string): TReference;
begin
  var Name := Text;
  Result := Default(TReference);
  Result.Tag := 'latest';
  var At := Name.IndexOf('@');
  if At >= 0 then
  begin
    Result.Tag := Name.Substring(At + 1);
    CheckDigest(Result.Tag);
    Name := Name.Substring(0, At);
  end;
  var Colon := Name.LastIndexOf(':');
  if Colon > Name.LastIndexOf('/') then
  begin
    if At < 0 then
      Result.Tag := Name.Substring(Colon + 1);
    Name := Name.Substring(0, Colon);
  end;
  var Slash := Name.IndexOf('/');
  if Slash >= 0 then
  begin
    // The first part is a host when it looks like one
    var First := Name.Substring(0, Slash);
    if First = 'docker.io' then
      Name := Name.Substring(Slash + 1)
    else if First.Contains('.') or First.Contains(':') or (First = 'localhost') then
      raise EPuybox.CreateFmt('only images of Docker Hub are supported: %s', [Text]);
  end;
  if (Name <> '') and not Name.Contains('/') then
    Name := 'library/' + Name;
  if not IsNameText(Name, '/._-') or not IsNameText(Result.Tag, '._-:') or
      Name.Contains('..') or Name.Contains('//') or Name.EndsWith('/') then
    raise EPuybox.CreateFmt('invalid image name: %s', [Text]);
  Result.Repository := Name;
end;

function TReference.ToString: string;
begin
  Result := Repository + ':' + Tag;
end;

{ TImage }

function TImage.Lowers: TArray<string>;
begin
  Result := nil;
  for var Overlay in Overlays do
    Result := ['layers/' + Overlay] + Result;
  Result := Result + ['images/' + Id];
end;

{ TRegistry }

constructor TRegistry.Create(const Root: string; const Server: string);
begin
  inherited Create;
  FRoot := Root;
  FServer := Server;
end;

function TRegistry.BlobFile(const Digest: string): string;
begin
  CheckDigest(Digest);
  Result := FRoot + '/blobs/sha256/' + Digest.Substring(7);
end;

function TRegistry.RefFile(const Reference: TReference): string;
begin
  Result := FRoot + '/refs/' + Sha256(Reference.ToString);
end;

// Challenge: Bearer realm="URL",service="NAME",scope="SCOPE"
procedure TRegistry.Authenticate(const Challenge: string);
begin
  if not Challenge.StartsWith('Bearer ') then
    raise EPuybox.CreateFmt('unsupported authentication: %s', [Challenge]);
  var Realm := '';
  var Query := '';
  var Parts := Challenge.Substring(7).Split(['"']);
  for var I := 0 to Length(Parts) div 2 - 1 do
  begin
    var Name := Parts[2 * I].Replace(',', '').Replace('=', '').Trim;
    var Value := Parts[2 * I + 1];
    if Name = 'realm' then
      Realm := Value
    else if (Name = 'service') or (Name = 'scope') then
      Query := Query + '&' + Name + '=' + Value;
  end;
  var Response := THTTPClient.Create.Get(Realm + '?' + Query.Substring(1));
  if Response.StatusCode <> 200 then
    raise EPuybox.CreateFmt('no token from %s: HTTP %d', [Realm, Response.StatusCode]);
  FAuthorization := 'Bearer ' +
      TJSONValue.Parse(Response.ContentAsString).GetValue<string>('token');
end;

procedure TRegistry.Download(const Path, Accept, FileName: string);
begin
  var Client := THTTPClient.Create;
  Client.ResponseTimeout := 600000;
  var Limits := Client.Limits;
  Limits.MaxBodySize := Int64(16) * 1024 * 1024 * 1024;
  Client.Limits := Limits;
  for var Attempt := 1 to 2 do
  begin
    var Headers := THttpHeaders.Create;
    if Accept <> '' then
      Headers.Add('Accept', Accept);
    // The client drops this header when it is redirected to another host (Registry_test)
    if FAuthorization <> '' then
      Headers.Add('Authorization', FAuthorization);
    var Response := Client.OpenStream('GET', FServer + Path, nil, Headers);
    if (Response.StatusCode = 401) and (Attempt = 1) then
    begin
      Authenticate(Response.HeaderValue('WWW-Authenticate'));
      Continue;
    end;
    if Response.StatusCode <> 200 then
      raise EPuybox.CreateFmt('%s%s: HTTP %d', [FServer, Path, Response.StatusCode]);
    var Target := TFile.Create(FileName);
    Target.CopyFrom(Response.ContentStream, 0);
    Target.Close;
    Exit;
  end;
end;

procedure TRegistry.FetchBlob(const Reference: TReference; const Digest: string);
begin
  var Target := BlobFile(Digest);
  if TFile.Exists(Target) then
    Exit;
  Note('fetching ' + Digest.Substring(0, 19));
  Download('/v2/' + Reference.Repository + '/blobs/' + Digest, '', Target + '.part');
  var Actual := LowerCase(THashSHA2.GetHashStringFromFile(Target + '.part'));
  if 'sha256:' + Actual <> Digest then
  begin
    TFile.Delete(Target + '.part');
    raise EPuybox.CreateFmt('%s: the content has the digest sha256:%s', [Digest, Actual]);
  end;
  if not RenameFile(Target + '.part', Target) then
    raise EPuybox.CreateFmt('cannot write %s', [Target]);
end;

// Returns the digest. A manifest is a blob like the others once it is here
function TRegistry.FetchManifest(const Reference: TReference; const Tag: string): string;
begin
  if Tag.StartsWith('sha256:') and TFile.Exists(BlobFile(Tag)) then
    Exit(Tag);
  var Part := FRoot + '/blobs/sha256/manifest.part';
  Download(
    '/v2/' + Reference.Repository + '/manifests/' + Tag,
    IndexTypes + ', ' + ManifestTypes,
    Part
  );
  Result := 'sha256:' + LowerCase(THashSHA2.GetHashStringFromFile(Part));
  if Tag.StartsWith('sha256:') and (Tag <> Result) then
  begin
    TFile.Delete(Part);
    raise EPuybox.CreateFmt('%s: the manifest has the digest %s', [Tag, Result]);
  end;
  if not RenameFile(Part, BlobFile(Result)) then
    raise EPuybox.CreateFmt('cannot write %s', [BlobFile(Result)]);
end;

procedure TRegistry.Pull(const Name: string);
begin
  var Reference := TReference.Parse(Name);
  TDirectory.CreateDirectory(FRoot + '/blobs/sha256');
  TDirectory.CreateDirectory(FRoot + '/refs');
  Note('pulling ' + Reference.ToString);
  var Digest := FetchManifest(Reference, Reference.Tag);
  var Manifest := TJSONValue.Parse(ReadText(BlobFile(Digest)));
  if Manifest.FindValue('manifests') is TJSONArray then
  begin
    Digest := '';
    for var Item in Manifest.FindValue('manifests') as TJSONArray do
      if (Item.FindValue('platform') <> nil) and
          (Item.GetValue<string>('platform.os') = 'linux') and
          (Item.GetValue<string>('platform.architecture') = Architecture) then
      begin
        Digest := Item.GetValue<string>('digest');
        Break;
      end;
    if Digest = '' then
      raise EPuybox.CreateFmt('%s has no image for linux/%s', [Name, Architecture]);
    Digest := FetchManifest(Reference, Digest);
    Manifest := TJSONValue.Parse(ReadText(BlobFile(Digest)));
  end;
  FetchBlob(Reference, Manifest.GetValue<string>('config.digest'));
  for var Layer in Manifest.GetValue<TJSONArray>('layers') do
    FetchBlob(Reference, Layer.GetValue<string>('digest'));
  WriteTextAtomic(RefFile(Reference), Digest);
end;

function StringsOf(const Value: TJSONValue): TArray<string>;
begin
  Result := nil;
  if Value is TJSONArray then
    for var Item in Value as TJSONArray do
      Result := Result + [Item.Value];
end;

function TextAt(const Value: TJSONValue; const Path: string): string;
begin
  var Found := Value.FindValue(Path);
  Result := '';
  if (Found <> nil) and not Found.Null then
    Result := Found.Value;
end;

function TRegistry.Get(const Name: string): TImage;
begin
  var Reference := TReference.Parse(Name);
  if not TFile.Exists(RefFile(Reference)) then
    Pull(Name);
  var Ref := ReadText(RefFile(Reference));
  // Not the digest of a manifest, but an image of `puybox build`
  if Ref.StartsWith('{') then
    Exit(TJson.Deserialize<TImage>(Ref));
  var Manifest := TJSONValue.Parse(ReadText(BlobFile(Ref)));
  var ConfigDigest := Manifest.GetValue<string>('config.digest');
  Result := Default(TImage);
  Result.Id := ConfigDigest.Substring(7);
  for var Layer in Manifest.GetValue<TJSONArray>('layers') do
  begin
    Result.Layers := Result.Layers + [Layer.GetValue<string>('digest')];
    Result.LayerTypes := Result.LayerTypes + [Layer.GetValue<string>('mediaType')];
  end;
  var Config := TJSONValue.Parse(ReadText(BlobFile(ConfigDigest)));
  if TextAt(Config, 'architecture') <> Architecture then
    raise EPuybox.CreateFmt('%s is not for linux/%s', [Name, Architecture]);
  Result.DiffIds := StringsOf(Config.FindValue('rootfs.diff_ids'));
  if Length(Result.DiffIds) <> Length(Result.Layers) then
    raise EPuybox.CreateFmt('%s: the layers do not match the configuration', [Name]);
  Result.Entrypoint := StringsOf(Config.FindValue('config.Entrypoint'));
  Result.Cmd := StringsOf(Config.FindValue('config.Cmd'));
  Result.Env := StringsOf(Config.FindValue('config.Env'));
  Result.User := TextAt(Config, 'config.User');
  Result.WorkingDir := TextAt(Config, 'config.WorkingDir');
end;

procedure TRegistry.Tag(const Name: string; const Image: TImage);
begin
  var Reference := TReference.Parse(Name);
  if Reference.Tag.StartsWith('sha256:') then
    raise EPuybox.CreateFmt('a digest cannot be the name of a built image: %s', [Name]);
  TDirectory.CreateDirectory(FRoot + '/refs');
  WriteTextAtomic(RefFile(Reference), TJson.Serialize<TImage>(Image));
end;

end.
