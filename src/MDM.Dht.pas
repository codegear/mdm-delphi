unit MDM.Dht;
{ 极简 DHT（BEP-5 / KRPC），只为「按 info_hash 找 peer」。

  - UDP 发 ping / find_node / get_peers，处理 'r' 回复；
  - 从回复的 nodes（26 字节一项）扩充节点表，从 values 收 peer；
  - 不做 announce_peer（只下载不做种，不需要告诉别人「我有」）；
  - 路由表就是一个列表：magnet 找 peer 只要问到几个活节点就够了。

  作用：magnet 没带 tr= 时，也能通过 DHT 找到 peer。 }

interface

uses
  Winapi.Windows, Winapi.WinSock,
  System.SysUtils, System.Classes, System.Generics.Collections, System.Hash, System.Math,
  MDM.Bencode, MDM.Tracker;

type
  TDhtNode = record
    Id: TBytes;      // 20 字节
    Host: string;
    Port: Word;
  end;

  TDht = class
  private
    FSock: TSocket;
    FId: TBytes;
    FNodes: TList<TDhtNode>;
    FFound: TList<TPeerAddr>;
    FQueried: TDictionary<string, Boolean>;
    FSeedHost: TArray<string>;   // bootstrap 主机（bootstrap 没给节点时直接问它们）
    FSeedPort: TArray<Word>;
    FReplies: Integer;      // 收到的回复条数（诊断用）
    function NewTransaction: TBytes;
    function SendQuery(const AHost: string; APort: Word; const AMsg: TBytes): Boolean;
    function MakeGetPeers(const AInfoHash: TBytes; const ATid: TBytes): TBytes;
    function MakeFindNode(const ATarget: TBytes; const ATid: TBytes): TBytes;
    procedure AddNode(const AId: TBytes; const AHost: string; APort: Word);
    procedure ParseNodes(const ACompact: TBytes);
    procedure HandleReply(const AData: TBytes);
    procedure Pump(ATimeoutMs: Integer);
    function NextUnqueried(out AHost: string; out APort: Word): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    { 向 AHosts 发 find_node 把节点表填起来；返回拿到的节点数 }
    function Bootstrap(const AHosts: array of string; APort: Word;
      ATimeoutMs: Integer): Integer;
    { 反复 find_node，把节点表滚大（真实 DHT 只靠一次 bootstrap 远远不够） }
    function Crawl(ATimeoutMs, AWant: Integer): Integer;
    { 查 info_hash；AMaxRounds 控制问几轮 }
    function GetPeers(const AInfoHash: TBytes; ATimeoutMs: Integer;
      AMaxRounds: Integer = 3): TArray<TPeerAddr>;
    property Id: TBytes read FId;
    function NodeCount: Integer;
    function ReplyCount: Integer;
    { 把一条 KRPC 回复喂进来解析（内部用；测试也用它灌合成数据） }
    procedure FeedReply(const AData: TBytes);
    { 目前收到的 peer }
    function FoundPeers: TArray<TPeerAddr>;
  end;

const
  { 公共 bootstrap 节点（真实网络用） }
  DHT_BOOTSTRAP_HOSTS: array[0..3] of string = (
    'router.bittorrent.com',
    'dht.transmissionbt.com',
    'router.utorrent.com',
    'dht.aelitis.com'
  );
  DHT_BOOTSTRAP_PORT = 6881;

implementation

const
  KRPC_WAIT_MS = 1200;

var
  GDhtWsa: Boolean = False;

procedure EnsureWsa;
var
  Data: TWSAData;
begin
  if not GDhtWsa then
  begin
    WSAStartup($0202, Data);
    GDhtWsa := True;
  end;
end;

constructor TDht.Create;
var
  H: THashSHA1;
  B: TBytes;
  Tv: Integer;
begin
  inherited Create;
  FNodes := TList<TDhtNode>.Create;
  FFound := TList<TPeerAddr>.Create;
  FQueried := TDictionary<string, Boolean>.Create;

  // 随机节点 ID（时间 + 线程 + 随机数凑 20 字节）
  Randomize;
  SetLength(B, 8);
  B[0] := Byte(Random(256));
  B[1] := Byte(Random(256));
  B[2] := Byte(Random(256));
  B[3] := Byte(Random(256));
  B[4] := Byte(GetTickCount and $FF);
  B[5] := Byte((GetTickCount shr 8) and $FF);
  B[6] := Byte(GetCurrentThreadId and $FF);
  B[7] := Byte(Random(256));
  H := THashSHA1.Create;
  H.Update(B);
  FId := H.HashAsBytes;

  EnsureWsa;
  FSock := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if FSock <> INVALID_SOCKET then
  begin
    Tv := KRPC_WAIT_MS;
    setsockopt(FSock, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@Tv), SizeOf(Tv));
  end;
end;

destructor TDht.Destroy;
begin
  if FSock <> INVALID_SOCKET then
    closesocket(FSock);
  FNodes.Free;
  FFound.Free;
  FQueried.Free;
  inherited;
end;

function TDht.NodeCount: Integer;
begin
  Result := FNodes.Count;
end;

