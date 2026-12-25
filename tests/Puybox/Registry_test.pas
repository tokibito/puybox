unit Puybox.Registry_test;

interface

implementation

uses
  Puy.Testing,
  Puybox.Base,
  Puybox.Layers,
  Puybox.Registry,
  Puybox.Support,
  System.IOUtils,
  System.SysUtils;

function BytesOf(const Text: string): TBytes;
begin
  Result := TEncoding.UTF8.GetBytes(Text);
end;

// Puts an image with one layer on the servers; returns the digest of the layer
function PutImage(const Server, Blobs: TFakeServer): string;
begin
  var Layer := TTarBuilder.Create.Add('0', 'hello', 'world').Bytes;
  var Packed_ := GZip(Layer);
  Result := 'sha256:' + Sha256(Packed_);
  Blobs.Put('/v2/a/b/blobs/' + Result, Packed_);
  var Config := '{"architecture": "' + Architecture + '", "os": "linux", "config": ' +
      '{"Env": ["A=1"], "Cmd": ["run"], "User": "u", "WorkingDir": "/w", "Entrypoint": null}, ' +
      '"rootfs": {"type": "layers", "diff_ids": ["sha256:' + Sha256(Layer) + '"]}}';
  Blobs.Put('/v2/a/b/blobs/sha256:' + Sha256(Config), BytesOf(Config));
  var Manifest := '{"schemaVersion": 2, "config": {"digest": "sha256:' + Sha256(Config) +
      '"}, "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", ' +
      '"digest": "' + Result + '"}]}';
  Server.Put('/v2/a/b/manifests/sha256:' + Sha256(Manifest), BytesOf(Manifest));
  Server.Put(
    '/v2/a/b/manifests/latest',
    BytesOf(
      '{"manifests": [{"digest": "sha256:00", "platform": {"os": "linux", ' +
          '"architecture": "s390x"}}, {"digest": "sha256:' + Sha256(Manifest) +
          '", "platform": {"os": "linux", "architecture": "' + Architecture + '"}}]}'
    )
  );
end;

[Test]
procedure PullsVerifiesAndCaches;
begin
  var Work := TWorkDir.Create;
  var Server := TFakeServer.Create;
  Server.Token := 'secret';
  Server.TokenUrl := Server.Url;
  // Another host as far as HTTP is concerned: another port
  var Blobs := TFakeServer.Create;
  Server.MovedTo := Blobs.Url;
  try
    PutImage(Server, Blobs);
    var Registry := TRegistry.Create(Work.Path, Server.Url);
    var Image := Registry.Get('a/b');
    Assert(JoinStrings(Image.Env, ' ') = 'A=1');
    Assert(JoinStrings(Image.Cmd, ' ') = 'run');
    Assert(Image.Entrypoint = nil);
    Assert((Image.User = 'u') and (Image.WorkingDir = '/w'));
    Assert(Length(Blobs.Requests) = 2);
    // Without the token
    for var Request in Blobs.Requests do
      Assert(Request.EndsWith(' '), Request);
    Assert(Server.Requests[High(Server.Requests)].EndsWith(' Bearer secret'));
    Assert(ReadText(UnpackImage(Work.Path, Registry, Image) + '/hello') = 'world');

    // Now it needs no server
    var Before := Length(Server.Requests);
    Assert(Registry.Get('a/b').Id = Image.Id);
    Assert(Length(Server.Requests) = Before);
    // A new pull asks for the manifest and fetches no blob again
    Registry.Pull('a/b');
    Assert(Length(Server.Requests) = Before + 1);
    Assert(Length(Blobs.Requests) = 2);
  finally
    Server.Stop;
    Blobs.Stop;
  end;
end;

[Test]
procedure RefusesAWrongBlob;
begin
  var Work := TWorkDir.Create;
  var Server := TFakeServer.Create;
  try
    var Digest := PutImage(Server, Server);
    Server.Contents[0][20] := Server.Contents[0][20] xor 1;
    var Registry := TRegistry.Create(Work.Path, Server.Url);
    var E := AssertRaises<EPuybox>(
      procedure
      begin
        Registry.Pull('a/b');
      end
    );
    Assert(E.Message.Contains(Digest + ': the content has the digest'), E.Message);
    Assert(not TFile.Exists(Registry.BlobFile(Digest)));
  finally
    Server.Stop;
  end;
end;

[Test]
procedure ReadsReferences;
begin
  Assert(TReference.Parse('nginx').ToString = 'library/nginx:latest');
  Assert(TReference.Parse('nginx:alpine').ToString = 'library/nginx:alpine');
  Assert(TReference.Parse('valkey/valkey:8-alpine').ToString = 'valkey/valkey:8-alpine');
  Assert(TReference.Parse('docker.io/library/a:b').ToString = 'library/a:b');
  var Bad: TArray<string> := ['', 'ghcr.io/a/b', 'localhost:5000/a', '../a', 'a:b c', 'a@sha256:1'];
  for var Name in Bad do
    AssertRaises<EPuybox>(
      procedure
      begin
        TReference.Parse(Name);
      end
    );
end;

end.
