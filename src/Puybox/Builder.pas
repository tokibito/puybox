unit Puybox.Builder;

// `puybox build`: runs the instructions of a Dockerfile. Each RUN and COPY gets a layer, which is the
// writable directory of an overlay and later one of the read-only ones of the next. A layer is never
// packed into an archive, so the kernel alone has to understand what it notes there about removed
// files.
//
//   ROOT/layers/ID      a layer
//   ROOT/cache/KEY      the ID of the layer that a step with this KEY has made, or `-` for none

interface

uses
  Puybox.Network,
  Puybox.Registry,
  System.SysUtils;

type
  TBuildOptions = record
    // The directory whose files COPY takes
    Context: string;
    FileName: string;
    // Empty for the last stage
    Target: string;
    // NAME=VALUE
    Args: TArray<string>;
    Network: TNetworkMode;
    // Runs every step, and remembers the new layers
    NoCache: Boolean;
  end;

  // A signal has ended the build
  EBuildStopped = class(Exception)
  public
    ExitCode: Integer;
  end;

function BuildImage(const Registry: TRegistry; const Options: TBuildOptions): TImage;

implementation

uses
  Puy.Json,
  Puy.Paths,
  Puy.Process,
  Puy.Signals,
  Puy.Tasks,
  Puybox.Base,
  Puybox.Container,
  Puybox.Copy,
  Puybox.Dockerfile,
  Puybox.Health,
  Puybox.Host,
  Puybox.Layers,
  Puybox.Limits,
  Puybox.RootFs,
  Puybox.Runtime,
  System.IOUtils;

const
  // To be raised when the same step gives another layer than with an older puybox
  CacheVersion = 1;
  // In the cache: the step has changed nothing
  NoLayer = '-';
  // These need no ARG, and do not count for the cache
  ProxyArgs: array[0..9] of string = (
    'HTTP_PROXY',
    'http_proxy',
    'HTTPS_PROXY',
    'https_proxy',
    'FTP_PROXY',
    'ftp_proxy',
    'NO_PROXY',
    'no_proxy',
    'ALL_PROXY',
    'all_proxy'
  );

type
  // What a stage has come to
  TState = record
    Image: TImage;
    // The ARGs so far, as NAME=VALUE
    Args: TArray<string>;
    Shell: TArray<string>;
    // A CMD of this Dockerfile and not of the image below
    HasCmd: Boolean;
    IsDone: Boolean;
  end;

  // What decides whether a layer can be used again
  TStepKey = record
    Version: Integer;
    Lowers: TArray<string>;
    Kind: string;
    Values: TArray<string>;
  end;

  TBuilder = class(TRefObject)
  private
    FRegistry: TRegistry;
    FOptions: TBuildOptions;
    FFile: TDockerfile;
    FKey: string;
    FNetwork: TNetwork;
    FStates: TArray<TState>;
    // Of the variables for FROM, and what an ARG without a value takes over
    FGlobals: TArray<string>;
    FIgnore: string;
    FSteps: Integer;
    procedure CheckArgs;
    function BundleOfStep: string;
    procedure Commit(const Key: string; var State: TState);
    procedure AddArg(const Instruction: TInstruction; var Args: TArray<string>; IsGlobal: Boolean);
    procedure Start(Index: Integer);
    procedure Execute(const Instruction: TInstruction; var State: TState);
    procedure RunStep(const Instruction: TInstruction; var State: TState);
    procedure CopyStep(const Instruction: TInstruction; var State: TState);
    procedure WorkDirStep(const Instruction: TInstruction; var State: TState);
    procedure CopyInto(
      const Key, Title: string;
      const Request: TCopyRequest;
      var State: TState
    );
    // Whether the step has a layer already, which State gets then
    function UseCache(const Key, Title: string; var State: TState): Boolean;
    procedure SetEnvironment(const Instruction: TInstruction; var State: TState);
  public
    constructor Create(const Registry: TRegistry; const Options: TBuildOptions);
    function Build: TImage;
  end;

constructor TBuilder.Create(const Registry: TRegistry; const Options: TBuildOptions);
begin
  inherited Create;
  FRegistry := Registry;
  FOptions := Options;
  FKey := RunKey(TOwner.Current);
  if not TDirectory.Exists(Options.Context) then
    raise EPuybox.CreateFmt('the context is not a directory: %s', [Options.Context]);
  FOptions.Context := TPath.GetFullPath(Options.Context);
  if TFile.Exists(FOptions.Context + '/.dockerignore') then
    FIgnore := ReadText(FOptions.Context + '/.dockerignore');
  if not TFile.Exists(Options.FileName) then
    raise EPuybox.CreateFmt('there is no %s', [Options.FileName]);
  FFile := ReadDockerfile(ReadText(Options.FileName));
  SetLength(FStates, Length(FFile.Stages));
