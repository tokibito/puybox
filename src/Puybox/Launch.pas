unit Puybox.Launch;

// The start of a container. puybox starts itself once more as process 1 of the new namespaces
// (TCommand.CreateRole). There it makes the mounts and changes the root, and then the command of the
// container takes its place.

interface

uses
  Puy.Process,
  Puybox.Base,
  Puybox.Limits,
  Puybox.RootFs;

const
  // What App looks for in TAppWorker.Role
  InitRole = 'init';
  // The exit codes of a command that cannot start, as in a shell
  CannotRun = 126;
  NotFound = 127;

type
  TVolumeMount = record
    Source: string;
    // Relative to the root of the container
    Target: string;
    ReadOnly: Boolean;
    // Source belongs to the user, and can be a file
    IsOfHost: Boolean;
  end;

  TLaunch = record
    Bundle: TBundle;
    CgroupDir: string;
    HostName: string;
    Volumes: TArray<TVolumeMount>;
    // As the image names it
    User: string;
    WorkingDir: string;
    // NAME=VALUE, over HOME of the user. A later value replaces an earlier one
    Environment: TArray<string>;
    Command: TArray<string>;
    // The contents of /etc/hosts and /etc/resolv.conf. No resolv.conf when it is empty
    Hosts, Resolv: string;
    Rights: TRights;
    // Shares the network of the host
    HostNetwork: Boolean;
    // Waits for Proceed before the command
    WaitForNetwork: Boolean;
  end;

  // The kind of an error that a shell reports with 126 or 127
  ENoProgram = class(EPuybox);

// The namespaces exist when this returns
function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
// Ends the waiting for the network
procedure Proceed(const Launch: TLaunch);
// A command in the container of the bundle, whose process 1 is Pid. It has the user, the environment
// and the limits of the container. Raises ENoProgram when there is none with this name
function EnterContainer(const Bundle: string; Pid: Int64; const Args: TArray<string>): TCommand;
// The role. Only returns when the command cannot start, with the exit code
function RunInit(const Bundle: string): Integer;

implementation

uses
  Puy.Containers,
  Puy.Json,
  Puy.Paths,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.IOUtils,
  System.SysUtils;

function LaunchFile(const Bundle: string): string;
begin
  Result := Bundle + '/launch.json';
end;

function GoFile(const Bundle: string): string;
begin
  Result := Bundle + '/go';
end;

procedure Proceed(const Launch: TLaunch);
begin
  TFile.WriteAllText(GoFile(Launch.Bundle.Directory), '');
end;

function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
begin
  // A container that starts again waits again
  if TFile.Exists(GoFile(Launch.Bundle.Directory)) then
    TFile.Delete(GoFile(Launch.Bundle.Directory));
  // In a file and not in the arguments, which every user can read: the environment has passwords
  if TFile.Exists(LaunchFile(Launch.Bundle.Directory)) then
    TFile.Delete(LaunchFile(Launch.Bundle.Directory));
  var Target := TFile.CreateNew(
    LaunchFile(Launch.Bundle.Directory),
    [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite]
  );
  var Bytes := TEncoding.UTF8.GetBytes(TJson.Serialize<TLaunch>(Launch));
  Target.WriteBuffer(Bytes, Length(Bytes));
  Target.Close;
  var Namespaces: TNamespaces := [
    TNamespace.Mount,
    TNamespace.Pid,
    TNamespace.Uts,
    TNamespace.Ipc
  ];
  if not Launch.HostNetwork then
    Include(Namespaces, TNamespace.Network);
  // Ctrl+C must reach puybox alone, which then stops the containers in order
  Result := TCommand.CreateRole(InitRole, [Launch.Bundle.Directory])
      .NewNamespaces(Namespaces)
      .Cgroup(Launch.CgroupDir)
      .Stdin(Stdin)
      .Stdout(Stdout)
      .Stderr(Stderr)
      .NewProcessGroup
      .KillOnParentExit
      .Spawn;
end;

function UserFile(const Bundle: string): string;
begin
  Result := Bundle + '/user.json';
end;

function CommandOf(const Launch: TLaunch; const User: TUser; const Name: string): TCommand;
begin
  Result := TCommand.Create(Name)
      .EnvClear
      .Env('HOME', User.Home)
      .Dir(Launch.WorkingDir)
      .UserId(User.UserId, User.GroupId)
      .Groups(User.ExtraGroups);
  Launch.Rights.Apply(Result, User.UserId);
  for var Item in Launch.Environment do
  begin
    var Equals := Item.IndexOf('=');
    if Equals > 0 then
      Result.Env(Item.Substring(0, Equals), Item.Substring(Equals + 1));
  end;
