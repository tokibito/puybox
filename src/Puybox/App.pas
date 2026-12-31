unit Puybox.App;

// The command line.

interface

function RunPuybox(const Args: TArray<string>): Integer;

implementation

uses
  Puy.CommandLine,
  Puy.Workers,
  Puybox.Base,
  Puybox.Builder,
  Puybox.Compose,
  Puybox.Copy,
  Puybox.Launch,
  Puybox.Layers,
  Puybox.Limits,
  Puybox.Network,
  Puybox.Registry,
  System.SysUtils;

type
  [Help('Builds an image from a Dockerfile.')]
  TBuildArguments = record
    [Short('t'), ValueName('NAME'), Help('The name of the image')]
    Tag: string;
    [Short('f'), ValueName('FILE'), Help('The Dockerfile, when it is not DIRECTORY/Dockerfile')]
    File_: string;
    [ArgName('build-arg'), ValueName('NAME=VALUE'), Help('The value of an ARG')]
    BuildArgs: TArray<string>;
    [ValueName('STAGE'), Help('Builds this stage and what it needs')]
    Target: string;
    [ValueName('bridge|host|none'), Help('The network of RUN')]
    Network: string;
    [ArgName('no-cache'), Help('Runs every step again')]
    NoCache: Boolean;
    [Positional, ArgName('DIRECTORY'), Help('The files for COPY')]
    Directory: string;
  end;

const
  Usage = '''
    usage: puybox pull IMAGE
           puybox images
           puybox run [OPTION...] IMAGE [COMMAND [ARGUMENT...]]
             --network bridge|host|none, --cap-add NAME, --cap-drop NAME
           puybox build [-t NAME] [OPTION...] DIRECTORY   (build --help shows them)

    for the compose file of this directory:
           puybox up [-d]
           puybox ps [--json]
           puybox logs [-f] [--tail N] [SERVICE...]
           puybox exec SERVICE COMMAND [ARGUMENT...]
           puybox down [--volumes]
    ''';

type
  // The arguments cannot be understood
  EUsage = class(Exception);

function RunCommand(const Args: TArray<string>): Integer;
begin
  var Mode := TNetworkMode.Bridge;
  var Add: TArray<string> := nil;
  var Drop: TArray<string> := nil;
  var I := 0;
  // The options of the command itself come after the image
  while (I + 1 < Length(Args)) and Args[I].StartsWith('-') do
  begin
    if Args[I] = '--network' then
      Mode := ParseNetworkMode(Args[I + 1])
    else if Args[I] = '--cap-add' then
      Add := Add + [Args[I + 1]]
    else if Args[I] = '--cap-drop' then
      Drop := Drop + [Args[I + 1]]
    else
      raise EUsage.CreateFmt('unknown option: %s', [Args[I]]);
    I := I + 2;
  end;
  if (I >= Length(Args)) or Args[I].StartsWith('-') then
    raise EUsage.Create('run needs an image');
  var Rights := TRights.Default_;
  Rights.Change(Add, Drop);
  Result := RunOne(Args[I], Copy(Args, I + 1, Length(Args) - I - 1), Mode, Rights);
end;

procedure Logs(const Args: TArray<string>);
begin
  var Follow := False;
  var Tail := -1;
  var Services: TArray<string> := nil;
  var I := 0;
  while I < Length(Args) do
  begin
    if Args[I] = '-f' then
      Follow := True
    else if (Args[I] = '--tail') and (I + 1 < Length(Args)) then
    begin
      Inc(I);
      Tail := StrToIntDef(Args[I], -1);
      if Tail < 0 then
        raise EUsage.CreateFmt('invalid number of lines: %s', [Args[I]]);
    end
    else if Args[I].StartsWith('-') then
      raise EUsage.CreateFmt('unknown option: %s', [Args[I]])
    else
      Services := Services + [Args[I]];
    Inc(I);
  end;
  ShowLogs(Services, Tail, Follow);
end;

