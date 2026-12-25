unit Puybox.Host;

// Every call of an external command is in this unit: what Puy 0.3.0 has no API for (FRICTION.md).
// The rest of puybox only sees the routines below, so an API can replace each of them.

interface

uses
  Puy.Process,
  System.SysUtils;

type
  TVolumeMount = record
    Source: string;
    // Relative to the root of the container
    Target: string;
    ReadOnly: Boolean;
  end;

  TLaunch = record
    // Holds the directories upper, work, merged and dev
    Bundle: string;
    Lower: string;
    CgroupDir: string;
    HostName: string;
    Volumes: TArray<TVolumeMount>;
    UserId, GroupId: Int64;
    ExtraGroups: TArray<string>;
    WorkingDir: string;
    // NAME=VALUE
    Environment: TArray<string>;
    Command: TArray<string>;
    // Creates BUNDLE/ready when the namespaces exist, then waits for a line on stdin.
    // The container itself gets /dev/null as stdin
    WaitForNetwork: Boolean;
  end;

// Files
procedure RemoveTree(const Root, Path: string);
procedure CopyOwnerAndMode(const Source, Target: string);
procedure MakeDevSkeleton(const Directory: string);
function MountPoints: TArray<string>;
function ListTar(const FileName: string): TArray<string>;
procedure ExtractTar(const FileName, Directory: string);

// Processes
function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
procedure SendTerm(Pid: Int64);

// Cgroups
function CgroupRoot: string;

// The network
function RoutesText: string;
procedure CreateBridge(const Name, Address: string);
procedure ConnectContainer(const Bridge, Link: string; Pid: Int64; const Address, Gateway: string);
function LinkNames: TArray<string>;
procedure DeleteLink(const Name: string);
procedure CreateNat(const Table, Bridge, Subnet: string);
function HasTable(const Name: string): Boolean;
procedure DeleteTable(const Name: string);
procedure SetIpForward(const Value: string);

implementation

uses
  Puybox.Base;

const
  Tools = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';

  // The stages of the start of a container. pivot_root changes the root of every process
  // whose root is the old one, and the commands of the host are gone after that. So the first
  // process keeps two descriptors: 9 is the root in the mount namespace of the host, which
  // pivot_root does not touch, and 8 is the root in the new mount namespace.

  // In the namespaces of the host: only joins the cgroup and makes the new namespaces
  Stage0 = '''
    set -eu
    puybox_0=$1 puybox_1=$2 puybox_2=$3 puybox_path=$PATH
    shift 3
    PATH=$1
    echo $$ > "$4/cgroup.procs"
    exec 9</
    exec unshare --mount --uts --ipc --net --pid /bin/sh -c "$puybox_0" sh \
      "$puybox_1" sh "$puybox_2" "$puybox_path" "$@"
    ''';

  // Still outside of the new process namespace: its first child becomes process 1. `unshare --fork`
  // would do the same, but reports the exit code 1 when process 1 is killed (DECISIONS.md D-07)
  Parent = '''
    setpriv --pdeathsig KILL /bin/sh -c "$@"
    exit $?
    ''';

  // Process 1 of the container, still with the files of the host: makes the mounts
  Stage1 = '''
    set -eu
    puybox_2=$1 puybox_path=$2 puybox_b=$4 puybox_lower=$5 puybox_host=$7
    puybox_uid=$8 puybox_gid=$9 puybox_groups=${10} puybox_dir=${11} puybox_wait=${12}
    puybox_volumes=${13}
    shift 13
    if [ "$puybox_wait" = 1 ]; then
      : > "$puybox_b/ready"
      read -r puybox_go
      exec < /dev/null
    fi
    echo "$puybox_host" > /proc/sys/kernel/hostname
    ip link set lo up
    mount -t overlay -o \
      "nodev,lowerdir=$puybox_lower,upperdir=$puybox_b/upper,workdir=$puybox_b/work" \
      puybox "$puybox_b/merged"
    cd "$puybox_b/merged"
    while [ "$puybox_volumes" -gt 0 ]; do
      mount --bind "$1" "./$2"
      [ "$3" = rw ] || mount -o remount,bind,ro "./$2"
      shift 3
      puybox_volumes=$((puybox_volumes - 1))
    done
    mount -t proc -o nosuid,nodev,noexec proc proc
    mount -t tmpfs -o nosuid,mode=755,size=1m puybox dev
    tar -C "$puybox_b/dev" -cf - . | tar -C dev -xf -
    mknod -m 666 dev/null c 1 3
    mknod -m 666 dev/zero c 1 5
    mknod -m 666 dev/full c 1 7
    mknod -m 666 dev/random c 1 8
    mknod -m 666 dev/urandom c 1 9
    mknod -m 666 dev/tty c 5 0
    mount -t tmpfs -o nosuid,nodev,noexec,mode=1777,size=64m puybox dev/shm
    exec 8</
    exec nsenter --root=/proc/self/fd/9 --wd=. /bin/sh -c "$puybox_2" sh "$puybox_path" \
      "$puybox_uid" "$puybox_gid" "$puybox_groups" "$puybox_dir" "$@"
    ''';

  // Process 1 with the root of the host namespace and the new root as its directory
  Stage2 = '''
    set -eu
    puybox_path=$1 puybox_uid=$2 puybox_gid=$3 puybox_groups=$4 puybox_dir=$5
    shift 5
    nsenter --root=/proc/self/fd/8 --wd=. pivot_root . .
    umount -l -c .
    puybox_setpriv=$(command -v setpriv)
    puybox_nsenter=$(command -v nsenter)
    PATH=$puybox_path
    exec "$puybox_setpriv" --regid "$puybox_gid" "$puybox_groups" \
      "$puybox_nsenter" --root=. --wdns="$puybox_dir" --setuid "$puybox_uid" -- "$@" 8<&- 9<&-
    ''';

