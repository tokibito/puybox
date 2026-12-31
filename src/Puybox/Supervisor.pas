unit Puybox.Supervisor;

// Runs the services of a project until all have ended or a signal comes. Each service has a task of
// its own, which waits for the services it depends on, starts the container and starts it again.

interface

uses
  Puybox.Model;

type
  // One line of `puybox ps`
  TServiceStatus = record
    Name: string;
    Image: string;
    State: string;
    // Empty without a healthcheck
    Health: string;
    ExitCode: Integer;
    Restarts: Integer;
    // Process 1 of the container, as the host sees it
    Pid: Int64;
    Published: TArray<TPort>;
  end;

  TProjectStatus = record
    Services: TArray<TServiceStatus>;
  end;

const
  StateWaiting = 'waiting';
  StateRunning = 'running';
  StateRestarting = 'restarting';
  StateEnded = 'ended';
  // The project has stopped before it could start
  StateNotStarted = 'not started';

// Returns the exit code of puybox. Detached is for a process that nobody watches: it writes only to
// the log once it is ready, and leaves the log and the status behind
function Supervise(const Project: TProject; Detached: Boolean): Integer;

// Exists when every service has started
function ReadyFile(const Key: string): string;
function LogFile(const Key: string): string;
function ReadStatus(const Key: string): TProjectStatus;

implementation

uses
  Puy.IO,
  Puy.Json,
  Puy.Net.Sockets,
  Puy.Paths,
  Puy.Process,
  Puy.Signals,
  Puy.Tasks,
  Puybox.Base,
  Puybox.Builder,
  Puybox.Container,
  Puybox.Health,
  Puybox.Launch,
  Puybox.Layers,
  Puybox.Network,
  Puybox.ProjectLog,
  Puybox.Proxy,
  Puybox.Registry,
  Puybox.Runtime,
  System.IOUtils,
  System.Math,
  System.SysUtils;

const
  // From the signal of the image to SIGKILL, in milliseconds
  StopTimeout = 10000;
  // How often the tasks look at each other
  Tick: Int64 = 50;
  // The pauses before a restart double from the first to the last
  FirstPause = 100;
  LastPause: Int64 = 60000;
  // A container that has run this long starts with the first pause again
  LongRun = 10000;

function ReadyFile(const Key: string): string;
begin
  Result := RunRoot + '/' + Key + '/ready';
end;

function LogFile(const Key: string): string;
begin
  Result := ProjectDir(Key) + '/log';
end;

function StatusFile(const Key: string): string;
begin
  Result := ProjectDir(Key) + '/status.json';
end;

function ReadStatus(const Key: string): TProjectStatus;
begin
  Result := Default(TProjectStatus);
  if TFile.Exists(StatusFile(Key)) then
    Result := TJson.Deserialize<TProjectStatus>(ReadText(StatusFile(Key)));
end;

type
  TServiceRun = class(TRefObject)
  public
    Service: TService;
    Image: TImage;
    Status: TServiceStatus;
    Container: TContainer;
    // Has run at least once
    HasStarted: Boolean;
    Task: ITask;
  end;

  TProjectRun = class(TRefObject)
  private
    FProject: TProject;
    FKey: string;
    FDetached: Boolean;
    FNetwork: TNetwork;
    // Held until this ends
    FLock: TFileLock;
    FSignals: TSignalWatcher;
    FRuns: TArray<TServiceRun>;
    FProxies: TArray<TPortProxy>;
    FLogs: TArray<ITask>;
    FLog: TProjectLog;
    // Tasks take turns while one of them writes a file
    FSaving: TMutex;
    FIsStopping: Boolean;
    procedure Prepare;
    procedure Save;
    procedure SetState(const Run: TServiceRun; const State: string);
    function FindRun(const Name: string): TServiceRun;
    procedure WaitForDependency(const Run: TServiceRun; const Needed: TDependency);
    // False when the project stops meanwhile
    function Pause(Milliseconds: Int64): Boolean;
    function MakeContainer(Index: Integer): TContainer;
    procedure StartLog(const Source: TIOStream; const Service: string);
    procedure Check(const Run: TServiceRun; const Health: THealthcheck);
    procedure RunService(Index: Integer);
    procedure StopAll;
    function WaitForAll: Integer;
  public
    constructor Create(const Project: TProject; Detached: Boolean);
    function Execute: Integer;
  end;

