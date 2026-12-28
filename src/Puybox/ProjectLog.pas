unit Puybox.ProjectLog;

// What the containers of a project write: one file for all, with the lines in their order as
// `SERVICE | TEXT`. The name of the older half ends with `.1`.
//
//   ROOT/projects/KEY/log, log.1

interface

uses
  Puy.Tasks,
  System.Classes,
  System.SysUtils;

type
  TProjectLog = class(TRefObject)
  private
    FPath: string;
    FFile: TFileStream;
    FSize: Int64;
    FEcho: Boolean;
    // Tasks take turns while one of them writes
    FWriting: TMutex;
    procedure Open;
  public
    // Echo writes the lines to the standard output too
    constructor Create(const Path: string; Echo: Boolean);
    procedure Add(const Service, Text: string);
  end;

// The lines of these services, or of all without one: the last ones, or all when Tail is negative.
// Follow goes on until IsOver gives True
procedure ShowLog(
  const Path: string;
  const Services: TArray<string>;
  Tail: Integer;
  Follow: Boolean;
  const IsOver: TFunc<Boolean>
);

implementation

uses
  Puybox.Base,
  System.IOUtils;

const
  MostBytes = 10 * 1024 * 1024;
  Separator = ' | ';

constructor TProjectLog.Create(const Path: string; Echo: Boolean);
begin
  inherited Create;
  FPath := Path;
  FEcho := Echo;
  FWriting := TMutex.Create;
  Open;
end;

procedure TProjectLog.Open;
begin
  FFile := TFile.Create(FPath);
  FSize := 0;
end;

procedure TProjectLog.Add(const Service, Text: string);
begin
  var Line := Service + Separator + Text;
  FWriting.Acquire;
  try
    if FEcho then
    begin
      WriteLn(Line);
      Flush(Output);
    end;
    var Bytes := TEncoding.UTF8.GetBytes(Line + #10);
    if FSize > MostBytes then
    begin
      FFile.Close;
      if TFile.Exists(FPath + '.1') then
        TFile.Delete(FPath + '.1');
      TFile.Move(FPath, FPath + '.1');
      Open;
    end;
    FFile.WriteBuffer(Bytes, Length(Bytes));
    FSize := FSize + Length(Bytes);
  finally
    FWriting.Release;
  end;
end;

function IsOf(const Line: string; const Services: TArray<string>): Boolean;
begin
  Result := Services = nil;
  for var Service in Services do
    Result := Result or Line.StartsWith(Service + Separator);
end;

type
  // Reads the lines that are complete, and goes on where it has stopped
  TLineReader = class(TRefObject)
  private
    FFile: TFileStream;
    FRest: TBytes;
  public
    constructor Create(const Path: string);
    function Next: TArray<string>;
    procedure Close;
  end;

constructor TLineReader.Create(const Path: string);
begin
  inherited Create;
  FFile := TFile.OpenRead(Path);
end;

function TLineReader.Next: TArray<string>;
begin
  Result := nil;
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  var Lines := TStringList.Create;
  try
    while True do
    begin
      var Count := FFile.Read(Buffer, 0, Length(Buffer));
      if Count = 0 then
        Break;
      FRest := FRest + Copy(Buffer, 0, Count);
      var Start := 0;
      for var I := 0 to High(FRest) do
        if FRest[I] = 10 then
        begin
          Lines.Add(TEncoding.UTF8.GetString(Copy(FRest, Start, I - Start)));
          Start := I + 1;
        end;
      FRest := Copy(FRest, Start, Length(FRest) - Start);
    end;
    Result := Lines.ToStringArray;
  finally
    Lines.Free;
  end;
end;

procedure TLineReader.Close;
begin
  FFile.Close;
end;

procedure ShowLog(
  const Path: string;
  const Services: TArray<string>;
  Tail: Integer;
  Follow: Boolean;
  const IsOver: TFunc<Boolean>
);
begin
  if not TFile.Exists(Path) then
    raise EPuybox.Create('there is no log: the project has not been started');
  var Chosen := TStringList.Create;
  var Reader: TLineReader := nil;
  try
    if TFile.Exists(Path + '.1') then
    begin
      var Older := TLineReader.Create(Path + '.1');
      for var Line in Older.Next do
        if IsOf(Line, Services) then
          Chosen.Add(Line);
      Older.Close;
    end;
    Reader := TLineReader.Create(Path);
    for var Line in Reader.Next do
      if IsOf(Line, Services) then
        Chosen.Add(Line);
    var First := 0;
    if (Tail >= 0) and (Tail < Chosen.Count) then
      First := Chosen.Count - Tail;
    for var I := First to Chosen.Count - 1 do
      WriteLn(Chosen[I]);
    Flush(Output);
  finally
    Chosen.Free;
  end;
  var Opened := TFile.GetInfo(Path).Inode;
  while Follow do
  begin
    // Before the reading, so that the last lines are not lost
    var Over := IsOver();
    for var Line in Reader.Next do
      if IsOf(Line, Services) then
        WriteLn(Line);
    Flush(Output);
    if Over then
      Exit;
    // Another file has the name now: the old one is read to its end
    if TFile.Exists(Path) and (TFile.GetInfo(Path).Inode <> Opened) then
    begin
      Reader.Close;
      Reader := TLineReader.Create(Path);
      Opened := TFile.GetInfo(Path).Inode;
      Continue;
    end;
    Sleep(200);
  end;
end;

end.
