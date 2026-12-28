unit Puybox.Host;

// The files, the mounts and the network of the host. Every call of an external command is in this
// unit: `ip` and `nft`, because Puy 0.4.0 has no API that changes the network (FRICTION.md). The
// rest of puybox only sees the routines below, so an API can replace each of them.

interface

uses
  Puy.Process;

// Files
procedure RemoveTree(const Root, Path: string);
procedure CopyOwnerAndMode(const Source, Target: string);
function HasSameOwnerAndMode(const One, Other: string): Boolean;
// Of all files below Path. A file with two names counts twice
function SizeOfTree(const Path: string): Int64;
function CgroupRoot: string;

// The network
function IsNetworkInUse(const Address: string): Boolean;
procedure CreateBridge(const Name, Address: string);
procedure ConnectContainer(
  const Bridge, Link: string;
  Pid: Int64;
  const Address, Gateway: string
);
function LinkNames: TArray<string>;
procedure DeleteLink(const Name: string);
// In place of a table that is there already
procedure CreateNat(const Table, Bridge, Subnet: string);
// Does nothing when there is none
procedure DeleteNat(const Table: string);
// Whether the iptables rules of the host, as Docker sets them, stop what containers send. Our own
// table cannot overrule them
function DropsForwarded: Boolean;

implementation

uses
  Puy.Containers,
  Puy.Net.Sockets,
  Puy.Paths,
  Puybox.Base,
  System.IOUtils,
  System.SysUtils;

const
  Tools = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';

function Tool(const Name: string; const Args: array of string): TCommand;
begin
  // The messages must not depend on the language of the user
  Result := TCommand.Create(Name).Args(Args).Env('PATH', Tools).Env('LC_ALL', 'C');
end;

procedure Run(const Command: TCommand; const Name: string);
begin
  var Done := Command.Output(False);
  if not Done.Status.Success then
    raise EPuybox.CreateFmt('%s failed: %s', [Name, Done.StderrText.Trim]);
end;

{ Files }

// Removes Path with what is in it, but only below Root, never through a symbolic link and never
// while something is mounted there
procedure RemoveTree(const Root, Path: string);
begin
  if (Root.Length < 2) or not Path.StartsWith(Root + '/') then
    raise EPuybox.CreateFmt('refused to remove %s: not below %s', [Path, Root]);
  var Relative := SafeRelative(Path.Substring(Root.Length + 1));
  if (Relative = '') or (Root + '/' + Relative <> Path) then
    raise EPuybox.CreateFmt('refused to remove %s', [Path]);
  // DeleteTree would keep what is mounted there, but remove the rest
  for var Mount in TMounts.List do
    if (Mount.Target = Path) or Mount.Target.StartsWith(Path + '/') then
      raise EPuybox.CreateFmt('refused to remove %s: %s is still mounted', [Path, Mount.Target]);
  try
    TDirectoryScope.Create(Root, TScopeLinks.NoLinks).DeleteTree(Relative);
  except
    on E: EInOutError do
    begin
      if E.ErrorKind = TIOErrorKind.ekPathEscapes then
        raise EPuybox.CreateFmt('refused to remove %s: %s', [Path, E.Message]);
      if PathKind(Path) <> TPathKind.Missing then
        raise;
    end;
  end;
end;

procedure CopyOwnerAndMode(const Source, Target: string);
begin
  var Info := TFile.GetInfo(Source);
  // The owner first: a change of it can clear permissions
  TFile.SetOwner(Target, Info.UserId, Info.GroupId);
  TFile.SetPermissions(Target, Info.Permissions);
end;

function HasSameOwnerAndMode(const One, Other: string): Boolean;
begin
  var A := TFile.GetInfo(One);
  var B := TFile.GetInfo(Other);
  Result := (A.UserId = B.UserId) and (A.GroupId = B.GroupId) and (A.Permissions = B.Permissions);
end;

function SizeOfTree(const Path: string): Int64;
begin
  Result := 0;
  if PathKind(Path) <> TPathKind.Directory then
    Exit;
  for var Entry in TFileSystem.Host.ListDirectory(Path) do
    if Entry.Kind = TFileKind.fkDirectory then
      Result := Result + SizeOfTree(Path + '/' + Entry.Name)
    else if Entry.Kind = TFileKind.fkFile then
      Result := Result + TFileSystem.Host.GetInfo(Path + '/' + Entry.Name, False).Size;
end;

function CgroupRoot: string;
begin
  for var Mount in TMounts.List do
    if Mount.Kind = 'cgroup2' then
      Exit(Mount.Target);
  raise EPuybox.Create('cgroup v2 is not mounted');
end;

{ The network }

// Whether a route of any table starts at Address
function IsNetworkInUse(const Address: string): Boolean;
begin
  // A line for each address with routes: `  |-- 10.201.3.0`
  Result := False;
  for var Line in TFile.ReadAllLines('/proc/net/fib_trie') do
    if Line.Trim = '|-- ' + Address then
      Exit(True);
end;

procedure CreateBridge(const Name, Address: string);
begin
  Run(Tool('ip', ['link', 'add', 'name', Name, 'type', 'bridge']), 'ip');
  Run(Tool('ip', ['addr', 'add', Address, 'dev', Name]), 'ip');
  Run(Tool('ip', ['link', 'set', Name, 'up']), 'ip');
end;

procedure ConnectContainer(
  const Bridge, Link: string;
  Pid: Int64;
  const Address, Gateway: string
);
begin
  var Target := IntToStr(Pid);
  Run(
    Tool(
      'ip',
      ['link', 'add', 'name', Link, 'type', 'veth', 'peer', 'name', 'eth0', 'netns', Target]
    ),
    'ip'
  );
  Run(Tool('ip', ['link', 'set', Link, 'master', Bridge, 'up']), 'ip');
  var Container := TProcesses.Open(Pid);
  var Inside: TProc<TCommand> := procedure(Command: TCommand)
  begin
    Run(Command.EnterNamespaces(Container, [TNamespace.Network]), 'ip');
  end;
  Inside(Tool('ip', ['addr', 'add', Address, 'dev', 'eth0']));
  Inside(Tool('ip', ['link', 'set', 'eth0', 'up']));
  Inside(Tool('ip', ['route', 'add', 'default', 'via', Gateway]));
end;

function LinkNames: TArray<string>;
begin
  Result := nil;
  for var Link in TNetworkInterface.All do
    Result := Result + [Link.Name];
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

// `add` does nothing when the table is there, so that `delete` always finds one. All rules of a
// call take effect at once
function WithoutTable(const Table: string): string;
begin
  Result := Format('add table ip %s; delete table ip %s; ', [Table, Table]);
end;

procedure CreateNat(const Table, Bridge, Subnet: string);
begin
  var Rules := Format(
    'table ip %s { chain postrouting { type nat hook postrouting priority 100; ' +
        'ip saddr %s oifname != "%s" masquerade; }; }',
    [Table, Subnet, Bridge]
  );
  Run(Tool('nft', [WithoutTable(Table) + Rules]), 'nft');
end;

procedure DeleteNat(const Table: string);
begin
  Run(Tool('nft', [WithoutTable(Table)]), 'nft');
end;

function DropsForwarded: Boolean;
begin
  var Done := Tool('nft', ['list', 'chain', 'ip', 'filter', 'FORWARD']).Output(False);
  Result := Done.Status.Success and Done.StdoutText.Contains('policy drop');
end;

end.
