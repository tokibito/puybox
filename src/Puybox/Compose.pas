unit Puybox.Compose;

// The third layer: runs what the model describes.

interface

uses
  Puybox.Network;

// Runs one container with the streams of puybox. Returns its exit code
function RunOne(
  const ImageName: string;
  const Command: TArray<string>;
  Mode: TNetworkMode
): Integer;
// Runs the project of the compose file in this directory until all containers have ended or a signal comes
function Up: Integer;
procedure Down(WithVolumes: Boolean);

implementation

uses
  Puy.IO,
  Puy.Net.Sockets,
  Puy.Paths,
  Puy.Process,
  Puy.Signals,
  Puy.Tasks,
  Puybox.Base,
  Puybox.Builder,
  Puybox.Container,
  Puybox.Launch,
  Puybox.Layers,
  Puybox.Model,
  Puybox.Proxy,
  Puybox.Registry,
  Puybox.Runtime,
  Puybox.Tree,
  Puybox.YamlTree,
  System.IOUtils,
  System.SysUtils;

const
  // From SIGTERM to SIGKILL, in milliseconds
  StopTimeout = 10000;

function RunOne(
  const ImageName: string;
  const Command: TArray<string>;
  Mode: TNetworkMode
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
      Container.Terminate;
    Result := ExitCodeOf(Exited.Value);
  finally
    CleanUp(Options.Key);
  end;
end;

// Writes the output of a container line by line behind its name
procedure CopyLog(const Source: TIOStream; const Prefix: string);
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
        WriteLn(Prefix, TEncoding.UTF8.GetString(Copy(Rest, Start, I - Start)));
        Start := I + 1;
      end;
    Rest := Copy(Rest, Start, Length(Rest) - Start);
    if (Rest <> nil) and ((Count = 0) or (Length(Rest) > LongestLine)) then
    begin
      WriteLn(Prefix, TEncoding.UTF8.GetString(Rest));
      Rest := nil;
    end;
    Flush(Output);
    if Count = 0 then
      Exit;
  end;
end;

procedure StartLog(var Logs: TArray<ITask>; const Source: TIOStream; const Prefix: string);
begin
  Logs := Logs + [
    TTask.Detached(
      procedure
      begin
        CopyLog(Source, Prefix);
      end
    )
  ];
end;

type
  TRun = class(TRefObject)
  private
    FProject: TProject;
    FKey: string;
    FNetwork: TNetwork;
    // Held until this ends
    FLock: TFileLock;
    FSignals: TSignalWatcher;
    FContainers: TArray<TContainer>;
    FProxies: TArray<TPortProxy>;
    FLogs: TArray<ITask>;
    procedure StartService(Index: Integer; const Image: TImage);
    procedure StopAll;
    // Returns the exit code of puybox
    function WaitForAll: Integer;
  public
    constructor Create(const Project: TProject);
    function Execute: Integer;
  end;

constructor TRun.Create(const Project: TProject);
begin
  inherited Create;
  FProject := Project;
  FKey := ProjectKey(GetCurrentDir);
end;

procedure TRun.StartService(Index: Integer; const Image: TImage);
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
  Options.Network := FNetwork;
  Options.Index := Index;
  for var I := 0 to High(FProject.Services) do
    Options.Hosts := Options.Hosts + FNetwork.AddressOf_(I) + #9 + FProject.Services[I].Name + #10;
  for var Volume in Service.Volumes do
  begin
    var Mount := Default(TVolumeMount);
    Mount.Source := VolumesDir(FKey) + '/' + Volume.Volume;
    Mount.Target := Volume.Target;
    Mount.ReadOnly := Volume.ReadOnly;
    TDirectory.CreateDirectory(Mount.Source);
    Options.Volumes := Options.Volumes + [Mount];
  end;

  var Container := TContainer.Create(Image, Options);
  Container.Start(TStdio.Null, TStdio.Pipe, TStdio.Pipe);
  FContainers := FContainers + [Container];
  StartLog(FLogs, Container.Process.Stdout, Service.Name + ' | ');
  StartLog(FLogs, Container.Process.Stderr, Service.Name + ' | ');
  Note('started ' + Service.Name);
end;

procedure TRun.StopAll;
begin
  // The ones that need others go first
  for var I := High(FContainers) downto 0 do
  begin
    var Container := FContainers[I];
    var Exited := Container.Process.Exited;
    if Exited.IsDone then
      Continue;
    Note('stopping ' + Container.Name);
    Container.Terminate;
    // A second signal ends the patience
    var Cases: TArray<ISelectCase> := [Exited, TTask.After(StopTimeout), FSignals.Receiving];
    if TTask.Select(Cases) <> 0 then
    begin
      Container.Kill;
      Exited.Wait;
    end;
  end;
end;

function TRun.WaitForAll: Integer;
begin
  Result := 0;
  var Running := FContainers;
  while Running <> nil do
  begin
    var Received := FSignals.Receiving;
    var Cases: TArray<ISelectCase> := [Received];
    for var Container in Running do
      Cases := Cases + [Container.Process.Exited];
    var Index := TTask.Select(Cases) - 1;
    if Index < 0 then
    begin
      StopAll;
      // As a shell reports a process that a signal has ended
      if Received.Value = TSignal.sigInt then
        Exit(130);
      Exit(143);
    end;
    var Code := ExitCodeOf(Running[Index].Process.Wait);
    Note(Format('%s has ended with exit code %d', [Running[Index].Name, Code]));
    if (Code <> 0) and (Result = 0) then
      Result := Code;
    var Others: TArray<TContainer> := nil;
    for var I := 0 to High(Running) do
      if I <> Index then
        Others := Others + [Running[I]];
    Running := Others;
  end;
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

function TRun.Execute: Integer;
begin
  // Only the lock tells two that start at the same moment apart; the state also knows one that runs
  // with another PUYBOX_ROOT
  TDirectory.CreateDirectory(DataRoot + '/locks');
  if not TFileLock.TryAcquire(DataRoot + '/locks/' + FKey, FLock) or ReadOwner(FKey).IsAlive then
    raise EPuybox.Create('this project is already running');
  if Length(FProject.Services) > MostContainers then
    raise EPuybox.Create('too many services');
  // Everything that takes long comes before the first change to the computer
  var Registry := TRegistry.Create(DataRoot);
  var Images: TArray<TImage> := nil;
  for var Service in FProject.Services do
  begin
    var Image: TImage;
    if Service.HasBuild then
      Image := BuildService(Registry, Service)
    else
      Image := Registry.Get(Service.Image);
    Images := Images + [Image];
    UnpackImage(DataRoot, Registry, Image);
  end;

  FSignals := TSignals.Watch([TSignal.sigInt, TSignal.sigTerm, TSignal.sigHup]);
  // What a run that was killed has left
  CleanUp(FKey);
  try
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
    for var I := 0 to High(FProject.Services) do
      StartService(I, Images[I]);
    Result := WaitForAll;
    for var Log in FLogs do
      Log.Wait;
  finally
    for var Proxy in FProxies do
      Proxy.Stop;
    CleanUp(FKey);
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

function Up: Integer;
begin
  var Files := ComposeFiles;
  var FileName := Files[0];
  if Length(Files) > 1 then
    Note(Format('using %s of %s', [FileName, JoinStrings(Files, ', ')]));
  var Project: TProject;
  try
    var Text := ReadText(FileName);
    if FileName.EndsWith('.json') then
      Project := ReadProject(ReadJson(Text))
    else
      Project := ReadProject(ReadYaml(Text));
  except
    on E: EPuybox do
      raise EPuybox.CreateFmt('%s: %s', [FileName, E.Message]);
  end;
  Result := TRun.Create(Project).Execute;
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
  if WithVolumes then
    RemoveVolumes(Key);
end;

end.
