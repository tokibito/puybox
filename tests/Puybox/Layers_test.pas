unit Puybox.Layers_test;

interface

implementation

uses
  Puy.Testing,
  Puybox.Base,
  Puybox.Host,
  Puybox.Layers,
  Puybox.Support,
  System.IOUtils,
  System.SysUtils;

type
  // A root file system next to a file that nothing may touch
  TFixture = class(TRefObject)
  private
    FWork: TWorkDir;
    FCount: Integer;
  public
    RootFs, Outside: string;
    constructor Create;
    procedure Apply(const Layer: TTarBuilder);
    // The layer must be refused, with nothing changed outside
    procedure Refuse(const Layer: TTarBuilder; const Message: string);
    procedure CheckOutside;
    function Tree: string;
  end;

constructor TFixture.Create;
begin
  inherited Create;
  FWork := TWorkDir.Create;
  RootFs := FWork.Path + '/rootfs';
  Outside := FWork.Path + '/outside';
  TDirectory.CreateDirectory(RootFs);
  TDirectory.CreateDirectory(Outside);
  TFile.WriteAllText(Outside + '/keep', 'original');
end;

procedure TFixture.Apply(const Layer: TTarBuilder);
begin
  Inc(FCount);
  var FileName := FWork.Path + '/layer' + IntToStr(FCount) + '.tar';
  Layer.Save(FileName);
  ApplyLayer(FWork.Path, RootFs, FileName);
end;

procedure TFixture.CheckOutside;
begin
  Assert(TDirectory.GetFileSystemEntries(Outside).Length = 1);
  Assert(TFile.ReadAllText(Outside + '/keep') = 'original');
end;

procedure TFixture.Refuse(const Layer: TTarBuilder; const Message: string);
begin
  var Fixture := Self;
  var E := AssertRaises<EPuybox>(
    procedure
    begin
      Fixture.Apply(Layer);
    end
  );
  Assert(E.Message.Contains(Message), E.Message);
  CheckOutside;
end;

// The names below the root, in order
function TFixture.Tree: string;
begin
  Result := RunTool('cd "$1"; find . -mindepth 1 | sort | tr "\n" " "', [RootFs]).Trim;
end;

[Test]
procedure LayersReplaceAndDelete;
begin
  var F := TFixture.Create;
  F.Apply(
    TTarBuilder.Create.Add('5', './').Add('5', './etc/').Add('0', './etc/a', '1').Add(
      '0',
      './etc/b',
      '1'
    ).Add('5', 'opt').Add('0', 'opt/x', '1').Add('5', 'opt/sub').Add('0', 'opt/sub/y', '1').Add(
      '2',
      'link',
      'etc'
    ).Add('1', 'hard', './etc/a')
  );
  Assert(F.Tree = './etc ./etc/a ./etc/b ./hard ./link ./opt ./opt/sub ./opt/sub/y ./opt/x');
  // The file in the opaque directory comes before the whiteout, and stays
  F.Apply(
    TTarBuilder.Create.Add('0', 'etc/.wh.a').Add('0', 'etc/b', '2').Add('5', 'opt').Add(
      '0',
      'opt/new',
      '2'
    ).Add('0', 'opt/.wh..wh..opq').Add('0', '.wh.link')
  );
  Assert(F.Tree = './etc ./etc/b ./hard ./opt ./opt/new');
  Assert(TFile.ReadAllText(F.RootFs + '/etc/b') = '2');
  Assert(TFile.ReadAllText(F.RootFs + '/hard') = '1');
end;

[Test]
procedure LayersChangeTheKindOfAPath;
begin
  var F := TFixture.Create;
  F.Apply(
    TTarBuilder.Create.Add('5', 'd').Add('0', 'd/x', '1').Add('0', 'f', '1').Add(
      '2',
      'l',
      F.Outside
    )
  );
  F.Apply(
    TTarBuilder.Create.Add('0', 'd', 'file').Add('5', 'f').Add('0', 'f/x', '2').Add('5', 'l').Add(
      '0',
      'l/keep',
      'changed'
    )
  );
  Assert(F.Tree = './d ./f ./f/x ./l ./l/keep');
  F.CheckOutside;
end;

[Test]
procedure RefusesNamesThatLeaveTheRoot;
begin
  var F := TFixture.Create;
  F.Refuse(TTarBuilder.Create.Add('0', '../outside/keep', 'x'), 'leaves the root');
  F.Refuse(TTarBuilder.Create.Add('0', 'a/../../outside/keep', 'x'), 'leaves the root');
  F.Refuse(TTarBuilder.Create.Add('0', F.Outside + '/keep', 'x'), 'is absolute');
  F.Refuse(TTarBuilder.Create.Add('1', 'hard', '../outside/keep'), 'leaves the root');
  F.Refuse(TTarBuilder.Create.Add('1', 'hard', F.Outside + '/keep'), 'is absolute');
  F.Refuse(TTarBuilder.Create.Add('0', '../outside/.wh.keep'), 'leaves the root');
  Assert(F.Tree = '');
