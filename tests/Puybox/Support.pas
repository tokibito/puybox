unit Puybox.Support;

// Archives with any names in them, a temporary directory and a registry on this computer.

interface

uses
  Puy.Net.HttpServer,
  Puy.Process,
  Puy.Tasks,
  System.Generics.Collections,
  System.SysUtils;

type
  // Writes the ustar format, without the checks a real tar has
  TTarBuilder = class(TRefObject)
  private
    FBytes: TBytes;
  public
    // Data is the content of a file or the target of a link. Id is the user and the group
    function Add(
      Kind: Char;
      const Name: string;
      const Data: string = '';
      Id: Integer = 0;
      const Mode: string = ''
    ): TTarBuilder;
    function Bytes: TBytes;
    procedure Save(const FileName: string);
  end;

  TWorkDir = class(TRefObject)
  public
    Path: string;
    constructor Create;
    destructor Destroy; override;
  end;

  // Answers with what is in Contents by path; other paths are 404. Paths in Moved are redirected
  TFakeServer = class(TRefObject)
  private
    FServer: THttpServer;
    FRunning: ITask;
    function Handle(const Request: THttpServerRequest): THttpServerResponse;
  public
    Token: string;
    TokenUrl: string;
    MovedTo: string;
    // `PATH AUTHORIZATION`
    Requests: TArray<string>;
    Names: TArray<string>;
    Contents: TArray<TBytes>;
    constructor Create;
    procedure Put(const Name: string; const Content: TBytes);
    procedure Stop;
    function Url: string;
  end;

// The built program
function Puybox(const Args: array of string; const Directory: string = '.'): TCommand;
// Everything puybox changes on the computer, as text
function Snapshot: string;
procedure CheckSame(const Before: string);
function MakeProject(const Text: string; const FileName: string = 'compose.json'): TWorkDir;
// Runs the check until it gives True, for 40 seconds
procedure Eventually(const What: string; const Check: TFunc<Boolean>);
procedure Down(const Work: TWorkDir);
// The `puybox up` that runs the project
function ReadOwnerProcess(const Key: string): TProcess;
function BytesOfLength(Count: Integer): TBytes;
function RunTool(const Script: string; const Args: array of string): string;
function GZip(const Bytes: TBytes): TBytes;

implementation

uses
  Puy.Net.Sockets,
  Puy.Paths,
  Puybox.Registry,
  Puybox.Runtime,
  System.Classes,
  System.IOUtils,
  System.ZLib;

function RunTool(const Script: string; const Args: array of string): string;
begin
  Result := TCommand.Create('/bin/sh').Args(['-euc', Script, 'sh']).Args(Args).Output.StdoutText;
end;

function GZip(const Bytes: TBytes): TBytes;
begin
  var Target := TMemoryStream.Create;
  var Stream := TZCompressionStream.Create(Target, TZCompressionLevel.zcDefault, 31);
  Stream.WriteBuffer(Bytes, Length(Bytes));
  Stream.Close;
  Result := Target.ToBytes;
end;

function Puybox(const Args: array of string; const Directory: string): TCommand;
begin
  var Folder := 'linux-x64';
  if Architecture = 'arm64' then
    Folder := 'linux-arm64';
  Result := TCommand.Create(TPath.GetFullPath('dist/' + Folder + '/puybox'))
      .Args(Args)
      .Dir(
        Directory
      );
end;

function Snapshot: string;
begin
  Result := RunTool(
    'mkdir -p /var/lib/puybox/blobs /var/lib/puybox/images /var/lib/puybox/refs /var/lib/puybox/locks ' +
        '/var/lib/puybox/layers /var/lib/puybox/cache; ' +
        'findmnt --raw --noheadings; ip -o link | sed "s/ qdisc.*//"; ip route; nft --stateless list ruleset; ' +
        'find /sys/fs/cgroup -type d -name "puybox*"; cat /proc/sys/net/ipv4/ip_forward; ' +
        'ls -d /run/puybox* 2>&1 || true; ls /var/lib/puybox; ps -e -o args= | grep "/linux-[^ ]*/puybo[x] " || true',
    []
  );
end;

