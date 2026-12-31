unit Puybox.Project_test;

// Projects in the background, and what starts, checks and limits their containers. Under the same
// conditions as Run_test.

interface

implementation

uses
  Puy.Process,
  Puy.Signals,
  Puy.Testing,
  Puybox.Base,
  Puybox.ProjectLog,
  Puybox.Registry,
  Puybox.Runtime,
  Puybox.Supervisor,
  Puybox.Support,
  System.IOUtils,
  System.JSON,
  System.SysUtils;

const
  // Ends at once on SIGTERM
  Endless = '["sh", "-c", "trap ''exit 0'' TERM; echo ready; while :; do sleep 0.1; done"]';

function Yaml(const Text: string): TWorkDir;
begin
  Result := MakeProject('services:'#10 + Text, 'compose.yaml');
end;

// The columns of `puybox ps` for one service, with one blank between them
function StatusOf(const Work: TWorkDir; const Service: string): string;
begin
  Result := '';
  for var Line in Puybox(['ps'], Work.Path).Output.StdoutText.Split([#10]) do
    if Line.StartsWith(Service + ' ') then
    begin
      Result := Line;
      while Result.Contains('  ') do
        Result := Result.Replace('  ', ' ');
    end;
end;

[Test]
procedure RunsInTheBackground;
begin
  var Before := Snapshot;
  var Work := Yaml('  a: {image: alpine, environment: {WHO: me}, command: ' + Endless + '}'#10);
  // The output ends although the project goes on
  var Done := Puybox(['up', '-d'], Work.Path).Output(False);
  Assert(Done.Status.Success and Done.StderrText.Contains('started a'), Done.StderrText);
  // At once, when the container has hardly started
  Assert(Puybox(['exec', 'a', 'cat', '/etc/hostname'], Work.Path).Output.StdoutText = 'a'#10);
  Assert(StatusOf(Work, 'a') = 'a alpine running 0', StatusOf(Work, 'a'));
  Done := Puybox(['up', '-d'], Work.Path).Output(False);
  Assert((Done.Status.Code = 1) and Done.StderrText.Contains('already running'), Done.StderrText);
  Eventually(
    'the first line',
    function: Boolean
    begin
      Result := Puybox(['logs'], Work.Path).Output.StdoutText.Contains('a | ready'#10);
    end
  );

  Done := Puybox(['exec', 'a', 'sh', '-c', 'echo $WHO $(hostname) $(cat); exit 5'], Work.Path)
      .Input(
        'input'
      )
      .Output(False);
  Assert((Done.Status.Code = 5) and (Done.StdoutText = 'me a input'#10), Done.StdoutText);
  // In the same namespaces: process 1 is that of the container
  Done := Puybox(['exec', 'a', 'cat', '/proc/1/comm'], Work.Path).Output;
  Assert(Done.StdoutText = 'sh'#10);
  Assert(Puybox(['exec', 'a', 'nothing-like-this'], Work.Path).Output(False).Status.Code = 127);
  Assert(Puybox(['exec', 'a', '/etc/passwd'], Work.Path).Output(False).Status.Code = 126);
  Done := Puybox(['exec', 'b', 'true'], Work.Path).Output(False);
  Assert(Done.StderrText.Contains('no service b'), Done.StderrText);

  // The end of a terminal does not end the project
  ReadOwnerProcess(ProjectKey(Work.Path)).SendSignal(TSignal.sigHup);
  Sleep(300);
  Assert(StatusOf(Work, 'a') = 'a alpine running 0', StatusOf(Work, 'a'));
  var Following := Puybox(['logs', '-f', 'a'], Work.Path).Stdout(TStdio.Pipe).Spawn;
  Down(Work);
  // Ends with the project
  Assert(Following.Communicate.Status.Success);
  Assert(StatusOf(Work, 'a') = '');
  CheckSame(Before);
end;

[Test]
procedure KeepsTheLogOfADetachedProject;
begin
  var Before := Snapshot;
  var Work := Yaml(
    '  a: {image: alpine, command: "sh -c ''echo from a; exit 4''"}'#10 +
        '  b: {image: alpine, command: "sh -c ''echo 1; echo 2 >&2''"}'#10
  );
  Puybox(['up', '-d'], Work.Path).Output;
  Eventually(
    'the end',
    function: Boolean
    begin
      Result := not ReadOwner(ProjectKey(Work.Path)).IsAlive;
    end
  );
  Assert(StatusOf(Work, 'a') = 'a alpine ended (4) 0', StatusOf(Work, 'a'));
  Assert(Puybox(['logs', 'a'], Work.Path).Output.StdoutText = 'a | from a'#10);
  var Text := Puybox(['logs', '--tail', '1', 'b'], Work.Path).Output.StdoutText;
  Assert((Text = 'b | 1'#10) or (Text = 'b | 2'#10), Text);
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure ShowsAKilledProject;
begin
  var Before := Snapshot;
  var Work := Yaml('  a: {image: alpine, command: ' + Endless + '}'#10);
  Puybox(['up', '-d'], Work.Path).Output;
  ReadOwnerProcess(ProjectKey(Work.Path)).Kill;
  Eventually(
    'the state',
    function: Boolean
    begin
      Result := StatusOf(Work, 'a') = 'a alpine dead 0';
    end
  );
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure WaitsForConditions;
begin
  var Before := Snapshot;
  var Work := Yaml(
    '  web:'#10'    image: alpine'#10'    command: cat /shared/order'#10'    volumes: ["v:/shared"]'#10 +
        '    depends_on: {db: {condition: service_healthy}, job: {condition: service_completed_successfully}}'#10 +
        '  db:'#10'    image: alpine'#10'    volumes: ["v:/shared"]'#10 +
        '    command: ["sh", "-c", "sleep 0.7; echo db >> /shared/order; touch /ok; sleep 2"]'#10 +
        '    healthcheck: {test: test -e /ok, interval: 100ms, start_period: 20s, start_interval: 100ms}'#10 +
        '  job:'#10'    image: alpine'#10'    volumes: ["v:/shared"]'#10 +
        '    command: ["sh", "-c", "sleep 0.3; echo job >> /shared/order"]'#10 + 'volumes: {v: }'#10
  );
  var Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.Status.Success, Done.StderrText);
  Assert(Done.StdoutText = 'web | job'#10'web | db'#10, Done.StdoutText);
  Assert(Done.StderrText.Contains('db is healthy'), Done.StderrText);
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure StopsWhenAConditionFails;
begin
  var Before := Snapshot;
  var Work := Yaml(
    '  web: {image: alpine, command: "true", depends_on: {db: {condition: service_healthy}}}'#10 +
        '  db: {image: alpine, command: ' + Endless +
        ', healthcheck: {test: "echo bad; false", interval: 100ms, retries: 2}}'#10
  );
  var Done := Puybox(['up', '-d'], Work.Path).Output(False);
  Assert(Done.Status.Code = 1, Done.Status.ToString);
  Assert(Done.StderrText.Contains('db is unhealthy: bad'), Done.StderrText);
  Assert(Done.StderrText.Contains('web cannot start: db is not healthy'), Done.StderrText);
  Assert(StatusOf(Work, 'web') = 'web alpine not started 0', StatusOf(Work, 'web'));
  Down(Work);
  TFile.WriteAllText(
    Work.Path + '/compose.yaml',
    'services:'#10 +
        '  web: {image: alpine, depends_on: {job: {condition: service_completed_successfully}}}'#10 +
        '  job: {image: alpine, command: "false"}'#10
  );
  Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.StderrText.Contains('job has ended with exit code 1'), Done.StderrText);
  Assert(Done.Status.Code = 1);
  TFile.WriteAllText(
    Work.Path + '/compose.yaml',
    'services:'#10 + '  web: {image: alpine, depends_on: {db: {condition: service_healthy}}}'#10 +
        '  db: {image: alpine}'#10
  );
  Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.StderrText.Contains('that has no healthcheck'), Done.StderrText);
  CheckSame(Before);
end;

[Test]
procedure StartsAgain;
begin
  var Before := Snapshot;
  // The writable layer and the address stay
  var Work := Yaml(
    '  a:'#10'    image: alpine'#10'    restart: on-failure:3'#10 +
        '    command: ["sh", "-c", "echo x >> /count; ip -o addr show eth0 | grep -c 10.201; wc -l < /count; ' +
        '[ $$(wc -l < /count) = 3 ]"]'#10
  );
  var Text := TFile.ReadAllText(Work.Path + '/compose.yaml').Replace('$$', '$');
  TFile.WriteAllText(Work.Path + '/compose.yaml', Text);
  var Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.Status.Success, Done.StderrText);
  Assert(
    Done.StdoutText = 'a | 1'#10'a | 1'#10'a | 1'#10'a | 2'#10'a | 1'#10'a | 3'#10,
    Done.StdoutText
  );
  // The limit
  TFile.WriteAllText(
    Work.Path + '/compose.yaml',
    'services: {a: {image: alpine, command: "sh -c ''echo x; exit 6''", restart: "on-failure:2"}}'
  );
  Done := Puybox(['up'], Work.Path).Output(False);
  Assert((Done.Status.Code = 6) and (Done.StdoutText = 'a | x'#10'a | x'#10'a | x'#10));
  // A pause between two starts does not keep it from stopping
  TFile.WriteAllText(
    Work.Path + '/compose.yaml',
    'services: {a: {image: alpine, command: "true", restart: always}}'
  );
  Puybox(['up', '-d'], Work.Path).Output;
  Sleep(1000);
  Assert(StatusOf(Work, 'a').StartsWith('a alpine re'), StatusOf(Work, 'a'));
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure UsesTheStopSignalAndTheHealthcheckOfTheImage;
begin
  var Before := Snapshot;
  var Work := Yaml('  a: {build: .}'#10);
  TFile.WriteAllText(
    Work.Path + '/Dockerfile',
    'FROM alpine'#10 + 'STOPSIGNAL SIGQUIT'#10 +
        'HEALTHCHECK --interval=100ms --retries=1 CMD test -e /nothing'#10 +
        'CMD trap "echo got quit; exit 0" QUIT; trap "" TERM; while :; do sleep 0.1; done'#10
  );
  Puybox(['up', '-d'], Work.Path).Output;
  Eventually(
    'the check',
    function: Boolean
    begin
      Result := StatusOf(Work, 'a') = 'a (built) running (unhealthy) 0';
    end
  );
  ReadOwnerProcess(ProjectKey(Work.Path)).Terminate;
  Eventually(
    'the end',
    function: Boolean
    begin
      Result := StatusOf(Work, 'a') = 'a (built) ended (0) 0';
    end
  );
  Assert(Puybox(['logs', 'a'], Work.Path).Output.StdoutText = 'a | got quit'#10);
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure MountsFoldersOfTheHost;
begin
  var Before := Snapshot;
  // The volume is written first, but lies in a folder
  var Work := Yaml(
    '  a:'#10'    image: alpine'#10 +
        '    volumes: ["v:/app/cache", "./src:/app", "./one.conf:/etc/one/one.conf:ro", ' +
        '"./src:/locked:ro", "./new/deep:/new", "~/x:/home"]'#10 +
        '    command: ["sh", "-c", "cat /app/in /etc/one/one.conf /home/h; echo out > /app/out; ' +
        'echo v > /app/cache/v; echo n > /new/n; echo x > /locked/x || echo x > /etc/one/one.conf || echo refused"]'#10 +
        'volumes: {v: }'#10
  );
  var Path := Work.Path;
  TDirectory.CreateDirectory(Path + '/src');
  TDirectory.CreateDirectory(Path + '/home/x');
  TFile.WriteAllText(Path + '/src/in', 'in'#10);
  TFile.WriteAllText(Path + '/one.conf', 'one'#10);
  TFile.WriteAllText(Path + '/home/x/h', 'home'#10);
  var Done := Puybox(['up'], Path).Env('HOME', Path + '/home').Output(False);
  Assert(Done.Status.Success, Done.StderrText);
  // The errors of the shell can come between them
  for var Line in ['in', 'one', 'home', 'refused'] do
    Assert(Done.StdoutText.Contains('a | ' + Line + #10), Done.StdoutText + Done.StderrText);
  Assert(Done.StderrText.Contains('making the missing folder ' + Path + '/new/deep'));
  Assert(TFile.ReadAllText(Path + '/src/out') = 'out'#10);
  Assert(TFile.ReadAllText(Path + '/new/deep/n') = 'n'#10);
  Assert(TFile.ReadAllText(Path + '/one.conf') = 'one'#10);
  // Only the place of the volume
  Assert(TDirectory.Exists(Path + '/src/cache') and not TFile.Exists(Path + '/src/cache/v'));
  Down(Work);
  // Not one of the volumes that go
  Assert(TFile.Exists(Path + '/src/in') and TFile.Exists(Path + '/new/deep/n'));
  CheckSame(Before);
end;

[Test]
procedure TakesNothingAwayInAFolderOfTheHost;
begin
  var Before := Snapshot;
  var Work := Yaml(
    '  a: {image: alpine, command: "true", volumes: ["./src:/app", "v:/app/link"]}'#10 +
        'volumes: {v: }'#10
  );
  TDirectory.CreateDirectory(Work.Path + '/src');
  TFile.CreateSymLink(Work.Path + '/src/link', '/etc');
  var Done := Puybox(['up'], Work.Path).Output(False);
  Assert(not Done.Status.Success and Done.StdoutText.Contains('no directory'), Done.StdoutText);
  Assert(TFile.GetSymLinkTarget(Work.Path + '/src/link') = '/etc');
  // A file cannot take the place of a directory either
  TFile.WriteAllText(
    Work.Path + '/compose.yaml',
    'services: {a: {image: alpine, command: "true", volumes: ["./compose.yaml:/etc"]}}'
  );
  Done := Puybox(['up'], Work.Path).Output(False);
  Assert(Done.StdoutText.Contains('/etc, which is a directory'), Done.StdoutText);
  Down(Work);
  CheckSame(Before);
end;

[Test]
procedure TellsProgramsWhatRuns;
begin
  var Before := Snapshot;
  var Work := Yaml(
    '  a: {image: alpine, ports: ["127.0.0.1:18080:80", "18081:81"], command: ' + Endless +
        ', healthcheck: {test: "true", interval: 100ms}}'#10 +
        '  b: {image: alpine, command: "sh -c ''exit 3''"}'#10
  );
  Puybox(['up', '-d'], Work.Path).Output;
  var Read: TFunc<string> := function: string
  begin
    Result := TJSONObject.ParseJSONValue(
      Puybox(['ps', '--json'], Work.Path).Output.StdoutText
    )
        .ToJSON;
  end;
  Eventually(
    'the check',
    function: Boolean
    begin
      Result := Read().Contains('"healthy"') and Read().Contains('"ended"');
    end
  );
  Assert(
    Read() =
        '{"services":[{"name":"a","image":"alpine","state":"running","health":"healthy",' +
        '"exitCode":null,"restarts":0,"ports":[' +
        '{"address":"127.0.0.1","hostPort":18080,"containerPort":80},' +
        '{"address":"0.0.0.0","hostPort":18081,"containerPort":81}]},' +
        '{"name":"b","image":"alpine","state":"ended","health":null,"exitCode":3,"restarts":0,' +
        '"ports":[]}]}',
    Read()
  );
  Assert(StatusOf(Work, 'a').EndsWith(' 0 127.0.0.1:18080->80, 18081->81'), StatusOf(Work, 'a'));
  Down(Work);
  Assert(Read() = '{"services":[]}', Read());
  CheckSame(Before);
end;

[Test]
procedure LimitsWhatAContainerMayDo;
begin
  var Try_: TFunc<TArray<string>, string, Boolean> := function(
    Options: TArray<string>;
    Script: string
  ): Boolean
  begin
    Result := Puybox(['run', '--network', 'none'] + Options + ['alpine', 'sh', '-c', Script])
        .Output(
          False
        )
        .Status
        .Success;
  end;
  Assert(Try_([], 'chown 5 /tmp && su nobody -s /bin/true'));
  Assert(not Try_([], 'mount -t tmpfs x /mnt'));
  Assert(not Try_([], 'mknod /x b 7 0'));
  // The value that is there already
  Assert(not Try_([], 'x=$(cat /proc/sys/kernel/panic); echo $x > /proc/sys/kernel/panic'));
  Assert(not Try_([], 'umount /proc/sys'));
  Assert(Try_([], '[ -z "$(cat /proc/keys)" ]'));
  Assert(Try_(['--cap-add', 'MKNOD'], 'mknod /x b 7 0'));
  Assert(not Try_(['--cap-drop', 'ALL'], 'chown 5 /tmp'));
  Assert(Try_(['--cap-drop', 'ALL', '--cap-add', 'CHOWN'], 'chown 5 /tmp'));
  // Another user than root has none
  var Work := Yaml('  a: {build: .}'#10);
  TFile.WriteAllText(
    Work.Path + '/Dockerfile',
    'FROM alpine'#10'USER nobody'#10'CMD grep -E "Cap(Prm|Eff|Bnd|Amb)" /proc/self/status | sort -u -k2'
  );
  var Text := Puybox(['up'], Work.Path).Output.StdoutText;
  Assert(Text.Contains('0000000000000000') and (Text.Split([#10]).Length = 2), Text);
end;

[Test]
procedure ListsImages;
begin
  var Work := TWorkDir.Create;
  TFile.WriteAllText(Work.Path + '/Dockerfile', 'FROM scratch'#10'COPY data /'#10'CMD ["x"]');
  TFile.WriteAllBytes(Work.Path + '/data', BytesOfLength(1500000));
  var Root := Work.Path + '/root';
  var Images: TFunc<string> := function: string
  begin
    Result := Puybox(['images']).Env('PUYBOX_ROOT', Root).Output.StdoutText;
  end;
  Assert(Images() = 'NAME   ID   CREATED   SIZE'#10, Images());
  for var Name in ['b/two:v1', 'one'] do
    Puybox(['build', '-t', Name, Work.Path]).Env('PUYBOX_ROOT', Root).Output;
  var Lines := Images().Split([#10]);
  Assert(Length(Lines) = 4, Images());
  Assert(Lines[1].StartsWith('b/two:v1 ') and Lines[1].EndsWith(' 1.5 MB'), Images());
  Assert(Lines[2].StartsWith('library/one:latest '), Images());
end;

[Test]
procedure TheLogHasALimit;
begin
  var Work := TWorkDir.Create;
  var Path := Work.Path + '/log';
  var Log := TProjectLog.Create(Path, False);
  var Long := StringOfChar('x', 1000000);
  for var I := 1 to 35 do
    Log.Add('s', Long);
  Assert(TFile.GetSize(Path) < 12000000);
  Assert((TFile.GetSize(Path + '.1') > 10000000) and (TFile.GetSize(Path + '.1') < 12000000));
end;

end.
