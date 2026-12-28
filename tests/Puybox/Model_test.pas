unit Puybox.Model_test;

interface

implementation

uses
  Puy.Testing,
  Puybox.Base,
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
  RefuseItem('"restart": "always"', 'line 2: services.s.restart is not supported');
  RefuseItem('"healthcheck": {}', 'services.s.healthcheck is not supported');
  RefuseItem('"depends_on": {"a": {}}', 'line 2: services.s.depends_on must be a list');
  RefuseItem('"volumes": ["./x:/y"]', 'only named volumes');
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
    # restart: image: s:
    services:
      restart:
        image: "restart: x"
      s:
        image: i
        %s
    ''';
  RefuseYaml(Format(Text, ['"restart": always']), 'line 7: services.s.restart is not supported');
  RefuseYaml(Format(Text, ['ports:'#10'    - 80:80'#10'    - 53:53/udp']), 'line 9: only TCP');
  RefuseYaml(Format(Text, ['volumes: ["./x:/y"]']), 'line 7: services.s.volumes: only named');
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
