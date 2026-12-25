unit Puybox.App;

// The command line.

interface

function RunPuybox(const Args: TArray<string>): Integer;

implementation

uses
  Puybox.Base,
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
  else
  begin
    WriteLn(ErrOutput, 'usage: puybox pull IMAGE');
    Result := 2;
  end;
end;

function RunPuybox(const Args: TArray<string>): Integer;
begin
  try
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
