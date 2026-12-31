unit Puybox.Compose;

// The third layer: runs what the model describes.

interface

uses
  Puybox.Limits,
  Puybox.Network;

const
  // What App looks for in TAppWorker.Role
  SupervisorRole = 'supervisor';

// Runs one container with the streams of puybox. Returns its exit code
function RunOne(
  const ImageName: string;
  const Command: TArray<string>;
  Mode: TNetworkMode;
  const Rights: TRights
): Integer;

// The project of the compose file in this directory

// Until all containers have ended or a signal comes
function Up: Integer;
// Returns when all services have started. A process goes on behind it
function UpDetached: Integer;
// The role of that process
function SupervisorMain: Integer;
procedure Down(WithVolumes: Boolean);
procedure ShowServices;
// The same for programs
procedure ShowServicesAsJson;
procedure ShowLogs(const Services: TArray<string>; Tail: Integer; Follow: Boolean);
function ExecIn(const Service: string; const Command: TArray<string>): Integer;
// Not only those of a project
procedure ShowImages;

implementation

uses
  Puy.Console,
  Puy.IO,
  Puy.Process,
  Puy.Signals,
  Puy.Tasks,
  Puybox.Base,
  Puybox.Container,
  Puybox.Host,
  Puybox.Launch,
  Puybox.Layers,
  Puybox.Model,
  Puybox.ProjectLog,
  Puybox.Registry,
  Puybox.Runtime,
  Puybox.Supervisor,
  Puybox.Tree,
  Puybox.YamlTree,
  System.Generics.Collections,
  System.IOUtils,
  System.JSON,
  System.Math,
  System.SysUtils;

function RunOne(
  const ImageName: string;
  const Command: TArray<string>;
  Mode: TNetworkMode;
  const Rights: TRights
): Integer;
begin
  var Registry := TRegistry.Create(DataRoot);
  var Image := Registry.Get(ImageName);
  UnpackImage(DataRoot, Registry, Image);
  CleanUpDeadRuns;
  var Options := Default(TContainerOptions);
  Options.Key := RunKey(TOwner.Current);
  Options.Name := 'main';
  Options.HostName := 'puybox';
  Options.HasCommand := Command <> nil;
  Options.Command := Command;
  Options.Hosts := '127.0.0.1'#9'puybox'#10;
  Options.Mode := Mode;
  Options.Rights := Rights;
  var Signals := TSignals.Watch([TSignal.sigTerm, TSignal.sigInt, TSignal.sigHup]);
  try
    if Mode = TNetworkMode.Bridge then
      Options.Network := TNetwork.Create(Options.Key, GetCurrentDir);
    var Container := TContainer.Create(Image, Options);
    Container.Start(TStdio.Inherit, TStdio.Inherit, TStdio.Inherit);
    var Exited := Container.Process.Exited;
    var Received := Signals.Receiving;
    var Cases: TArray<ISelectCase> := [Exited, Received];
    while TTask.Select(Cases) = 1 do
      Container.Process.Terminate;
    Result := ExitCodeOf(Exited.Value);
  finally
    CleanUp(Options.Key);
  end;
end;

// The first one is used. Raises when there is none
function ComposeFiles: TArray<string>;
begin
  Result := nil;
  for var Name in ['compose.yaml', 'compose.yml', 'compose.json'] do
    if TFile.Exists(Name) then
      Result := Result + [Name];
  if Result = nil then
    raise EPuybox.Create('there is no compose.yaml, compose.yml or compose.json here');
end;

function LoadProject: TProject;
begin
  var Files := ComposeFiles;
  var FileName := Files[0];
  if Length(Files) > 1 then
    Note(Format('using %s of %s', [FileName, JoinStrings(Files, ', ')]));
  try
    var Text := ReadText(FileName);
    if FileName.EndsWith('.json') then
      Result := ReadProject(ReadJson(Text))
    else
      Result := ReadProject(ReadYaml(Text));
  except
    on E: EPuybox do
      raise EPuybox.CreateFmt('%s: %s', [FileName, E.Message]);
  end;
end;

function Up: Integer;
begin
  Result := Supervise(LoadProject, False);
end;

function SupervisorMain: Integer;
begin
  Result := Supervise(LoadProject, True);
end;

procedure Relay(const Source: TIOStream; IsError: Boolean);
begin
  var Buffer: TBytes;
  SetLength(Buffer, 4096);
  while True do
  begin
    var Count := Source.Read(Buffer, 0, Length(Buffer));
    if Count = 0 then
      Exit;
    if IsError then
      TConsole.Error.WriteBuffer(Buffer, Count)
    else
      TConsole.Output.WriteBuffer(Buffer, Count);
  end;