constructor TProjectRun.Create(const Project: TProject; Detached: Boolean);
begin
  inherited Create;
  FProject := Project;
  FDetached := Detached;
  FKey := ProjectKey(GetCurrentDir);
  FSaving := TMutex.Create;
end;

{ The status }

procedure TProjectRun.Save;
begin
  FSaving.Acquire;
  try
    var Status := Default(TProjectStatus);
    var AllStarted := True;
    for var Run in FRuns do
    begin
      Status.Services := Status.Services + [Run.Status];
      AllStarted := AllStarted and (Run.HasStarted or (Run.Status.State = StateEnded));
    end;
    WriteTextAtomic(StatusFile(FKey), TJson.Serialize<TProjectStatus>(Status));
    if AllStarted and FDetached and not FIsStopping and not TFile.Exists(ReadyFile(FKey)) then
    begin
      // Whoever has started this process goes away now, and nobody reads what it writes
      var Log := FLog;
      NoteTarget := procedure(Text: string)
      begin
        Log.Add('puybox', Text);
      end;
      TFile.WriteAllText(ReadyFile(FKey), '');
    end;
  finally
    FSaving.Release;
  end;
end;

procedure TProjectRun.SetState(const Run: TServiceRun; const State: string);
begin
  Run.Status.State := State;
  Run.Status.Health := '';
  Run.Status.Pid := 0;
  if State = StateRunning then
  begin
    Run.HasStarted := True;
    Run.Status.Pid := Run.Container.Process.Pid;
  end;
  Save;
end;

function TProjectRun.FindRun(const Name: string): TServiceRun;
begin
  Result := nil;
  for var Run in FRuns do
    if Run.Service.Name = Name then
      Exit(Run);
end;

{ The log }

// Writes the output of a container line by line
procedure CopyLog(const Source: TIOStream; const Log: TProjectLog; const Service: string);
const
  LongestLine = 65536;
begin
  var Buffer: TBytes;
  SetLength(Buffer, 4096);
  var Rest: TBytes := nil;
  while True do
  begin
    var Count := Source.Read(Buffer, 0, Length(Buffer));
    Rest := Rest + Copy(Buffer, 0, Count);
    var Start := 0;
    for var I := 0 to High(Rest) do
      if Rest[I] = 10 then
      begin
        Log.Add(Service, TEncoding.UTF8.GetString(Copy(Rest, Start, I - Start)));
        Start := I + 1;
      end;
    Rest := Copy(Rest, Start, Length(Rest) - Start);
    if (Rest <> nil) and ((Count = 0) or (Length(Rest) > LongestLine)) then
    begin
      Log.Add(Service, TEncoding.UTF8.GetString(Rest));
      Rest := nil;
    end;
    if Count = 0 then
      Exit;
  end;
end;

procedure TProjectRun.StartLog(const Source: TIOStream; const Service: string);
begin
  var Log := FLog;
  FLogs := FLogs + [
    TTask.Detached(
      procedure
      begin
        CopyLog(Source, Log, Service);
      end
    )
  ];
end;

{ One service }

function TProjectRun.Pause(Milliseconds: Int64): Boolean;
begin
  var Left := Milliseconds;
  while (Left > 0) and not FIsStopping do
  begin
    Sleep(Cardinal(Min(Left, Tick)));
    Left := Left - Tick;
  end;
  Result := not FIsStopping;
end;

procedure TProjectRun.WaitForDependency(const Run: TServiceRun; const Needed: TDependency);
begin
  var Other := FindRun(Needed.Service);
  while not FIsStopping do
  begin
    var HasEnded := Other.Status.State = StateEnded;
    case Needed.Condition of
      TCondition.Started:
        if Other.HasStarted or HasEnded then
          Exit;
      TCondition.Healthy:
      begin
        if Other.Status.Health = Healthy then
          Exit;
        if HasEnded or (Other.Status.Health = Unhealthy) then
          raise EPuybox.CreateFmt(
            '%s cannot start: %s is not healthy',
            [Run.Service.Name, Needed.Service]
          );
      end;
      TCondition.Completed:
        if HasEnded then
        begin
          if Other.Status.ExitCode = 0 then
            Exit;
          raise EPuybox.CreateFmt(
            '%s cannot start: %s has ended with exit code %d',
            [Run.Service.Name, Needed.Service, Other.Status.ExitCode]
          );
        end;
    end;
    Sleep(Cardinal(Tick));
  end;
