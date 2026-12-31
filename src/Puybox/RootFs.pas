unit Puybox.RootFs;

// The root file system of a container while nothing runs in it: the overlay, and the names in it as
// a process in the container would see them. All of it happens in a mount namespace of its own
// (Launch and Copy), so the host never sees the mounts.

interface

uses
  Puy.Paths,
  System.SysUtils;

const
  // Layers of puybox itself, which stay below what one call of mount takes (4096 bytes)
  MostOverlays = 100;

type
  // What an overlay is made of
  TBundle = record
    // Holds the directories upper, work and merged
    Directory: string;
    // Lowers are relative to it: that keeps the options of the mount short
    Root: string;
    // The topmost first
    Lowers: TArray<string>;
    function Upper: string;
    function Merged: string;
    // Without the mount
    procedure Prepare;
  end;

  TUser = record
    UserId, GroupId: Cardinal;
    ExtraGroups: TArray<Cardinal>;
    Home: string;
  end;

  // The attributes of the directories that MakeDirectories makes
  TNewDirectory = record
    HasOwner: Boolean;
    UserId, GroupId: Cardinal;
    Permissions: TFilePermissions;
    // rwxr-xr-x, of root
    class function Plain: TNewDirectory; static;
  end;

// Changes the working directory. Returns the root; no name in it can lead out
function MountBundle(const Bundle: TBundle): TDirectoryScope;
// Without a writable layer
function MountLowers(const Bundle: TBundle; const Target: string): TDirectoryScope;

// Follows the symbolic links in Path as after a change of the root: an absolute one starts at Root.
// What does not exist stays as it is. The result is relative, and empty for the root itself
function ResolveInRoot(
  const Root: TDirectoryScope;
  const Path: string;
  FollowLast: Boolean = True
): string;
// Makes the missing directories of Path, which may go through links
function MakeDirectories(
  const Root: TDirectoryScope;
  const Path: string;
  const Attributes: TNewDirectory
): string;
// The same, but takes away what is in the way, be it a link: for the place of a mount
procedure MakeRealDirectories(const Root: TDirectoryScope; const Path: string);
// The place for the mount of a directory or a file. Kept are the places where folders of the host are
// mounted already: nothing is taken away in them, but it raises
procedure MakeMountPoint(
  const Root: TDirectoryScope;
  const Path: string;
  IsFile: Boolean;
  const Kept: TArray<string>
);
procedure ReplaceText(const Root: TDirectoryScope; const Name, Text: string);

// User is NAME, UID, NAME:GROUP and so on
function FindUser(const Root: TDirectoryScope; const User: string): TUser;
// The same for files: a number alone is the group too
function FindOwner(const Root: TDirectoryScope; const User: string): TUser;

implementation

uses
  Puy.Containers,
  Puybox.Base,
  Puybox.Host,
  System.IOUtils;

const
  PlainMode: TFilePermissions = [
    TFilePermission.fpOwnerRead,
    TFilePermission.fpOwnerWrite,
    TFilePermission.fpOwnerExecute,
    TFilePermission.fpGroupRead,
    TFilePermission.fpGroupExecute,
    TFilePermission.fpOtherRead,
    TFilePermission.fpOtherExecute
  ];

{ TBundle }

function TBundle.Upper: string;
begin
  Result := Directory + '/upper';
end;

function TBundle.Merged: string;
begin
  Result := Directory + '/merged';
end;

procedure TBundle.Prepare;
begin
  for var Lower in Lowers do
    if not TDirectory.Exists(Root + '/' + Lower) then
      raise EPuybox.CreateFmt('a layer of the image is missing: %s/%s', [Root, Lower]);
  for var Name in ['/upper', '/work', '/merged'] do
    TDirectory.CreateDirectory(Directory + Name);
  // The root of the overlay has the attributes of the uppermost layer
  CopyOwnerAndMode(Root + '/' + Lowers[0], Upper);
end;

function LowerDirOption(const Bundle: TBundle): string;
begin
  SetCurrentDir(Bundle.Root);
  Result := '';
  for var Lower in Bundle.Lowers do
  begin
    if Result <> '' then
      Result := Result + ':';
    Result := Result + TMounts.OverlayPath(Lower);
  end;
  Result := 'lowerdir=' + Result;
end;

function MountBundle(const Bundle: TBundle): TDirectoryScope;
begin
  TMounts.Mount(
    'overlay',
    'puybox',
    Bundle.Merged,
    [
      LowerDirOption(Bundle),
      'upperdir=' + TMounts.OverlayPath(Bundle.Upper),
      'workdir=' + TMounts.OverlayPath(Bundle.Directory + '/work')
    ],
    [TMountFlag.NoDev]
  );
  Result := TDirectoryScope.Create(Bundle.Merged, TScopeLinks.NoLinks);
