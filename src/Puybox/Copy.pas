unit Puybox.Copy;

// COPY: which files of the context or of another stage are meant, a digest of them for the cache, and
// the copying itself. The copying happens in a process with a mount namespace of its own, because it
// needs to see the files of the image below it: an existing directory, a link, the names of users.

interface

uses
  Puy.Paths,
  Puybox.Patterns,
  Puybox.RootFs,
  System.SysUtils;

const
  // What App looks for in TAppWorker.Role
  CopyRole = 'copy';

type
  TCopyRequest = record
    // Gets the files in its writable layer
    Bundle: TBundle;
    // The directory of the context, or the layers of another image
    Context: string;
    FromLowers: TArray<string>;
    // The contents of .dockerignore
    Ignore: string;
    // With wildcards. Without any, only the directory of the target is made
    Sources: TArray<string>;
    // Absolute. A directory when it ends with `/`
    Target: string;
    // Empty for the permissions of the source, and for root or the owner in the other image
    Owner, Mode: string;
  end;

// Of the names, the contents and the permissions, but not of the times
function DigestOfSources(const Request: TCopyRequest): string;
// Raises with the message of the process when it fails
procedure RunCopy(const Request: TCopyRequest);
// The role. Returns the exit code
function CopyMain(const Bundle: string): Integer;

implementation

uses
  Puy.Json,
  Puy.Process,
  Puybox.Base,
  Puybox.Dockerfile,
  System.Classes,
  System.Hash,
  System.IOUtils;

type
  TItem = record
    // In the source
    Path: string;
    // Below the target. Empty for the source itself, when it is a directory
    Relative: string;
    Info: TFileSystemInfo;
  end;

  TScanner = class(TRefObject)
  private
    FRoot: TDirectoryScope;
    FIgnore: TIgnore;
    procedure AddTree(const Path, Relative: string);
    procedure Match(const Directory: string; const Parts: TArray<string>; const Pattern: string);
    procedure AddSource(const Path, Name: string);
  public
    Items: TArray<TItem>;
    // Of the sources
    Count: Integer;
    HasDirectory: Boolean;
    constructor Create(const Root: TDirectoryScope; const Request: TCopyRequest);
  end;

function JoinPath(const Directory, Name: string): string;
begin
  Result := Directory;
  if (Directory <> '') and (Name <> '') then
    Result := Result + '/';
  Result := Result + Name;
end;

// `.` for the root, as TDirectoryScope wants it
function InScope(const Path: string): string;
begin
  Result := Path;
  if Result = '' then
    Result := '.';
end;

{ TScanner }

constructor TScanner.Create(const Root: TDirectoryScope; const Request: TCopyRequest);
begin
  inherited Create;
  FRoot := Root;
  FIgnore := TIgnore.Parse(Request.Ignore);
  for var Source in Request.Sources do
  begin
    var Before := Count;
    var Parts: TArray<string> := nil;
    for var Part in Source.Split(['/']) do
      if Part = '..' then
        raise EPuybox.CreateFmt('%s leaves the context', [Source])
      else if (Part <> '') and (Part <> '.') then
        Parts := Parts + [Part];
    Match('', Parts, Source);
    if Count = Before then
      raise EPuybox.CreateFmt(
        '%s does not exist, or .dockerignore leaves it out',
        [Source]
      );
  end;
end;

// Goes down along the parts of the pattern
procedure TScanner.Match(
  const Directory: string;
  const Parts: TArray<string>;
  const Pattern: string
);
begin
  if Parts = nil then
  begin
    AddSource(Directory, LastPart(Directory));
    Exit;
  end;
  var Rest := Copy(Parts, 1, Length(Parts) - 1);
  if not HasWildcard(Parts[0]) then
  begin
    var Path := JoinPath(Directory, Parts[0]);
    if FRoot.Exists(ResolveInRoot(FRoot, Path), False) then
      Match(Path, Rest, Pattern);
    Exit;
  end;
  var Resolved := InScope(ResolveInRoot(FRoot, Directory));
  if FRoot.GetInfo(Resolved, False).Kind = TFileKind.fkDirectory then
    for var Entry in FRoot.GetEntries(Resolved) do
      if MatchName(Parts[0], Entry.Name) then
      begin
        var Path := JoinPath(Directory, Entry.Name);
        if (Rest = nil) or FRoot.Exists(ResolveInRoot(FRoot, Path), False) then
          Match(Path, Rest, Pattern);
      end;
end;

// A source that is a link stands for what it points to; the links in a directory stay links
procedure TScanner.AddSource(const Path, Name: string);
begin
  var Resolved := ResolveInRoot(FRoot, Path);
  if not FRoot.Exists(InScope(Resolved), False) then
    Exit;
  var Info := FRoot.GetInfo(InScope(Resolved), False);
  var IsDirectory := Info.Kind = TFileKind.fkDirectory;
  var Ignored := (Path <> '') and FIgnore.IsIgnored(Path);
  if Ignored and not (IsDirectory and FIgnore.HasExceptions) then
    Exit;
  Inc(Count);
  if IsDirectory then
  begin
    HasDirectory := True;
    AddTree(Resolved, '');
    Exit;
  end;
  var Item := Default(TItem);
  Item.Path := Resolved;
  Item.Relative := Name;
  Item.Info := Info;
  Items := Items + [Item];