end;

function PlatformName: string;
begin
  Result := 'linux/' + Architecture;
end;

function VariablesOf(const State: TState): TArray<string>;
begin
  // ENV goes before ARG
  Result := State.Args + State.Image.Env;
end;

{ Layers }

function TBuilder.BundleOfStep: string;
begin
  Result := 'step-' + IntToStr(FSteps);
end;

function KeyOf(const State: TState; const Kind: string; const Values: TArray<string>): string;
begin
  var Key := Default(TStepKey);
  Key.Lowers := State.Image.Lowers;
  Key.Version := CacheVersion;
  Key.Kind := Kind;
  Key.Values := Values;
  Result := Sha256(TJson.Serialize<TStepKey>(Key));
end;

function TBuilder.UseCache(const Key, Title: string; var State: TState): Boolean;
begin
  Result := False;
  var FileName := DataRoot + '/cache/' + Key;
  if not FOptions.NoCache and TFile.Exists(FileName) then
  begin
    var Layer := ReadText(FileName);
    if Layer = NoLayer then
      Result := True
    else if TDirectory.Exists(DataRoot + '/layers/' + Layer) then
    begin
      State.Image.Overlays := State.Image.Overlays + [Layer];
      Result := True;
    end;
  end;
  if Result then
    Note(Title + ' (cached)')
  else
    Note(Title);
  if not Result and (Length(State.Image.Overlays) >= MostOverlays) then
    raise EPuybox.CreateFmt('an image can have at most %d layers', [MostOverlays]);
end;

// Turns the writable layer of the step into one of the image
procedure TBuilder.Commit(const Key: string; var State: TState);
begin
  var Upper := BundleDir(FKey, BundleOfStep) + '/upper';
  var Layer: string := NoLayer;
  TDirectory.CreateDirectory(DataRoot + '/layers');
  TDirectory.CreateDirectory(DataRoot + '/cache');
  if not TDirectory.IsEmpty(Upper) or
      not HasSameOwnerAndMode(Upper, DataRoot + '/' + State.Image.Lowers[0]) then
  begin
    Layer := Sha256(TGUID.NewGuid.ToString).Substring(0, 24);
    TDirectory.Move(Upper, DataRoot + '/layers/' + Layer);
    State.Image.Overlays := State.Image.Overlays + [Layer];
  end;
  // After the layer is there, for a build that runs at the same time
  WriteTextAtomic(DataRoot + '/cache/' + Key, Layer);
end;

{ Instructions }

procedure TBuilder.AddArg(
  const Instruction: TInstruction;
  var Args: TArray<string>;
  IsGlobal: Boolean
);
begin
  for var Word_ in SplitWords(Instruction.Text) do
  begin
    var Name := Word_.Split(['='])[0];
    var Value: string;
    if not FindVariable(FOptions.Args, Name, Value) then
      if Word_.Contains('=') then
        Value := Expand(Word_.Substring(Length(Name) + 1), Args)
      else if IsGlobal or not FindVariable(FGlobals, Name, Value) then
        Continue;
    Args := SetVariable(Args, Name, Value);
  end;
end;

procedure TBuilder.Start(Index: Integer);
begin
  if FStates[Index].IsDone then
    Exit;
  var Stage := FFile.Stages[Index];
  var State := Default(TState);
  State.Shell := ['/bin/sh', '-c'];
  try
    var Platform_ := Expand(Stage.Platform, FGlobals);
    if (Platform_ <> '') and (Platform_ <> PlatformName) then
      raise EPuybox.CreateFmt(
        'only images for %s can run here, not for %s',
        [PlatformName, Platform_]
      );
    var Name := Expand(Stage.Image, FGlobals);
    if Name = '' then
      raise EPuybox.CreateFmt('FROM %s: the name is empty', [Stage.Image]);
    var Other := -1;
    for var I := 0 to Index - 1 do
      if (Stage.Image <> '') and SameText(FFile.Stages[I].Name, Name) then
        Other := I;
    if Other >= 0 then
    begin
      Start(Other);
      State := FStates[Other];
    end
    else if Name = 'scratch' then
      // No layers: the root is an empty directory
      State.Image.Id := 'scratch'
    else
      State.Image := FRegistry.Get(Name);
    UnpackImage(DataRoot, FRegistry, State.Image);
  except
    on E: EPuybox do
    begin
      if E.Message.StartsWith('line ') then
        raise;
      FailAt(Stage.Line, '%s', [E.Message]);
    end;
  end;
  State.HasCmd := False;
  for var Instruction in Stage.Instructions do
    try
      Execute(Instruction, State);
    except
      on E: EPuybox do
      begin
        if E.Message.StartsWith('line ') then
          raise;
        FailAt(Instruction.Line, '%s: %s', [Instruction.Name, E.Message]);
      end;
    end;
  State.IsDone := True;
  FStates[Index] := State;
