unit Puybox.Compose;

// The third layer: runs what the model describes.

interface

uses
  Puybox.Registry;

// Runs one container with the streams of puybox, and without a network. Returns its exit code
function RunOne(const ImageName: string; const Command: TArray<string>): Integer;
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
  Puybox.Container,
  Puybox.Host,
  Puybox.Launch,
  Puybox.Layers,
  Puybox.Model,
  Puybox.Proxy,
  Puybox.Runtime,
  Puybox.Tree,
  Puybox.YamlTree,
  System.IOUtils,
  System.SysUtils;

const
  LocalHosts = '127.0.0.1'#9'localhost'#10;
  // From SIGTERM to SIGKILL, in milliseconds
  StopTimeout = 10000;

function RunOne(const ImageName: string; const Command: TArray<string>): Integer;
begin
  var Registry := TRegistry.Create(DataRoot);
  var Image := Registry.Get(ImageName);
  var RootFs := UnpackImage(DataRoot, Registry, Image);
  CleanUpDeadRuns;
  var Options := Default(TContainerOptions);
  Options.Key := RunKey(TOwner.Current);
  Options.Name := 'main';
  Options.HostName := 'puybox';
  Options.HasCommand := Command <> nil;
  Options.Command := Command;
  Options.Hosts := LocalHosts + '127.0.0.1'#9'puybox'#10;
  var Signals := TSignals.Watch([TSignal.sigTerm, TSignal.sigInt, TSignal.sigHup]);
  try
    var Container := TContainer.Create(RootFs, Image, Options);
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

// The first three numbers of a network that no route uses yet
function ChooseSubnet(const Key: string): string;
begin
  var First := StrToInt('$' + Key.Substring(0, 2));
  for var I := 0 to 255 do
  begin
    Result := '10.201.' + IntToStr((First + I) mod 256) + '.';
    if not IsNetworkInUse(Result + '0') then
      Exit;
  end;
  raise EPuybox.Create('every network from 10.201.0.0 to 10.201.255.0 is in use');
end;

// The name servers the containers can reach: the local one of systemd-resolved is not one
function ResolvConf: string;
const
  Upstream = '/run/systemd/resolve/resolv.conf';
begin
  Result := '';
  if TFile.Exists('/etc/resolv.conf') then
    Result := ReadText('/etc/resolv.conf');
  if Result.Contains('127.0.0.53') and TFile.Exists(Upstream) then
    Result := ReadText(Upstream);
end;

type
  TRun = class(TRefObject)
  private
    FProject: TProject;
    FKey, FSubnet: string;
    // Held until this ends
    FLock: TFileLock;
    FSignals: TSignalWatcher;
    FContainers: TArray<TContainer>;
    FProxies: TArray<TPortProxy>;
    FLogs: TArray<ITask>;
    function AddressOf_(Index: Integer): string;
    procedure StartService(Index: Integer; const Image: TImage; const RootFs: string);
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

function TRun.AddressOf_(Index: Integer): string;
begin
  // The first address is the bridge
  Result := FSubnet + IntToStr(Index + 2);
end;

procedure TRun.StartService(Index: Integer; const Image: TImage; const RootFs: string);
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
  Options.Resolv := ResolvConf;
  Options.WaitForNetwork := True;
  Options.Hosts := LocalHosts;
  for var I := 0 to High(FProject.Services) do
    Options.Hosts := Options.Hosts + AddressOf_(I) + #9 + FProject.Services[I].Name + #10;
  for var Volume in Service.Volumes do
  begin
    var Mount := Default(TVolumeMount);
    Mount.Source := VolumesDir(FKey) + '/' + Volume.Volume;
    Mount.Target := Volume.Target;
    Mount.ReadOnly := Volume.ReadOnly;
    TDirectory.CreateDirectory(Mount.Source);
    Options.Volumes := Options.Volumes + [Mount];
  end;

  var Container := TContainer.Create(RootFs, Image, Options);
  Container.Start(TStdio.Pipe, TStdio.Pipe, TStdio.Pipe);
  FContainers := FContainers + [Container];
  StartLog(FLogs, Container.Process.Stdout, Service.Name + ' | ');
  StartLog(FLogs, Container.Process.Stderr, Service.Name + ' | ');
  ConnectContainer(
    BridgeName(FKey),
    BridgeName(FKey) + '-' + IntToStr(Index),
    Container.Process.Pid,
    AddressOf_(Index) + '/24',
    FSubnet + '1'
  );
  Container.Process.Stdin.WriteText('go'#10);
  Container.Process.Stdin.Close;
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

function TRun.Execute: Integer;
begin
  // Only the lock tells two that start at the same moment apart; the state also knows one that runs
  // with another PUYBOX_ROOT
  TDirectory.CreateDirectory(DataRoot + '/locks');
  if not TFileLock.TryAcquire(DataRoot + '/locks/' + FKey, FLock) or ReadOwner(FKey).IsAlive then
    raise EPuybox.Create('this project is already running');
  if Length(FProject.Services) > 250 then
    raise EPuybox.Create('too many services');
  // Everything that takes long comes before the first change to the computer
  var Registry := TRegistry.Create(DataRoot);
  var Images: TArray<TImage> := nil;
  var Roots: TArray<string> := nil;
  for var Service in FProject.Services do
  begin
    var Image := Registry.Get(Service.Image);
    Images := Images + [Image];
    Roots := Roots + [UnpackImage(DataRoot, Registry, Image)];
  end;

  FSignals := TSignals.Watch([TSignal.sigInt, TSignal.sigTerm, TSignal.sigHup]);
  // What a run that was killed has left
  CleanUp(FKey);
  FSubnet := ChooseSubnet(FKey);
  try
    WriteState(FKey, GetCurrentDir, FSubnet + '0/24');
    // Before the containers, because a port can be in use
    for var I := 0 to High(FProject.Services) do
      for var Port in FProject.Services[I].Ports do
        FProxies := FProxies +
            [
              TPortProxy.Create(
                Port.HostAddress,
                Port.HostPort,
                TIPEndPoint.Create(TIPAddress.Parse(AddressOf_(I)), Port.ContainerPort)
              )
            ];
    CreateBridge(BridgeName(FKey), FSubnet + '1/24');
    EnableIpForward;
    CreateNat(TableName(FKey), BridgeName(FKey), FSubnet + '0/24');
    for var I := 0 to High(FProject.Services) do
      StartService(I, Images[I], Roots[I]);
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