end;

[Test]
procedure RefusesLinksOfTheSameLayer;
begin
  var F := TFixture.Create;
  F.Refuse(
    TTarBuilder.Create.Add('2', 'l', F.Outside).Add('0', 'l/keep', 'x'),
    'through the symbolic link l'
  );
  F.Refuse(
    TTarBuilder.Create.Add('2', 'l', '../outside').Add('5', 'l').Add('0', 'l/keep', 'x'),
    'through the symbolic link l'
  );
  F.Refuse(
    TTarBuilder.Create.Add('2', 'l', F.Outside).Add('1', 'hard', 'l/keep'),
    'through the symbolic link l'
  );
  // A hard link to a symbolic link
  F.Refuse(
    TTarBuilder.Create.Add('2', 'l', F.Outside).Add('1', 'm', 'l').Add('0', 'm/keep', 'x'),
    'through the symbolic link m'
  );
end;

[Test]
procedure RefusesLinksOfALowerLayer;
begin
  var F := TFixture.Create;
  F.Apply(TTarBuilder.Create.Add('2', 'l', F.Outside).Add('2', 'r', '../outside'));
  F.Refuse(TTarBuilder.Create.Add('0', 'l/keep', 'x'), 'through the symbolic link l');
  F.Refuse(TTarBuilder.Create.Add('0', 'r/new', 'x'), 'through the symbolic link r');
  F.Refuse(TTarBuilder.Create.Add('1', 'hard', 'l/keep'), 'through the symbolic link l');
  F.Refuse(TTarBuilder.Create.Add('0', 'l/.wh.keep'), 'through the symbolic link l');
  F.Refuse(TTarBuilder.Create.Add('0', 'l/.wh..wh..opq'), 'through the symbolic link l');
  // The link itself can be removed
  F.Apply(TTarBuilder.Create.Add('0', '.wh.l'));
  Assert(F.Tree = './r');
  F.CheckOutside;
end;

[Test]
procedure RefusesWhiteoutsOfDots;
begin
  var F := TFixture.Create;
  F.Refuse(TTarBuilder.Create.Add('0', 'a/.wh...'), 'unsafe whiteout');
  F.Refuse(TTarBuilder.Create.Add('0', 'a/.wh..'), 'unsafe whiteout');
  F.Refuse(TTarBuilder.Create.Add('0', 'a/.wh.'), 'unsafe whiteout');
end;

[Test]
procedure RemovesOnlyBelowTheRoot;
begin
  var F := TFixture.Create;
  F.Apply(TTarBuilder.Create.Add('2', 'l', F.Outside).Add('5', 'd').Add('2', 'd/m', F.Outside));
  var Bad: TArray<string> := [
    F.Outside,
    F.RootFs,
    F.RootFs + '/',
    F.RootFs + '/../outside',
    F.RootFs + '/l/keep',
    F.RootFs + '/d/m/keep',
    '/'
  ];
  for var Path in Bad do
    AssertRaises<EPuybox>(
      procedure
      begin
        RemoveTree(F.RootFs, Path);
      end
    );
  // Links in the tree are removed, not followed
  RemoveTree(F.RootFs, F.RootFs + '/d');
  F.CheckOutside;
end;

[Test]
procedure DoesNotRemoveBelowAMount;
begin
  var F := TFixture.Create;
  F.Apply(TTarBuilder.Create.Add('5', 'd').Add('5', 'd/mounted here'));
  RunTool('mount --bind "$1" "$2"', [F.Outside, F.RootFs + '/d/mounted here']);
  try
    var E := AssertRaises<EPuybox>(
      procedure
      begin
        RemoveTree(F.RootFs, F.RootFs + '/d');
      end
    );
    Assert(E.Message.Contains('still mounted'), E.Message);
  finally
    RunTool('umount "$1"', [F.RootFs + '/d/mounted here']);
  end;
  F.CheckOutside;
  RemoveTree(F.RootFs, F.RootFs + '/d');
  Assert(F.Tree = '');
end;

[Test]
procedure ReadsQuotedNames;
begin
  var Entry := ParseTarLine(
    'lrwxrwxrwx 0/0   0 2024-01-01 00:00 "a \"b\" \\ \303\251\n -> x" -> "t"'
  );
  Assert(Entry.Kind = 'l');
  Assert(Entry.Name = 'a "b" \ é'#10' -> x');
  Assert(Entry.Link = 't');
  AssertRaises<EPuybox>(
    procedure
    begin
      ParseTarLine('-rw-r--r-- 0/0   0 2024-01-01 00:00 "\377"');
    end
  );
end;

end.
