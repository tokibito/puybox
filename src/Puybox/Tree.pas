unit Puybox.Tree;

// The first of the three layers of the input: a tree that does not know the file format it came
// from. A reader for YAML would make the same tree.

interface

uses
  System.SysUtils;

type
  TNodeKind = (NullValue, Scalar, List, Map);

  TNode = class(TRefObject)
  public
    Kind: TNodeKind;
    // Where the node starts in the file; 0 when it is not known
    Line: Integer;
    // Of a scalar. IsString is False for numbers, True and False
    Text: string;
    IsString: Boolean;
    // Of a list or a map. Keys has the names for a map, in the order of the file
    Items: TArray<TNode>;
    Keys: TArray<string>;
    // nil when there is none
    function Find(const Key: string): TNode;
  end;

function ReadJson(const Text: string): TNode;

implementation

uses
  Puybox.Base,
  System.JSON.Readers,
  System.JSON.Types;

function TNode.Find(const Key: string): TNode;
begin
  Result := nil;
  for var I := 0 to High(Keys) do
    if Keys[I] = Key then
      Exit(Items[I]);
end;

// The reader stands on the first token of the node, and on its last one afterwards
function ReadNode(const Reader: TJsonTextReader): TNode;
begin
  Result := TNode.Create;
  Result.Line := Reader.Line;
  case Reader.TokenType of
    TJsonToken.StartObject:
    begin
      Result.Kind := TNodeKind.Map;
      while Reader.Read and (Reader.TokenType <> TJsonToken.EndObject) do
      begin
        Result.Keys := Result.Keys + [Reader.Text];
        Reader.Read;
        Result.Items := Result.Items + [ReadNode(Reader)];
      end;
    end;
    TJsonToken.StartArray:
    begin
      Result.Kind := TNodeKind.List;
      while Reader.Read and (Reader.TokenType <> TJsonToken.EndArray) do
        Result.Items := Result.Items + [ReadNode(Reader)];
    end;
    TJsonToken.Null: Result.Kind := TNodeKind.NullValue;
  else
    Result.Kind := TNodeKind.Scalar;
    Result.Text := Reader.Text;
    Result.IsString := Reader.TokenType = TJsonToken.&String;
  end;
end;

function ReadJson(const Text: string): TNode;
begin
  try
    var Reader := TJsonTextReader.Create(Text);
    Reader.Read;
    Result := ReadNode(Reader);
    if Reader.Read then
      raise EPuybox.CreateFmt('line %d: there is something after the end', [Reader.Line]);
  except
    on E: EJSONParseException do
      raise EPuybox.CreateFmt('line %d: %s', [E.Line, E.Message]);
  end;
end;

end.