end;

// Relative to the directory of the compose file, which is the current one
function FullHostPath(const Path: string): string;
begin
  Result := Path;
  if Path.StartsWith('~') then
  begin
    var Home := EnvVar('HOME');
    if not Home.StartsWith('/') then
      raise EPuybox.CreateFmt('%s: there is no HOME', [Path]);
    Result := Home + Path.Substring(1);
  end;
  Result := TPath.GetFullPath(Result);
end;

function TProjectRun.MakeContainer(Index: Integer): TContainer;
begin
  var Service := FProject.Services[Index];
  var Options := Default(TContainerOptions);
  Options.Key := FKey;
  Options.Name := Service.Name;
  Options.HostName := Service.Name;
  Options.HasCommand := Service.HasCommand;
  Options.Command := Service.Command;
  Options.Environment := Service.Environment;
  Options.MemoryLimit := Service.MemoryLimit;
  Options.Rights := Service.Rights;
  Options.Network := FNetwork;
  Options.Index := Index;
  for var I := 0 to High(FProject.Services) do
    Options.Hosts := Options.Hosts + FNetwork.AddressOf_(I) + #9 + FProject.Services[I].Name + #10;
  for var Volume in Service.Volumes do
  begin
    var Mount := Default(TVolumeMount);
    Mount.IsOfHost := Volume.HostPath <> '';
    if Mount.IsOfHost then
      Mount.Source := FullHostPath(Volume.HostPath)
    else
      Mount.Source := VolumesDir(FKey) + '/' + Volume.Volume;
    Mount.Target := Volume.Target;
    Mount.ReadOnly := Volume.ReadOnly;
    // As Docker does. But a wrong path should not go unnoticed
    if Mount.IsOfHost and not TFile.Exists(Mount.Source) and
        not TDirectory.Exists(Mount.Source) then
      Note(Format('%s: making the missing folder %s', [Service.Name, Mount.Source]));
    if not TFile.Exists(Mount.Source) then
      TDirectory.CreateDirectory(Mount.Source);
    Options.Volumes := Options.Volumes + [Mount];
  end;
  Result := TContainer.Create(FRuns[Index].Image, Options);
end;

// Whether one check has succeeded. Message is what the command says
function Probe(
  const Container: TContainer;
  const Health: THealthcheck;
  out Message: string
): Boolean;
begin
  Result := False;
  Message := '';
  try
    var Done := TTask.WithTimeout<TProcessOutput>(
      Cardinal(Health.Timeout),
      function: TProcessOutput
      begin
        Result := Container.Enter(Health.Command).Stderr(TStdio.ToStdout).Output(False);
      end
    );
    Message := Done.StdoutText.Trim;
    Result := Done.Status.Success;
  except
    on E: ETimeoutError do
      Message := 'the check took too long';
    // Such as a missing program, or a container that ends at this moment
    on E: EPuybox do
      Message := E.Message;
    on E: EInOutError do
      Message := E.Message;
    on E: EArgumentException do
      Message := E.Message;
  end;
end;

// Until the task is canceled
procedure TProjectRun.Check(const Run: TServiceRun; const Health: THealthcheck);
begin
  var Tracker := Default(THealthTracker);
  Tracker.Status := Starting;
  Run.Status.Health := Starting;
  Save;
  var Elapsed: Int64 := 0;
  while True do
  begin
    var Interval := Health.Interval;
    if (Tracker.Status = Starting) and (Elapsed < Health.StartPeriod) then
      Interval := Min(Interval, Health.StartInterval);
    Sleep(Cardinal(Interval));
    Elapsed := Elapsed + Interval;
    var Message: string;
    var Success := Probe(Run.Container, Health, Message);
    if Tracker.Add(Health, Success, Elapsed) then
    begin
      Run.Status.Health := Tracker.Status;
      Save;
      if Success then
        Note(Run.Service.Name + ' is healthy')
      else
        Note(Format('%s is unhealthy: %s', [Run.Service.Name, Message]));
    end;
  end;
