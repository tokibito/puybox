unit Puybox.Limits;

// What a container may do: its capabilities, and the parts of /proc that belong to the host.

interface

uses
  Puy.Process;

type
  TRights = record
    Capabilities: TLinuxCapabilities;
    // No setuid program gives more rights
    NoNewPrivileges: Boolean;
    class function Default_: TRights; static;
    // What is left for a user. Puy gives the capabilities to every user (FRICTION.md F-18), but only
    // root has any here
    function Apply(const Command: TCommand; UserId: Cardinal): TCommand;
    // Names as in the compose file: NET_ADMIN, CAP_NET_ADMIN or ALL. Drop goes first
    procedure Change(const Add, Drop: TArray<string>);
  end;

const
  // In /proc: what tells about the host or changes it
  HiddenFiles: array[0..5] of string = (
    'kcore',
    'keys',
    'latency_stats',
    'timer_list',
    'sched_debug',
    'kallsyms'
  );
  HiddenDirectories: array[0..2] of string = ('acpi', 'scsi', 'asound');
  ReadOnlyPaths: array[0..4] of string = ('bus', 'fs', 'irq', 'sys', 'sysrq-trigger');

implementation

uses
  Puybox.Base,
  System.Rtti,
  System.SysUtils;

class function TRights.Default_: TRights;
begin
  Result := Default(TRights);
  // Those of Docker without MKNOD: nothing else here keeps a container from the disks of the host
  Result.Capabilities := [
    TLinuxCapability.Chown,
    TLinuxCapability.DacOverride,
    TLinuxCapability.Fowner,
    TLinuxCapability.Fsetid,
    TLinuxCapability.Kill,
    TLinuxCapability.Setgid,
    TLinuxCapability.Setuid,
    TLinuxCapability.Setpcap,
    TLinuxCapability.NetBindService,
    TLinuxCapability.NetRaw,
    TLinuxCapability.SysChroot,
    TLinuxCapability.AuditWrite,
    TLinuxCapability.Setfcap
  ];
end;

function TRights.Apply(const Command: TCommand; UserId: Cardinal): TCommand;
begin
  Result := Command.NoNewPrivileges(NoNewPrivileges);
  if UserId = 0 then
    Result.Capabilities(Capabilities)
  else
    Result.Capabilities([]);
end;

function Parse(const Text: string): TLinuxCapabilities;
begin
  Result := [];
  var Name := UpperCase(Text);
  if Name.StartsWith('CAP_') then
    Name := Name.Substring(4);
  Name := Name.Replace('_', '');
  for var Capability := Low(TLinuxCapability) to High(TLinuxCapability) do
    if (Name = 'ALL') or
        SameText(TRttiEnumerationType.GetName<TLinuxCapability>(Capability), Name) then
      Include(Result, Capability);
  if Result = [] then
    raise EPuybox.CreateFmt('unknown capability: %s', [Text]);
end;

procedure TRights.Change(const Add, Drop: TArray<string>);
begin
  for var Name in Drop do
    Capabilities := Capabilities - Parse(Name);
  for var Name in Add do
    Capabilities := Capabilities + Parse(Name);
end;

end.