end;

function MountLowers(const Bundle: TBundle; const Target: string): TDirectoryScope;
begin
  TDirectory.CreateDirectory(Target);
  // An overlay without a writable layer needs two others
  if Length(Bundle.Lowers) = 1 then
    TMounts.Bind(Bundle.Root + '/' + Bundle.Lowers[0], Target, [TMountFlag.ReadOnly], False)
  else
    TMounts.Mount(
      'overlay',
      'puybox',
      Target,
      [LowerDirOption(Bundle)],
      [TMountFlag.ReadOnly, TMountFlag.NoDev]
    );
  Result := TDirectoryScope.Create(Target, TScopeLinks.NoLinks);
end;

{ Names }

function NonEmptyParts(const Path: string): TArray<string>;
begin
  Result := nil;
  for var Part in Path.Split(['/']) do
    if (Part <> '') and (Part <> '.') then
      Result := Result + [Part];
end;

function ResolveInRoot(
  const Root: TDirectoryScope;
  const Path: string;
  FollowLast: Boolean
): string;
begin
  Result := '';
  var Rest := NonEmptyParts(Path);
  var Links := 0;
  var Missing := False;
  while Rest <> nil do
  begin
    var Part := Rest[0];
    Rest := Copy(Rest, 1, Length(Rest) - 1);
    if Part = '..' then
    begin
      // Above the root is the root again
      Result := ParentOf(Result);
      Missing := False;
      Continue;
    end;
    var Next := Part;
    if Result <> '' then
      Next := Result + '/' + Part;
    // The kernel does not look below a file or something that is missing either
    Missing := Missing or not Root.Exists(Next, False);
    if not Missing and (FollowLast or (Rest <> nil)) and
        (Root.GetInfo(Next, False).Kind = TFileKind.fkSymLink) then
    begin
      Inc(Links);
      if Links > 40 then
        raise EPuybox.CreateFmt('too many symbolic links: %s', [Path]);
      var Target := Root.GetSymLinkTarget(Next);
      if Target.StartsWith('/') then
        Result := '';
      Rest := NonEmptyParts(Target) + Rest;
      Continue;
    end;
    Result := Next;
  end;
end;

function KindIn(const Root: TDirectoryScope; const Name: string; out Kind: TFileKind): Boolean;
begin
  Kind := TFileKind.fkOther;
  Result := Root.Exists(Name, False);
  if Result then
    Kind := Root.GetInfo(Name, False).Kind;
end;

class function TNewDirectory.Plain: TNewDirectory;
begin
  Result := Default(TNewDirectory);
  Result.Permissions := PlainMode;
end;

function MakeDirectories(
  const Root: TDirectoryScope;
  const Path: string;
  const Attributes: TNewDirectory
): string;
begin
  Result := ResolveInRoot(Root, Path);
  var Above: string := '.';
  var Done := '';
  for var Part in NonEmptyParts(Result) do
  begin
    if Done <> '' then
      Done := Done + '/';
    Done := Done + Part;
    var Kind: TFileKind;
    if not KindIn(Root, Done, Kind) then
    begin
      // As mkdir does below a directory with this bit
      var Parent := Root.GetInfo(Above);
      var Inherits := TFilePermission.fpSetGroupId in Parent.Permissions;
      var Permissions := Attributes.Permissions;
      if Inherits then
        Include(Permissions, TFilePermission.fpSetGroupId);
      Root.CreateNewDirectory(Done, Attributes.Permissions);
      if Attributes.HasOwner then
        Root.SetOwner(Done, Attributes.UserId, Attributes.GroupId)
      else if Inherits then
        Root.SetOwner(Done, 0, Parent.GroupId);
      Root.SetPermissions(Done, Permissions);
    end
    else if Kind <> TFileKind.fkDirectory then
      raise EPuybox.CreateFmt('/%s is not a directory', [Done]);
    Above := Done;
  end;
end;

procedure MakeRealDirectories(const Root: TDirectoryScope; const Path: string);
begin
  var Done := '';
  for var Part in NonEmptyParts(Path) do
  begin
    if Done <> '' then
      Done := Done + '/';
    Done := Done + Part;
    var Kind: TFileKind;
    var Exists := KindIn(Root, Done, Kind);
    if Exists and (Kind <> TFileKind.fkDirectory) then
      Root.DeleteFile(Done);
    if not Exists or (Kind <> TFileKind.fkDirectory) then
      Root.CreateNewDirectory(Done, PlainMode);
  end;
end;

