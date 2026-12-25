unit Puybox.Model_test;

interface

implementation

uses
  Puy.Testing,
  Puybox.Base,
  Puybox.Model,
  Puybox.Tree,
  System.IOUtils,
  System.SysUtils;

[Test]
procedure ReadsTheGoal;
begin
  var Project := ReadProject(ReadJson(TFile.ReadAllText('demo/compose.json')));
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
  RefuseItem('"mem_limit": "1.5g"', 'invalid size');
  RefuseItem('"environment": ["A"]', 'A has no value');
  Refuse('{"services": {"s": {"image": "i"}}, "networks": {}}', 'networks is not supported');
  Refuse('{"services": {"s": {"image": "i"}}, "volumes": {"v": {"driver": "x"}}}', 'v.driver');
  Refuse('{"services": {"../s": {"image": "i"}}}', 'invalid service name');
  Refuse('{"services": {"s": {}}}', 'has no image');
  Refuse('{"services": {}}', 'no services');
  Refuse('{"services": '#10'{"s": }}', 'line 2');
  Refuse('{"services": {"s": {"image": "i"}, "s": {"image": "j"}}}', 'line 1');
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