function Tool(const Name: string; const Args: array of string): TCommand;
begin
  // The names and messages must not depend on the language of the user
  Result := TCommand.Create(Name).Args(Args).Env('PATH', Tools).Env('LC_ALL', 'C').Stdin(
    TStdio.Null
  );
end;

function Run(const Name: string; const Args: array of string): string;
begin
  var Done := Tool(Name, Args).Output(False);
  if not Done.Status.Success then
    raise EPuybox.CreateFmt('%s failed: %s', [Name, Done.StderrText.Trim]);
  Result := Done.StdoutText;
end;

function Lines(const Text: string): TArray<string>;
begin
  if Text = '' then
    Exit(nil);
  Result := Text.TrimRight([#10]).Split([#10]);
end;

{ Files }

// findmnt writes a space in a path as \x20
function MountPoints: TArray<string>;
begin
  Result := Lines(Run('findmnt', ['--raw', '--noheadings', '--output', 'TARGET']));
  for var I := 0 to High(Result) do
    Result[I] := Result[I].Replace('\x20', ' ').Replace('\x5c', '\');
end;

// Removes Path with what is in it, but only below Root, never through a symbolic link and never
// while something is mounted there
procedure RemoveTree(const Root, Path: string);
begin
  if (Root.Length < 2) or not Path.StartsWith(Root + '/') then
    raise EPuybox.CreateFmt('refused to remove %s: not below %s', [Path, Root]);
  var Relative := SafeRelative(Path.Substring(Root.Length + 1));
  if (Relative = '') or (Root + '/' + Relative <> Path) then
    raise EPuybox.CreateFmt('refused to remove %s', [Path]);
  CheckParents(Root, Relative);
  if PathKind(Path) = TPathKind.Missing then
    Exit;
  for var Point in MountPoints do
    if (Point = Path) or Point.StartsWith(Path + '/') then
      raise EPuybox.CreateFmt('refused to remove %s: %s is still mounted', [Path, Point]);
  Run('rm', ['-rf', '--one-file-system', '--', Path]);
end;

procedure CopyOwnerAndMode(const Source, Target: string);
begin
  Run('chown', ['--reference=' + Source, '--', Target]);
  Run('chmod', ['--reference=' + Source, '--', Target]);
end;

procedure MakeDevSkeleton(const Directory: string);
begin
  Run('ln', ['-s', '/proc/self/fd', Directory + '/fd']);
  Run('ln', ['-s', '/proc/self/fd/0', Directory + '/stdin']);
  Run('ln', ['-s', '/proc/self/fd/1', Directory + '/stdout']);
  Run('ln', ['-s', '/proc/self/fd/2', Directory + '/stderr']);
end;

function ListTar(const FileName: string): TArray<string>;
begin
  Result := Lines(
    Run(
      'tar',
      [
        '--list',
        '--verbose',
        '--absolute-names',
        '--numeric-owner',
        '--quoting-style=c',
        '--file',
        FileName
      ]
    )
  );
end;

procedure ExtractTar(const FileName, Directory: string);
begin
  Run(
    'tar',
    [
      '--extract',
      '--same-permissions',
      '--same-owner',
      '--numeric-owner',
      '--xattrs',
      '--xattrs-include=*',
      '--exclude=.wh.*',
      '--file',
      FileName,
      '--directory',
      Directory
    ]
  );
end;

{ Processes }

function SpawnContainer(const Launch: TLaunch; const Stdin, Stdout, Stderr: TStdio): TChildProcess;
begin
  var Command := TCommand.Create('/bin/sh').Args(['-c', Stage0, 'sh', Parent, Stage1, Stage2]);
  Command.Args([Tools, Launch.Bundle, Launch.Lower, Launch.CgroupDir, Launch.HostName]);
  Command.Args([IntToStr(Launch.UserId), IntToStr(Launch.GroupId)]);
  if Launch.ExtraGroups = nil then
    Command.Arg('--clear-groups')
  else
    Command.Arg('--groups=' + JoinStrings(Launch.ExtraGroups, ','));
  Command.Arg(Launch.WorkingDir);
  if Launch.WaitForNetwork then
    Command.Arg('1')
  else
    Command.Arg('0');
  Command.Arg(IntToStr(Length(Launch.Volumes)));
  for var Volume in Launch.Volumes do
  begin
    Command.Args([Volume.Source, Volume.Target]);
    if Volume.ReadOnly then
      Command.Arg('ro')
    else
      Command.Arg('rw');
  end;
  Command.Args(Launch.Command);
  Command.EnvClear;
  for var Item in Launch.Environment do
  begin
    var Equals := Item.IndexOf('=');
    if Equals > 0 then
      Command.Env(Item.Substring(0, Equals), Item.Substring(Equals + 1));
  end;
  // Ctrl+C must reach puybox alone, which then stops the containers in order
  Result := Command.Stdin(Stdin).Stdout(Stdout).Stderr(
    Stderr
  ).NewProcessGroup.KillOnParentExit.Spawn;
end;

procedure SendTerm(Pid: Int64);
begin
  // The process may have ended by now
  Tool('/bin/sh', ['-c', 'kill -TERM "$1"', 'sh', IntToStr(Pid)]).Output(False);
end;

{ Cgroups }

function CgroupRoot: string;
begin
  var Found := Lines(
    Tool('findmnt', ['--raw', '--noheadings', '--output', 'TARGET', '--types', 'cgroup2']).Output(
      False
    ).StdoutText
  );
  if Found = nil then
    raise EPuybox.Create('cgroup v2 is not mounted');
  Result := Found[0];
end;

{ The network }

function RoutesText: string;
begin
  Result := Run('ip', ['-4', 'route', 'show', 'table', 'all']);
end;

procedure CreateBridge(const Name, Address: string);
begin
  Run('ip', ['link', 'add', 'name', Name, 'type', 'bridge']);
  Run('ip', ['addr', 'add', Address, 'dev', Name]);
  Run('ip', ['link', 'set', Name, 'up']);
end;

procedure ConnectContainer(const Bridge, Link: string; Pid: Int64; const Address, Gateway: string);
begin
  var Target := IntToStr(Pid);
  Run(
    'ip',
    ['link', 'add', 'name', Link, 'type', 'veth', 'peer', 'name', 'eth0', 'netns', Target]
  );
  Run('ip', ['link', 'set', Link, 'master', Bridge, 'up']);
  var Net := '--net=/proc/' + Target + '/ns/net';
  Run('nsenter', [Net, 'ip', 'addr', 'add', Address, 'dev', 'eth0']);
  Run('nsenter', [Net, 'ip', 'link', 'set', 'eth0', 'up']);
  Run('nsenter', [Net, 'ip', 'route', 'add', 'default', 'via', Gateway]);
end;

function LinkNames: TArray<string>;
begin
  // `3: NAME@if2: <FLAGS> ...`
  Result := Lines(Run('ip', ['-oneline', 'link', 'show']));
  for var I := 0 to High(Result) do
    Result[I] := Result[I].Split([': '])[1].Split(['@'])[0];
end;

procedure DeleteLink(const Name: string);
begin
  var Done := Tool('ip', ['link', 'delete', Name]).Output(False);
  if Done.Status.Success then
    Exit;
  // The kernel removes the link of a container itself, some time after its last process has ended
  for var Other in LinkNames do
    if Other = Name then
      raise EPuybox.CreateFmt('ip failed: %s', [Done.StderrText.Trim]);
end;

procedure CreateNat(const Table, Bridge, Subnet: string);
begin
  var Rules := Format(
    'table ip %s { chain postrouting { type nat hook postrouting priority 100; ' +
        'ip saddr %s oifname != "%s" masquerade; }; }',
    [Table, Subnet, Bridge]
  );
  Run('nft', [Rules]);
end;

function HasTable(const Name: string): Boolean;
begin
  Result := False;
  for var Line in Lines(Run('nft', ['list', 'tables'])) do
    if Line.Trim = 'table ip ' + Name then
      Exit(True);
end;

procedure DeleteTable(const Name: string);
begin
  Run('nft', ['delete', 'table', 'ip', Name]);
end;

procedure SetIpForward(const Value: string);
begin
  Run('sysctl', ['-q', '-w', 'net.ipv4.ip_forward=' + Value]);
end;

end.
