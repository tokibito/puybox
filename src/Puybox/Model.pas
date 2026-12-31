unit Puybox.Model;

// The second layer of the input: checks the tree and turns the short forms into plain values
// (Compose Specification). What runs the containers only sees the types below.

interface

uses
  Puybox.Health,
  Puybox.Limits,
  Puybox.Network,
  Puybox.Tree,
  System.SysUtils;

type
  TPort = record
    // Empty for all addresses
    HostAddress: string;
    HostPort, ContainerPort: Integer;
  end;

  TVolumeUse = record
    // The name of a volume, or empty with a path of the host
    Volume: string;
    // As it is written: absolute, or starting with `.` or `~`
    HostPath: string;
    Target: string;
    ReadOnly: Boolean;
  end;

  TBuild = record
    Context: string;
    // Relative to Context
    Dockerfile: string;
    Target: string;
    // NAME=VALUE
    Args: TArray<string>;
    Network: TNetworkMode;
  end;

  TCondition = (Started, Healthy, Completed);

  TDependency = record
    Service: string;
    Condition: TCondition;
  end;

  TRestart = record
    // When the exit code is 0 too
    Always: Boolean;
    OnFailure: Boolean;
    // Of the restarts, 0 for no limit
    Limit: Integer;
    class function Parse(const Text: string): TRestart; static;
    // Count is the number of the restarts so far
    function IsDue(ExitCode, Count: Integer): Boolean;
  end;

  TService = record
    Name: string;
    // Empty for one that is only built
    Image: string;
    HasBuild: Boolean;
    Build: TBuild;
    // Without a command the one of the image is used
    HasCommand: Boolean;
    Command: TArray<string>;
    // NAME=VALUE
    Environment: TArray<string>;
    Volumes: TArray<TVolumeUse>;
    Ports: TArray<TPort>;
    DependsOn: TArray<TDependency>;
    Health: THealthcheck;
    Restart: TRestart;
    Rights: TRights;
    // In bytes, 0 for no limit
    MemoryLimit: Int64;
  end;

  TProject = record
    // In the order to start them in
    Services: TArray<TService>;
    Volumes: TArray<string>;
  end;

function ReadProject(const Tree: TNode): TProject;
function ParsePort(const Text: string): TPort;
function ParseSize(const Text: string): Int64;
// Splits as a shell does, with quotes and backslashes but without expanding anything
function SplitCommand(const Text: string): TArray<string>;

implementation

uses
  Puy.Net.Sockets,
  Puybox.Base;

procedure Fail(const Node: TNode; const Message: string; const Args: array of const);
begin
  raise EPuybox.Create(Format('line %d: ', [Node.Line]) + Format(Message, Args));
end;

procedure Expect(const Node: TNode; Kind: TNodeKind; const Path: string);
const
  Names: array[TNodeKind] of string = ('null', 'a single value', 'a list', 'a mapping');
begin
  if Node.Kind <> Kind then
    Fail(Node, '%s must be %s', [Path, Names[Kind]]);
end;

function TextOf(const Node: TNode; const Path: string): string;
begin
  Expect(Node, TNodeKind.Scalar, Path);
  Result := Node.Text;
end;

function StringsOf(const Node: TNode; const Path: string): TArray<string>;
begin
  Expect(Node, TNodeKind.List, Path);
  Result := nil;
  for var Item in Node.Items do
    Result := Result + [TextOf(Item, Path)];
end;

// The names become parts of paths and host names
procedure CheckName(const Node: TNode; const Name, What: string);
begin
  var Good := (Name <> '') and (Length(Name) <= 63);
  for var I := 0 to Length(Name) - 1 do
  begin
    var C := Name.Chars[I];
    var IsAlphaNumeric := ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
        ((C >= '0') and (C <= '9'));
    if not IsAlphaNumeric and ((I = 0) or ('._-'.IndexOf(C) < 0)) then
      Good := False;
  end;
  if not Good then
    Fail(Node, 'invalid %s name: %s', [What, Name]);
end;

function PortNumber(const Text: string): Integer;
begin
  if not TryStrToInt(Text, Result) or (Result < 1) or (Result > 65535) then
    raise EPuybox.CreateFmt('invalid port: %s', [Text]);
end;

