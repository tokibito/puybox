unit Puybox.YamlTree;

// The tree of a YAML file, with anchors, aliases and `<<` already in their places.

interface

uses
  Puybox.Tree;

function ReadYaml(const Text: string): TNode;

implementation

uses
  Puy.Yaml,
  Puybox.Base,
  System.SysUtils;

{ Lines }

// Puy.Yaml does not tell where a value stands (FRICTION.md F-12). So the line is only looked for when
// a message needs it: a place in the text is the right one when, with another word there, the file
// has that word at the path of the node.

// The value at Path, whose parts are keys and the numbers of the items in lists. nil when there is
// none
function ValueAt(const Root: TYamlValue; const Path: TArray<string>): TYamlValue;
begin
  Result := Root;
  for var Part in Path do
  begin
    var Next: TYamlValue := nil;
    if Result.Kind = TYamlKind.ykMapping then
      Result.AsMapping.TryGetValue(Part, Next)
    else if Result.Kind = TYamlKind.ykSequence then
    begin
      var Index := StrToIntDef(Part, -1);
      if (Index >= 0) and (Index < Result.AsSequence.Count) then
        Next := Result.AsSequence[Index];
    end;
    if Next = nil then
      Exit(nil);
    Result := Next;
  end;
end;

function IsMarked(
  const Changed, Marker: string;
  const Parent: TArray<string>;
  const Last: string;
  const Original: TYamlValue;
  IsKey: Boolean
): Boolean;
begin
  var Root: TYamlValue;
  try
    Root := TYaml.Parse(Changed);
  except
    on E: EYamlError do
      Exit(False);
  end;
  if IsKey then
  begin
    // The same value too: `<<` may bring in the key from another place
    var Found := ValueAt(Root, Parent + [Marker]);
    Result := (Found <> nil) and (Found.ToYaml = Original.ToYaml);
  end
  else
  begin
    var Found := ValueAt(Root, Parent + [Last]);
    Result := (Found is TYamlString) and (Found.AsString = Marker);
  end;
end;

// 0 when Word_ is not found, as when it is written with escapes
function FindWord(
  const Text, Word_: string;
  const Parent: TArray<string>;
  const Last: string;
  const Original: TYamlValue;
  IsKey: Boolean
): Integer;
begin
  Result := 0;
  if Word_ = '' then
    Exit;
  var Marker := 'puybox-marker';
  while Text.Contains(Marker) do
    Marker := Marker + '-';
  var At := Text.IndexOf(Word_);
  while At >= 0 do
  begin
    var Before := Text.Substring(0, At);
    var After := Text.Substring(At + Length(Word_));
    // Spares most of the parsing
    var Fits := not IsKey or After.TrimLeft(['"', '''', ' ', #9]).StartsWith(':');
    if Fits and IsMarked(Before + Marker + After, Marker, Parent, Last, Original, IsKey) then
      Exit(Length(Before.Split([#10])));
    At := Text.IndexOf(Word_, At + 1);
  end;
end;

// The line of the key or the item at Path, or of the nearest one around it that is found
function LineOf(const Text: string; const Root: TYamlValue; const Path: TArray<string>): Integer;
begin
  for var Count := Length(Path) downto 1 do
  begin
    var Parent := Copy(Path, 0, Count - 1);
    var Last := Path[Count - 1];
    var Value := ValueAt(Root, Parent + [Last]);
    var IsKey := ValueAt(Root, Parent).Kind = TYamlKind.ykMapping;
    var Word_ := Last;
    if not IsKey then
      if Value is TYamlString then
        Word_ := Value.AsString
      else
        Word_ := '';
    Result := FindWord(Text, Word_, Parent, Last, Value, IsKey);
    if Result > 0 then
      Exit;
  end;
  Result := 1;
end;

{ The tree }

function ReadNode(
  const Text: string;
  const Root, Value: TYamlValue;
  const Path: TArray<string>
): TNode;
begin
  Result := TNode.Create;
  Result.FindLine := function: Integer
  begin
    Result := LineOf(Text, Root, Path);
  end;
  case Value.Kind of
    TYamlKind.ykNull: Result.Kind := TNodeKind.NullValue;
    TYamlKind.ykMapping:
    begin
      Result.Kind := TNodeKind.Map;
      for var Pair in Value.AsMapping do
      begin
        Result.Keys := Result.Keys + [Pair.Key];
        Result.Items := Result.Items + [ReadNode(Text, Root, Pair.Value, Path + [Pair.Key])];
      end;
    end;
    TYamlKind.ykSequence:
    begin
      Result.Kind := TNodeKind.List;
      for var I := 0 to Value.AsSequence.Count - 1 do
        Result.Items := Result.Items +
            [ReadNode(Text, Root, Value.AsSequence[I], Path + [IntToStr(I)])];
    end;
    TYamlKind.ykString:
    begin
      Result.Kind := TNodeKind.Scalar;
      Result.Text := Value.AsString;
      Result.IsString := True;
    end;
  else
    Result.Kind := TNodeKind.Scalar;
    Result.Text := Value.ToYaml.Trim;
    // 1.0 is 1, as for Docker Compose
    if (Value.Kind = TYamlKind.ykFloat) and Result.Text.EndsWith('.0') then
      Result.Text := Result.Text.Substring(0, Length(Result.Text) - 2);
  end;
end;

function ReadYaml(const Text: string): TNode;
begin
  try
    var Root := TYaml.Parse(Text);
    Result := ReadNode(Text, Root, Root, []);
  except
    on E: EYamlParseError do
      // The message ends with the place
      raise EPuybox.CreateFmt(
        'line %d: %s',
        [E.Line, E.Message.Substring(0, E.Message.LastIndexOf(' at line '))]
      );
  end;
end;

end.