end;

procedure TProjectRun.RunService(Index: Integer);
begin
  var Run := FRuns[Index];
  for var Needed in Run.Service.DependsOn do
    WaitForDependency(Run, Needed);
  if FIsStopping then
  begin
    SetState(Run, StateNotStarted);
    Exit;
  end;
  var Health := Run.Image.Health.MergedWith(Run.Service.Health);
  Health.SetDefaults;
  Run.Container := MakeContainer(Index);
  var Pause_: Int64 := FirstPause;
  while True do
  begin
    Run.Container.Start(TStdio.Null, TStdio.Pipe, TStdio.Pipe);
    StartLog(Run.Container.Process.Stdout, Run.Service.Name);
    StartLog(Run.Container.Process.Stderr, Run.Service.Name);
    // Before the state: with that of the last service a detached puybox falls silent
    Note('started ' + Run.Service.Name);
    SetState(Run, StateRunning);
    var Since := TInstant.Now;
    var Checking: ITask := nil;
    if Health.IsActive then
      Checking := TTask.Detached(
        procedure
        begin
          Self.Check(Run, Health);
        end
      );
    var Code := ExitCodeOf(Run.Container.Process.Wait);
    if Checking <> nil then
    begin
      Checking.Cancel;
      // It must not write a status after this
      TTask.WaitForAny([Checking]);
    end;
    Run.Status.ExitCode := Code;
    Note(Format('%s has ended with exit code %d', [Run.Service.Name, Code]));
    if FIsStopping or not Run.Service.Restart.IsDue(Code, Run.Status.Restarts) then
      Break;
    if TInstant.Now.ToUnixMillis - Since.ToUnixMillis >= LongRun then
      Pause_ := FirstPause;
    SetState(Run, StateRestarting);
    if not Pause(Pause_) then
      Break;
    Pause_ := Min(Pause_ * 2, LastPause);
    Inc(Run.Status.Restarts);
  end;
  SetState(Run, StateEnded);
end;

{ The project }

procedure TProjectRun.StopAll;
begin
  FIsStopping := True;
  // The ones that need others go first
  for var I := High(FRuns) downto 0 do
  begin
    var Run := FRuns[I];
    if (Run.Task = nil) or Run.Task.IsDone then
      Continue;
    var Signaled: TChildProcess := nil;
    var Left: Int64 := StopTimeout;
    var IsImpatient := False;
    while not Run.Task.IsDone do
    begin
      // It may be about to start just now
      if (Run.Status.State = StateRunning) and (Run.Container.Process <> Signaled) then
      begin
        Signaled := Run.Container.Process;
        Note('stopping ' + Run.Service.Name);
        Run.Container.Terminate;
        Left := StopTimeout;
      end;
      if (Signaled <> nil) and ((Left <= 0) or IsImpatient) then
        Run.Container.Kill;
      // A second signal ends the patience
      var Cases: TArray<ISelectCase> := [Run.Task, TTask.After(Cardinal(Tick)), FSignals.Receiving];
      if TTask.Select(Cases) = 2 then
        IsImpatient := True;
      Left := Left - Tick;
    end;
  end;
end;

function TProjectRun.WaitForAll: Integer;
begin
  while True do
  begin
    var Received := FSignals.Receiving;
    var Cases: TArray<ISelectCase> := [Received];
    for var Run in FRuns do
      if not Run.Task.IsDone then
        Cases := Cases + [Run.Task];
    if Length(Cases) > 1 then
      if TTask.Select(Cases) = 0 then
      begin
        // The end of the terminal is none of ours any more
        if FDetached and (Received.Value = TSignal.sigHup) then
          Continue;
        StopAll;
        // As a shell reports a process that a signal has ended
        if Received.Value = TSignal.sigInt then
          Exit(130);
        Exit(143);
      end;
    for var Run in FRuns do
      if Run.Task.Status = TTaskStatus.Failed then
      begin
        if not Run.HasStarted then
          Run.Status.State := StateNotStarted
        else
          Run.Status.State := StateEnded;
        StopAll;
        // Raises what the task has raised
        Run.Task.Wait;
      end;
    if Length(Cases) = 1 then
      Break;
  end;
  Result := 0;
  for var Run in FRuns do
    if (Run.Status.ExitCode <> 0) and (Result = 0) then
      Result := Run.Status.ExitCode;
