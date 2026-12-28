unit Puybox.Launch;

// The start of a container. puybox starts itself once more as process 1 of the new namespaces
// (TCommand.CreateRole). There it makes the mounts and changes the root, and then the command of the
// container takes its place.

interface

uses
  Puy.Process;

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
    // Holds the directories upper, work and merged
    Bundle: string;
    Lower: string;
    CgroupDir: string;
    HostName: string;
    Volumes: TArray<TVolumeMount>;
    UserId, GroupId: Cardinal;
    ExtraGroups: TArray<Cardinal>;
    WorkingDir: string;
    // NAME=VALUE
    Environment: TArray<string>;
    Command: TArray<string>;
    // Waits for a line on stdin before the command. The command itself gets /dev/null as stdin
    WaitForNetwork: Boolean;
  end;

// The namespaces exist when this returns
function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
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

function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
begin
  // In a file and not in the arguments, which every user can read: the environment has passwords
  var Target := TFile.CreateNew(
    LaunchFile(Launch.Bundle),
    [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite]
  );
  var Bytes := TEncoding.UTF8.GetBytes(TJson.Serialize<TLaunch>(Launch));
  Target.WriteBuffer(Bytes, Length(Bytes));
  Target.Close;
  // Ctrl+C must reach puybox alone, which then stops the containers in order
  Result := TCommand.CreateRole(InitRole, [Launch.Bundle])
      .NewNamespaces([
        TNamespace.Mount,
        TNamespace.Pid,
        TNamespace.Uts,
        TNamespace.Ipc,
        TNamespace.Network
      ])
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

procedure MountAll(const Launch: TLaunch; const Merged: string);
begin
  TMounts.Mount(
    'overlay',
    'puybox',
    Merged,
    [
      'lowerdir=' + TMounts.OverlayPath(Launch.Lower),
      'upperdir=' + TMounts.OverlayPath(Launch.Bundle + '/upper'),
      'workdir=' + TMounts.OverlayPath(Launch.Bundle + '/work')
    ],
    [TMountFlag.NoDev]
  );
  // Held open: no link of the image can lead a mount out of it
  var Root := TDirectoryScope.Create(Merged, TScopeLinks.NoLinks);
  for var Volume in Launch.Volumes do
  begin
    var Flags: TMountFlags := [];
    if Volume.ReadOnly then
      Flags := [TMountFlag.ReadOnly];
    TMounts.Bind(Volume.Source, Root, Volume.Target, Flags, False);
  end;
  TMounts.Mount(
    'proc',
    'proc',
    Root,
    'proc',
    [],
    [TMountFlag.NoSuid, TMountFlag.NoDev, TMountFlag.NoExec]
  );
  MountDev(Root);
  Root.Close;
end;

function RunInit(const Bundle: string): Integer;
const
  CannotRun = 126;
  NotFound = 127;
begin
  var Launch := TJson.Deserialize<TLaunch>(ReadText(LaunchFile(Bundle)));
  if Launch.WaitForNetwork then
  begin
    var Go := '';
    ReadLn(Go);
    // The end of the input: puybox has failed
    if Go = '' then
      Exit(1);
  end;
  TContainer.SetHostName(Launch.HostName);
  var Merged := Bundle + '/merged';
  MountAll(Launch, Merged);
  TContainer.SwitchRoot(Merged);

  var Command := TCommand.Create(Launch.Command[0])
      .Args(Copy(Launch.Command, 1, Length(Launch.Command) - 1))
      .EnvClear
      .Dir(Launch.WorkingDir)
      .UserId(Launch.UserId, Launch.GroupId)
      .Groups(Launch.ExtraGroups);
  for var Item in Launch.Environment do
  begin
    var Equals := Item.IndexOf('=');
    if Equals > 0 then
      Command.Env(Item.Substring(0, Equals), Item.Substring(Equals + 1));
  end;
  if Launch.WaitForNetwork then
    Command.Stdin(TStdio.Null);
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
