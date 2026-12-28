unit Puybox.Run_test;

// Runs the built program with real images: as root, in a virtual machine that can be thrown away,
// with cgroup v2 and one test at a time (`puy test -j 1`). Uses the images in /var/lib/puybox and
// fetches them when they are missing.

interface

implementation

uses
  Puy.Net.HttpClient,
  Puy.Net.Sockets,
  Puy.Process,
  Puy.Signals,
  Puy.Tasks,
  Puy.Testing,
  Puybox.Base,
  Puybox.Host,
  Puybox.Registry,
  Puybox.Runtime,
  Puybox.Support,
  System.IOUtils,
  System.SysUtils;

function Puybox(const Args: array of string; const Directory: string = '.'): TCommand;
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

// Everything puybox changes on the computer, as text
function Snapshot: string;
begin
  Result := RunTool(
    'mkdir -p /var/lib/puybox/blobs /var/lib/puybox/images /var/lib/puybox/refs /var/lib/puybox/locks; ' +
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

function MakeProject(const Text: string; const FileName: string = 'compose.json'): TWorkDir;
begin
  Result := TWorkDir.Create;
  TFile.WriteAllText(Result.Path + '/' + FileName, Text);
end;

// Runs the check until it gives True, for 40 seconds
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

function WebAnswers: Boolean;
begin
  try
    var Response := THTTPClient.Create.Get('http://127.0.0.1:8080/');
    Result := (Response.StatusCode = 200) and Response.ContentAsString.Contains('nginx');
  except
    on E: Exception do
      Result := False;
  end;
end;

function LogOf(const Work: TWorkDir): string;
begin
  Result := TFile.ReadAllText(Work.Path + '/log');
end;

function StartUp(const Work: TWorkDir): TChildProcess;
begin
  // A file, because a pipe nobody reads fills up
  Result := Puybox(['up'], Work.Path)
      .Stdout(TStdio.FromFile(Work.Path + '/log'))
      .Stderr(
        TStdio.Null
      )
      .Spawn;
end;

function InService(const Work: TWorkDir; const Service, Script: string): string;
begin
  var Processes := TFile.ReadAllLines(
    '/sys/fs/cgroup/puybox/' + ProjectKey(Work.Path) + '/' + Service + '/cgroup.procs'
  );
  Result := TCommand.Create('/bin/sh')
      .Args(['-c', Script])
      .EnterNamespaces(
        TProcesses.Open(StrToInt64(Processes[0])),
        [
          TNamespace.Mount,
          TNamespace.Pid,
          TNamespace.Uts,
          TNamespace.Ipc,
          TNamespace.Network
        ]
      )
      .Output
      .StdoutText;
end;

procedure Down(const Work: TWorkDir);
begin
  var Done := Puybox(['down', '--volumes'], Work.Path).Output(False);
  Assert(Done.Status.Success, Done.StderrText);
end;

[Test]
procedure RunReturnsTheExitCode;
begin
  var Before := Snapshot;
  var Done := Puybox(['run', 'alpine', 'sh', '-c', 'echo out; echo err >&2; exit 7']).Output(False);
  Assert(Done.Status.Code = 7);
  Assert(Done.StdoutText = 'out'#10);
  Assert(Done.StderrText.Contains('err'));
  Assert(Puybox(['run', 'alpine', 'true']).Output(False).Status.Success);
  Assert(Puybox(['run', 'alpine', 'nothing-like-this']).Output(False).Status.Code = 127);
  Assert(Puybox(['run', 'alpine', '/etc/passwd']).Output(False).Status.Code = 126);
  CheckSame(Before);
end;

[Test]
procedure RunIsInItsOwnNamespaces;
begin
  var Text := Puybox([
    'run',
    'alpine',
    'sh',
    '-c',
    'echo $$; hostname; ls /sys/class/net /proc/self/task | wc -l; ls /; ' +
        'cat /proc/mounts; echo x > /dev/null; echo changed > /etc/alpine-release; ls -d /proc/1/root/run'
  ]).Output.StdoutText;
  Assert(Text.StartsWith('1'#10'puybox'#10), Text);
  // Nothing of the host is mounted, not even hidden behind the root
  Assert(
    not Text.Contains('/dev/vda') and not Text.Contains('ext4') and not Text.Contains('cgroup')
  );
  // The image has not changed
  var Release := Puybox(['run', 'alpine', 'cat', '/etc/alpine-release']).Output.StdoutText;
  Assert(Release.StartsWith('3.'), Release);
end;

[Test]
procedure RunUsesTheConfiguration;
begin
  // An image of its own: the files of alpine with another configuration
  var Images := TRegistry.Create(DataRoot);
  var Alpine := Images.Get('alpine');
  var Work := TWorkDir.Create;
  var Server := TFakeServer.Create;
  try
    var Layer := TFile.ReadAllBytes(Images.BlobFile(Alpine.Layers[0]));
    Server.Put('/v2/test/image/blobs/' + Alpine.Layers[0], Layer);
    var Config := '{"architecture": "' + Architecture + '", "config": {"User": "nobody:adm", ' +
        '"WorkingDir": "/new/directory", "Env": ["GREETING=hello world", "PATH=/usr/bin:/bin"], ' +
        '"Entrypoint": ["sh", "-c", "id -u; id -g; pwd; echo $GREETING $HOME; echo $0 $@"], ' +
        '"Cmd": ["zero", "one"]}, "rootfs": {"diff_ids": ["' + Alpine.DiffIds[0] + '"]}}';
    var ConfigBytes := TEncoding.UTF8.GetBytes(Config);
    Server.Put('/v2/test/image/blobs/sha256:' + Sha256(Config), ConfigBytes);
    var Manifest := '{"config": {"digest": "sha256:' + Sha256(Config) + '"}, "layers": ' +
        '[{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": "' +
        Alpine.Layers[0] + '"}]}';
    Server.Put('/v2/test/image/manifests/latest', TEncoding.UTF8.GetBytes(Manifest));
    TRegistry.Create(Work.Path, Server.Url).Pull('test/image');
  finally
    Server.Stop;
  end;
  var Expected := '65534'#10'4'#10'/new/directory'#10'hello world /'#10;
  var Text := Puybox(['run', 'test/image']).Env('PUYBOX_ROOT', Work.Path).Output.StdoutText;
  Assert(Text = Expected + 'zero one'#10, Text);
  // Arguments replace Cmd, and Entrypoint stays
  Text := Puybox(['run', 'test/image', 'a', 'b c']).Env('PUYBOX_ROOT', Work.Path).Output.StdoutText;
  Assert(Text = Expected + 'a b c'#10, Text);
end;

[Test]
procedure RunPassesSigterm;
begin
  var Before := Snapshot;
  var Script := 'trap "echo got it; exit 9" TERM; echo ready; while true; do sleep 0.1; done';
  var Child := Puybox(['run', 'alpine', 'sh', '-c', Script]).Stdout(TStdio.Pipe).Spawn;
  var Buffer: TBytes;
  SetLength(Buffer, 100);
  Child.Stdout.Read(Buffer, 0, 100);
  Child.Terminate;
  var Done := Child.Communicate;
  Assert(Done.Status.Code = 9, Done.Status.ToString);
  Assert(Done.StdoutText = 'got it'#10);
  CheckSame(Before);
end;

[Test]
procedure RunCleansUpAfterAKilledOne;
begin
  var Before := Snapshot;
  var Child := Puybox(['run', 'alpine', 'sh', '-c', 'echo ready; sleep 1000'])
      .Stdout(
        TStdio.Pipe
      )
      .Spawn;
  var Buffer: TBytes;
  SetLength(Buffer, 100);
  Child.Stdout.Read(Buffer, 0, 100);
  Child.Kill;
  Child.Wait;
  Puybox(['run', 'alpine', 'true']).Output;
  CheckSame(Before);
end;

[Test]
procedure TheGoalThreeTimes;
begin
  var Before := Snapshot;
  var Work := MakeProject(TFile.ReadAllText('demo/compose.yaml'), 'compose.yaml');
  for var Round := 1 to 3 do
  begin
    var Child := StartUp(Work);
    Eventually('an answer on port 8080', WebAnswers);
    // By the name of the service, from the other container
    var Reply := InService(Work, 'web', '(printf "PING\r\n"; sleep 1) | nc cache 6379');
    Assert(Reply.Trim = '+PONG', Reply);
    Assert(
      TFile.ReadAllText(
        '/sys/fs/cgroup/puybox/' + ProjectKey(Work.Path) + '/cache/memory.max'
      ).Trim = '134217728'
    );
    if Round = 2 then
    begin
      // Ctrl+C
      Child.SendSignal(TSignal.sigInt);
      Assert(Child.Wait.Code = 130);
      var Log := LogOf(Work);
      Assert(Log.Contains('web | ') and Log.Contains('cache | '), Log);
    end;
    Down(Work);
    Child.Wait;
    CheckSame(Before);
  end;
end;

[Test]
procedure DownAfterAKilledUp;
begin
  var Before := Snapshot;
  var Work := MakeProject(TFile.ReadAllText('demo/compose.yaml'), 'compose.yaml');
  // More than once, because the kernel removes the links of the dead containers at the same time
  for var Round := 1 to 5 do
  begin
    var Child := StartUp(Work);
    Eventually('an answer on port 8080', WebAnswers);
    Child.Kill;
    Child.Wait;
    Down(Work);
    CheckSame(Before);
  end;
end;

[Test]
procedure ALinkMayBeGoneAlready;
begin
  DeleteLink('puyboxnone');
  // Other failures still count
  AssertRaises<EPuybox>(
    procedure
    begin
      DeleteLink('lo');
    end
  );
end;

[Test]
procedure VolumesStayWithoutTheOption;
begin
  var Before := Snapshot;
  var Work := MakeProject(
    '{"services": {"s": {"image": "alpine", "volumes": ["v:/deep/data"], ' +
        '"command": ["sh", "-c", "cat /deep/data/x; echo kept > /deep/data/x"]}}, "volumes": {"v": {}}}'
  );
  Puybox(['up'], Work.Path).Output(False);
  Puybox(['down'], Work.Path).Output;
  var Second := Puybox(['up'], Work.Path).Output.StdoutText;
  Assert(Second.Contains('s | kept'), Second);
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure MemoryLimitStopsTheProcess;
begin
  var Before := Snapshot;
  // tail keeps the only line of its input, which never ends
  var Text := '{"services": {"s": {"image": "alpine", "mem_limit": "32m", "command": [%s]}}}';
  var Work := MakeProject(Format(Text, ['"tail", "/dev/zero"']));
  var Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.Status.Code = 137, Done.StderrText);
  // The same with less memory than the limit
  TFile.WriteAllText(
    Work.Path + '/compose.json',
    Format(Text, ['"sh", "-c", "head -c 8000000 /dev/zero | tail | wc -c"'])
  );
  Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.Status.Success and Done.StdoutText.Contains('s | 8000000'), Done.StdoutText);
  CheckSame(Before);
end;

[Test]
procedure ChoosesTheComposeFile;
begin
  var Work := MakeProject('not JSON');
  var Refuse: TProc<string> := procedure(Message: string)
  begin
    var Done := Puybox(['up'], Work.Path).Output(False);
    Assert((Done.Status.Code = 1) and Done.StderrText.Contains(Message), Done.StderrText);
  end;
  Refuse('compose.json: line 1');
  TFile.WriteAllText(Work.Path + '/compose.yml', 'services:'#10'  s: {image: i, restart: no}');
  Refuse('compose.yml: line 2: services.s.restart is not supported');
  Refuse('using compose.yml of compose.yml, compose.json');
  TFile.WriteAllText(Work.Path + '/compose.yaml', 'a: [');
  Refuse('compose.yaml: line 1');
  for var Name in ['compose.yaml', 'compose.yml', 'compose.json'] do
    TFile.Delete(Work.Path + '/' + Name);
  Refuse('there is no compose.yaml, compose.yml or compose.json here');
end;

[Test]
procedure OnlyOneUpAtATime;
begin
  var Before := Snapshot;
  var Work := MakeProject(
    '{"services": {"s": {"image": "alpine", "command": ["sh", "-c", ' +
        '"trap \"exit 0\" TERM; echo ready; while true; do sleep 0.1; done"]}}}'
  );
  // Both at the same moment: the state of the first may not be written yet
  var Children: TArray<TChildProcess> := nil;
  for var I := 1 to 2 do
    Children := Children +
        [
          Puybox(['up'], Work.Path)
              .Stdout(TStdio.Null)
              .Stderr(
                TStdio.FromFile(Work.Path + '/err' + IntToStr(I))
              )
              .Spawn
        ];
  var Cases: TArray<ISelectCase> := [Children[0].Exited, Children[1].Exited];
  var Refused := TTask.Select(Cases);
  Assert(Children[Refused].Wait.Code = 1);
  var Message := TFile.ReadAllText(Work.Path + '/err' + IntToStr(Refused + 1));
  Assert(Message.Contains('already running'), Message);
  var Other := 1 - Refused;
  Eventually(
    'the start of the service',
    function: Boolean
    begin
      Result := TFile.ReadAllText(Work.Path + '/err' + IntToStr(Other + 1)).Contains('started s');
    end
  );
  Down(Work);
  Children[Other].Wait;
  CheckSame(Before);
end;

[Test]
procedure FailedStartLeavesNothing;
begin
  var Before := Snapshot;
  // A port that is in use
  var Listener := TTcpListener.Listen(TIPEndPoint.Create(TIPAddress.Loopback, 0));
  var Port := IntToStr(Listener.LocalEndPoint.Port);
  var Work := MakeProject(
    '{"services": {"a": {"image": "alpine", "command": "sleep 1000"}, ' +
        '"b": {"image": "alpine", "command": "x", "ports": ["' + Port + ':1"]}}}'
  );
  var Done := Puybox(['up'], Work.Path).Output(False);
  Assert(not Done.Status.Success and Done.StderrText.Contains('port ' + Port), Done.StderrText);
  Listener.Close;
  CheckSame(Before);
end;

end.