end;

// Always looks at the files, because the cache makes that fast when nothing has changed
function BuildService(const Registry: TRegistry; const Service: TService): TImage;
begin
  Note('building ' + Service.Name);
  var Options := Default(TBuildOptions);
  Options.Context := Service.Build.Context;
  Options.FileName := Service.Build.Dockerfile;
  if not Options.FileName.StartsWith('/') then
    Options.FileName := Options.Context + '/' + Options.FileName;
  Options.Target := Service.Build.Target;
  Options.Args := Service.Build.Args;
  Options.Network := Service.Build.Network;
  Result := BuildImage(Registry, Options);
  if Service.Image <> '' then
    Registry.Tag(Service.Image, Result);
end;

// Everything that takes long comes before the first change to the computer
procedure TProjectRun.Prepare;
begin
  var Registry := TRegistry.Create(DataRoot);
  for var Service in FProject.Services do
  begin
    var Run := TServiceRun.Create;
    Run.Service := Service;
    if Service.HasBuild then
      Run.Image := BuildService(Registry, Service)
    else
      Run.Image := Registry.Get(Service.Image);
    UnpackImage(DataRoot, Registry, Run.Image);
    Run.Status.Name := Service.Name;
    Run.Status.Image := Service.Image;
    if Service.Image = '' then
      Run.Status.Image := '(built)';
    Run.Status.State := StateWaiting;
    Run.Status.Published := Service.Ports;
    FRuns := FRuns + [Run];
  end;
  for var Run in FRuns do
    for var Needed in Run.Service.DependsOn do
    begin
      var Other := FindRun(Needed.Service);
      if (Needed.Condition = TCondition.Healthy) and
          not Other.Image.Health.MergedWith(Other.Service.Health).IsActive then
        raise EPuybox.CreateFmt(
          '%s waits for %s to be healthy, but that has no healthcheck',
          [Run.Service.Name, Needed.Service]
        );
    end;
end;

function TProjectRun.Execute: Integer;
begin
  FLock := LockProject(FKey);
  if Length(FProject.Services) > MostContainers then
    raise EPuybox.Create('too many services');
  Prepare;

  FSignals := TSignals.Watch([TSignal.sigInt, TSignal.sigTerm, TSignal.sigHup]);
  // What a run that was killed has left, or a detached one that has ended
  CleanUp(FKey);
  RemoveProject(FKey);
  try
    TDirectory.CreateDirectory(ProjectDir(FKey));
    FLog := TProjectLog.Create(LogFile(FKey), not FDetached);
    FNetwork := TNetwork.Create(FKey, GetCurrentDir);
    // Before the containers, because a port can be in use
    for var I := 0 to High(FProject.Services) do
      for var Port in FProject.Services[I].Ports do
        FProxies := FProxies +
            [
              TPortProxy.Create(
                Port.HostAddress,
                Port.HostPort,
                TIPEndPoint.Create(TIPAddress.Parse(FNetwork.AddressOf_(I)), Port.ContainerPort)
              )
            ];
    var This := Self;
    for var I := 0 to High(FRuns) do
      FRuns[I].Task := TTask.Detached(
        procedure
        begin
          This.RunService(I);
        end
      );
    Result := WaitForAll;
    for var Log in FLogs do
      Log.Wait;
  finally
    for var Proxy in FProxies do
      Proxy.Stop;
    CleanUp(FKey);
    if not FDetached then
      RemoveProject(FKey);
  end;
end;

function Supervise(const Project: TProject; Detached: Boolean): Integer;
begin
  Result := TProjectRun.Create(Project, Detached).Execute;
end;

end.
