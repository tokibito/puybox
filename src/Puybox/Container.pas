unit Puybox.Container;

// One container: what the image and the caller ask for becomes a TLaunch.

interface

uses
  Puy.Process,
  Puybox.Host,
  Puybox.Registry;

type
  TContainerOptions = record
    Key, Name: string;
    HostName: string;
    HasCommand: Boolean;
    Command: TArray<string>;
    Environment: TArray<string>;
    Volumes: TArray<TVolumeMount>;
    MemoryLimit: Int64;
    // The contents of /etc/hosts and /etc/resolv.conf. No resolv.conf when it is empty
    Hosts, Resolv: string;
    WaitForNetwork: Boolean;
  end;

  TContainer = class(TRefObject)
  private
    FLaunch: TLaunch;
    FProcess: TChildProcess;
  public
    Name: string;
    constructor Create(const RootFs: string; const Image: TImage; const Options: TContainerOptions);
    procedure Start(const Stdin, Stdout, Stderr: TStdio);
    // Until the namespaces exist
    procedure WaitUntilReady;
    // To process 1 of the container
    procedure Terminate;
    procedure Kill;
    property Process: TChildProcess read FProcess;
  end;

function ExitCodeOf(const Status: TExitStatus): Integer;

implementation

uses
  Puybox.Base,
  Puybox.Runtime,
  System.IOUtils,
  System.SysUtils;

function ExitCodeOf(const Status: TExitStatus): Integer;
begin
  if Status.Kind = TExitKind.Signaled then
    Result := 128 + Status.SignalNumber
  else
    Result := Integer(Status.Code);
end;

