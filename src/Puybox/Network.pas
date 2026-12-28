unit Puybox.Network;

// The network of a project, or of one `run` or `build`: a bridge with NAT, and a pair of links for
// each container.

interface

type
  TNetworkMode = (
    // A bridge of its own
    Bridge,
    // The network of the host itself, with all its ports
    Host,
    // Only a loopback
    None
  );

  TNetwork = class(TRefObject)
  private
    FKey: string;
    // The first three numbers of the addresses
    FSubnet: string;
  public
    // Makes everything but the links. CleanUp(Key) removes all of it, also when this fails
    constructor Create(const Key, Directory: string);
    // Of the container with this number, from 0 on
    function AddressOf_(Index: Integer): string;
    procedure Connect(Index: Integer; Pid: Int64);
  end;

const
  // The name of a link has at most 15 characters
  MostContainers = 100;

function ParseNetworkMode(const Text: string): TNetworkMode;
// The name servers the containers can reach: the local one of systemd-resolved is not one, but in
// the network of the host
function ResolvConf(Mode: TNetworkMode): string;

implementation

uses
  Puy.Paths,
  Puybox.Base,
  Puybox.Host,
  Puybox.Runtime,
  System.IOUtils,
  System.SysUtils;

function ParseNetworkMode(const Text: string): TNetworkMode;
begin
  if (Text = 'bridge') or (Text = 'default') then
    Result := TNetworkMode.Bridge
  else if Text = 'host' then
    Result := TNetworkMode.Host
  else if Text = 'none' then
    Result := TNetworkMode.None
  else
    raise EPuybox.CreateFmt('the network must be bridge, host or none: %s', [Text]);
end;

function ResolvConf(Mode: TNetworkMode): string;
const
  Upstream = '/run/systemd/resolve/resolv.conf';
begin
  Result := '';
  if Mode = TNetworkMode.None then
    Exit;
  if TFile.Exists('/etc/resolv.conf') then
    Result := ReadText('/etc/resolv.conf');
  if (Mode = TNetworkMode.Bridge) and Result.Contains('127.0.0.53') and
      TFile.Exists(Upstream) then
    Result := ReadText(Upstream);
end;

// The first three numbers of a network that no route uses yet
function ChooseSubnet(const Key: string): string;
begin
  var First := StrToInt('$' + ShortKey(Key).Substring(0, 2));
  for var I := 0 to 255 do
  begin
    Result := '10.201.' + IntToStr((First + I) mod 256) + '.';
    if not IsNetworkInUse(Result + '0') then
      Exit;
  end;
  raise EPuybox.Create('every network from 10.201.0.0 to 10.201.255.0 is in use');
end;

constructor TNetwork.Create(const Key, Directory: string);
begin
  inherited Create;
  FKey := Key;
  // Two that start at the same moment must not choose the same subnet
  var Lock := LockNetwork;
  try
    FSubnet := ChooseSubnet(Key);
    WriteState(Key, Directory, FSubnet + '0/24');
    CreateBridge(BridgeName(Key), FSubnet + '1/24');
    EnableIpForward;
    CreateNat(TableName(Key), BridgeName(Key), FSubnet + '0/24');
  finally
    Lock.Release;
  end;
  if DropsForwarded then
    Note(
      'the firewall of this host (its iptables chain FORWARD) drops what the containers send to ' +
          'other computers. `--network host` of run and build does without it'
    );
end;

function TNetwork.AddressOf_(Index: Integer): string;
begin
  // The first address is the bridge
  Result := FSubnet + IntToStr(Index + 2);
end;

procedure TNetwork.Connect(Index: Integer; Pid: Int64);
begin
  var Link := BridgeName(FKey) + '-' + IntToStr(Index);
  // The kernel may not have removed yet that of the container before a restart
  for var Name in LinkNames do
    if Name = Link then
      DeleteLink(Link);
  ConnectContainer(
    BridgeName(FKey),
    Link,
    Pid,
    AddressOf_(Index) + '/24',
    FSubnet + '1'
  );
end;

end.
