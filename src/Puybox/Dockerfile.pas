unit Puybox.Dockerfile;

// Reads a Dockerfile: lines, flags, quotes and variables. What the instructions do is in
// Puybox.Builder. Like the compose file, it stops at what is not supported, with the line.

interface

type
  TInstruction = record
    Line: Integer;
    // In capitals
    Name: string;
    // NAME=VALUE of each `--NAME=VALUE`
    Flags: TArray<string>;
    // What follows the flags
    Text: string;
    // The JSON form: `["a", "b"]`
    IsList: Boolean;
    List: TArray<string>;
    function Flag(const FlagName: string): string;
  end;

  TStage = record
    // Empty without `AS NAME`
    Name: string;
    // With its variables
    Image, Platform: string;
    Line: Integer;
    Instructions: TArray<TInstruction>;
  end;

  TDockerfile = record
    // The ARGs before the first FROM
    Args: TArray<TInstruction>;
    Stages: TArray<TStage>;
    // By name or number; -1 when there is none
    function FindStage(const Name: string): Integer;
    // The one an instruction belongs to
    function StageAt(Line: Integer): Integer;
  end;

function ReadDockerfile(const Text: string): TDockerfile;
procedure FailAt(Line: Integer; const Message: string; const Args: array of const);
// Sets IsList and List when Text is a list of strings
procedure ReadList(var Instruction: TInstruction);

// At blanks outside of quotes. The quotes stay
function SplitWords(const Text: string): TArray<string>;
// Takes away the quotes and puts in $NAME, ${NAME}, ${NAME:-WORD} and ${NAME:+WORD}. Variables are
// NAME=VALUE; the last one with a name counts
function Expand(const Text: string; const Variables: TArray<string>): string;
function FindVariable(
  const Variables: TArray<string>;
  const Name: string;
  out Value: string
): Boolean;
function HasVariable(const Variables: TArray<string>; const Name: string): Boolean;
// Without the ones that had the name before
function SetVariable(const Variables: TArray<string>; const Name, Value: string): TArray<string>;

implementation

uses
  Puybox.Base,
  System.JSON,
  System.RegularExpressions,
  System.SysUtils;

procedure FailAt(Line: Integer; const Message: string; const Args: array of const);
begin
  raise EPuybox.Create(Format('line %d: ', [Line]) + Format(Message, Args));
end;

{ TInstruction }

function TInstruction.Flag(const FlagName: string): string;
begin
  Result := '';
  FindVariable(Flags, FlagName, Result);
end;

{ TDockerfile }

function TDockerfile.FindStage(const Name: string): Integer;
begin
  for var I := High(Stages) downto 0 do
    if (Name <> '') and SameText(Stages[I].Name, Name) then
      Exit(I);
  Result := StrToIntDef(Name, -1);
  if Result > High(Stages) then
    Result := -1;
end;

function TDockerfile.StageAt(Line: Integer): Integer;
begin
  Result := High(Stages);
  while (Result > 0) and (Stages[Result].Line > Line) do
    Dec(Result);
end;

{ Variables }

function FindVariable(
  const Variables: TArray<string>;
  const Name: string;
  out Value: string
): Boolean;
begin
  Value := '';
  Result := False;
  for var I := High(Variables) downto 0 do
    if Variables[I].StartsWith(Name + '=') then
    begin
      Value := Variables[I].Substring(Length(Name) + 1);
      Exit(True);
    end;
end;

function HasVariable(const Variables: TArray<string>; const Name: string): Boolean;
begin
  Result := False;
  for var Item in Variables do
    if Item.StartsWith(Name + '=') then
      Exit(True);
end;

function SetVariable(const Variables: TArray<string>; const Name, Value: string): TArray<string>;
begin
  Result := nil;
  for var Item in Variables do
    if not Item.StartsWith(Name + '=') then
      Result := Result + [Item];
  Result := Result + [Name + '=' + Value];
end;

function IsNameChar(C: Char): Boolean;
begin
  Result := ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
      ((C >= '0') and (C <= '9')) or (C = '_');
end;

