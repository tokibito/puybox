unit Puybox.Runtime;

// What a project leaves on the computer while it runs, and how all of it is removed again. Every
// name follows from the key of the project, so the removal needs nothing from a run that crashed:
//
//   ROOT/containers/KEY/SERVICE/   the writable layer        CGROUP2/puybox/KEY/SERVICE
//   ROOT/volumes/KEY/NAME/         the named volumes         bridge puyboxKEY, links puyboxKEY-N
//   ROOT/projects/KEY/             the log and the status
//   /run/puybox/KEY/state.json     who runs it               nftables table ip puybox_KEY
//
// `puybox run` and `puybox build` are projects too, with a key made of their process. Its hash takes
// the place of the key where a name must be short.

interface

uses
  Puy.Paths,
  Puy.Process;

type
  TOwner = record
    Pid: Int64;
    // From the start of the process: another process with the same number has another one
    Started: string;
    // False when it has ended
    function Find(out Process: TProcess): Boolean;
    function IsAlive: Boolean;
    class function Current: TOwner; static;
  end;

function ProjectKey(const Directory: string): string;
// The key itself when it is the one of a directory
function ShortKey(const Key: string): string;
function ContainersDir(const Key: string): string;
function BundleDir(const Key, Name: string): string;
function VolumesDir(const Key: string): string;
function ProjectDir(const Key: string): string;
function BridgeName(const Key: string): string;
function TableName(const Key: string): string;

// Held while the network of the host is changed
function LockNetwork: TFileLock;
// Held as long as the project runs. Raises when it runs already
function LockProject(const Key: string): TFileLock;
procedure WriteState(const Key, Directory, Subnet: string);
// Pid is 0 when there is no state
function ReadOwner(const Key: string): TOwner;

// Returns the directory of the new cgroup. MemoryLimit is 0 for no limit
function CreateCgroup(const Key, Name: string; MemoryLimit: Int64): string;
procedure KillCgroup(const Directory: string);

// Remembers the value to restore once no project is left
procedure EnableIpForward;

// Kills what still runs and removes everything but the named volumes and the images
procedure CleanUp(const Key: string);
procedure RemoveVolumes(const Key: string);
// The log and the status, which stay when a detached project ends
procedure RemoveProject(const Key: string);
// The same for each `puybox run` and `puybox build` that was killed
procedure CleanUpDeadRuns;
function RunKey(const Owner: TOwner): string;

implementation

uses
  Puy.OS,
  Puybox.Base,
  Puybox.Host,
  System.IOUtils,
  System.JSON,
  System.SysUtils;

const
  ForwardFile = '/proc/sys/net/ipv4/ip_forward';
  SavedForward = RunRoot + '/ip_forward';

// StartId in a form that can be a part of a file name
function StartOf(const Process: TProcess): string;
begin
  Result := Sha256(Process.StartId).Substring(0, 12);
end;

function TOwner.Find(out Process: TProcess): Boolean;
begin
  Result := (Pid > 0) and TProcesses.TryOpen(Pid, Process) and Process.IsRunning and
      (StartOf(Process) = Started);
end;

function TOwner.IsAlive: Boolean;
begin
  var Process: TProcess;
  Result := Find(Process);
end;

class function TOwner.Current: TOwner;
begin
  Result := Default(TOwner);
  Result.Pid := GetProcessId;
  Result.Started := StartOf(TProcesses.Open(Result.Pid));
end;

function ProjectKey(const Directory: string): string;
begin
  // Short, because the name of a network interface has at most 15 characters
  Result := Sha256(Directory).Substring(0, 6);
end;

function ShortKey(const Key: string): string;
begin
  Result := Key;
  if Length(Key) > 6 then
    Result := Sha256(Key).Substring(0, 6);
end;

function LockNetwork: TFileLock;
begin
  TDirectory.CreateDirectory(DataRoot + '/locks');
  Result := TFileLock.Acquire(DataRoot + '/locks/network');
end;

function ContainersDir(const Key: string): string;
begin
  Result := DataRoot + '/containers/' + Key;
end;

function BundleDir(const Key, Name: string): string;
begin
  Result := ContainersDir(Key) + '/' + Name;
end;

function VolumesDir(const Key: string): string;
begin
  Result := DataRoot + '/volumes/' + Key;
end;

function ProjectDir(const Key: string): string;
begin
  Result := DataRoot + '/projects/' + Key;
end;

function BridgeName(const Key: string): string;
begin
  Result := 'puybox' + ShortKey(Key);
end;

function TableName(const Key: string): string;
begin
  Result := 'puybox_' + ShortKey(Key);
end;

procedure WriteState(const Key, Directory, Subnet: string);
begin
  var Owner := TOwner.Current;
  var State := TJSONObject.Create;
  State.AddPair('directory', Directory).AddPair('pid', Owner.Pid);
  State.AddPair('started', Owner.Started).AddPair('subnet', Subnet);
  TDirectory.CreateDirectory(RunRoot + '/' + Key);
  WriteTextAtomic(RunRoot + '/' + Key + '/state.json', State.ToJSON);
end;

function ReadOwner(const Key: string): TOwner;
begin
  Result := Default(TOwner);
  var FileName := RunRoot + '/' + Key + '/state.json';
  if not TFile.Exists(FileName) then
    Exit;
  var State := TJSONValue.Parse(ReadText(FileName));
  Result.Pid := State.GetValue<Int64>('pid');
  Result.Started := State.GetValue<string>('started');
end;

