unit Puybox.Build_test;

// `puybox build` with real images, under the same conditions as Run_test.

interface

implementation

uses
  Puy.Net.HttpClient,
  Puy.Net.HttpServer,
  Puy.Net.Sockets,
  Puy.Process,
  Puy.Signals,
  Puy.Tasks,
  Puy.Testing,
  Puybox.Base,
  Puybox.Support,
  System.IOUtils,
  System.SysUtils;

const
  Tag = 'puybox-test/image';

// Returns what the build says
function Build(
  const Work: TWorkDir;
  const Dockerfile: string;
  const More: array of string
): string;
begin
  TFile.WriteAllText(Work.Path + '/Dockerfile', Dockerfile);
  var Done := Puybox(['build', '-t', Tag] + More + [Work.Path]).Output(False);
  Assert(Done.Status.Success, Done.StderrText);
  Result := Done.StderrText;
end;

function RunIt(const Script: string): string;
begin
  Result := Puybox(['run', '--network', 'none', Tag, 'sh', '-c', Script]).Output.StdoutText;
end;

procedure Refuse(const Work: TWorkDir; const Dockerfile, Message: string);
begin
  TFile.WriteAllText(Work.Path + '/Dockerfile', Dockerfile);
  var Done := Puybox(['build', Work.Path]).Output(False);
  Assert((Done.Status.Code = 1) and Done.StderrText.Contains(Message), Done.StderrText);
end;

// The files as `NAME MODE USER:GROUP`
function ListFiles(const Paths: string): string;
begin
  Result := RunIt('find ' + Paths + ' -exec stat -c "%n %a %u:%g" {} \; | sort');
end;