end;

procedure TBuilder.SetEnvironment(const Instruction: TInstruction; var State: TState);
begin
  // Every value sees the variables from before the instruction
  var Variables := VariablesOf(State);
  var Words := SplitWords(Instruction.Text);
  if not Words[0].Contains('=') then
  begin
    // The old form: ENV NAME VALUE WITH BLANKS
    if Length(Words) < 2 then
      raise EPuybox.CreateFmt('%s has no value', [Words[0]]);
    var Value := Instruction.Text.Substring(Length(Words[0])).Trim;
    State.Image.Env := SetVariable(State.Image.Env, Words[0], Expand(Value, Variables));
    Exit;
  end;
  for var Word_ in Words do
  begin
    var Name := Word_.Split(['='])[0];
    if (Name = '') or not Word_.Contains('=') then
      raise EPuybox.CreateFmt('%s is not NAME=VALUE', [Word_]);
    State.Image.Env := SetVariable(
      State.Image.Env,
      Name,
      Expand(Word_.Substring(Length(Name) + 1), Variables)
    );
  end;
end;

// HEALTHCHECK [--interval=30s ...] CMD COMMAND, or NONE
function ReadHealth(const Instruction: TInstruction; const Shell: TArray<string>): THealthcheck;
begin
  Result := Default(THealthcheck);
  if SameText(Instruction.Text, 'NONE') then
  begin
    Result.Test := ['NONE'];
    Exit;
  end;
  if not UpperCase(Instruction.Text).StartsWith('CMD ') then
    raise EPuybox.Create('it must be NONE or CMD COMMAND');
  var Command := Default(TInstruction);
  Command.Text := Instruction.Text.Substring(4).Trim;
  ReadList(Command);
  if Command.IsList then
    Result.Test := ['CMD'] + Command.List
  else
    Result.Test := ['CMD'] + Shell + [Command.Text];
  if Instruction.Flag('interval') <> '' then
    Result.Interval := ParseDuration(Instruction.Flag('interval'));
  if Instruction.Flag('timeout') <> '' then
    Result.Timeout := ParseDuration(Instruction.Flag('timeout'));
  if Instruction.Flag('start-period') <> '' then
    Result.StartPeriod := ParseDuration(Instruction.Flag('start-period'));
  if Instruction.Flag('start-interval') <> '' then
    Result.StartInterval := ParseDuration(Instruction.Flag('start-interval'));
  Result.Retries := StrToIntDef(Instruction.Flag('retries'), 0);
end;

procedure TBuilder.Execute(const Instruction: TInstruction; var State: TState);
begin
  var Name := Instruction.Name;
  var Command := Instruction.List;
  if not Instruction.IsList then
    Command := State.Shell + [Instruction.Text];
  if Name = 'RUN' then
    RunStep(Instruction, State)
  else if Name = 'COPY' then
    CopyStep(Instruction, State)
  else if Name = 'ARG' then
    AddArg(Instruction, State.Args, False)
  else if Name = 'ENV' then
    SetEnvironment(Instruction, State)
  else if Name = 'USER' then
    State.Image.User := Expand(Instruction.Text, VariablesOf(State))
  else if Name = 'WORKDIR' then
  begin
    var Path := Expand(Instruction.Text, VariablesOf(State));
    if not Path.StartsWith('/') then
      Path := State.Image.WorkingDir + '/' + Path;
    State.Image.WorkingDir := '/' + CleanPath(Path);
    WorkDirStep(Instruction, State);
  end
  else if Name = 'CMD' then
  begin
    State.Image.Cmd := Command;
    State.HasCmd := True;
  end
  else if Name = 'ENTRYPOINT' then
  begin
    State.Image.Entrypoint := Command;
    // The CMD of the image below was meant for its own ENTRYPOINT
    if not State.HasCmd then
      State.Image.Cmd := nil;
  end
  else if Name = 'SHELL' then
  begin
    if not Instruction.IsList or (Instruction.List = nil) then
      raise EPuybox.Create('it must be a list: ["/bin/sh", "-c"]');
    State.Shell := Instruction.List;
  end
  else if Name = 'STOPSIGNAL' then
  begin
    State.Image.StopSignal := Expand(Instruction.Text, VariablesOf(State));
    // Raises when it is not one
    SignalNumber(State.Image.StopSignal);
  end
  else if Name = 'HEALTHCHECK' then
    State.Image.Health := ReadHealth(Instruction, State.Shell)
  else if Name = 'VOLUME' then
    Note(Format('line %d: VOLUME has no effect', [Instruction.Line]));
  // EXPOSE, LABEL and MAINTAINER are notes for the reader