// The lines of /etc/passwd or /etc/group in the image, split at the colons
function ReadTable(const RootFs, Name: string; Fields: Integer): TArray<TArray<string>>;
begin
  Result := nil;
  CheckParents(RootFs, Name);
  if PathKind(RootFs + '/' + Name) <> TPathKind.FileOrOther then
    Exit;
  for var Line in ReadText(RootFs + '/' + Name).Split([#10]) do
  begin
    var Parts := Line.Split([':']);
    if Length(Parts) >= Fields then
      Result := Result + [Parts];
  end;
end;

// User is NAME, UID, NAME:GROUP and so on. Returns the home directory
function FindUser(const RootFs, User: string; var Launch: TLaunch): string;
begin
  Result := '/';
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
  var Found := Int64.TryParse(UserPart, Launch.UserId);
  Launch.GroupId := 0;
  for var Row in ReadTable(RootFs, 'etc/passwd', 7) do
    if (Row[0] = UserPart) or (Row[2] = UserPart) then
    begin
      Found := True;
      UserName := Row[0];
      Launch.UserId := StrToInt64(Row[2]);
      Launch.GroupId := StrToInt64(Row[3]);
      Result := Row[5];
      Break;
    end;
  if not Found then
    raise EPuybox.CreateFmt('the image has no user %s', [UserPart]);
  var Groups := ReadTable(RootFs, 'etc/group', 4);
  if GroupPart <> '' then
  begin
    Found := Int64.TryParse(GroupPart, Launch.GroupId);
    for var Row in Groups do
      if Row[0] = GroupPart then
      begin
        Found := True;
        Launch.GroupId := StrToInt64(Row[2]);
      end;
    if not Found then
      raise EPuybox.CreateFmt('the image has no group %s', [GroupPart]);
  end
  else if UserName <> '' then
    for var Row in Groups do
      for var Member in Row[3].Split([',']) do
        if Member = UserName then
          Launch.ExtraGroups := Launch.ExtraGroups + [Row[2]];
end;

function HasVariable(const Environment: TArray<string>; const Name: string): Boolean;
begin
  Result := False;
  for var Item in Environment do
    if Item.StartsWith(Name + '=') then
      Exit(True);
end;

// Makes a directory in the writable layer. The parts that the image has keep their owner and
// mode. They are real directories, so a mount there cannot follow a link of the image
procedure MakeInUpper(const RootFs, Upper, Relative: string);
begin
  var Done := '';
  // Never look behind a symbolic link of the image: it would lead to the files of the host
  var InImage := True;
  for var Part in Relative.Split(['/']) do
  begin
    Done := Done + '/' + Part;
    InImage := InImage and (PathKind(RootFs + Done) = TPathKind.Directory);
    if TDirectory.Exists(Upper + Done) then
      Continue;
    TDirectory.CreateDirectory(Upper + Done);
    if InImage then
      CopyOwnerAndMode(RootFs + Done, Upper + Done);
  end;
end;

// Whether something of the image is on the way, be it a link
function ExistsInImage(const RootFs, Relative: string): Boolean;
begin
  Result := True;
  var Done := RootFs;
  for var Part in Relative.Split(['/']) do
  begin
    Done := Done + '/' + Part;
    case PathKind(Done) of
      TPathKind.Missing: Exit(False);
      TPathKind.Directory: ;
    else
      Exit;
    end;
  end;
end;

constructor TContainer.Create(
  const RootFs: string;
  const Image: TImage;
  const Options: TContainerOptions
);
begin
  inherited Create;
  Name := Options.Name;
  FLaunch.Lower := RootFs;
  FLaunch.HostName := Options.HostName;
  FLaunch.Volumes := Options.Volumes;
  FLaunch.WaitForNetwork := Options.WaitForNetwork;
  FLaunch.Command := Image.Entrypoint;
  if Options.HasCommand then
    FLaunch.Command := FLaunch.Command + Options.Command
  else
    FLaunch.Command := FLaunch.Command + Image.Cmd;
  if FLaunch.Command = nil then
    raise EPuybox.CreateFmt('%s: the image has no command, and none was given', [Name]);

  // A later value replaces an earlier one
  var Home := FindUser(RootFs, Image.User, FLaunch);
  FLaunch.Environment := ['HOSTNAME=' + Options.HostName];
  if not HasVariable(Image.Env, 'PATH') then
    FLaunch.Environment := FLaunch.Environment + ['PATH=' + DefaultPath];
  if not HasVariable(Image.Env, 'HOME') then
    FLaunch.Environment := FLaunch.Environment + ['HOME=' + Home];
  FLaunch.Environment := FLaunch.Environment + Image.Env + Options.Environment;

  FLaunch.Bundle := ContainersDir(Options.Key) + '/' + Options.Name;
  var Upper := FLaunch.Bundle + '/upper';
  var Directories: TArray<string> := ['/upper', '/work', '/merged', '/dev/shm'];
  for var Directory in Directories do
    TDirectory.CreateDirectory(FLaunch.Bundle + Directory);
  MakeDevSkeleton(FLaunch.Bundle + '/dev');
  CopyOwnerAndMode(RootFs, Upper);
  var Needed: TArray<string> := ['proc', 'dev', 'etc'];
  for var Directory in Needed do
    MakeInUpper(RootFs, Upper, Directory);
  for var Volume in FLaunch.Volumes do
    MakeInUpper(RootFs, Upper, Volume.Target);
  FLaunch.WorkingDir := '/' + SafeRelative(Image.WorkingDir.TrimLeft(['/']));
  if (FLaunch.WorkingDir <> '/') and
      not ExistsInImage(RootFs, FLaunch.WorkingDir.Substring(1)) then
    MakeInUpper(RootFs, Upper, FLaunch.WorkingDir.Substring(1));
  TFile.WriteAllText(Upper + '/etc/hosts', Options.Hosts);
  TFile.WriteAllText(Upper + '/etc/hostname', Options.HostName + #10);
  if Options.Resolv <> '' then
    TFile.WriteAllText(Upper + '/etc/resolv.conf', Options.Resolv);
  FLaunch.CgroupDir := CreateCgroup(Options.Key, Options.Name, Options.MemoryLimit);
end;

procedure TContainer.Start(const Stdin, Stdout, Stderr: TStdio);
begin
  FProcess := SpawnContainer(FLaunch, Stdin, Stdout, Stderr);
end;

procedure TContainer.WaitUntilReady;
begin
  var Status: TExitStatus;
  while not TFile.Exists(FLaunch.Bundle + '/ready') do
  begin
    if FProcess.TryWait(Status) then
      raise EPuybox.CreateFmt('%s could not start: %s', [Name, Status.ToString]);
    Sleep(5);
  end;
end;

procedure TContainer.Terminate;
begin
  // The child of puybox is a shell; process 1 of the container is the child of that
  var Parent := IntToStr(Int64(FProcess.Pid));
  var Children := '';
  try
    Children := ReadText('/proc/' + Parent + '/task/' + Parent + '/children').Trim;
  except
    // It has ended
    on E: EInOutError do
      Exit;
  end;
  if Children = '' then
    Kill
  else
    SendTerm(StrToInt64(Children.Split([' '])[0]));
end;

procedure TContainer.Kill;
begin
  KillCgroup(FLaunch.CgroupDir);
end;

end.
