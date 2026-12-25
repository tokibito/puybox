unit Puybox.Runtime;

// What a project leaves on the computer while it runs, and how all of it is removed again. Every
// name follows from the key of the project, so the removal needs nothing from a run that crashed:
//
//   ROOT/containers/KEY/SERVICE/   the writable layer        CGROUP2/puybox/KEY/SERVICE
//   ROOT/volumes/KEY/NAME/         the named volumes         bridge puyboxKEY, links puyboxKEY-N
//   /run/puybox/KEY/state.json     who runs it               nftables table ip puybox_KEY

interface

type
  TOwner = record
    Pid: Int64;
    // The start time of the process: another process with the same number has another one
    Started: string;
    function IsAlive: Boolean;
    class function Current: TOwner; static;
  end;

function ProjectKey(const Directory: string): string;
function ContainersDir(const Key: string): string;
function VolumesDir(const Key: string): string;
function BridgeName(const Key: string): string;
function TableName(const Key: string): string;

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
// The same for the containers of `puybox run` that was killed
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

function StartTime(Pid: Int64): string;
begin
  Result := '';
  var Path := '/proc/' + IntToStr(Pid) + '/stat';
  try
    var Text := ReadText(Path);
    // The name in the parentheses can have spaces: count from its end. Field 3 is the first one
    var Fields := Text.Substring(Text.LastIndexOf(')') + 2).Split([' ']);
    // A zombie does not run any more
    if (Fields[0] <> 'Z') and (Fields[0] <> 'X') then
      Result := Fields[22 - 3];
  except
    on E: EInOutError do
      Result := '';
  end;
end;

function TOwner.IsAlive: Boolean;
begin
  Result := (Pid > 0) and (Started <> '') and (StartTime(Pid) = Started);
end;

class function TOwner.Current: TOwner;
begin
  Result := Default(TOwner);
  Result.Pid := GetProcessId;
  Result.Started := StartTime(Result.Pid);
end;

function ProjectKey(const Directory: string): string;
begin
  // Short, because the name of a network interface has at most 15 characters
  Result := Sha256(Directory).Substring(0, 6);
end;

function ContainersDir(const Key: string): string;
begin
  Result := DataRoot + '/containers/' + Key;
end;

function VolumesDir(const Key: string): string;
begin
  Result := DataRoot + '/volumes/' + Key;
end;

function BridgeName(const Key: string): string;
begin
  Result := 'puybox' + Key;
end;

function TableName(const Key: string): string;
begin
  Result := 'puybox_' + Key;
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
    SetIpForward('1');
end;

procedure RestoreIpForward;
begin
  if not TDirectory.Exists(RunRoot) or (TDirectory.GetDirectories(RunRoot) <> nil) then
    Exit;
  if TFile.Exists(SavedForward) then
  begin
    var Value := ReadText(SavedForward);
    if ReadText(ForwardFile).Trim <> Value then
      SetIpForward(Value);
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

procedure CleanUp(const Key: string);
begin
  RemoveCgroups(Key);
  for var Name in LinkNames do
    if Name.StartsWith(BridgeName(Key) + '-') or (Name = BridgeName(Key)) then
      DeleteLink(Name);
  if HasTable(TableName(Key)) then
    DeleteTable(TableName(Key));
  // The mounts of the containers were in their own namespaces, and went with them
  RemoveBelowData(ContainersDir(Key));
  if TDirectory.Exists(RunRoot + '/' + Key) then
    RemoveTree(RunRoot, RunRoot + '/' + Key);
  RestoreIpForward;
end;

procedure RemoveVolumes(const Key: string);
begin
  RemoveBelowData(VolumesDir(Key));
end;

function RunKey(const Owner: TOwner): string;
begin
  Result := 'run-' + IntToStr(Owner.Pid) + '-' + Owner.Started;
end;

procedure CleanUpDeadRuns;
begin
  if not TDirectory.Exists(DataRoot + '/containers') then
    Exit;
  for var Entry in TFileSystem.Host.ListDirectory(DataRoot + '/containers') do
  begin
    var Parts := Entry.Name.Split(['-']);
    if (Length(Parts) <> 3) or (Parts[0] <> 'run') then
      Continue;
    var Owner := Default(TOwner);
    Owner.Pid := StrToInt64(Parts[1]);
    Owner.Started := Parts[2];
    if Owner.IsAlive then
      Continue;
    RemoveCgroups(Entry.Name);
    RemoveBelowData(ContainersDir(Entry.Name));
  end;
end;

end.