procedure Build(const Args: TArray<string>);
begin
  var Default_ := Default(TBuildArguments);
  Default_.Network := 'bridge';
  var Parsed: TBuildArguments;
  var Outcome: TCommandLineResult;
  if not TCommandLine.TryParse<TBuildArguments>(Args, Default_, Parsed, Outcome) then
  begin
    if Outcome.Outcome = TCommandLineOutcome.coHelp then
      WriteLn(Outcome.Text.Replace('Usage: puybox', 'Usage: puybox build'))
    else
      raise EPuybox.Create(Outcome.Errors[0].Message);
    Exit;
  end;
  var Options := Default(TBuildOptions);
  Options.Context := Parsed.Directory;
  Options.FileName := Parsed.File_;
  if Options.FileName = '' then
    Options.FileName := Parsed.Directory + '/Dockerfile';
  Options.Target := Parsed.Target;
  for var Item in Parsed.BuildArgs do
    if Item.IndexOf('=') < 1 then
      raise EPuybox.CreateFmt('--build-arg must be NAME=VALUE: %s', [Item]);
  Options.Args := Parsed.BuildArgs;
  Options.Network := ParseNetworkMode(Parsed.Network);
  Options.NoCache := Parsed.NoCache;
  var Registry := TRegistry.Create(DataRoot);
  // A wrong name must not show up only after the work
  if Parsed.Tag <> '' then
    TReference.Parse(Parsed.Tag);
  var Image := BuildImage(Registry, Options);
  if Parsed.Tag = '' then
    Note('built, but without a name (-t NAME)')
  else
  begin
    Registry.Tag(Parsed.Tag, Image);
    Note('built ' + TReference.Parse(Parsed.Tag).ToString);
  end;
end;

function Dispatch(const Args: TArray<string>): Integer;
begin
  Result := 0;
  var Name := '';
  if Length(Args) > 0 then
    Name := Args[0];
  if (Name = 'pull') and (Length(Args) = 2) then
  begin
    var Registry := TRegistry.Create(DataRoot);
    Registry.Pull(Args[1]);
    UnpackImage(DataRoot, Registry, Registry.Get(Args[1]));
  end
  else if Name = 'run' then
    Result := RunCommand(Copy(Args, 1, Length(Args) - 1))
  else if Name = 'build' then
    Build(Copy(Args, 1, Length(Args) - 1))
  else if (Name = 'up') and (Length(Args) = 1) then
    Result := Up
  else if (Name = 'up') and (Length(Args) = 2) and (Args[1] = '-d') then
    Result := UpDetached
  else if (Name = 'ps') and (Length(Args) = 1) then
    ShowServices
  else if (Name = 'ps') and (Length(Args) = 2) and (Args[1] = '--json') then
    ShowServicesAsJson
  else if Name = 'logs' then
    Logs(Copy(Args, 1, Length(Args) - 1))
  else if (Name = 'exec') and (Length(Args) >= 3) and not Args[1].StartsWith('-') then
    Result := ExecIn(Args[1], Copy(Args, 2, Length(Args) - 2))
  else if (Name = 'images') and (Length(Args) = 1) then
    ShowImages
  else if (Name = 'down') and (Length(Args) = 1) then
    Down(False)
  else if (Name = 'down') and (Length(Args) = 2) and (Args[1] = '--volumes') then
    Down(True)
  else
  begin
    WriteLn(ErrOutput, Usage);
    Result := 2;
  end;
end;

function RunPuybox(const Args: TArray<string>): Integer;
begin
  try
    if TAppWorker.Role = InitRole then
      Result := RunInit(Args[0])
    else if TAppWorker.Role = CopyRole then
      Result := CopyMain(Args[0])
    else if TAppWorker.Role = SupervisorRole then
      Result := SupervisorMain
    else
      Result := Dispatch(Args);
  except
    on E: EBuildStopped do
    begin
      Note(E.Message);
      Result := E.ExitCode;
    end;
    on E: EUsage do
    begin
      Note(E.Message);
      WriteLn(ErrOutput, Usage);
      Result := 2;
    end;
    on E: Exception do
    begin
      Note(E.Message);
      Result := 1;
    end;
  end;
end;

end.