end;

procedure TScanner.AddTree(const Path, Relative: string);
begin
  for var Entry in FRoot.GetEntries(InScope(Path)) do
  begin
    var Item := Default(TItem);
    Item.Path := JoinPath(Path, Entry.Name);
    Item.Relative := JoinPath(Relative, Entry.Name);
    var IsDirectory := Entry.Kind = TFileKind.fkDirectory;
    var Ignored := FIgnore.IsIgnored(Item.Path);
    if Entry.Kind = TFileKind.fkOther then
    begin
      if not Ignored then
        Note('left out, because it is a device, a socket or a FIFO: ' + Item.Path);
      Continue;
    end;
    if not Ignored then
    begin
      Item.Info := FRoot.GetInfo(Item.Path, False);
      Items := Items + [Item];
    end;
    if IsDirectory and (not Ignored or FIgnore.HasExceptions) then
      AddTree(Item.Path, Item.Relative);
  end;
end;

{ The digest }

function DigestOfSources(const Request: TCopyRequest): string;
begin
  var Root := TDirectoryScope.Create(Request.Context, TScopeLinks.NoLinks);
  var Hash := THashSHA2.Create;
  for var Item in TScanner.Create(Root, Request).Items do
  begin
    var Mode := 0;
    for var Permission in Item.Info.Permissions do
      Mode := Mode or (1 shl Ord(Permission));
    var Content := '';
    case Item.Info.Kind of
      TFileKind.fkFile:
      begin
        var Source := Root.OpenRead(Item.Path);
        Content := THashSHA2.GetHashString(Source);
        Source.Close;
      end;
      TFileKind.fkSymLink: Content := Root.GetSymLinkTarget(Item.Path);
    end;
    // No name has a #0
    Hash.Update(
      JoinStrings([IntToStr(Ord(Item.Info.Kind)), IntToStr(Mode), Item.Relative, Content, ''], #0)
    );
  end;
  Result := LowerCase(Hash.HashAsString);
end;

{ The copying }

// Three or four octal digits
function ReadMode(const Text: string): TFilePermissions;
begin
  Result := [];
  if (Length(Text) < 3) or (Length(Text) > 4) then
    raise EPuybox.CreateFmt('--chmod must be an octal number such as 755: %s', [Text]);
  var Value := 0;
  for var C in Text do
  begin
    if (C < '0') or (C > '7') then
      raise EPuybox.CreateFmt('--chmod must be an octal number such as 755: %s', [Text]);
    Value := Value * 8 + Ord(C) - Ord('0');
  end;
  // From the lowest bit on
  var Bits: TArray<TFilePermission> := [
    TFilePermission.fpOtherExecute,
    TFilePermission.fpOtherWrite,
    TFilePermission.fpOtherRead,
    TFilePermission.fpGroupExecute,
    TFilePermission.fpGroupWrite,
    TFilePermission.fpGroupRead,
    TFilePermission.fpOwnerExecute,
    TFilePermission.fpOwnerWrite,
    TFilePermission.fpOwnerRead,
    TFilePermission.fpSticky,
    TFilePermission.fpSetGroupId,
    TFilePermission.fpSetUserId
  ];
  for var I := 0 to High(Bits) do
    if Value and (1 shl I) <> 0 then
      Include(Result, Bits[I]);
end;

type
  TCopier = class(TRefObject)
  private
    FFrom, FTo: TDirectoryScope;
    // With what --chown and --chmod say
    FNew: TNewDirectory;
    FHasMode: Boolean;
    // Files of another image keep their owner
    FKeepOwner: Boolean;
    // The last directory that was looked up, for all the files in it
    FParent, FResolved: string;
    procedure Finish(const Target: string; const Item: TItem);
    function DirectoryFor(const Parent: string): string;
    procedure CopyItem(const Item: TItem; const Target: string);
  public
    constructor Create(const Source, Target: TDirectoryScope; const Request: TCopyRequest);
    procedure Run(const Request: TCopyRequest);
  end;

constructor TCopier.Create(const Source, Target: TDirectoryScope; const Request: TCopyRequest);
begin
  inherited Create;
  FFrom := Source;
  FTo := Target;
  FParent := #0;
  FNew := TNewDirectory.Plain;
  FNew.HasOwner := Request.Owner <> '';
  if FNew.HasOwner then
  begin
    var Owner := FindOwner(Target, Request.Owner);
    FNew.UserId := Owner.UserId;
    FNew.GroupId := Owner.GroupId;
  end;
  FKeepOwner := (Request.FromLowers <> nil) and not FNew.HasOwner;
  FHasMode := Request.Mode <> '';
  if FHasMode then
    FNew.Permissions := ReadMode(Request.Mode);
end;

procedure TCopier.Finish(const Target: string; const Item: TItem);
begin
  if FKeepOwner then
    FTo.SetOwner(Target, Item.Info.UserId, Item.Info.GroupId, False)
  else
    FTo.SetOwner(Target, FNew.UserId, FNew.GroupId, False);
  if Item.Info.Kind = TFileKind.fkSymLink then
    Exit;
  // After the owner: a change of it can clear permissions
  if FHasMode then
    FTo.SetPermissions(Target, FNew.Permissions)
  else
    FTo.SetPermissions(Target, Item.Info.Permissions);
end;

function TCopier.DirectoryFor(const Parent: string): string;
begin
  if Parent <> FParent then
  begin
    FResolved := MakeDirectories(FTo, Parent, FNew);
    FParent := Parent;
  end;
  Result := FResolved;
end;

procedure TCopier.CopyItem(const Item: TItem; const Target: string);
begin
  if Item.Info.Kind = TFileKind.fkDirectory then
  begin
    // One that is there already keeps its owner and permissions
    var Resolved := ResolveInRoot(FTo, Target);
    var IsNew := not FTo.Exists(InScope(Resolved), False);
    MakeDirectories(FTo, Resolved, FNew);
    if IsNew then
      Finish(Resolved, Item);
    Exit;
  end;
  var Path := JoinPath(DirectoryFor(ParentOf(Target)), LastPart(Target));
  if FTo.Exists(Path, False) then
  begin
    if FTo.GetInfo(Path, False).Kind = TFileKind.fkDirectory then
      raise EPuybox.CreateFmt('/%s is a directory, but the source is not', [Path]);
    FTo.DeleteFile(Path);
  end;
  if Item.Info.Kind = TFileKind.fkSymLink then
    FTo.CreateSymLink(Path, FFrom.GetSymLinkTarget(Item.Path))
  else
  begin
    var Source := FFrom.OpenRead(Item.Path);
    var Written := FTo.CreateNew(Path, [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite]);
    Written.CopyFrom(Source, 0);
    Written.Close;
    Source.Close;
  end;
  Finish(Path, Item);
  if Item.Info.Kind = TFileKind.fkFile then
    FTo.SetLastWriteInstant(Path, TInstant.FromUnixNanos(Item.Info.Modified));
end;

procedure TCopier.Run(const Request: TCopyRequest);
begin
  if Request.Sources = nil then
  begin
    MakeDirectories(FTo, Request.Target, FNew);
    Exit;
  end;
  var Scanner := TScanner.Create(FFrom, Request);
  var Target := ResolveInRoot(FTo, Request.Target);
  var IntoDirectory := Request.Target.EndsWith('/') or Scanner.HasDirectory;
  if not IntoDirectory then
  begin
    IntoDirectory := FTo.Exists(InScope(Target), False) and
        (FTo.GetInfo(InScope(Target), False).Kind = TFileKind.fkDirectory);
    if not IntoDirectory and (Scanner.Count > 1) then
      raise EPuybox.CreateFmt(
        'with more than one source the target must end with /: %s',
        [Request.Target]
      );
  end;
  if IntoDirectory then
    MakeDirectories(FTo, Target, FNew);
  for var Item in Scanner.Items do
    if IntoDirectory then
      CopyItem(Item, JoinPath(Target, Item.Relative))
    else
      CopyItem(Item, Target);
end;

{ The process }

function RequestFile(const Bundle: string): string;
begin
  Result := Bundle + '/copy.json';
end;

procedure RunCopy(const Request: TCopyRequest);
begin
  Request.Bundle.Prepare;
  TFile.WriteAllText(RequestFile(Request.Bundle.Directory), TJson.Serialize<TCopyRequest>(Request));
  var Done := TCommand.CreateRole(CopyRole, [Request.Bundle.Directory])
      .NewNamespaces([TNamespace.Mount])
      .NewProcessGroup
      .KillOnParentExit
      .Output(False);
  if not Done.Status.Success then
    raise EPuybox.Create(Done.StderrText.Replace('puybox: ', '').Trim);
  Write(ErrOutput, Done.StderrText);
  Flush(ErrOutput);
end;

function CopyMain(const Bundle: string): Integer;
begin
  var Request := TJson.Deserialize<TCopyRequest>(ReadText(RequestFile(Bundle)));
  var Source: TDirectoryScope := nil;
  if Request.FromLowers <> nil then
  begin
    var From := Request.Bundle;
    From.Lowers := Request.FromLowers;
    Source := MountLowers(From, Bundle + '/from');
  end
  else if Request.Sources <> nil then
    Source := TDirectoryScope.Create(Request.Context, TScopeLinks.NoLinks);
  TCopier.Create(Source, MountBundle(Request.Bundle), Request).Run(Request);
  Result := 0;
end;

end.
