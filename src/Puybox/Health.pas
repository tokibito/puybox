unit Puybox.Health;

// When a container counts as healthy. The image and the compose file both can say it.

interface

type
  THealthcheck = record
    // Empty for none. ['NONE'], ['CMD', PROGRAM, ARGUMENT...] or ['CMD-SHELL', COMMAND]
    Test: TArray<string>;
    // In milliseconds, 0 for the default
    Interval, Timeout, StartPeriod, StartInterval: Int64;
    Retries: Integer;
    function IsActive: Boolean;
    // What Other says goes before this one
    function MergedWith(const Other: THealthcheck): THealthcheck;
    function Command: TArray<string>;
    procedure SetDefaults;
  end;

  // The result of the checks so far
  THealthTracker = record
    Status: string;
    Failures: Integer;
    // Returns whether the status has changed. Elapsed is the time since the start
    function Add(const Check: THealthcheck; Success: Boolean; Elapsed: Int64): Boolean;
  end;

const
  Starting = 'starting';
  Healthy = 'healthy';
  Unhealthy = 'unhealthy';

// `1h2m3s`, `500ms`, in milliseconds
function ParseDuration(const Text: string): Int64;

implementation

uses
  Puybox.Base,
  System.SysUtils;

function ParseDuration(const Text: string): Int64;
begin
  Result := 0;
  var I := 0;
  while I < Length(Text) do
  begin
    var Start := I;
    while (I < Length(Text)) and (Text.Chars[I] >= '0') and (Text.Chars[I] <= '9') do
      Inc(I);
    var Number := StrToInt64Def(Text.Substring(Start, I - Start), -1);
    Start := I;
    while (I < Length(Text)) and ((Text.Chars[I] < '0') or (Text.Chars[I] > '9')) do
      Inc(I);
    var Unit_ := Text.Substring(Start, I - Start);
    var Factor: Int64 := 0;
    if Unit_ = 'ms' then
      Factor := 1
    else if Unit_ = 's' then
      Factor := 1000
    else if Unit_ = 'm' then
      Factor := 60000
    else if Unit_ = 'h' then
      Factor := 3600000
    else if (Unit_ = '') and (Text = '0') then
      Factor := 1;
    // A month is more than anybody means
    if (Number < 0) or (Number > 2592000000) or (Factor = 0) then
      raise EPuybox.CreateFmt('invalid duration, it must be like 1m30s: %s', [Text]);
    Result := Result + Number * Factor;
  end;
  if Text = '' then
    raise EPuybox.Create('the duration is empty');
end;

function THealthcheck.IsActive: Boolean;
begin
  Result := (Test <> nil) and (Test[0] <> 'NONE');
end;

function THealthcheck.MergedWith(const Other: THealthcheck): THealthcheck;
begin
  Result := Self;
  if Other.Test <> nil then
    Result.Test := Other.Test;
  if Other.Interval > 0 then
    Result.Interval := Other.Interval;
  if Other.Timeout > 0 then
    Result.Timeout := Other.Timeout;
  if Other.StartPeriod > 0 then
    Result.StartPeriod := Other.StartPeriod;
  if Other.StartInterval > 0 then
    Result.StartInterval := Other.StartInterval;
  if Other.Retries > 0 then
    Result.Retries := Other.Retries;
end;

function THealthcheck.Command: TArray<string>;
begin
  Result := Copy(Test, 1, Length(Test) - 1);
  if Test[0] = 'CMD-SHELL' then
    Result := ['/bin/sh', '-c'] + Result;
end;

procedure THealthcheck.SetDefaults;
begin
  if Interval = 0 then
    Interval := 30000;
  if Timeout = 0 then
    Timeout := 30000;
  if StartInterval = 0 then
    StartInterval := 5000;
  if Retries = 0 then
    Retries := 3;
end;

function THealthTracker.Add(const Check: THealthcheck; Success: Boolean; Elapsed: Int64): Boolean;
begin
  var Before := Status;
  if Success then
  begin
    Failures := 0;
    Status := Healthy;
  end
    // While it starts, a failure says nothing
  else if (Status <> Starting) or (Elapsed >= Check.StartPeriod) then
  begin
    Inc(Failures);
    if Failures >= Check.Retries then
      Status := Unhealthy;
  end;
  Result := Status <> Before;
end;

end.
