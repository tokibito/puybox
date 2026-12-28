unit Puybox.Dockerfile_test;

interface

implementation

uses
  Puy.Testing,
  Puybox.Base,
  Puybox.Dockerfile,
  Puybox.Patterns,
  System.SysUtils;

[Test]
procedure ReadsInstructions;
begin
  var Parsed := ReadDockerfile(
    '# syntax=docker/dockerfile:1'#10 + 'ARG V=1'#13#10 + #10 + 'from alpine:$V As build'#10 +
        'RUN one && \'#10 + '  # a comment'#10 + #10 + '    two \  '#10 + '  three'#10 +
        'RUN ["a", "b c"]'#10 + 'CMD [ not json ]'#10 + 'FROM scratch'#10 +
        'COPY --from=build --chown=1:2 a b /c/'
  );
  Assert((Length(Parsed.Args) = 1) and (Parsed.Args[0].Text = 'V=1'));
  Assert(Length(Parsed.Stages) = 2);
  var Build := Parsed.Stages[0];
  Assert((Build.Name = 'build') and (Build.Image = 'alpine:$V') and (Build.Line = 4));
  Assert(Length(Build.Instructions) = 3);
  Assert(Build.Instructions[0].Line = 5);
  Assert(Build.Instructions[0].Text = 'one &&     two   three', Build.Instructions[0].Text);
  Assert(Build.Instructions[1].IsList);
  Assert(JoinStrings(Build.Instructions[1].List, '|') = 'a|b c');
  Assert(not Build.Instructions[2].IsList);
  var Copying := Parsed.Stages[1].Instructions[0];
  Assert((Copying.Flag('from') = 'build') and (Copying.Flag('chown') = '1:2'));
  Assert((Copying.Flag('chmod') = '') and (Copying.Text = 'a b /c/'));
  Assert((Parsed.FindStage('BUILD') = 0) and (Parsed.FindStage('1') = 1));
  Assert((Parsed.FindStage('2') = -1) and (Parsed.FindStage('alpine') = -1));
  Assert((Parsed.StageAt(5) = 0) and (Parsed.StageAt(13) = 1));
end;

procedure Refuse(const Text, Message: string);
begin
  var E := AssertRaises<EPuybox>(
    procedure
    begin
      ReadDockerfile(Text);
    end
  );
  Assert(E.Message.Contains(Message), E.Message);
end;

[Test]
procedure NamesWhatIsNotSupported;
begin
  Refuse('FROM a'#10'ADD x /', 'line 2: ADD is not supported');
  Refuse('FROM a'#10#10'ONBUILD RUN x', 'line 3: ONBUILD is not supported');
  Refuse('FROM a'#10'FOO x', 'FOO is not supported');
  Refuse('FROM a'#10'RUN --mount=type=cache,target=/x y', 'RUN --mount is not supported');
  Refuse('FROM a'#10'COPY --exclude=x a b', 'COPY --exclude is not supported');
  Refuse('FROM a'#10'RUN <<EOF'#10'x'#10'EOF', 'line 2: here-documents');
  Refuse('FROM a'#10'COPY <<-"E" /x', 'line 2: here-documents');
  Refuse('# escape=`'#10'FROM a', 'line 1: only \');
  Refuse('RUN x', 'line 1: RUN stands before the first FROM');
  Refuse('# nothing', 'there is no FROM');
  Refuse('FROM a b', 'FROM must be');
  Refuse('FROM a AS 1x', 'invalid name of a stage');
  Refuse('FROM a'#10'RUN', 'RUN needs an argument');
  // Not a here-document
  ReadDockerfile('FROM a'#10'RUN echo $((1<<2)) && cat <<< x');
end;

[Test]
procedure ExpandsVariables;
begin
  var Variables: TArray<string> := ['A=old', 'A=1', 'EMPTY=', 'B=x y'];
  var Check: TProc<string, string> := procedure(Text, Expected: string)
  begin
    Assert(Expand(Text, Variables) = Expected, Text + ' gives ' + Expand(Text, Variables));
  end;
  Check('$A/${A}b$', '1/1b$');
  Check('$NONE.${NONE:-d}.${EMPTY:-d}.${EMPTY-d}.${NONE-d}', '.d.d..d');
  Check('${A:+s}.${EMPTY:+s}.${EMPTY+s}.${NONE:+s}', 's..s.');
  Check('${NONE:-${A}$B}', '1x y');
  Check('"$B" ''$B'' \$B \"', 'x y $B $B "');
  Check('"a\"b\c\$A"', 'a"b\c$A');
  AssertRaises<EPuybox>(
    procedure
    begin
      Expand('${A', []);
    end
  );
  AssertRaises<EPuybox>(
    procedure
    begin
      Expand('${A#x}', []);
    end
  );
  Assert(JoinStrings(SplitWords('A="b c"  D=e\ f G=''h "i'''), '|') = 'A="b c"|D=e\ f|G=''h "i''');
  Assert(JoinStrings(SetVariable(Variables, 'A', '2'), '|') = 'EMPTY=|B=x y|A=2');
end;

[Test]
procedure MatchesNames;
begin
  for var Pattern in ['a*c', '*', 'a?c', '*b*', 'abc', 'a[a-c]c', 'a[^x]c', '\abc', '**', 'abc*'] do
    Assert(MatchName(Pattern, 'abc'), Pattern);
  for var Pattern in ['', 'ab', 'abcd', 'a[^a-c]c', '?', '*b', 'a?bc', '\*'] do
    Assert(not MatchName(Pattern, 'abc'), Pattern);
  Assert(MatchName('[]a]', ']') and MatchName('[\]]', ']'));
  AssertRaises<EPuybox>(
    procedure
    begin
      MatchName('[a', 'a');
    end
  );
end;

[Test]
procedure IgnoresFiles;
begin
  var Ignore := TIgnore.Parse(
    '# comment'#13#10'/build/'#10'*.log'#10'**/*.tmp'#10'docs/**/draft'#10'!keep.log'#10 +
        'vendor'#10'!vendor/ours'
  );
  for var Path in [
    'build',
    'build/x/y',
    'a.log',
    'a.tmp',
    'x/y/a.tmp',
    'docs/draft',
    'docs/a/b/draft/z',
    'vendor/other'
  ] do
    Assert(Ignore.IsIgnored(Path), Path);
  for var Path in [
    'src/build',
    'x/a.log',
    'keep.log',
    'docs',
    'docs/a',
    'vendor/ours/x',
    '# comment'
  ] do
    Assert(not Ignore.IsIgnored(Path), Path);
  Assert(Ignore.HasExceptions and not TIgnore.Parse('a').HasExceptions);
  // The last rule counts
  Assert(TIgnore.Parse('!a'#10'a').IsIgnored('a'));
end;

end.