end;

procedure TBuilder.RunStep(const Instruction: TInstruction; var State: TState);
begin
  Inc(FSteps);
  var Title := Format('line %d: RUN %s', [Instruction.Line, Instruction.Text]);
  var Args: TArray<string> := nil;
  for var Item in State.Args do
    if not HasVariable(State.Image.Env, Item.Split(['='])[0]) then
      Args := Args + [Item];
  var Image := State.Image;
  Image.Entrypoint := nil;
  Image.Cmd := Instruction.List;
  if not Instruction.IsList then
    Image.Cmd := State.Shell + [Instruction.Text];
  var Key := KeyOf(
    State,
    'RUN',
    [Image.User, Image.WorkingDir, TJson.Serialize<TArray<string>>(Image.Cmd)] + Image.Env + Args
  );
  if UseCache(Key, Title, State) then
    Exit;
  for var Name in ProxyArgs do
  begin
    var Value: string;
    if FindVariable(FOptions.Args, Name, Value) then
      Args := Args + [Name + '=' + Value];
  end;
  var Options := Default(TContainerOptions);
  Options.Key := FKey;
  Options.Name := BundleOfStep;
  Options.HostName := 'puybox';
  Options.Hosts := '127.0.0.1'#9'puybox'#10;
  Options.Environment := Args;
  Options.Mode := FOptions.Network;
  Options.Rights := TRights.Default_;
  if FOptions.Network = TNetworkMode.Bridge then
  begin
    if FNetwork = nil then
      FNetwork := TNetwork.Create(FKey, FOptions.Context);
    Options.Network := FNetwork;
    // The link of the step with the same number is long gone
    Options.Index := FSteps mod MostContainers;
  end;
  var Container := TContainer.Create(Image, Options);
  Container.Start(TStdio.Null, TStdio.Inherit, TStdio.Inherit);
  var Code := ExitCodeOf(Container.Process.Wait);
  if Code <> 0 then
    raise EPuybox.CreateFmt('the command has ended with exit code %d', [Code]);
  // These belong to the container and not to the image
  var Upper := TDirectoryScope.Create(
    BundleDir(FKey, BundleOfStep) + '/upper',
    TScopeLinks.NoLinks
  );
  for var Name in ['etc/hosts', 'etc/hostname', 'etc/resolv.conf'] do
    if Upper.Exists(Name, False) then
      Upper.DeleteTree(Name);
  Upper.Close;
  Commit(Key, State);
end;

procedure TBuilder.CopyStep(const Instruction: TInstruction; var State: TState);
begin
  Inc(FSteps);
  var Title := Format('line %d: COPY %s', [Instruction.Line, Instruction.Text]);
  var Variables := VariablesOf(State);
  var Words := Instruction.List;
  if not Instruction.IsList then
    Words := SplitWords(Instruction.Text);
  if Length(Words) < 2 then
    raise EPuybox.Create('it needs a source and a target');
  var Request := Default(TCopyRequest);
  for var I := 0 to High(Words) - 1 do
    Request.Sources := Request.Sources + [Expand(Words[I], Variables)];
  Request.Target := Expand(Words[High(Words)], Variables);
  if Request.Target.EndsWith('/.') or (Request.Target = '.') then
    Request.Target := Request.Target + '/';
  if not Request.Target.StartsWith('/') then
    Request.Target := State.Image.WorkingDir + '/' + Request.Target;
  Request.Owner := Expand(Instruction.Flag('chown'), Variables);
  Request.Mode := Expand(Instruction.Flag('chmod'), Variables);
  var From := Expand(Instruction.Flag('from'), FGlobals);
  var Digest := '';
  if From <> '' then
  begin
    var Index := FFile.FindStage(From);
    var Image: TImage;
    if Index >= 0 then
    begin
      if Index >= FFile.StageAt(Instruction.Line) then
        raise EPuybox.CreateFmt('the stage %s does not come before this one', [From]);
      Start(Index);
      Image := FStates[Index].Image;
    end
    else
    begin
      Image := FRegistry.Get(From);
      UnpackImage(DataRoot, FRegistry, Image);
    end;
    Request.FromLowers := Image.Lowers;
    // The layers never change, so their names are enough
    Digest := JoinStrings(Request.FromLowers, ' ');
  end
  else
  begin
    Request.Context := FOptions.Context;
    Request.Ignore := FIgnore;
    Digest := DigestOfSources(Request);
  end;
  var Key := KeyOf(
    State,
    'COPY',
    [Digest, Request.Target, Request.Owner, Request.Mode] + Request.Sources
  );
  CopyInto(Key, Title, Request, State);