function TDht.ReplyCount: Integer;
begin
  Result := FReplies;
end;

procedure TDht.FeedReply(const AData: TBytes);
begin
  HandleReply(AData);
end;

function TDht.FoundPeers: TArray<TPeerAddr>;
begin
  Result := FFound.ToArray;
end;

function TDht.NewTransaction: TBytes;
begin
  Result := BytesOfText('m' + IntToHex(Random(256), 2) + IntToHex(Random(256), 2));
end;

{ d1:ad2:id20:..9:info_hash20:..e1:q9:get_peers1:t2:..1:y1:qe }
function TDht.MakeGetPeers(const AInfoHash: TBytes; const ATid: TBytes): TBytes;
begin
  Result := BencCat([
    BytesOfText('d1:ad2:id'), BencStr(FId),
    BytesOfText('9:info_hash'), BencStr(AInfoHash),
    BytesOfText('e1:q9:get_peers1:t'), BencStr(ATid),
    BytesOfText('1:y1:qe')
  ]);
end;

function TDht.MakeFindNode(const ATarget: TBytes; const ATid: TBytes): TBytes;
begin
  Result := BencCat([
    BytesOfText('d1:ad2:id'), BencStr(FId),
    BytesOfText('6:target'), BencStr(ATarget),
    BytesOfText('e1:q9:find_node1:t'), BencStr(ATid),
    BytesOfText('1:y1:qe')
  ]);
end;


procedure TDht.AddNode(const AId: TBytes; const AHost: string; APort: Word);
var
  N: TDhtNode;
  I: Integer;
begin
  if (Length(AId) <> 20) or (APort = 0) or (AHost = '') then
    Exit;
  if FNodes.Count > 500 then
    Exit;
  for I := 0 to FNodes.Count - 1 do
    if (FNodes[I].Host = AHost) and (FNodes[I].Port = APort) then
      Exit;
  N.Id := AId;
  N.Host := AHost;
  N.Port := APort;
  FNodes.Add(N);
end;

procedure TDht.ParseNodes(const ACompact: TBytes);
var
  I: Integer;
  Id: TBytes;
begin
  I := 0;
  while I + 26 <= Length(ACompact) do
  begin
    Id := Copy(ACompact, I, 20);
    AddNode(Id,
      Format('%d.%d.%d.%d', [ACompact[I + 20], ACompact[I + 21],
        ACompact[I + 22], ACompact[I + 23]]),
      Word((ACompact[I + 24] shl 8) or ACompact[I + 25]));
    Inc(I, 26);
  end;
end;

function TDht.SendQuery(const AHost: string; APort: Word;
  const AMsg: TBytes): Boolean;
var
  Addr: TSockAddrIn;
  Ip: Cardinal;
  HE: PHostEnt;
  Host: AnsiString;
  P: PAnsiChar;
begin
  Result := False;
  if FSock = INVALID_SOCKET then
    Exit;
  Host := AnsiString(AHost);
  Ip := inet_addr(PAnsiChar(Host));
  if Ip = INADDR_NONE then
  begin
    HE := gethostbyname(PAnsiChar(Host));
    if (HE = nil) or (HE^.h_addr_list = nil) then
      Exit;
    P := HE^.h_addr_list^;
    if P = nil then
      Exit;
    Move(P^, Ip, 4);
  end;
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(APort);
  Addr.sin_addr.S_addr := Ip;
  Result := sendto(FSock, AMsg[0], Length(AMsg), 0, PSockAddr(@Addr)^,
    SizeOf(Addr)) = Length(AMsg);
end;

{ 处理一条 KRPC 回复：nodes 加进节点表，values 是 peer }
procedure TDht.HandleReply(const AData: TBytes);
var
  Root, R, Values: TBValue;
  I: Integer;
  B: TBytes;
  Addr: TPeerAddr;
begin
  if Length(AData) = 0 then
    Exit;
  try
    Root := BencParse(AData);
  except
    Exit;
  end;
  try
    if Root.GetText('y') <> 'r' then
      Exit;
    Inc(FReplies);
    R := Root.Get('r');
    if R = nil then
      Exit;

    if R.Has('nodes') then
      ParseNodes(R.Get('nodes').StrVal);

    Values := R.Get('values');
    if (Values <> nil) and (Values.Kind = bvList) then
      for I := 0 to Values.Count - 1 do
      begin
        B := Values.Item(I).StrVal;
        if Length(B) = 6 then
        begin
          Addr.Host := Format('%d.%d.%d.%d', [B[0], B[1], B[2], B[3]]);
          Addr.Port := Word((B[4] shl 8) or B[5]);
          FFound.Add(Addr);
        end;
      end;
  finally
    Root.Free;
  end;
end;

procedure TDht.Pump(ATimeoutMs: Integer);
var
  Buf: array[0..2047] of Byte;
  N: Integer;
  T: UInt64;
  Data: TBytes;
