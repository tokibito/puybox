unit Puybox.Patterns;

// The wildcards of COPY and of .dockerignore.

interface

type
  // The rules of a .dockerignore
  TIgnore = record
  private
    type
      TRule = record
        // `!PATTERN` takes back what a rule before it has left out
        Negated: Boolean;
        Parts: TArray<string>;
      end;
    var
      FRules: TArray<TRule>;
  public
    class function Parse(const Text: string): TIgnore; static;
    // Path is relative to the context. The last rule that matches it or a directory above it counts
    function IsIgnored(const Path: string): Boolean;
    // Whether something below an ignored directory can be back in
    function HasExceptions: Boolean;
  end;

function HasWildcard(const Text: string): Boolean;
// `*`, `?`, `[a-z]`, `[^a-z]` and `\` before a character. Name has no `/`
function MatchName(const Pattern, Name: string): Boolean;

implementation

uses
  Puybox.Base,
  System.SysUtils;

function HasWildcard(const Text: string): Boolean;
begin
  Result := Text.IndexOfAny(['*', '?', '[', '\']) >= 0;
end;

function NextOfClass(const Pattern: string; var At: Integer): Char;
begin
  if (At < Length(Pattern)) and (Pattern.Chars[At] = '\') then
    Inc(At);
  if At >= Length(Pattern) then
    raise EPuybox.CreateFmt('a [ is not closed in the pattern %s', [Pattern]);
  Result := Pattern.Chars[At];
  Inc(At);
end;

// At stands behind the `[`, and behind the `]` afterwards
function MatchClass(const Pattern: string; var At: Integer; C: Char): Boolean;
begin
  Result := False;
  var Negated := (At < Length(Pattern)) and (Pattern.Chars[At] = '^');
  if Negated then
    Inc(At);
  repeat
    var First := NextOfClass(Pattern, At);
    var Last := First;
    if (At < Length(Pattern)) and (Pattern.Chars[At] = '-') then
    begin
      Inc(At);
      Last := NextOfClass(Pattern, At);
    end;
    Result := Result or ((C >= First) and (C <= Last));
  until (At < Length(Pattern)) and (Pattern.Chars[At] = ']');
  Inc(At);
  Result := Result <> Negated;
end;

function MatchName(const Pattern, Name: string): Boolean;
begin
  Result := False;
  var P := 0;
  var N := 0;
  // Where to go on when the last `*` has to take one character more
  var StarAt := -1;
  var StarName := 0;
  while True do
  begin
    if P = Length(Pattern) then
    begin
      if N = Length(Name) then
        Exit(True);
    end
    else if Pattern.Chars[P] = '*' then
    begin
      Inc(P);
      StarAt := P;
      StarName := N;
      Continue;
    end
    else if N < Length(Name) then
    begin
      var C := Pattern.Chars[P];
      Inc(P);
      var Fits := True;
      if C = '[' then
        Fits := MatchClass(Pattern, P, Name.Chars[N])
      else if C <> '?' then
      begin
        if (C = '\') and (P < Length(Pattern)) then
        begin
          C := Pattern.Chars[P];
          Inc(P);
        end;
        Fits := C = Name.Chars[N];
      end;
      if Fits then
      begin
        Inc(N);
        Continue;
      end;
    end;
    if (StarAt < 0) or (StarName >= Length(Name)) then
      Exit(False);
    Inc(StarName);
    P := StarAt;
    N := StarName;
  end;
end;

// Whether the pattern matches the path or a directory above it. `**` stands for any number of
// directories
function MatchParts(const Pattern, Path: TArray<string>; P, N: Integer): Boolean;
begin
  if P = Length(Pattern) then
    Exit(N > 0);
  if Pattern[P] = '**' then
  begin
    for var Skip := N to Length(Path) do
      if MatchParts(Pattern, Path, P + 1, Skip) then
        Exit(True);
    Exit(False);
  end;
  Result := (N < Length(Path)) and MatchName(Pattern[P], Path[N]) and
      MatchParts(Pattern, Path, P + 1, N + 1);
end;

class function TIgnore.Parse(const Text: string): TIgnore;
begin
  Result := Default(TIgnore);
  for var Line in Text.Split([#10]) do
  begin
    var Pattern := Line.Trim;
    if (Pattern = '') or Pattern.StartsWith('#') then
      Continue;
    var Rule := Default(TRule);
    Rule.Negated := Pattern.StartsWith('!');
    if Rule.Negated then
      Pattern := Pattern.Substring(1).Trim;
    for var Part in Pattern.Split(['/']) do
      if Part = '..' then
        raise EPuybox.CreateFmt('.dockerignore: %s leaves the context', [Line.Trim])
      else if (Part <> '') and (Part <> '.') then
        Rule.Parts := Rule.Parts + [Part];
    if Rule.Parts <> nil then
      Result.FRules := Result.FRules + [Rule];
  end;
end;

function TIgnore.IsIgnored(const Path: string): Boolean;
begin
  Result := False;
  var Parts := Path.Split(['/']);
  for var Rule in FRules do
    if (Rule.Negated = Result) and MatchParts(Rule.Parts, Parts, 0, 0) then
      Result := not Rule.Negated;
end;

function TIgnore.HasExceptions: Boolean;
begin
  Result := False;
  for var Rule in FRules do
    Result := Result or Rule.Negated;
end;

end.