function LockProject(const Key: string): TFileLock;
begin
  // Only the lock tells two that start at the same moment apart; the state also knows one that runs
  // with another PUYBOX_ROOT
  TDirectory.CreateDirectory(DataRoot + '/locks');
  if not TFileLock.TryAcquire(DataRoot + '/locks/' + Key, Result) or ReadOwner(Key).IsAlive then
    raise EPuybox.Create('this project is already running');
end;

{ Cgroups }

function CreateCgroup(const Key, Name: string; MemoryLimit: Int64): string;
begin
  var Root := CgroupRoot;
  var Project := Root + '/puybox/' + Key;
  Result := Project + '/' + Name;
  TDirectory.CreateDirectory(Result);
  if MemoryLimit = 0 then
    Exit;
  if not (' ' + ReadText(Root + '/cgroup.subtree_control').Trim + ' ').Contains(' memory ') then
    raise EPuybox.CreateFmt(
      'mem_limit needs the memory controller of cgroup v2, which %s/cgroup.subtree_control ' +
          'does not have',
      [Root]
    );
  TFile.WriteAllText(Root + '/puybox/cgroup.subtree_control', '+memory');
  TFile.WriteAllText(Project + '/cgroup.subtree_control', '+memory');
  TFile.WriteAllText(Result + '/memory.max', IntToStr(MemoryLimit));
  // Otherwise the rest goes to the swap space, and nothing stops
  if TFile.Exists(Result + '/memory.swap.max') then
    TFile.WriteAllText(Result + '/memory.swap.max', '0');
end;

procedure KillCgroup(const Directory: string);
begin
  if not TDirectory.Exists(Directory) then
    Exit;
  TFile.WriteAllText(Directory + '/cgroup.kill', '1');
  for var I := 1 to 500 do
  begin
    if ReadText(Directory + '/cgroup.events').Contains('populated 0') then
      Exit;
    Sleep(20);
  end;
  raise EPuybox.CreateFmt('the processes in %s do not end', [Directory]);
end;

procedure RemoveCgroups(const Key: string);
begin
  var Root := CgroupRoot + '/puybox';
  var Project := Root + '/' + Key;
  if TDirectory.Exists(Project) then
  begin
    KillCgroup(Project);
    for var Child in TDirectory.GetDirectories(Project) do
      TDirectory.Delete(Child);
    TDirectory.Delete(Project);
  end;
  if TDirectory.Exists(Root) and (TDirectory.GetDirectories(Root) = nil) then
    TDirectory.Delete(Root);
end;

{ ip_forward }

procedure EnableIpForward;
begin
  var Value := ReadText(ForwardFile).Trim;
  if not TFile.Exists(SavedForward) then
    WriteTextAtomic(SavedForward, Value);
  if Value <> '1' then
    TFile.WriteAllText(ForwardFile, '1');
end;

procedure RestoreIpForward;
begin
  if not TDirectory.Exists(RunRoot) or (TDirectory.GetDirectories(RunRoot) <> nil) then
    Exit;
  if TFile.Exists(SavedForward) then
  begin
    var Value := ReadText(SavedForward);
    if ReadText(ForwardFile).Trim <> Value then
      TFile.WriteAllText(ForwardFile, Value);
    TFile.Delete(SavedForward);
  end;
  TDirectory.Delete(RunRoot);
end;

{ Removal }

procedure RemoveBelowData(const Path: string);
begin
  RemoveTree(DataRoot, Path);
  var Parent := TPath.GetDirectoryName(Path);
  if TDirectory.Exists(Parent) and TDirectory.IsEmpty(Parent) then
    TDirectory.Delete(Parent);
end;

procedure RemoveNetwork(const Key: string);
begin
  var Lock := LockNetwork;
  try
    var Links: TArray<string> := nil;
    for var Name in LinkNames do
      if Name.StartsWith(BridgeName(Key) + '-') or (Name = BridgeName(Key)) then
        Links := Links + [Name];
    // The bridge comes before the table and goes after it: without a link there is no table, and
    // `puybox run --network none` needs no nft
    if Links <> nil then
      DeleteNat(TableName(Key));
    for var Name in Links do
      DeleteLink(Name);
    if TDirectory.Exists(RunRoot + '/' + Key) then
      RemoveTree(RunRoot, RunRoot + '/' + Key);
    RestoreIpForward;
  finally
    Lock.Release;
  end;
end;

procedure CleanUp(const Key: string);
begin
  RemoveCgroups(Key);
  // The mounts of the containers were in their own namespaces, and went with them
  RemoveBelowData(ContainersDir(Key));
  RemoveNetwork(Key);
end;

procedure RemoveVolumes(const Key: string);
begin
  RemoveBelowData(VolumesDir(Key));
end;

procedure RemoveProject(const Key: string);
begin
  RemoveBelowData(ProjectDir(Key));
end;

function RunKey(const Owner: TOwner): string;
begin
  Result := 'run-' + IntToStr(Owner.Pid) + '-' + Owner.Started;
end;

procedure CleanUpDeadRuns;
begin
  for var Root in [DataRoot + '/containers', RunRoot] do
  begin
    if not TDirectory.Exists(Root) then
      Continue;
    for var Entry in TFileSystem.Host.ListDirectory(Root) do
    begin
      var Parts := Entry.Name.Split(['-']);
      if (Length(Parts) <> 3) or (Parts[0] <> 'run') then
        Continue;
      var Owner := Default(TOwner);
      Owner.Pid := StrToInt64(Parts[1]);
      Owner.Started := Parts[2];
      if not Owner.IsAlive then
        CleanUp(Entry.Name);
    end;
  end;
end;

end.
