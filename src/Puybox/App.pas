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
  else if (Name = 'run') and (Length(Args) >= 2) and not Args[1].StartsWith('-') then
    Result := RunOne(Args[1], Copy(Args, 2, Length(Args) - 2), TNetworkMode.Bridge)
  else if (Name = 'run') and (Length(Args) >= 4) and (Args[1] = '--network') then
    Result := RunOne(Args[3], Copy(Args, 4, Length(Args) - 4), ParseNetworkMode(Args[2]))
  else if Name = 'build' then
    Build(Copy(Args, 1, Length(Args) - 1))
  else if (Name = 'up') and (Length(Args) = 1) then
    Result := Up
  else if (Name = 'down') and (Length(Args) = 1) then
    Down(False)
  else if (Name = 'down') and (Length(Args) = 2) and (Args[1] = '--volumes') then
    Down(True)
  else
  begin
    WriteLn(ErrOutput, 'usage: puybox pull IMAGE');
    WriteLn(
      ErrOutput,
      '       puybox run [--network bridge|host|none] IMAGE [COMMAND [ARGUMENT...]]'
    );
    WriteLn(
      ErrOutput,
      '       puybox build [-t NAME] [OPTION...] DIRECTORY   (build --help shows them)'
    );
    WriteLn(ErrOutput, '       puybox up');
    WriteLn(ErrOutput, '       puybox down [--volumes]');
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
    else
      Result := Dispatch(Args);
  except
    on E: EBuildStopped do
    begin
      Note(E.Message);
      Result := E.ExitCode;
    end;
    on E: Exception do
    begin
      Note(E.Message);
      Result := 1;
    end;
  end;
end;

end.