procedure CheckSame(const Before: string);
begin
  var After := Snapshot;
  Assert(After = Before, 'before:'#10 + Before + 'after:'#10 + After);
end;

function MakeProject(const Text: string; const FileName: string): TWorkDir;
begin
  Result := TWorkDir.Create;
  TFile.WriteAllText(Result.Path + '/' + FileName, Text);
end;

procedure Eventually(const What: string; const Check: TFunc<Boolean>);
begin
  for var I := 1 to 200 do
  begin
    if Check() then
      Exit;
    Sleep(200);
  end;
  Assert(False, 'this did not happen: ' + What);
end;

procedure Down(const Work: TWorkDir);
begin
  var Done := Puybox(['down', '--volumes'], Work.Path).Output(False);
  Assert(Done.Status.Success, Done.StderrText);
end;

function ReadOwnerProcess(const Key: string): TProcess;
begin
  Assert(ReadOwner(Key).Find(Result), 'no `puybox up` runs');
end;

function BytesOfLength(Count: Integer): TBytes;
begin
  Result := nil;
  SetLength(Result, Count);
end;

{ TTarBuilder }

function Octal(Value, Digits: Integer): string;
begin
  Result := '';
  for var I := 1 to Digits do
  begin
    Result := IntToStr(Value mod 8) + Result;
    Value := Value div 8;
  end;
end;

function TTarBuilder.Add(
  Kind: Char;
  const Name, Data: string;
  Id: Integer;
  const Mode: string
): TTarBuilder;
begin
  var Header: TBytes;
  SetLength(Header, 512);
  var Put: TProc<Integer, string> := procedure(At: Integer; Text: string)
  begin
    var Value := TEncoding.UTF8.GetBytes(Text);
    for var I := 0 to High(Value) do
      Header[At + I] := Value[I];
  end;
  var Content: TBytes := nil;
  if Kind = '0' then
    Content := TEncoding.UTF8.GetBytes(Data)
  else
    Put(157, Data);
  Put(0, Name);
  if Mode <> '' then
    Put(100, '000' + Mode)
  else if Kind = '5' then
    Put(100, '0000755')
  else
    Put(100, '0000644');
  Put(108, Octal(Id, 7));
  Put(116, Octal(Id, 7));
  Put(124, Octal(Length(Content), 11));
  Put(136, '00000000000');
  Put(148, '        ');
  Put(156, Kind);
  Put(257, 'ustar');
  Put(263, '00');
  var Sum := 0;
  for var B in Header do
    Inc(Sum, B);
  Put(148, Octal(Sum, 6) + #0' ');
  var Padding: TBytes;
  SetLength(Padding, (512 - Length(Content) mod 512) mod 512);
  FBytes := FBytes + Header + Content + Padding;
  Result := Self;
end;

function TTarBuilder.Bytes: TBytes;
begin
  var Finish: TBytes;
  SetLength(Finish, 1024);
  Result := FBytes + Finish;
end;

procedure TTarBuilder.Save(const FileName: string);
begin
  TFile.WriteAllBytes(FileName, Bytes);
end;

{ TWorkDir }

constructor TWorkDir.Create;
begin
  inherited Create;
  Path := '/tmp/puybox-test.' + TGUID.NewGuid.ToString.Trim(['{', '}']);
  TDirectory.CreateDirectory(Path);
end;

destructor TWorkDir.Destroy;
begin
  // What a failed test has left in the background
  if ReadOwner(ProjectKey(Path)).IsAlive then
    Puybox(['down', '--volumes'], Path).Output(False);
  TDirectoryScope.Create('/tmp').DeleteTree(TPath.GetFileName(Path));
  inherited Destroy;
end;

{ TFakeServer }

constructor TFakeServer.Create;
begin
  inherited Create;
  FServer := THttpServer.Create(Handle);
  FServer.Listen(TIPEndPoint.Create(TIPAddress.Loopback, 0));
  var Server := FServer;
  FRunning := TTask.Future(
    procedure
    begin
      Server.Run;
    end
  );
end;

procedure TFakeServer.Put(const Name: string; const Content: TBytes);
begin
  Names := Names + [Name];
  Contents := Contents + [Content];
end;

procedure TFakeServer.Stop;
begin
  FServer.Shutdown;
  FRunning.Wait;
end;

function TFakeServer.Url: string;
begin
  Result := 'http://' + FServer.LocalEndPoints[0].ToString;
end;

function TFakeServer.Handle(const Request: THttpServerRequest): THttpServerResponse;
begin
  Requests := Requests + [Request.Path + ' ' + Request.Headers.Value('Authorization')];
  if Request.Path = '/token' then
    Exit(THttpServerResponse.Text('{"token": "' + Token + '"}'));
  if (Token <> '') and (Request.Headers.Value('Authorization') <> 'Bearer ' + Token) then
    Exit(
      THttpServerResponse.Text('no', 401).WithHeader(
        'WWW-Authenticate',
        'Bearer realm="' + TokenUrl + '/token",service="s",scope="repository:a/b:pull"'
      )
    );
  if (MovedTo <> '') and Request.Path.Contains('/blobs/') then
    Exit(THttpServerResponse.Text('', 307).WithHeader('Location', MovedTo + Request.Path));
  for var I := 0 to High(Names) do
    if Names[I] = Request.Path then
      Exit(THttpServerResponse.Bytes(Contents[I], 'application/octet-stream', 200));
  Result := THttpServerResponse.Text('nothing here', 404);
end;

end.