function SplitWords(const Text: string): TArray<string>;
begin
  Result := nil;
  var Word_ := '';
  var Quote := #0;
  var I := 0;
  while I < Length(Text) do
  begin
    var C := Text.Chars[I];
    Inc(I);
    if (Quote = #0) and ((C = ' ') or (C = #9)) then
    begin
      if Word_ <> '' then
        Result := Result + [Word_];
      Word_ := '';
      Continue;
    end;
    Word_ := Word_ + C;
    if (C = '\') and (Quote <> '''') and (I < Length(Text)) then
    begin
      Word_ := Word_ + Text.Chars[I];
      Inc(I);
    end
    else if C = Quote then
      Quote := #0
    else if (Quote = #0) and ((C = '''') or (C = '"')) then
      Quote := C;
  end;
  if Quote <> #0 then
    raise EPuybox.CreateFmt('a quote is not closed: %s', [Text]);
  if Word_ <> '' then
    Result := Result + [Word_];
end;

// The part in the braces of ${...}
function ExpandBraces(const Inner: string; const Variables: TArray<string>): string;
begin
  var Size := 0;
  while (Size < Length(Inner)) and IsNameChar(Inner.Chars[Size]) do
    Inc(Size);
  var Value: string;
  var IsSet := FindVariable(Variables, Inner.Substring(0, Size), Value);
  var Rest := Inner.Substring(Size);
  if Rest.StartsWith(':') then
  begin
    IsSet := Value <> '';
    Rest := Rest.Substring(1);
  end
  else if Rest = '' then
    Rest := ' ';
  if Size = 0 then
    Rest := '';
  if Rest = ' ' then
    Result := Value
  else if Rest.StartsWith('-') then
  begin
    Result := Value;
    if not IsSet then
      Result := Expand(Rest.Substring(1), Variables);
  end
  else if Rest.StartsWith('+') then
  begin
    Result := '';
    if IsSet then
      Result := Expand(Rest.Substring(1), Variables);
  end
  else
    raise EPuybox.CreateFmt('${%s} is not supported', [Inner]);
end;

function Expand(const Text: string; const Variables: TArray<string>): string;
begin
  Result := '';
  var Quote := #0;
  var I := 0;
  while I < Length(Text) do
  begin
    var C := Text.Chars[I];
    Inc(I);
    if (C = '\') and (Quote <> '''') and (I < Length(Text)) then
    begin
      var Next := Text.Chars[I];
      Inc(I);
      if (Quote = '"') and ('"\$'.IndexOf(Next) < 0) then
        Result := Result + C;
      Result := Result + Next;
    end
    else if C = Quote then
      Quote := #0
    else if (Quote = #0) and ((C = '''') or (C = '"')) then
      Quote := C
    else if (C = '$') and (Quote <> '''') and (I < Length(Text)) then
      if Text.Chars[I] = '{' then
      begin
        // The braces of a variable in the word count too
        var Start := I + 1;
        var Depth := 0;
        repeat
          if I >= Length(Text) then
            raise EPuybox.CreateFmt('a ${ is not closed: %s', [Text]);
          if Text.Chars[I] = '{' then
            Inc(Depth)
          else if Text.Chars[I] = '}' then
            Dec(Depth);
          Inc(I);
        until Depth = 0;
        Result := Result + ExpandBraces(Text.Substring(Start, I - Start - 1), Variables);
      end
      else
      begin
        var Start := I;
        while (I < Length(Text)) and IsNameChar(Text.Chars[I]) do
          Inc(I);
        var Value: string;
        if I = Start then
          Value := '$'
        else
          FindVariable(Variables, Text.Substring(Start, I - Start), Value);
        Result := Result + Value;
      end
    else
      Result := Result + C;
  end;
end;

{ Instructions }

// The flags that change nothing here have an effect only on the cache of Docker (--link)
function KnownFlags(const Name: string): TArray<string>;
begin
  Result := nil;
  if Name = 'FROM' then
    Result := ['platform']
  else if Name = 'COPY' then
    Result := ['from', 'chown', 'chmod', 'link']
  else if Name = 'HEALTHCHECK' then
    Result := ['interval', 'timeout', 'start-period', 'start-interval', 'retries'];
end;

function Contains(const Items: array of string; const Text: string): Boolean;
begin
  Result := False;
  for var Item in Items do
    if Item = Text then
      Exit(True);
end;

procedure ReadList(var Instruction: TInstruction);
begin
  if not Instruction.Text.StartsWith('[') then
    Exit;
  // What is not a list of strings is a command for the shell, as for Docker
  var Value: TJSONValue;
  try
    Value := TJSONValue.Parse(Instruction.Text);
  except
    on E: Exception do
      Exit;
  end;
  if not (Value is TJSONArray) then
    Exit;
  var List: TArray<string> := nil;
  for var Item in Value as TJSONArray do
  begin
    if not (Item is TJSONString) then
      Exit;
    List := List + [Item.Value];
  end;
  Instruction.IsList := True;
  Instruction.List := List;
end;

function FirstBlank(const Text: string): Integer;
begin
  Result := Text.IndexOfAny([' ', #9]);
  if Result < 0 then
    Result := Length(Text);
end;

function ReadInstruction(const Text: string; Line: Integer): TInstruction;
const
  Known: array[0..16] of string = (
    'FROM',
    'ARG',
    'RUN',
    'COPY',
    'WORKDIR',
    'ENV',
    'USER',
    'CMD',
    'ENTRYPOINT',
    'SHELL',
    'EXPOSE',
    'LABEL',
    'MAINTAINER',
    'VOLUME',
    'STOPSIGNAL',
    'HEALTHCHECK',
    'ONBUILD'
  );
begin
  Result := Default(TInstruction);
  Result.Line := Line;
  Result.Name := UpperCase(Text.Substring(0, FirstBlank(Text)));
  Result.Text := Text.Substring(FirstBlank(Text)).Trim;
  if Result.Name = 'ADD' then
    FailAt(Line, 'ADD is not supported: use COPY for files, and RUN to download or unpack', []);
  if (Result.Name = 'ONBUILD') or not Contains(Known, Result.Name) then
    FailAt(Line, '%s is not supported', [Result.Name]);
  while Result.Text.StartsWith('--') and
      Contains(['FROM', 'RUN', 'COPY', 'HEALTHCHECK'], Result.Name) do
  begin
    var Word_ := Result.Text.Substring(2, FirstBlank(Result.Text) - 2);
    Result.Text := Result.Text.Substring(FirstBlank(Result.Text)).Trim;
    var FlagName := Word_.Split(['='])[0];
    if not Contains(KnownFlags(Result.Name), FlagName) then
      FailAt(Line, '%s --%s is not supported', [Result.Name, FlagName]);
    if not Word_.Contains('=') then
      Word_ := Word_ + '=';
    Result.Flags := Result.Flags + [Word_];
  end;
  if Result.Text = '' then
    FailAt(Line, '%s needs an argument', [Result.Name]);
  if Contains(['RUN', 'COPY'], Result.Name) and
      TRegEx.IsMatch(Result.Text, '(^|\s)\d*<<-?["'']?[A-Za-z_]') then
    FailAt(Line, 'here-documents (<<) are not supported', []);
  ReadList(Result);
end;

function ReadStage(const From: TInstruction): TStage;
begin
  Result := Default(TStage);
  Result.Line := From.Line;
  Result.Platform := From.Flag('platform');
  var Words := SplitWords(From.Text);
  if (Length(Words) = 3) and SameText(Words[1], 'as') then
  begin
    Result.Name := Words[2];
    if not TRegEx.IsMatch(Result.Name, '^[A-Za-z][A-Za-z0-9_.-]*$') then
      FailAt(From.Line, 'invalid name of a stage: %s', [Result.Name]);
  end
  else if Length(Words) <> 1 then
    FailAt(From.Line, 'FROM must be IMAGE [AS NAME]: %s', [From.Text]);
  Result.Image := Words[0];
end;

function ReadDockerfile(const Text: string): TDockerfile;
begin
  Result := Default(TDockerfile);
  var Lines := Text.Replace(#13#10, #10).Split([#10]);
  var AtTop := True;
  var I := 0;
  while I < Length(Lines) do
  begin
    var Start := I + 1;
    var Joined := '';
    var Open := True;
    // Joins the lines that end with a backslash. Comments and empty lines between them do not count
    while Open and (I < Length(Lines)) do
    begin
      var Line := Lines[I];
      Inc(I);
      var Trimmed := Line.Trim;
      if Trimmed.StartsWith('#') then
      begin
        // The directives stand before everything else. `syntax` names a parser we do not have
        if AtTop and TRegEx.IsMatch(Trimmed, '^#\s*escape\s*=\s*[^\\\s]') then
          FailAt(I, 'only \ is supported as the escape character', []);
      end
      else if Trimmed <> '' then
      begin
        AtTop := False;
        Open := Trimmed.EndsWith('\');
        if Open then
          Line := Line.TrimRight.Substring(0, Length(Line.TrimRight) - 1);
        Joined := Joined + Line;
      end;
      if (Joined = '') and Open then
        Start := I + 1;
    end;
    Joined := Joined.Trim;
    if Joined = '' then
      Continue;
    var Instruction := ReadInstruction(Joined, Start);
    if Instruction.Name = 'FROM' then
      Result.Stages := Result.Stages + [ReadStage(Instruction)]
    else if Result.Stages <> nil then
      Result.Stages[High(Result.Stages)].Instructions :=
          Result.Stages[High(Result.Stages)].Instructions + [Instruction]
    else if Instruction.Name = 'ARG' then
      Result.Args := Result.Args + [Instruction]
    else
      FailAt(Start, '%s stands before the first FROM', [Instruction.Name]);
  end;
  if Result.Stages = nil then
    raise EPuybox.Create('there is no FROM');
end;

end.
