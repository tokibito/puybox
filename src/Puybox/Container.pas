unit Puybox.Container;

// One container: what the image and the caller ask for becomes a TLaunch.

interface

uses
  Puy.Process,
  Puybox.Launch,
  Puybox.Network,
  Puybox.Registry;

type
  TContainerOptions = record
    Key, Name: string;
    HostName: string;
    HasCommand: Boolean;
    Command: TArray<string>;
    Environment: TArray<string>;
    Volumes: TArray<TVolumeMount>;
    MemoryLimit: Int64;
    // The lines of /etc/hosts besides those of the container itself
    Hosts: string;
    Mode: TNetworkMode;
    // With TNetworkMode.Bridge, and the number of the container in it
    Network: TNetwork;
    Index: Integer;
  end;

  TContainer = class(TRefObject)
  private
    FLaunch: TLaunch;
    FNetwork: TNetwork;
    FIndex: Integer;
    FProcess: TChildProcess;
  public
    Name: string;
    constructor Create(const Image: TImage; const Options: TContainerOptions);
    procedure Start(const Stdin, Stdout, Stderr: TStdio);
    // Process is process 1 of the container
    procedure Terminate;
    procedure Kill;
    property Process: TChildProcess read FProcess;
  end;

function ExitCodeOf(const Status: TExitStatus): Integer;

implementation

uses
  Puybox.Base,
  Puybox.Runtime,
  System.SysUtils;

function ExitCodeOf(const Status: TExitStatus): Integer;
begin
  if Status.Kind = TExitKind.Signaled then
    Result := 128 + Status.SignalNumber
  else
    Result := Integer(Status.Code);
end;

constructor TContainer.Create(const Image: TImage; const Options: TContainerOptions);
begin
  inherited Create;
  Name := Options.Name;
  FNetwork := Options.Network;
  FIndex := Options.Index;
  FLaunch.HostName := Options.HostName;
  FLaunch.Volumes := Options.Volumes;
  FLaunch.User := Image.User;
  FLaunch.WorkingDir := Image.WorkingDir;
  if FLaunch.WorkingDir = '' then
    FLaunch.WorkingDir := '/';
  if not FLaunch.WorkingDir.StartsWith('/') then
    raise EPuybox.CreateFmt('the working directory is not absolute: %s', [FLaunch.WorkingDir]);
  FLaunch.HostNetwork := Options.Mode = TNetworkMode.Host;
  FLaunch.WaitForNetwork := FNetwork <> nil;
  FLaunch.Command := Image.Entrypoint;
  if Options.HasCommand then
    FLaunch.Command := FLaunch.Command + Options.Command
  else
    FLaunch.Command := FLaunch.Command + Image.Cmd;
  if FLaunch.Command = nil then
    raise EPuybox.CreateFmt('%s: the image has no command, and none was given', [Name]);
  FLaunch.Environment := ['HOSTNAME=' + Options.HostName, 'PATH=' + DefaultPath] + Image.Env +
      Options.Environment;
  FLaunch.Hosts := '127.0.0.1'#9'localhost'#10 + Options.Hosts;
  FLaunch.Resolv := ResolvConf(Options.Mode);

  FLaunch.Bundle.Directory := BundleDir(Options.Key, Options.Name);
  FLaunch.Bundle.Root := DataRoot;
  FLaunch.Bundle.Lowers := Image.Lowers;
  FLaunch.Bundle.Prepare;
  FLaunch.CgroupDir := CreateCgroup(Options.Key, Options.Name, Options.MemoryLimit);
end;

procedure TContainer.Start(const Stdin, Stdout, Stderr: TStdio);
begin
  FProcess := SpawnContainer(FLaunch, Stdin, Stdout, Stderr);
  if FNetwork <> nil then
  begin
    FNetwork.Connect(FIndex, FProcess.Pid);
    Proceed(FLaunch);
  end;
end;

procedure TContainer.Terminate;
begin
  FProcess.Terminate;
end;

procedure TContainer.Kill;
begin
  KillCgroup(FLaunch.CgroupDir);
end;

end.
