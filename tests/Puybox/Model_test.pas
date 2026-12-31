unit Puybox.Model_test;

interface

implementation

uses
  Puy.Process,
  Puy.Testing,
  Puybox.Base,
  Puybox.Container,
  Puybox.Health,
  Puybox.Model,
  Puybox.Network,
  Puybox.Tree,
  Puybox.YamlTree,
  System.IOUtils,
  System.SysUtils;

[Test]
procedure ReadsTheGoal;
begin
  var Project := ReadProject(ReadYaml(TFile.ReadAllText('demo/compose.yaml')));
  Assert(JoinStrings(Project.Volumes, ' ') = 'cachedata');
  Assert(Length(Project.Services) = 2);
  // cache comes first, because web depends on it
  var Cache := Project.Services[0];
  Assert(Cache.Name = 'cache');
  Assert(Cache.Image = 'valkey/valkey:8-alpine');
  Assert(Cache.HasCommand and (JoinStrings(Cache.Command, '|') = 'valkey-server|--save|'));
  Assert(Cache.MemoryLimit = 128 * 1024 * 1024);
  Assert((Cache.Volumes[0].Volume = 'cachedata') and (Cache.Volumes[0].Target = 'data'));
  Assert(not Cache.Volumes[0].ReadOnly);
  var Web := Project.Services[1];
  Assert((Web.Name = 'web') and not Web.HasCommand and (Web.MemoryLimit = 0));
  Assert((Web.Ports[0].HostPort = 8080) and (Web.Ports[0].ContainerPort = 80));
  Assert(Web.Ports[0].HostAddress = '');
end;

[Test]
procedure JsonGivesTheSameAsYaml;
begin
  var Text := '{"services": {"web": {"image": "nginx:alpine", "ports": ["8080:80"]}}}';
  // JSON is YAML too
  for var Tree in [ReadJson(Text), ReadYaml(Text)] do
  begin
    var Service := ReadProject(Tree).Services[0];
    Assert((Service.Name = 'web') and (Service.Image = 'nginx:alpine'));
    Assert((Service.Ports[0].HostPort = 8080) and (Service.Ports[0].ContainerPort = 80));
  end;
end;