function ParsePort(const Text: string): TPort;
begin
  Result := Default(TPort);
  var Rest := Text;
  var Slash := Rest.IndexOf('/');
  if Slash >= 0 then
  begin
    if Rest.Substring(Slash) <> '/tcp' then
      raise EPuybox.CreateFmt('only TCP ports are supported: %s', [Text]);
    Rest := Rest.Substring(0, Slash);
  end;
  var Parts := Rest.Split([':']);
  case Length(Parts) of
    2: ;
    3:
    begin
      var Address: TIPAddress;
      if not TIPAddress.TryParse(Parts[0], Address) then
        raise EPuybox.CreateFmt('invalid address of the port: %s', [Text]);
      Result.HostAddress := Address.ToString;
    end;
  else
    raise EPuybox.CreateFmt('a port must be [ADDRESS:]HOST:CONTAINER[/tcp]: %s', [Text]);
  end;
  Result.HostPort := PortNumber(Parts[High(Parts) - 1]);
  Result.ContainerPort := PortNumber(Parts[High(Parts)]);
end;

function ParseSize(const Text: string): Int64;
begin
  var Digits := 0;
  while (Digits < Length(Text)) and (Text.Chars[Digits] >= '0') and (Text.Chars[Digits] <= '9') do
    Inc(Digits);
  var Unit_ := LowerCase(Text.Substring(Digits));
  var Factor: Int64 := 0;
  if (Unit_ = '') or (Unit_ = 'b') then
    Factor := 1
  else if (Unit_ = 'k') or (Unit_ = 'kb') then
    Factor := 1024
  else if (Unit_ = 'm') or (Unit_ = 'mb') then
    Factor := 1024 * 1024
  else if (Unit_ = 'g') or (Unit_ = 'gb') then
    Factor := 1024 * 1024 * 1024;
  Result := 0;
  if (Digits = 0) or (Digits > 15) or (Factor = 0) then
    raise EPuybox.CreateFmt('invalid size: %s', [Text]);
  Result := StrToInt64(Text.Substring(0, Digits));
  if (Result = 0) or (Result > High(Int64) div Factor) then
    raise EPuybox.CreateFmt('invalid size: %s', [Text]);
  Result := Result * Factor;
end;