end;

// Looks for the program as a shell in the container does. A program of another mount namespace needs
// its full path (FRICTION.md F-19)
function FindProgram(
  const Launch: TLaunch;
  const Root: TDirectoryScope;
  const Name: string
): string;
begin
  if Name.StartsWith('/') then
    Exit(Name);
  if Name.Contains('/') then
    Exit(Launch.WorkingDir + '/' + Name);
  var Path := '';
  for var Item in Launch.Environment do
    if Item.StartsWith('PATH=') then
      Path := Item.Substring(5);
  for var Directory in Path.Split([':']) do
  begin
    if Directory = '' then
      Continue;
    var Resolved := ResolveInRoot(Root, Directory + '/' + Name);
    if Root.Exists(Resolved, False) then
    begin
      var Info := Root.GetInfo(Resolved, False);
      if (Info.Kind = TFileKind.fkFile) and
          (Info.Permissions *
          [
            TFilePermission.fpOwnerExecute,
            TFilePermission.fpGroupExecute,
            TFilePermission.fpOtherExecute
          ] <> []) then
        Exit(Directory + '/' + Name);
    end;
  end;
  raise ENoProgram.CreateFmt('the container has no program %s', [Name]);
end;

// Until the command of the container has taken the place of puybox. Before that, process 1 still has
// the files of the host
procedure WaitForCommand(const Bundle: string; Pid: Int64);
begin
  for var I := 1 to 2000 do
  begin
    // The argument of the role
    if not ReadText('/proc/' + IntToStr(Pid) + '/cmdline').Contains(Bundle) then
      Exit;
    Sleep(5);
  end;
  raise EPuybox.Create('the container does not start');
end;

function EnterContainer(const Bundle: string; Pid: Int64; const Args: TArray<string>): TCommand;
begin
  WaitForCommand(Bundle, Pid);
  var Launch := TJson.Deserialize<TLaunch>(ReadText(LaunchFile(Bundle)));
  var User := TJson.Deserialize<TUser>(ReadText(UserFile(Bundle)));
  var Process := TProcesses.Open(Pid);
  // The files as the container sees them now
  var Root := TDirectoryScope.Create('/proc/' + IntToStr(Pid) + '/root', TScopeLinks.NoLinks);
  var Name := FindProgram(Launch, Root, Args[0]);
  Root.Close;
  var Namespaces: TNamespaces := [
    TNamespace.Mount,
    TNamespace.Pid,
    TNamespace.Uts,
    TNamespace.Ipc
  ];
  if not Launch.HostNetwork then
    Include(Namespaces, TNamespace.Network);
  Result := CommandOf(Launch, User, Name)
      .Args(Copy(Args, 1, Length(Args) - 1))
      .EnterNamespaces(Process, Namespaces)
      .Cgroup(Launch.CgroupDir);
end;

// Without these the root of the container could change the settings of the host
procedure LimitProc(const Root: TDirectoryScope);
begin
  for var Name in HiddenFiles do
    if Root.Exists('proc/' + Name, False) then
      TMounts.Bind('/dev/null', Root, 'proc/' + Name, [TMountFlag.ReadOnly], False);
  for var Name in HiddenDirectories do
    if Root.Exists('proc/' + Name, False) then
      TMounts.Mount(
        'tmpfs',
        'puybox',
        Root,
        'proc/' + Name,
        ['size=0'],
        [TMountFlag.ReadOnly, TMountFlag.NoSuid, TMountFlag.NoDev, TMountFlag.NoExec]
      );
  for var Name in ReadOnlyPaths do
    if Root.Exists('proc/' + Name, False) then
      TMounts.Bind(
        Root.Path + '/proc/' + Name,
        Root,
        'proc/' + Name,
        [TMountFlag.ReadOnly, TMountFlag.NoSuid, TMountFlag.NoDev, TMountFlag.NoExec],
        False
      );
end;

procedure MountDev(const Root: TDirectoryScope);
type
  TDevice = record
    Name: string;
    Major, Minor: Cardinal;
  end;
const
  Devices: array[0..5] of TDevice = (
    (Name: 'null'; Major: 1; Minor: 3),
    (Name: 'zero'; Major: 1; Minor: 5),
    (Name: 'full'; Major: 1; Minor: 7),
    (Name: 'random'; Major: 1; Minor: 8),
    (Name: 'urandom'; Major: 1; Minor: 9),
    (Name: 'tty'; Major: 5; Minor: 0)
  );