end;

function UpDetached: Integer;
begin
  Result := 0;
  ComposeFiles;
  var Key := ProjectKey(GetCurrentDir);
  // The mark of an earlier time would look like success
  var Lock := LockProject(Key);
  CleanUp(Key);
  Lock.Release;
  // In pipes, and not in the streams of this process: whoever waits for their end would wait for the
  // project
  var Child := TCommand.CreateRole(SupervisorRole, [])
      .NewProcessGroup
      .Stdin(TStdio.Null)
      .Stdout(TStdio.Pipe)
      .Stderr(TStdio.Pipe)
      .Spawn;
  var Relays: TArray<ITask> := [
    TTask.Detached(
      procedure
      begin
        Relay(Child.Stdout, False);
      end
    ),
    TTask.Detached(
      procedure
      begin
        Relay(Child.Stderr, True);
      end
    )
  ];
  var Signals := TSignals.Watch([TSignal.sigInt, TSignal.sigTerm, TSignal.sigHup]);
  while not TFile.Exists(ReadyFile(Key)) do
  begin
    var Cases: TArray<ISelectCase> := [Child.Exited, Signals.Receiving, TTask.After(20)];
    case TTask.Select(Cases) of
      0:
      begin
        TTask.WaitForAll(Relays);
        Exit(ExitCodeOf(Child.Wait));
      end;
      1: Child.Terminate;
    end;
  end;
  // What it has written before it was ready
  Sleep(50);
  for var Task in Relays do
    Task.Cancel;
end;

procedure Down(WithVolumes: Boolean);
begin
  // The file is not read, so that a changed one does not matter. But there must be one, or a
  // wrong directory would look like success
  ComposeFiles;
  var Key := ProjectKey(GetCurrentDir);
  var Owner := ReadOwner(Key);
  var Running: TProcess;
  if Owner.Find(Running) then
  begin
    Note('stopping the running `puybox up`');
    Running.Terminate;
    Running.Wait;
  end;
  CleanUp(Key);
  RemoveProject(Key);
  if WithVolumes then
    RemoveVolumes(Key);
end;

{ What runs }

// The status of the services, as they are and not as a killed supervisor has left them
function CurrentStatus: TProjectStatus;
begin
  ComposeFiles;
  var Key := ProjectKey(GetCurrentDir);
  Result := ReadStatus(Key);
  if ReadOwner(Key).IsAlive then
    Exit;
  for var I := 0 to High(Result.Services) do
    if (Result.Services[I].State <> StateEnded) and
        (Result.Services[I].State <> StateNotStarted) then
      Result.Services[I].State := 'dead';
end;

procedure WriteTable(const Rows: TArray<TArray<string>>);
begin
  var Widths: TArray<Integer>;
  SetLength(Widths, Length(Rows[0]));
  for var Row in Rows do
    for var I := 0 to High(Row) do
      Widths[I] := Max(Widths[I], Length(Row[I]));
  for var Row in Rows do
  begin
    var Line := '';
    for var I := 0 to High(Row) do
      Line := Line + Row[I].PadRight(Widths[I] + 3);
    WriteLn(Line.TrimRight);
  end;
end;

function PortsText(const Ports: TArray<TPort>): string;
begin
  Result := '';
  for var Port in Ports do
  begin
    if Result <> '' then
      Result := Result + ', ';
    if Port.HostAddress <> '' then
      Result := Result + Port.HostAddress + ':';
    Result := Result + Format('%d->%d', [Port.HostPort, Port.ContainerPort]);
  end;
end;

procedure ShowServices;
begin
  var Rows: TArray<TArray<string>> := [['SERVICE', 'IMAGE', 'STATUS', 'RESTARTS', 'PORTS']];
  for var Service in CurrentStatus.Services do
  begin
    var Text := Service.State;
    if Service.State = StateEnded then
      Text := Format('%s (%d)', [Text, Service.ExitCode])
    else if (Service.State = StateRunning) and (Service.Health <> '') then
      Text := Format('%s (%s)', [Text, Service.Health]);
    Rows := Rows +
        [
          [
            Service.Name,
            Service.Image,
            Text,
            IntToStr(Service.Restarts),
            PortsText(Service.Published)
          ]
        ];
  end;
  WriteTable(Rows);
end;

