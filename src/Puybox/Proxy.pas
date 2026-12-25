unit Puybox.Proxy;

// Passes the TCP connections of a port of the host on to a container.

interface

uses
  Puy.Net.Sockets,
  Puy.Tasks;

type
  TPortProxy = class(TRefObject)
  private
    FListener: TTcpListener;
    FRunning: ITask;
  public
    // Listens from now on. HostAddress is empty for all addresses
    constructor Create(const HostAddress: string; HostPort: Integer; const Target: TIPEndPoint);
    procedure Stop;
    // With port 0 as the port of the host: the one the system has chosen
    function Port: Integer;
  end;

implementation

uses
  Puybox.Base,
  System.SysUtils;

// Until the end of the data in this direction; the other direction can go on
procedure CopyStream(const Source, Target: TTcpClient);
begin
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  try
    while True do
    begin
      var Count := Source.Read(Buffer, 0, Length(Buffer));
      if Count = 0 then
        Break;
      Target.WriteBuffer(Buffer, Count);
    end;
    Target.ShutdownWrite;
  except
    // One side is gone: end the other direction too
    on E: Exception do
    begin
      Source.Close;
      Target.Close;
    end;
  end;
end;

procedure Serve(const Client: TTcpClient; const Target: TIPEndPoint);
begin
  try
    var Server := TTcpClient.Connect(Target, 10000);
    Client.NoDelay := True;
    Server.NoDelay := True;
    TTask.Group(
      procedure(Group: TTaskGroup)
      begin
        Group.Future(
          procedure
          begin
            CopyStream(Client, Server);
          end
        );
        Group.Future(
          procedure
          begin
            CopyStream(Server, Client);
          end
        );
      end
    );
    Server.Close;
  except
    on E: ESocketError do
      Note(Format('cannot reach %s: %s', [Target.ToString, E.Message]));
  end;
  Client.Close;
end;

constructor TPortProxy.Create(
  const HostAddress: string;
  HostPort: Integer;
  const Target: TIPEndPoint
);
begin
  inherited Create;
  var Address := TIPAddress.Any;
  if HostAddress <> '' then
    Address := TIPAddress.Parse(HostAddress);
  try
    FListener := TTcpListener.Listen(TIPEndPoint.Create(Address, HostPort));
  except
    on E: ESocketError do
      raise EPuybox.CreateFmt('cannot listen on port %d: %s', [HostPort, E.Message]);
  end;
  var Listener := FListener;
  FRunning := TTask.Detached(
    procedure
    begin
      while True do
      begin
        var Client := Listener.Accept;
        TTask.Detached(
          procedure
          begin
            Serve(Client, Target);
          end
        );
      end;
    end
  );
end;

procedure TPortProxy.Stop;
begin
  FRunning.Cancel;
  FListener.Close;
end;

function TPortProxy.Port: Integer;
begin
  Result := FListener.LocalEndPoint.Port;
end;

end.