procedure MakeMountPoint(
  const Root: TDirectoryScope;
  const Path: string;
  IsFile: Boolean;
  const Kept: TArray<string>
);
begin
  var Directories := Path;
  if IsFile then
    Directories := ParentOf(Path);
  for var Place in Kept do
    if Path.StartsWith(Place + '/') then
    begin
      var Done := Place;
      for var Part in NonEmptyParts(Path.Substring(Length(Place))) do
      begin
        Done := Done + '/' + Part;
        var Kind: TFileKind;
        if not KindIn(Root, Done, Kind) then
          Break;
        if (Kind <> TFileKind.fkDirectory) and
            (not IsFile or (Done <> Path) or
            (Kind = TFileKind.fkSymLink)) then
          raise EPuybox.CreateFmt(
            'cannot mount at /%s: /%s is in a folder of the host and no directory',
            [Path, Done]
          );
      end;
    end;
  MakeRealDirectories(Root, Directories);
  if not IsFile then
    Exit;
  var Kind: TFileKind;
  if KindIn(Root, Path, Kind) then
  begin
    if Kind = TFileKind.fkDirectory then
      raise EPuybox.CreateFmt('cannot mount a file at /%s, which is a directory', [Path]);
    if Kind <> TFileKind.fkSymLink then
      Exit;
    Root.DeleteFile(Path);
  end;
  Root.WriteAllText(Path, '');
end;

procedure ReplaceText(const Root: TDirectoryScope; const Name, Text: string);
begin
  // A link would lead the writing to another file
  if Root.Exists(Name, False) then
    Root.DeleteTree(Name);
  Root.WriteAllText(Name, Text);
end;

{ Users }

// The lines of /etc/passwd or /etc/group, split at the colons
function ReadTable(
  const Root: TDirectoryScope;
  const Name: string;
  Fields: Integer
): TArray<TArray<string>>;
begin
  Result := nil;
  var Kind: TFileKind;
  var Path := ResolveInRoot(Root, Name);
  if not KindIn(Root, Path, Kind) or (Kind <> TFileKind.fkFile) then
    Exit;
  for var Line in Root.ReadAllText(Path).Split([#10]) do
  begin
    var Parts := Line.Split([':']);
    if Length(Parts) >= Fields then
      Result := Result + [Parts];
  end;
end;

// False when it is not a number, but a name
function TryReadId(const Text: string; var Id: Cardinal): Boolean;
begin
  var Value: Int64;
  if not Int64.TryParse(Text, Value) then
    Exit(False);
  // The last number stands for no user or group
  if (Value < 0) or (Value >= High(Cardinal)) then
    raise EPuybox.CreateFmt('the image has an invalid user or group: %s', [Text]);
  Id := Cardinal(Value);
  Result := True;
end;

function ReadId(const Text: string): Cardinal;
begin
  Result := 0;
  if not TryReadId(Text, Result) then
    raise EPuybox.CreateFmt('the image has an invalid user or group: %s', [Text]);
end;

function FindUser(const Root: TDirectoryScope; const User: string): TUser;
begin
  Result := Default(TUser);
  Result.Home := '/';
  var UserPart := User;
  var GroupPart := '';
  var Colon := User.IndexOf(':');
  if Colon >= 0 then
  begin
    UserPart := User.Substring(0, Colon);
    GroupPart := User.Substring(Colon + 1);
  end;
  if UserPart = '' then
    UserPart := '0';
  var UserName := '';
  var Found := TryReadId(UserPart, Result.UserId);
  for var Row in ReadTable(Root, 'etc/passwd', 7) do
    if (Row[0] = UserPart) or (Row[2] = UserPart) then
    begin
      Found := True;
      UserName := Row[0];
      Result.UserId := ReadId(Row[2]);
      Result.GroupId := ReadId(Row[3]);
      Result.Home := Row[5];
      Break;
    end;
  if not Found then
    raise EPuybox.CreateFmt('the image has no user %s', [UserPart]);
  var Groups := ReadTable(Root, 'etc/group', 4);
  if GroupPart <> '' then
  begin
    Found := TryReadId(GroupPart, Result.GroupId);
    for var Row in Groups do
      if Row[0] = GroupPart then
      begin
        Found := True;
        Result.GroupId := ReadId(Row[2]);
      end;
    if not Found then
      raise EPuybox.CreateFmt('the image has no group %s', [GroupPart]);
  end
  else if UserName <> '' then
    for var Row in Groups do
      for var Member in Row[3].Split([',']) do
        if (Member = UserName) and (ReadId(Row[2]) <> Result.GroupId) then
          Result.ExtraGroups := Result.ExtraGroups + [ReadId(Row[2])];
  // The main group too, as for Docker
  Result.ExtraGroups := [Result.GroupId] + Result.ExtraGroups;
end;

function FindOwner(const Root: TDirectoryScope; const User: string): TUser;
begin
  Result := FindUser(Root, User);
  if StrToInt64Def(User, -1) >= 0 then
    Result.GroupId := Result.UserId;
end;

end.