begin
  T := GetTickCount64;
  repeat
    N := recv(FSock, Buf, SizeOf(Buf), 0);
    if N > 0 then
    begin
      SetLength(Data, N);
      Move(Buf[0], Data[0], N);
      HandleReply(Data);
    end
    else
    begin
      // 收到 ICMP 端口不可达（WSAECONNRESET）之类也很正常：
      // 死节点只影响它自己，不能把整轮等待提前结束。
      if GetTickCount64 - T >= UInt64(ATimeoutMs) then
        Break;
      Sleep(5);
    end;
  until GetTickCount64 - T > UInt64(ATimeoutMs);
end;

function TDht.NextUnqueried(out AHost: string; out APort: Word): Boolean;
var
  I: Integer;
  Key: string;
begin
  Result := False;
  for I := 0 to FNodes.Count - 1 do
  begin
    Key := FNodes[I].Host + ':' + IntToStr(FNodes[I].Port);
    if not FQueried.ContainsKey(Key) then
    begin
      FQueried.Add(Key, True);
      AHost := FNodes[I].Host;
      APort := FNodes[I].Port;
      Exit(True);
    end;
  end;
end;

function TDht.Bootstrap(const AHosts: array of string; APort: Word;
  ATimeoutMs: Integer): Integer;
var
  I: Integer;
  T: UInt64;
  Target: TBytes;
begin
  Result := 0;
  if FSock = INVALID_SOCKET then
    Exit;

  SetLength(Target, 20);
  for I := 0 to 19 do
    Target[I] := Byte(Random(256));

  // 记下种子主机：万一它们不回 nodes，还可以直接问它们要 peer
  SetLength(FSeedHost, Length(AHosts));
  SetLength(FSeedPort, Length(AHosts));
  for I := 0 to High(AHosts) do
  begin
    FSeedHost[I] := AHosts[I];
    FSeedPort[I] := APort;
    SendQuery(AHosts[I], APort, MakeFindNode(Target, NewTransaction));
  end;

  // 收回复里的 nodes；有几个就够了，别等满
  T := GetTickCount64;
  while (GetTickCount64 - T < UInt64(ATimeoutMs)) and (FNodes.Count < 16) do
    Pump(300);

  Result := FNodes.Count;
end;

{ 迭代爬节点：对每个还没问过的节点发 find_node，回复里的 nodes 再加进表里，
  直到节点表够大或者时间用完。真实 DHT 只靠一次 bootstrap 拿到 1~8 个节点，
  直接拿这点节点去 get_peers 命中率很低。 }
function TDht.Crawl(ATimeoutMs, AWant: Integer): Integer;
var
  Target: TBytes;
  Host: string;
  Port: Word;
  Round, Sent, I: Integer;
  Deadline, RoundEnd: UInt64;
  Slice: UInt64;
begin
  if FSock = INVALID_SOCKET then
  begin
    Result := 0;
    Exit;
  end;

  SetLength(Target, 20);
  for I := 0 to 19 do
    Target[I] := Byte(Random(256));

  Deadline := GetTickCount64 + UInt64(ATimeoutMs);
  Slice := Max(600, ATimeoutMs div 6);

  for Round := 1 to 6 do
  begin
    Sent := 0;
    while Sent < 16 do
    begin
      if not NextUnqueried(Host, Port) then
        Break;
      SendQuery(Host, Port, MakeFindNode(Target, NewTransaction));
      Inc(Sent);
    end;
    if Sent = 0 then
      Break;   // 没有新节点可问了

    RoundEnd := GetTickCount64 + Slice;
    while (GetTickCount64 < RoundEnd) and (GetTickCount64 < Deadline) do
      Pump(300);

    if FNodes.Count >= AWant then
      Break;
  end;

  Result := FNodes.Count;
end;

function TDht.GetPeers(const AInfoHash: TBytes; ATimeoutMs: Integer;
  AMaxRounds: Integer): TArray<TPeerAddr>;
var
  Round, I: Integer;
  T: UInt64;
  Host: string;
  Port: Word;
  Sent: Integer;
  Slice: Int64;
  Deadline: UInt64;
begin
  FFound.Clear;
  FQueried.Clear;

  if FSock = INVALID_SOCKET then
    Exit(nil);

  Deadline := GetTickCount64 + UInt64(ATimeoutMs);

  // 一个节点都没拿到（bootstrap 都哑了）：直接问种子主机要 peer
  if FNodes.Count = 0 then
    for I := 0 to High(FSeedHost) do
      SendQuery(FSeedHost[I], FSeedPort[I], MakeGetPeers(AInfoHash, NewTransaction));

  Slice := Max(1000, ATimeoutMs div Max(1, AMaxRounds));
  for Round := 1 to AMaxRounds do
  begin
    Sent := 0;
    while (Sent < 16) and NextUnqueried(Host, Port) do
    begin
      SendQuery(Host, Port, MakeGetPeers(AInfoHash, NewTransaction));
      Inc(Sent);
    end;

    // 这一轮没有新节点可问，也得把已经在飞的回复收完
    T := GetTickCount64;
    while (GetTickCount64 - T < UInt64(Slice)) and (GetTickCount64 < Deadline) do
      Pump(300);

    if FFound.Count >= 30 then
      Break;   // 够用了
    if (Sent = 0) and (GetTickCount64 >= Deadline) then
      Break;
  end;

  Result := FFound.ToArray;
end;

end.