[Test]
procedure KeepsLineNumbers;
begin
  var Tree := ReadJson('{'#10'"a": 1,'#10'"b": ['#10'null, "x"]}');
  Assert(Tree.Find('a').Line = 2);
  Assert(Tree.Find('b').Line = 3);
  Assert(Tree.Find('b').Items[1].Line = 4);
  Assert(Tree.Find('b').Items[1].IsString and not Tree.Find('a').IsString);
  Assert(Tree.Find('c') = nil);
end;

[Test]
procedure ReadsShortForms;
begin
  var Port := ParsePort('127.0.0.1:8080:80/tcp');
  Assert((Port.HostAddress = '127.0.0.1') and (Port.HostPort = 8080));
  Assert(ParseSize('64k') = 65536);
  Assert(ParseSize('2GB') = Int64(2) * 1024 * 1024 * 1024);
  Assert(ParseSize('10') = 10);
  Assert(
    JoinStrings(SplitCommand('a "b c" d\ e ''f\g'' "" "h\"i\j"'), '|') = 'a|b c|d e|f\g||h"i\j'
  );
  Assert(SplitCommand('  ') = nil);
  var Tree := ReadJson(
    '{"services": {"s": {"image": "i", "environment": {"A": 1, "B": "x=y"}, ' +
        '"command": "sh -c ''exit 1''", "volumes": ["v:/a/b:ro"]}}, "volumes": {"v": null}}'
  );
  var Service := ReadProject(Tree).Services[0];
  Assert(JoinStrings(Service.Environment, ' ') = 'A=1 B=x=y');
  Assert(JoinStrings(Service.Command, '|') = 'sh|-c|exit 1');
  Assert(Service.Volumes[0].ReadOnly and (Service.Volumes[0].Target = 'a/b'));
end;

[Test]
procedure ReadsFoldersOfTheHost;
begin
  var Volumes := ReadProject(
    ReadYaml(
      'services:'#10'  a:'#10'    image: i'#10 +
          '    volumes: [".:/app", "../x/y:/b:ro", "~/z:/c", "/etc/hosts:/d/e:rw", "v:/f"]'#10 +
          'volumes: {v: }'
    )
  )
      .Services[0]
      .Volumes;
  var Text := '';
  for var Volume in Volumes do
  begin
    Text := Text + Format('%s|%s|%s', [Volume.Volume, Volume.HostPath, Volume.Target]);
    if Volume.ReadOnly then
      Text := Text + '|ro';
    Text := Text + #10;
  end;
  Assert(Text = '|.|app'#10'|../x/y|b|ro'#10'|~/z|c'#10'|/etc/hosts|d/e'#10'v||f'#10, Text);
end;

[Test]
procedure ReadsBuild;
begin
  var Project := ReadProject(
    ReadYaml(
      'services:'#10'  a: {build: ./x}'#10'  b:'#10'    image: name'#10'    build:'#10 +
          '      context: y'#10'      dockerfile: D'#10'      target: t'#10'      args: {A: 1}'#10 +
          '      network: host'
    )
  );
  var A := Project.Services[0];
  Assert(A.HasBuild and (A.Image = '') and (A.Build.Context = './x'));
  Assert((A.Build.Dockerfile = 'Dockerfile') and (A.Build.Network = TNetworkMode.Bridge));
  var B := Project.Services[1];
  Assert(B.HasBuild and (B.Image = 'name') and (B.Build.Context = 'y'));
  Assert((B.Build.Dockerfile = 'D') and (B.Build.Target = 't'));
  Assert((JoinStrings(B.Build.Args, '|') = 'A=1') and (B.Build.Network = TNetworkMode.Host));
end;

[Test]
procedure ReadsHowToRun;
begin
  var Project := ReadProject(
    ReadYaml(
      'services:'#10'  a:'#10'    image: i'#10'    restart: on-failure:2'#10 +
          '    depends_on: {b: {condition: service_healthy}, c: {condition: service_completed_successfully}}'#10 +
          '    cap_drop: [ALL]'#10'    cap_add: [NET_ADMIN, cap_chown]'#10 +
          '    security_opt: ["no-new-privileges:true"]'#10'  b:'#10'    image: i'#10'    restart: no'#10 +
          '    healthcheck: {test: a b, interval: 1m30s, retries: 2, start_period: 500ms}'#10 +
          '  c: {image: i, restart: always, healthcheck: {disable: true}}'
    )
  );
  var A := Project.Services[2];
  Assert((A.Name = 'a') and (Length(A.DependsOn) = 2));
  Assert((A.DependsOn[0].Service = 'b') and (A.DependsOn[0].Condition = TCondition.Healthy));
  Assert(A.DependsOn[1].Condition = TCondition.Completed);
  Assert(A.Rights.NoNewPrivileges);
  Assert(A.Rights.Capabilities = [TLinuxCapability.NetAdmin, TLinuxCapability.Chown]);
  Assert(A.Restart.IsDue(1, 1) and not A.Restart.IsDue(1, 2) and not A.Restart.IsDue(0, 0));
  var B := Project.Services[0];
  Assert((JoinStrings(B.Health.Test, '|') = 'CMD-SHELL|a b') and (B.Health.Interval = 90000));
  Assert((B.Health.Retries = 2) and (B.Health.StartPeriod = 500));
  Assert(not B.Restart.IsDue(1, 0) and not B.Rights.NoNewPrivileges);
  Assert(TLinuxCapability.Chown in B.Rights.Capabilities);
  Assert(not (TLinuxCapability.SysAdmin in B.Rights.Capabilities));
  var C := Project.Services[1];
  Assert(C.Restart.IsDue(0, 1000) and not C.Health.IsActive);
end;

[Test]
procedure TracksTheHealth;
begin
  var Check := Default(THealthcheck);
  Check.Test := ['CMD', 'x'];
  Check.StartPeriod := 1000;
  Check.SetDefaults;
  Assert((Check.Interval = 30000) and (Check.Retries = 3));
  var Tracker := Default(THealthTracker);
  Tracker.Status := Starting;
  // Failures count only after the start period
  for var I := 1 to 5 do
    Assert(not Tracker.Add(Check, False, 900));
  Assert(not Tracker.Add(Check, False, 1000) and not Tracker.Add(Check, False, 1100));
  Assert(Tracker.Add(Check, False, 1200) and (Tracker.Status = Unhealthy));
  Assert(Tracker.Add(Check, True, 1300) and (Tracker.Status = Healthy));
  // In a row
  Assert(not Tracker.Add(Check, False, 0) and not Tracker.Add(Check, False, 0));
  Assert(not Tracker.Add(Check, True, 0) and not Tracker.Add(Check, False, 0));
  Assert(ParseDuration('1h2m3s4ms') = 3723004);
  var Other := Default(THealthcheck);
  Other.Interval := 5;
  Assert((Check.MergedWith(Other).Interval = 5) and (Check.MergedWith(Other).Test[1] = 'x'));
end;

[Test]
procedure KnowsSignals;
begin
  Assert((SignalNumber('') = 15) and (SignalNumber('SIGQUIT') = 3) and (SignalNumber('int') = 2));
  Assert((SignalNumber('37') = 37) and (SignalNumber('SIGRTMIN+3') = 37));
  AssertRaises<EPuybox>(
    procedure
    begin
      SignalNumber('SIGNOPE');
    end
  );
end;

procedure Refuse(const Text, Message: string);
begin
  var E := AssertRaises<EPuybox>(
    procedure
    begin
      ReadProject(ReadJson(Text));
    end
  );
  Assert(E.Message.Contains(Message), E.Message);
end;

procedure RefuseItem(const Item, Message: string);
begin
  Refuse('{"services": {"s": {"image": "i",'#10 + Item + '}}, "volumes": {"v": {}}}', Message);
end;

[Test]
procedure NamesWhatIsNotSupported;
begin
  RefuseItem('"tty": true', 'line 2: services.s.tty is not supported');
  RefuseItem('"restart": "sometimes"', 'line 2: restart must be');
  RefuseItem('"restart": "on-failure:x"', 'invalid number of restarts');
  RefuseItem('"healthcheck": {"x": 1}', 'services.s.healthcheck.x is not supported');
  RefuseItem('"healthcheck": {"test": ["wget"]}', 'must start with CMD');
  RefuseItem('"healthcheck": {"interval": "5"}', 'invalid duration');
  RefuseItem('"depends_on": {"a": {"restart": true}}', 'depends_on.a.restart is not supported');
  RefuseItem('"depends_on": {"a": {"condition": "x"}}', 'unknown condition x');
  RefuseItem('"cap_add": ["SYS_NOTHING"]', 'unknown capability: SYS_NOTHING');
  RefuseItem('"security_opt": ["seccomp:x"]', 'seccomp:x is not supported');
  RefuseItem('"volumes": ["./x"]', 'a volume must be');
  RefuseItem('"volumes": [":/y"]', 'the volume has no name');
  RefuseItem('"volumes": ["~other/x:/y"]', 'only the own home');
  RefuseItem('"volumes": ["./x:/"]', 'cannot replace the root');
  RefuseItem('"volumes": ["./x:/y:cached"]', 'unsupported volume option: cached');
  RefuseItem('"volumes": ["w:/y"]', 'the volume w is not in');
  RefuseItem('"volumes": ["v:/a/../.."]', 'leaves the root');
  RefuseItem('"volumes": ["v:/"]', 'cannot replace the root');
  RefuseItem('"ports": ["80"]', 'a port must be');
  RefuseItem('"ports": ["53:53/udp"]', 'only TCP');
  RefuseItem('"ports": ["0:80"]', 'invalid port');
  RefuseItem('"build": {"context": ".", "ssh": "x"}', 's.build.ssh is not supported');
  RefuseItem('"build": {"network": "x"}', 'the network must be');
  RefuseItem('"mem_limit": "1.5g"', 'invalid size');
  RefuseItem('"environment": ["A"]', 'A has no value');
  Refuse('{"services": {"s": {"image": "i"}}, "networks": {}}', 'networks is not supported');
  Refuse('{"services": {"s": {"image": "i"}}, "volumes": {"v": {"driver": "x"}}}', 'v.driver');
  Refuse('{"services": {"../s": {"image": "i"}}}', 'invalid service name');
  Refuse('{"services": {"s": {}}}', 'has no image and no build');
  Refuse('{"services": {}}', 'no services');
  Refuse('{"services": '#10'{"s": }}', 'line 2');
  Refuse('{"services": {"s": {"image": "i"}, "s": {"image": "j"}}}', 'line 1');
end;

procedure RefuseYaml(const Text, Message: string);
begin
  var E := AssertRaises<EPuybox>(
    procedure
    begin
      ReadProject(ReadYaml(Text));
    end
  );
  Assert(E.Message.Contains(Message), E.Message);
end;

[Test]
procedure ReadsYaml;
begin
  var Project := ReadProject(
    ReadYaml(
      '''
      services:
        a: &base
          image: i
          environment: &env {A: 1, B: yes, C: true, D: 1.5, E: 2.0, F: "010"}
          command: >
            sh -c
            'exit 1'
        b:
          <<: *base
          image: j
          environment:
            <<: *env
            A: other
          command: [sleep, 10]
          ports:
            - 127.0.0.1:22:22
      '''
    )
  );
  var A := Project.Services[0];
  Assert(JoinStrings(A.Environment, ' ') = 'A=1 B=yes C=true D=1.5 E=2 F=010');
  Assert(JoinStrings(A.Command, '|') = 'sh|-c|exit 1');
  var B := Project.Services[1];
  Assert(B.Image = 'j');
  Assert(JoinStrings(B.Command, '|') = 'sleep|10');
  Assert((Length(B.Environment) = 6) and JoinStrings(B.Environment, ' ').Contains('A=other'));
  Assert((B.Ports[0].HostPort = 22) and (B.Ports[0].HostAddress = '127.0.0.1'));
end;

[Test]
procedure FindsTheLinesOfYaml;
begin
  // The words come more than once, also in comments and in values
  var Text := '''
    # tty: image: s:
    services:
      tty:
        image: "tty: x"
      s:
        image: i
        %s
    ''';
  RefuseYaml(Format(Text, ['"tty": always']), 'line 7: services.s.tty is not supported');
  RefuseYaml(Format(Text, ['ports:'#10'    - 80:80'#10'    - 53:53/udp']), 'line 9: only TCP');
  RefuseYaml(Format(Text, ['volumes: ["./x:y"]']), 'line 7: services.s.volumes: the path in');
  RefuseYaml(Format(Text, ['mem_limit: 1.5']), 'line 7: invalid size: 1.5');
  RefuseYaml(
    'services:'#10'  s:'#10'    command: x',
    'line 2: services.s has no image and no build'
  );
  // The key of an alias stands where the anchor is
  RefuseYaml(
    'services:'#10'  a: &a'#10'    image: i'#10'    tty: 1'#10'  b:'#10'    <<: *a',
    'line 4: services.a.tty'
  );
  RefuseYaml('services:'#10'  a: {image: i}'#10'  a: {image: j}', 'line 3: key `a` is already');
  RefuseYaml('', 'line 1: the file must be a mapping');
  RefuseYaml('a: 1'#10'---'#10'b: 2', 'line 2: expected one document');
end;

[Test]
procedure SortsByDependencies;
begin
  var Project := ReadProject(
    ReadJson(
      '{"services": {"a": {"image": "i", "depends_on": ["c"]}, "b": {"image": "i"}, ' +
          '"c": {"image": "i", "depends_on": ["d"]}, "d": {"image": "i"}}}'
    )
  );
  var Names := '';
  for var Service in Project.Services do
    Names := Names + Service.Name;
  Assert(Names = 'bdca', Names);
  RefuseItem('"depends_on": ["s"]', 'circle');
  RefuseItem('"depends_on": ["t"]', 't, which does not exist');
end;

end.
