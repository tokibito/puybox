unit Puybox.App;

// The command line.

interface

function RunPuybox(const Args: TArray<string>): Integer;

implementation

uses
  Puy.Workers,
  Puybox.Base,
  Puybox.Compose,
  Puybox.Launch,
  Puybox.Layers,
  Puybox.Registry,
  System.SysUtils;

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
    Result := RunOne(Args[1], Copy(Args, 2, Length(Args) - 2))
  else if (Name = 'up') and (Length(Args) = 1) then
    Result := Up
  else if (Name = 'down') and (Length(Args) = 1) then
    Down(False)
  else if (Name = 'down') and (Length(Args) = 2) and (Args[1] = '--volumes') then
    Down(True)
  else
  begin
    WriteLn(ErrOutput, 'usage: puybox pull IMAGE');
    WriteLn(ErrOutput, '       puybox run IMAGE [COMMAND [ARGUMENT...]]');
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
    else
      Result := Dispatch(Args);
  except
    on E: Exception do
    begin
      Note(E.Message);
      Result := 1;
    end;
  end;
end;

end.
