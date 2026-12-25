program Main;

uses
  Puy.CommandLine,
  Puybox.App;

begin
  ExitCode := RunPuybox(TCommandLine.Arguments);
end.