end;

procedure TBuilder.CopyInto(
  const Key, Title: string;
  const Request: TCopyRequest;
  var State: TState
);
begin
  if UseCache(Key, Title, State) then
    Exit;
  var Complete := Request;
  Complete.Bundle.Directory := BundleDir(FKey, BundleOfStep);
  Complete.Bundle.Root := DataRoot;
  Complete.Bundle.Lowers := State.Image.Lowers;
  RunCopy(Complete);
  Commit(Key, State);
end;

procedure TBuilder.WorkDirStep(const Instruction: TInstruction; var State: TState);
begin
  Inc(FSteps);
  var Request := Default(TCopyRequest);
  Request.Target := State.Image.WorkingDir;
  Request.Owner := State.Image.User;
  CopyInto(
    KeyOf(State, 'WORKDIR', [Request.Target, Request.Owner]),
    Format('line %d: WORKDIR %s', [Instruction.Line, Request.Target]),
    Request,
    State
  );
end;

// A mistake in the name of --build-arg would have no effect at all
procedure TBuilder.CheckArgs;
begin
  var Known: TArray<string> := nil;
  for var Name in ProxyArgs do
    Known := Known + [Name + '='];
  var Instructions := FFile.Args;
  for var Stage in FFile.Stages do
    Instructions := Instructions + Stage.Instructions;
  for var Instruction in Instructions do
    if Instruction.Name = 'ARG' then
      for var Word_ in SplitWords(Instruction.Text) do
        Known := Known + [Word_.Split(['='])[0] + '='];
  for var Item in FOptions.Args do
    if not HasVariable(Known, Item.Split(['='])[0]) then
      Note(Format('no ARG uses the build argument %s', [Item.Split(['='])[0]]));
end;

function TBuilder.Build: TImage;
begin
  FGlobals := [
    'TARGETPLATFORM=' + PlatformName,
    'TARGETOS=linux',
    'TARGETARCH=' + Architecture,
    'BUILDPLATFORM=' + PlatformName,
    'BUILDOS=linux',
    'BUILDARCH=' + Architecture
  ];
  for var Instruction in FFile.Args do
    AddArg(Instruction, FGlobals, True);
  CheckArgs;
  var Index := High(FFile.Stages);
  if FOptions.Target <> '' then
    Index := FFile.FindStage(FOptions.Target);
  if Index < 0 then
    raise EPuybox.CreateFmt('there is no stage %s', [FOptions.Target]);
  // Only what the target needs
  Start(Index);
  Result := FStates[Index].Image;
  Result.Created := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss"Z"', TInstant.Now.ToDateTime);
end;

function BuildUntil(
  const Signals: TSignalWatcher;
  const Registry: TRegistry;
  const Options: TBuildOptions
): TImage;
begin
  Result := Default(TImage);
  try
    var Builder := TBuilder.Create(Registry, Options);
    // A task, because a signal must be able to stop a download too
    var Building := TTask.Detached<TImage>(
      function: TImage
      begin
        Result := Builder.Build;
      end
    );
    var Received := Signals.Receiving;
    var Cases: TArray<ISelectCase> := [Building, Received];
    if TTask.Select(Cases) = 1 then
    begin
      Building.Cancel;
      var Interrupted := EBuildStopped.Create('the build was stopped');
      Interrupted.ExitCode := 143;
      if Received.Value = TSignal.sigInt then
        Interrupted.ExitCode := 130;
      raise Interrupted;
    end;
    Result := Building.Value;
  except
    on E: EPuybox do
      raise EPuybox.CreateFmt('%s: %s', [Options.FileName, E.Message]);
  end;
end;

function BuildImage(const Registry: TRegistry; const Options: TBuildOptions): TImage;
begin
  CleanUpDeadRuns;
  Result := Default(TImage);
  var Signals := TSignals.Watch([TSignal.sigTerm, TSignal.sigInt, TSignal.sigHup]);
  try
    Result := BuildUntil(Signals, Registry, Options);
  finally
    Signals.Close;
    CleanUp(RunKey(TOwner.Current));
  end;
end;

end.