[Test]
procedure BuildsAndUsesTheCache;
begin
  var Before := Snapshot;
  var Work := TWorkDir.Create;
  TFile.WriteAllText(Work.Path + '/data', 'one');
  // A command of its own each time, or the first build would find the layer of the last test
  var Text := 'FROM alpine'#10 + 'ENV A=1 B="two words" ID=' + TGUID.NewGuid.ToString + #10 +
      'WORKDIR /work'#10 +
      'RUN echo $A $B > first'#10 + 'COPY data .'#10 + 'RUN cat first data > second'#10 +
      'CMD cat second; pwd'#10;
  var Log := Build(Work, Text, ['--network', 'none']);
  Assert(not Log.Contains('first (cached)'), Log);
  Assert(Puybox(['run', Tag]).Output.StdoutText = '1 two words'#10'one/work'#10);
  Log := Build(Work, Text, ['--network', 'none']);
  Assert(Log.Split(['(cached)']).Length = 5, Log);
  // A change of the file reaches the steps after it, and only those
  TFile.WriteAllText(Work.Path + '/data', 'two');
  Log := Build(Work, Text, ['--network', 'none']);
  Assert(Log.Contains('first (cached)') and Log.Contains('second'#10), Log);
  Assert(RunIt('cat second') = '1 two words'#10'two');
  // What does not change the files does not count
  Log := Build(Work, Text.Replace('WORKDIR', 'LABEL x=y'#10'EXPOSE 80'#10'WORKDIR'), []);
  Assert(Log.Split(['(cached)']).Length = 5, Log);
  Log := Build(Work, Text, ['--network', 'none', '--no-cache']);
  Assert(not Log.Contains('cached'), Log);
  CheckSame(Before);
end;

[Test]
procedure LayersKeepWhatIsRemoved;
begin
  var Work := TWorkDir.Create;
  Build(
    Work,
    'FROM alpine'#10 + 'RUN mkdir -p /d/sub && echo 1 > /d/sub/old && echo 1 > /d/gone'#10 +
        // A directory that hides the one below it
        'RUN rm /d/gone && rm -r /d/sub && mkdir /d/sub && echo 2 > /d/sub/new'#10 +
        'RUN rm -r /etc/apk; echo changed > /etc/hosts'#10 + 'RUN test ! -e /etc/apk'#10,
    ['--network', 'none']
  );
  Assert(RunIt('find /d | sort') = '/d'#10'/d/sub'#10'/d/sub/new'#10);
  Assert(RunIt('ls -d /etc/apk || cat /etc/hosts').StartsWith('127.0.0.1'));
end;

[Test]
procedure CopiesLikeDocker;
begin
  // Each expectation is what Docker 29 does with the same Dockerfile
  var Work := TWorkDir.Create;
  RunTool(
    'cd "$1"; mkdir -p tree/sub private; echo f > tree/sub/f; echo t > tree/t; chmod 750 tree/t; ' +
        'chmod 700 private; echo p > private/p; ln -s t tree/link; ln -s tree/t outer; echo 1 > a.md; ' +
        'echo 2 > b.md; echo l > tree/x.log; mkfifo tree/pipe; printf "**/*.log\nb.md\n" > .dockerignore',
    [Work.Path]
  );
  Build(
    Work,
    'FROM alpine AS one'#10 + 'RUN adduser -D -u 77 bob && mkdir /real && ln -s /real /abs'#10 +
        'COPY tree /r/new'#10 + 'COPY tree/t /abs/'#10 + 'COPY private /r/private'#10 +
        'COPY outer /r/outer'#10 + 'COPY *.md /r/md/'#10 +
        'COPY --chown=bob --chmod=701 tree/sub /r/own/sub'#10 + 'COPY --chown=88 tree/t /r/88'#10 +
        'USER bob'#10 + 'WORKDIR /r/wd'#10 + 'FROM alpine'#10 + 'COPY --from=one /r /real /r/'#10 +
        'COPY --from=one --chown=5:6 /r/88 /r2/x'#10,
    ['--network', 'none']
  );
  var Expected := '/r 755 0:0'#10 + '/r/88 750 88:88'#10 + '/r/md 755 0:0'#10 +
      '/r/md/a.md 644 0:0'#10 + '/r/new 755 0:0'#10 + '/r/new/link 777 0:0'#10 +
      '/r/new/sub 755 0:0'#10 + '/r/new/sub/f 644 0:0'#10 + '/r/new/t 750 0:0'#10 +
      '/r/outer 750 0:0'#10 + '/r/own 701 77:77'#10 + '/r/own/sub 701 77:77'#10 +
      '/r/own/sub/f 701 77:77'#10 + '/r/private 755 0:0'#10 + '/r/private/p 644 0:0'#10 +
      '/r/t 750 0:0'#10 + '/r/wd 755 77:77'#10 + '/r2 755 5:6'#10 + '/r2/x 750 5:6'#10;
  var Found := ListFiles('/r /r2');
  Assert(Found = Expected, Found);
  Assert(RunIt('readlink /r/new/link; cat /r/new/link') = 't'#10't'#10);
end;

[Test]
procedure ArgumentsAndStages;
begin
  var Work := TWorkDir.Create;
  var Text := 'ARG BASE=nothing-like-this'#10 + 'ARG SHARED=s'#10 + 'FROM $BASE AS first'#10 +
      'ARG SHARED'#10 + 'ARG OWN=${SHARED}own'#10 + 'ENV OWN2=$OWN'#10 +
      'RUN echo $SHARED $OWN $OWN2 $BASE > /x'#10 + 'ENTRYPOINT ["cat"]'#10 + 'CMD ["/x"]'#10 +
      'FROM $BASE AS broken'#10 + 'RUN exit 1'#10 + 'FROM first AS last'#10 +
      'RUN echo $OWN >> /x'#10 + 'ENTRYPOINT ["tail", "-n", "+1"]'#10 + 'CMD ["/x"]'#10;
  Build(Work, Text, ['--build-arg', 'BASE=alpine', '--network', 'none']);
  Assert(Puybox(['run', Tag]).Output.StdoutText = 's sown sown'#10'sown'#10);
  Build(
    Work,
    Text,
    ['--build-arg', 'BASE=alpine', '--build-arg=SHARED=t', '--target=first', '--network=none']
  );
  Assert(Puybox(['run', Tag]).Output.StdoutText = 't town town'#10);
  // ENTRYPOINT takes away the CMD of the image below
  Build(Work, 'FROM ' + Tag + #10'ENTRYPOINT ["echo", "only"]', []);
  Assert(Puybox(['run', Tag]).Output.StdoutText = 'only'#10);
  // An image without any file but one
  TFile.WriteAllText(Work.Path + '/data', 'x');
  Build(Work, 'FROM scratch'#10'COPY data /'#10'CMD ["/none"]', []);
  Assert(Puybox(['run', Tag]).Output(False).Status.Code = 127);
end;

[Test]
procedure RefusesWithTheLine;
begin
  var Before := Snapshot;
  var Work := TWorkDir.Create;
  TFile.WriteAllText(Work.Path + '/a', 'x');
  TFile.WriteAllText(Work.Path + '/b', 'x');
  Refuse(Work, 'FROM alpine'#10'RUN exit 3', 'line 2: RUN: the command has ended with exit code 3');
  Refuse(Work, 'FROM alpine'#10'COPY nope /', 'line 2: COPY: nope does not exist');
  Refuse(Work, 'FROM alpine'#10'COPY ../a /', '../a leaves the context');
  Refuse(Work, 'FROM alpine'#10'COPY a b /x', 'the target must end with /');
  Refuse(Work, 'FROM alpine'#10'COPY a /etc/passwd/x', '/etc/passwd is not a directory');
  Refuse(Work, 'FROM alpine'#10'COPY --chown=nobody2 a /x', 'the image has no user nobody2');
  Refuse(Work, 'FROM alpine'#10'COPY --chmod=u+x a /x', '--chmod must be an octal number');
  Refuse(Work, 'FROM alpine AS s'#10'COPY --from=s a /x', 'the stage s does not come before');
  Refuse(Work, 'FROM --platform=linux/s390x alpine', 'line 1: only images for linux/');
  CheckSame(Before);
end;

[Test]
procedure RunReachesTheNetwork;
begin
  var Before := Snapshot;
  // A server on this computer, which the container finds behind its gateway
  var Server := THttpServer.Create(
    function(const Request: THttpServerRequest): THttpServerResponse
    begin
      Result := THttpServerResponse.Text('from outside');
    end
  );
  Server.Listen(TIPEndPoint.Create(TIPAddress.Any, 0));
  var Running := TTask.Future(
    procedure
    begin
      Server.Run;
    end
  );
  var Port := IntToStr(Server.LocalEndPoints[0].Port);
  var Work := TWorkDir.Create;
  try
    Build(
      Work,
      'FROM alpine'#10 + 'RUN wget -qO /x http://$(ip route | awk "/default/ {print \$3}"):' + Port,
      []
    );
    Assert(RunIt('cat /x') = 'from outside');
    Build(Work, 'FROM alpine'#10'RUN wget -qO /x http://127.0.0.1:' + Port, ['--network=host']);
    // Another command than the one in the cache
    Refuse(Work, 'FROM alpine'#10'RUN wget -qO /y http://127.0.0.1:' + Port, 'exit code 1');
    var Script := 'wget -qO- http://$(ip route | awk "/default/ {print \$3}"):' + Port;
    Assert(Puybox(['run', 'alpine', 'sh', '-c', Script]).Output.StdoutText = 'from outside');
  finally
    Server.Shutdown;
    Running.Wait;
  end;
  CheckSame(Before);
end;

[Test]
procedure StopsAndCleansUp;
begin
  var Before := Snapshot;
  var Work := TWorkDir.Create;
  TFile.WriteAllText(Work.Path + '/Dockerfile', 'FROM alpine'#10'RUN echo ready; sleep 1000');
  for var Kill in [False, True] do
  begin
    var Child := Puybox(['build', '--no-cache', Work.Path])
        .Stdout(
          TStdio.Pipe
        )
        .Stderr(TStdio.Null)
        .Spawn;
    var Buffer: TBytes;
    SetLength(Buffer, 100);
    Child.Stdout.Read(Buffer, 0, 100);
    if Kill then
      Child.Kill
    else
      Child.SendSignal(TSignal.sigInt);
    var Status := Child.Wait;
    Assert(Kill or (Status.Code = 130), Status.ToString);
    if Kill then
      Puybox(['run', 'alpine', 'true']).Output;
    CheckSame(Before);
  end;
end;

[Test]
procedure ManyLayers;
begin
  var Work := TWorkDir.Create;
  var Text := 'FROM alpine'#10;
  for var I := 1 to 100 do
    Text := Text + 'RUN echo ' + IntToStr(I) + ' >> /n'#10;
  Build(Work, Text, ['--network', 'none']);
  Assert(RunIt('wc -l < /n').Trim = '100');
  Refuse(Work, Text + 'RUN true', 'line 102: RUN: an image can have at most 100 layers');
end;

[Test]
procedure UpBuildsTheDemo;
begin
  var Before := Snapshot;
  var Work := TWorkDir.Create;
  RunTool('cp -r demo/build/. "$1"', [Work.Path]);
  var Child := Puybox(['up'], Work.Path).Stdout(TStdio.Null).Stderr(TStdio.Null).Spawn;
  Eventually(
    'the page',
    function: Boolean
    begin
      try
        Result := THTTPClient.Create.Get('http://127.0.0.1:8080/')
            .ContentAsString
            .Contains(
              '<h1>Hello from puybox build</h1>'
            );
      except
        on E: Exception do
          Result := False;
      end;
    end
  );
  Down(Work);
  Child.Wait;
  CheckSame(Before);
end;

end.