begin
  TMounts.Mount('tmpfs', 'puybox', Root, 'dev', ['mode=755', 'size=1m'], [TMountFlag.NoSuid]);
  // Nothing of the image is in this path any more, so it needs no scope
  for var Device in Devices do
    TContainer.MakeCharDevice(Root.Path + '/dev/' + Device.Name, Device.Major, Device.Minor);
  Root.CreateSymLink('dev/fd', '/proc/self/fd');
  Root.CreateSymLink('dev/stdin', '/proc/self/fd/0');
  Root.CreateSymLink('dev/stdout', '/proc/self/fd/1');
  Root.CreateSymLink('dev/stderr', '/proc/self/fd/2');
  Root.CreateDirectory('dev/shm');
  TMounts.Mount(
    'tmpfs',
    'puybox',
    Root,
    'dev/shm',
    ['mode=1777', 'size=64m'],
    [TMountFlag.NoSuid, TMountFlag.NoDev, TMountFlag.NoExec]
  );
end;

procedure MountVolumes(const Root: TDirectoryScope; const Volumes: TArray<TVolumeMount>);
begin
  // One that lies in another comes after it
  var Sorted := Copy(Volumes);
  TArray.Sort<TVolumeMount>(
    Sorted,
    TComparer<TVolumeMount>.Construct(
      function(const Left, Right: TVolumeMount): Integer
      begin
        Result := Length(Left.Target) - Length(Right.Target);
      end
    )
  );
  var OfHost: TArray<string> := nil;
  for var Volume in Sorted do
  begin
    MakeMountPoint(Root, Volume.Target, not TDirectory.Exists(Volume.Source), OfHost);
    var Flags: TMountFlags := [];
    if Volume.ReadOnly then
      Flags := [TMountFlag.ReadOnly];
    // A folder of the host can have other mounts in it
    TMounts.Bind(Volume.Source, Root, Volume.Target, Flags, Volume.IsOfHost);
    if Volume.IsOfHost then
      OfHost := OfHost + [Volume.Target];
  end;
end;

// Everything that needs to see the files of the image
procedure PrepareRoot(const Launch: TLaunch; const Root: TDirectoryScope; out User: TUser);
begin
  User := FindUser(Root, Launch.User);
  // Real directories, so that a mount there cannot follow a link of the image
  for var Name in ['proc', 'dev', 'etc'] do
    MakeRealDirectories(Root, Name);
  ReplaceText(Root, 'etc/hosts', Launch.Hosts);
  ReplaceText(Root, 'etc/hostname', Launch.HostName + #10);
  if Launch.Resolv <> '' then
    ReplaceText(Root, 'etc/resolv.conf', Launch.Resolv);
  MountVolumes(Root, Launch.Volumes);
  MakeDirectories(Root, Launch.WorkingDir, TNewDirectory.Plain);
  TMounts.Mount(
    'proc',
    'proc',
    Root,
    'proc',
    [],
    [TMountFlag.NoSuid, TMountFlag.NoDev, TMountFlag.NoExec]
  );
  LimitProc(Root);
  MountDev(Root);
end;

function RunInit(const Bundle: string): Integer;
begin
  var Launch := TJson.Deserialize<TLaunch>(ReadText(LaunchFile(Bundle)));
  TContainer.SetHostName(Launch.HostName);
  // No link of the image can lead a mount or a file out of it
  var Root := MountBundle(Launch.Bundle);
  var User: TUser;
  PrepareRoot(Launch, Root, User);
  Root.Close;
  // For those who enter the container later
  TFile.WriteAllText(UserFile(Bundle), TJson.Serialize<TUser>(User));
  // puybox kills this process when it fails
  if Launch.WaitForNetwork then
    while not TFile.Exists(GoFile(Bundle)) do
      Sleep(5);
  TContainer.SwitchRoot(Launch.Bundle.Merged);

  var Command := CommandOf(Launch, User, Launch.Command[0]).Args(
    Copy(Launch.Command, 1, Length(Launch.Command) - 1)
  );
  Result := CannotRun;
  try
    Command.Exec;
  except
    on E: EInOutError do
    begin
      Note(Format('cannot run %s: %s', [Launch.Command[0], E.Message]));
      if E.ErrorKind = TIOErrorKind.ekNotFound then
        Result := NotFound;
    end;
  end;
end;

end.