procedure ShowServicesAsJson;
begin
  var Services := TJSONArray.Create;
  for var Service in CurrentStatus.Services do
  begin
    var Item := TJSONObject.Create
        .AddPair('name', Service.Name)
        .AddPair('image', Service.Image)
        .AddPair('state', Service.State);
    // Null where there is nothing to tell, so that every service has the same keys
    if (Service.State = StateRunning) and (Service.Health <> '') then
      Item.AddPair('health', Service.Health)
    else
      Item.AddPair('health', TJSONNull.Create);
    if Service.State = StateEnded then
      Item.AddPair('exitCode', Int64(Service.ExitCode))
    else
      Item.AddPair('exitCode', TJSONNull.Create);
    var Ports := TJSONArray.Create;
    for var Port in Service.Published do
    begin
      var Address := Port.HostAddress;
      if Address = '' then
        Address := '0.0.0.0';
      Ports.Add(
        TJSONObject.Create
            .AddPair('address', Address)
            .AddPair('hostPort', Int64(Port.HostPort))
            .AddPair('containerPort', Int64(Port.ContainerPort))
      );
    end;
    Services.Add(Item.AddPair('restarts', Int64(Service.Restarts)).AddPair('ports', Ports));
  end;
  WriteLn(TJSONObject.Create.AddPair('services', Services).Format(2));
end;

procedure CheckServices(const Names: TArray<string>; const Status: TProjectStatus);
begin
  for var Name in Names do
  begin
    var Found := Name = 'puybox';
    for var Service in Status.Services do
      Found := Found or (Service.Name = Name);
    if not Found then
      raise EPuybox.CreateFmt('no service %s has been started', [Name]);
  end;
end;

procedure ShowLogs(const Services: TArray<string>; Tail: Integer; Follow: Boolean);
begin
  CheckServices(Services, CurrentStatus);
  var Key := ProjectKey(GetCurrentDir);
  ShowLog(
    LogFile(Key),
    Services,
    Tail,
    Follow,
    function: Boolean
    begin
      Result := not ReadOwner(Key).IsAlive;
    end
  );
end;

function ExecIn(const Service: string; const Command: TArray<string>): Integer;
begin
  var Status := CurrentStatus;
  CheckServices([Service], Status);
  var Pid: Int64 := 0;
  for var Item in Status.Services do
    if (Item.Name = Service) and (Item.State = StateRunning) then
      Pid := Item.Pid;
  if Pid = 0 then
    raise EPuybox.CreateFmt('%s is not running', [Service]);
  try
    var Child := EnterContainer(BundleDir(ProjectKey(GetCurrentDir), Service), Pid, Command)
        .KillOnParentExit
        .Spawn;
    // Ctrl+C of the terminal reaches the command too, and that decides
    var Signals := TSignals.Watch([
      TSignal.sigInt,
      TSignal.sigQuit,
      TSignal.sigTerm,
      TSignal.sigHup
    ]);
    while True do
    begin
      var Received := Signals.Receiving;
      var Cases: TArray<ISelectCase> := [Child.Exited, Received];
      if TTask.Select(Cases) = 0 then
        Break;
      if (Received.Value = TSignal.sigTerm) or (Received.Value = TSignal.sigHup) then
        Child.Terminate;
    end;
    Result := ExitCodeOf(Child.Wait);
  except
    on E: ENoProgram do
    begin
      Note(E.Message);
      Result := NotFound;
    end;
    on E: EInOutError do
    begin
      Note(Format('cannot run %s: %s', [Command[0], E.Message]));
      Result := CannotRun;
      if E.ErrorKind = TIOErrorKind.ekNotFound then
        Result := NotFound;
    end;
  end;
end;

{ Images }

function SizeText(Bytes: Int64): string;
begin
  if Bytes < 1000000 then
    Result := Format('%d kB', [(Bytes + 999) div 1000])
  else if Bytes < 1000000000 then
    Result := Format('%.1f MB', [Bytes / 1000000])
  else
    Result := Format('%.2f GB', [Bytes / 1000000000]);
end;

procedure ShowImages;
begin
  var Rows: TArray<TArray<string>> := [['NAME', 'ID', 'CREATED', 'SIZE']];
  // Images share their layers
  var Known := TDictionary<string, Int64>.Create;
  try
    for var Item in TRegistry.Create(DataRoot).List do
    begin
      var Size: Int64 := 0;
      for var Lower in Item.Image.Lowers do
      begin
        var Part: Int64;
        if not Known.TryGetValue(Lower, Part) then
        begin
          Part := SizeOfTree(DataRoot + '/' + Lower);
          Known.Add(Lower, Part);
        end;
        Size := Size + Part;
      end;
      var Name := Item.Name;
      if Name = '' then
        Name := '(unknown, pull it again)';
      Rows := Rows +
          [
            [
              Name,
              Item.Image.IdText,
              Item.Image.Created.Substring(0, 16).Replace('T', ' '),
              SizeText(Size)
            ]
          ];
    end;
  finally
    Known.Free;
  end;
  WriteTable(Rows);
end;

end.