function SplitCommand(const Text: string): TArray<string>;
begin
  Result := nil;
  var Word_ := '';
  var InWord := False;
  var Quote := #0;
  var I := 0;
  while I < Length(Text) do
  begin
    var C := Text.Chars[I];
    Inc(I);
    if (C = '\') and (Quote <> '''') then
    begin
      if I >= Length(Text) then
        raise EPuybox.CreateFmt('nothing after the last backslash: %s', [Text]);
      var Next := Text.Chars[I];
      Inc(I);
      // In double quotes the backslash stays before most characters
      if (Quote = '"') and ('"\$`'.IndexOf(Next) < 0) then
        Word_ := Word_ + C;
      Word_ := Word_ + Next;
      InWord := True;
    end
    else if Quote <> #0 then
      if C = Quote then
        Quote := #0
      else
        Word_ := Word_ + C
    else if (C = '''') or (C = '"') then
    begin
      Quote := C;
      InWord := True;
    end
    else if (C = ' ') or (C = #9) or (C = #10) then
    begin
      if InWord then
        Result := Result + [Word_];
      Word_ := '';
      InWord := False;
    end
    else
    begin
      Word_ := Word_ + C;
      InWord := True;
    end;
  end;
  if Quote <> #0 then
    raise EPuybox.CreateFmt('a quote is not closed: %s', [Text]);
  if InWord then
    Result := Result + [Word_];
end;

function ReadEnvironment(const Node: TNode; const Path: string): TArray<string>;
begin
  Result := nil;
  if Node.Kind = TNodeKind.List then
  begin
    Result := StringsOf(Node, Path);
    for var Item in Result do
      if Item.IndexOf('=') < 1 then
        Fail(Node, '%s: %s has no value', [Path, Item]);
    Exit;
  end;
  Expect(Node, TNodeKind.Map, Path);
  for var I := 0 to High(Node.Items) do
    Result := Result + [Node.Keys[I] + '=' + TextOf(Node.Items[I], Path + '.' + Node.Keys[I])];
end;

class function TRestart.Parse(const Text: string): TRestart;
begin
  Result := Default(TRestart);
  var Parts := Text.Split([':']);
  // YAML reads `no` without quotes as false in its older version
  if (Text = 'always') or (Text = 'unless-stopped') then
    Result.Always := True
  else if (Parts[0] = 'on-failure') and (Length(Parts) <= 2) then
  begin
    Result.OnFailure := True;
    if Length(Parts) = 2 then
    begin
      Result.Limit := StrToIntDef(Parts[1], 0);
      if Result.Limit < 1 then
        raise EPuybox.CreateFmt('invalid number of restarts: %s', [Text]);
    end;
  end
  else if (Text <> 'no') and not SameText(Text, 'false') then
    raise EPuybox.CreateFmt(
      'restart must be no, always, on-failure[:N] or unless-stopped: %s',
      [Text]
    );
end;

function TRestart.IsDue(ExitCode, Count: Integer): Boolean;
begin
  Result := Always or (OnFailure and (ExitCode <> 0) and ((Limit = 0) or (Count < Limit)));
end;

function ReadDependencies(const Node: TNode; const Path: string): TArray<TDependency>;
begin
  Result := nil;
  if Node.Kind = TNodeKind.List then
  begin
    for var Name in StringsOf(Node, Path) do
    begin
      var Item := Default(TDependency);
      Item.Service := Name;
      Result := Result + [Item];
    end;
    Exit;
  end;
  Expect(Node, TNodeKind.Map, Path);
  for var I := 0 to High(Node.Items) do
  begin
    var Item := Default(TDependency);
    Item.Service := Node.Keys[I];
    var ItemPath := Path + '.' + Item.Service;
    Expect(Node.Items[I], TNodeKind.Map, ItemPath);
    for var J := 0 to High(Node.Items[I].Items) do
    begin
      var Value := Node.Items[I].Items[J];
      if Node.Items[I].Keys[J] <> 'condition' then
        Fail(Value, '%s.%s is not supported', [ItemPath, Node.Items[I].Keys[J]]);
      var Text := TextOf(Value, ItemPath + '.condition');
      if Text = 'service_started' then
        Item.Condition := TCondition.Started
      else if Text = 'service_healthy' then
        Item.Condition := TCondition.Healthy
      else if Text = 'service_completed_successfully' then
        Item.Condition := TCondition.Completed
      else
        Fail(Value, '%s: unknown condition %s', [ItemPath, Text]);
    end;
    Result := Result + [Item];
  end;
end;

function ReadHealthcheck(const Node: TNode; const Path: string): THealthcheck;
begin
  Result := Default(THealthcheck);
  Expect(Node, TNodeKind.Map, Path);
  for var I := 0 to High(Node.Items) do
  begin
    var Key := Node.Keys[I];
    var Value := Node.Items[I];
    var ItemPath := Path + '.' + Key;
    if Key = 'test' then
    begin
      if Value.Kind = TNodeKind.Scalar then
        Result.Test := ['CMD-SHELL', Value.Text]
      else
        Result.Test := StringsOf(Value, ItemPath);
      var Good := Result.Test <> nil;
      if Good then
        Good := (Result.Test[0] = 'NONE') or
            ((Length(Result.Test) > 1) and
            ((Result.Test[0] = 'CMD') or (Result.Test[0] = 'CMD-SHELL')));
      if not Good then
        Fail(Value, '%s must start with CMD, CMD-SHELL or NONE', [ItemPath]);
    end
    else if Key = 'interval' then
      Result.Interval := ParseDuration(TextOf(Value, ItemPath))
    else if Key = 'timeout' then
      Result.Timeout := ParseDuration(TextOf(Value, ItemPath))
    else if Key = 'start_period' then
      Result.StartPeriod := ParseDuration(TextOf(Value, ItemPath))
    else if Key = 'start_interval' then
      Result.StartInterval := ParseDuration(TextOf(Value, ItemPath))
    else if Key = 'retries' then
    begin
      Result.Retries := StrToIntDef(TextOf(Value, ItemPath), 0);
      if Result.Retries < 1 then
        Fail(Value, '%s must be a number from 1 on', [ItemPath]);
    end
    else if Key = 'disable' then
    begin
      if SameText(TextOf(Value, ItemPath), 'true') then
        Result.Test := ['NONE'];
    end
    else
      Fail(Value, '%s is not supported', [ItemPath]);
  end;
end;

function ReadBuild(const Node: TNode; const Path: string): TBuild;
begin
  Result := Default(TBuild);
  Result.Context := '.';
  Result.Dockerfile := 'Dockerfile';
  if Node.Kind = TNodeKind.Scalar then
  begin
    Result.Context := Node.Text;
    Exit;
  end;
  Expect(Node, TNodeKind.Map, Path);
  for var I := 0 to High(Node.Items) do
  begin
    var Key := Node.Keys[I];
    var Value := Node.Items[I];
    var ItemPath := Path + '.' + Key;
    if Key = 'context' then
      Result.Context := TextOf(Value, ItemPath)
    else if Key = 'dockerfile' then
      Result.Dockerfile := TextOf(Value, ItemPath)
    else if Key = 'target' then
      Result.Target := TextOf(Value, ItemPath)
    else if Key = 'args' then
      Result.Args := ReadEnvironment(Value, ItemPath)
    else if Key = 'network' then
      Result.Network := ParseNetworkMode(TextOf(Value, ItemPath))
    else
      Fail(Value, '%s is not supported', [ItemPath]);
  end;
end;

function ReadVolume(const Node: TNode; const Path: string; const Known: TArray<string>): TVolumeUse;
begin
  Result := Default(TVolumeUse);
  var Text := TextOf(Node, Path);
  var Parts := Text.Split([':']);
  if (Length(Parts) < 2) or (Length(Parts) > 3) then
    Fail(Node, '%s: a volume must be NAME:PATH[:ro|:rw] or ./HOST:PATH[:ro|:rw]: %s', [Path, Text]);
  var Source := Parts[0];
  if Source = '' then
    Fail(Node, '%s: the volume has no name: %s', [Path, Text]);
  if './~'.IndexOf(Source.Chars[0]) >= 0 then
  begin
    if Source.StartsWith('~') and (Source <> '~') and not Source.StartsWith('~/') then
      Fail(Node, '%s: only the own home directory can be written as ~: %s', [Path, Text]);
    Result.HostPath := Source;
  end
  else
  begin
    Result.Volume := Source;
    var Found := False;
    for var Name in Known do
      Found := Found or (Name = Source);
    if not Found then
      Fail(
        Node,
        '%s: the volume %s is not in `volumes` (a folder of the host is written ./%s)',
        [Path, Source, Source]
      );
  end;
  if not Parts[1].StartsWith('/') then
    Fail(Node, '%s: the path in the container must be absolute: %s', [Path, Text]);
  Result.Target := SafeRelative(Parts[1].Substring(1));
  if Result.Target = '' then
    Fail(Node, '%s: a volume cannot replace the root: %s', [Path, Text]);
  if Length(Parts) = 3 then
  begin
    Result.ReadOnly := Parts[2] = 'ro';
    if not Result.ReadOnly and (Parts[2] <> 'rw') then
      Fail(Node, '%s: unsupported volume option: %s', [Path, Parts[2]]);
  end;
end;

function ReadPort(const Node: TNode; const Path: string): TPort;
begin
  Result := Default(TPort);
  var Text := TextOf(Node, Path);
  try
    Result := ParsePort(Text);
  except
    // With the line of this port and not of the list
    on E: EPuybox do
      Fail(Node, '%s', [E.Message]);
  end;
end;

function ReadService(
  const Name: string;
  const Node: TNode;
  const Volumes: TArray<string>
): TService;
begin
  Result := Default(TService);
  Result.Name := Name;
  Result.Rights := TRights.Default_;
  var Add: TArray<string> := nil;
  var Drop: TArray<string> := nil;
  var Path := 'services.' + Name;
  Expect(Node, TNodeKind.Map, Path);
  for var I := 0 to High(Node.Items) do
  begin
    var Key := Node.Keys[I];
    var Value := Node.Items[I];
    var ItemPath := Path + '.' + Key;
    try
      if Key = 'image' then
        Result.Image := TextOf(Value, ItemPath)
      else if Key = 'build' then
      begin
        Result.HasBuild := True;
        Result.Build := ReadBuild(Value, ItemPath);
      end
      else if Key = 'command' then
      begin
        Result.HasCommand := Value.Kind <> TNodeKind.NullValue;
        if Value.Kind = TNodeKind.Scalar then
          Result.Command := SplitCommand(Value.Text)
        else if Result.HasCommand then
          Result.Command := StringsOf(Value, ItemPath);
      end
      else if Key = 'environment' then
        Result.Environment := ReadEnvironment(Value, ItemPath)
      else if Key = 'volumes' then
      begin
        Expect(Value, TNodeKind.List, ItemPath);
        for var Item in Value.Items do
          Result.Volumes := Result.Volumes + [ReadVolume(Item, ItemPath, Volumes)];
      end
      else if Key = 'ports' then
      begin
        Expect(Value, TNodeKind.List, ItemPath);
        for var Item in Value.Items do
          Result.Ports := Result.Ports + [ReadPort(Item, ItemPath)];
      end
      else if Key = 'depends_on' then
        Result.DependsOn := ReadDependencies(Value, ItemPath)
      else if Key = 'healthcheck' then
        Result.Health := ReadHealthcheck(Value, ItemPath)
      else if Key = 'restart' then
        Result.Restart := TRestart.Parse(TextOf(Value, ItemPath))
      else if Key = 'cap_add' then
        Add := StringsOf(Value, ItemPath)
      else if Key = 'cap_drop' then
        Drop := StringsOf(Value, ItemPath)
      else if Key = 'security_opt' then
        for var Option in StringsOf(Value, ItemPath) do
          if (Option = 'no-new-privileges') or (Option = 'no-new-privileges:true') then
            Result.Rights.NoNewPrivileges := True
          else
            raise EPuybox.CreateFmt('%s: %s is not supported', [ItemPath, Option])
      else if Key = 'mem_limit' then
        Result.MemoryLimit := ParseSize(TextOf(Value, ItemPath))
      else
        raise EPuybox.CreateFmt('%s is not supported', [ItemPath]);
    except
      on E: EPuybox do
      begin
        if E.Message.StartsWith('line ') then
          raise;
        Fail(Value, '%s', [E.Message]);
      end;
    end;
  end;
  try
    Result.Rights.Change(Add, Drop);
  except
    on E: EPuybox do
      Fail(Node, '%s: %s', [Path, E.Message]);
  end;
  if (Result.Image = '') and not Result.HasBuild then
    Fail(Node, '%s has no image and no build', [Path]);
end;

// Puts every service after the ones it depends on, and keeps the order of the file otherwise
function SortServices(const Services: TArray<TService>; const Node: TNode): TArray<TService>;
begin
  Result := nil;
  var Placed: TArray<Boolean>;
  SetLength(Placed, Length(Services));
  while Length(Result) < Length(Services) do
  begin
    var Before := Length(Result);
    for var I := 0 to High(Services) do
    begin
      var Ready := not Placed[I];
      for var Needed in Services[I].DependsOn do
      begin
        var Index := -1;
        for var J := 0 to High(Services) do
          if Services[J].Name = Needed.Service then
            Index := J;
        if Index < 0 then
          Fail(Node, '%s depends on %s, which does not exist', [Services[I].Name, Needed.Service]);
        Ready := Ready and Placed[Index];
      end;
      if Ready then
      begin
        Placed[I] := True;
        Result := Result + [Services[I]];
        // Start over, for the order of the file
        Break;
      end;
    end;
    if Length(Result) = Before then
      Fail(Node, 'depends_on goes round in a circle', []);
  end;
end;

function ReadProject(const Tree: TNode): TProject;
begin
  Result := Default(TProject);
  Expect(Tree, TNodeKind.Map, 'the file');
  for var I := 0 to High(Tree.Keys) do
    if (Tree.Keys[I] <> 'services') and (Tree.Keys[I] <> 'volumes') then
      Fail(Tree.Items[I], '%s is not supported', [Tree.Keys[I]]);
  var Volumes := Tree.Find('volumes');
  if Volumes <> nil then
  begin
    Expect(Volumes, TNodeKind.Map, 'volumes');
    for var I := 0 to High(Volumes.Keys) do
    begin
      var Item := Volumes.Items[I];
      CheckName(Item, Volumes.Keys[I], 'volume');
      if Item.Kind <> TNodeKind.NullValue then
      begin
        Expect(Item, TNodeKind.Map, 'volumes.' + Volumes.Keys[I]);
        if Item.Keys <> nil then
          Fail(Item.Items[0], 'volumes.%s.%s is not supported', [Volumes.Keys[I], Item.Keys[0]]);
      end;
    end;
    Result.Volumes := Volumes.Keys;
  end;
  var Services := Tree.Find('services');
  if (Services = nil) or (Services.Kind <> TNodeKind.Map) or (Services.Items = nil) then
    Fail(Tree, 'there are no services', []);
  var Found: TArray<TService> := nil;
  for var I := 0 to High(Services.Items) do
  begin
    CheckName(Services.Items[I], Services.Keys[I], 'service');
    Found := Found + [ReadService(Services.Keys[I], Services.Items[I], Result.Volumes)];
  end;
  Result.Services := SortServices(Found, Services);
end;

end.
