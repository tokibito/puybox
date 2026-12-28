unit Puybox.Launch;

// The start of a container. puybox starts itself once more as process 1 of the new namespaces
// (TCommand.CreateRole). There it makes the mounts and changes the root, and then the command of the
// container takes its place.

interface

uses
  Puy.Process,
  Puybox.RootFs;

const
  // What App looks for in TAppWorker.Role
  InitRole = 'init';

type
  TVolumeMount = record
    Source: string;
    // Relative to the root of the container
    Target: string;
    ReadOnly: Boolean;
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
    // Shares the network of the host
    HostNetwork: Boolean;
    // Waits for Proceed before the command
    WaitForNetwork: Boolean;
  end;

// The namespaces exist when this returns
function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
// Ends the waiting for the network
procedure Proceed(const Launch: TLaunch);
// The role. Only returns when the command cannot start, with the exit code
function RunInit(const Bundle: string): Integer;

implementation

uses
  Puy.Containers,
  Puy.Json,
  Puy.Paths,
  Puybox.Base,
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
  // In a file and not in the arguments, which every user can read: the environment has passwords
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
  for var Volume in Launch.Volumes do
  begin
    MakeRealDirectories(Root, Volume.Target);
    var Flags: TMountFlags := [];
    if Volume.ReadOnly then
      Flags := [TMountFlag.ReadOnly];
    TMounts.Bind(Volume.Source, Root, Volume.Target, Flags, False);
  end;
  MakeDirectories(Root, Launch.WorkingDir, TNewDirectory.Plain);
  TMounts.Mount(
    'proc',
    'proc',
    Root,
    'proc',
    [],
    [TMountFlag.NoSuid, TMountFlag.NoDev, TMountFlag.NoExec]
  );
  MountDev(Root);
end;

function RunInit(const Bundle: string): Integer;
const
  CannotRun = 126;
  NotFound = 127;
begin
  var Launch := TJson.Deserialize<TLaunch>(ReadText(LaunchFile(Bundle)));
  TContainer.SetHostName(Launch.HostName);
  // No link of the image can lead a mount or a file out of it
  var Root := MountBundle(Launch.Bundle);
  var User: TUser;
  PrepareRoot(Launch, Root, User);
  Root.Close;
  // puybox kills this process when it fails
  if Launch.WaitForNetwork then
    while not TFile.Exists(GoFile(Bundle)) do
      Sleep(5);
  TContainer.SwitchRoot(Launch.Bundle.Merged);

  var Command := TCommand.Create(Launch.Command[0])
      .Args(Copy(Launch.Command, 1, Length(Launch.Command) - 1))
      .EnvClear
      .Env('HOME', User.Home)
      .Dir(Launch.WorkingDir)
      .UserId(User.UserId, User.GroupId)
      .Groups(User.ExtraGroups);
  for var Item in Launch.Environment do
  begin
    var Equals := Item.IndexOf('=');
    if Equals > 0 then
      Command.Env(Item.Substring(0, Equals), Item.Substring(Equals + 1));
  end;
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
