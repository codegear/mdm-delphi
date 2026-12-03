unit MDM.BT;
{ 极简 BitTorrent 下载器（够用版）。

  支持：
    * .torrent（单文件 / 多文件）
    * magnet（带 tr= tracker）：用 ut_metadata 扩展从 peer 取元数据
    * HTTP/HTTPS tracker 的 announce
    * TCP 对等连接、不加密；只下载，不做种
  不支持（不假装支持）：
    * DHT / PEX（所以 magnet 必须带 tracker）
    * UDP tracker、uTP、协议加密（MSE/PE）
    * 断点续传（重新开始会覆盖已有文件）
    * 限速

  结构：1 个监督线程（解析 / announce / 建文件 / 调度 / 收尾）+ N 个 peer 线程
  （每条 TCP 连接一个线程：认领整块 → 流水线请求 → 收齐 → SHA-1 校验 → 写盘）。 }

interface

uses
  Winapi.Windows, Winapi.WinSock,
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections,
  System.Math, System.Hash, System.IOUtils, System.JSON, System.Types,
  MDM.Types, MDM.Format, MDM.Bencode, MDM.Torrent, MDM.Tracker, MDM.Lang,
  MDM.Dht;

type
  TBTDownload = class;

  { 一个被认领的块 }
  TPieceState = record
    Buffer: TBytes;      // 整块数据
    BlocksGot: TBytes;   // 每个小块 1 字节标记（已收到）
    BlocksAsked: TBytes; // 每个小块 1 字节标记（已请求）
    BlockCount: Integer;
    GotCount: Integer;
    Owner: Integer;      // 0=空闲，-1=已完成，>0 = worker 编号 + 1
    Tries: Integer;
  end;

  TBTWorker = class(TThread)
  private
    FOwner: TBTDownload;
    FIndex: Integer;
    FPeerHost: string;
    FPeerPort: Word;
    FSock: Int64;   // 连接句柄；-1 表示没有
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TBTDownload; AIndex: Integer;
      const AHost: string; APort: Word);
    { 从别的线程调用：关掉 socket，让阻塞在 recv 上的线程立刻返回 }
    procedure StopPeer;
  end;

  TBTBoss = class(TThread)
  private
    FOwner: TBTDownload;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TBTDownload);
  end;

  TBTDownload = class
  private
    FSource: string;
    FDestDir: string;
    FOpt: TDownloadOptions;
    FLock: TCriticalSection;
    FCancel: Integer;
    FTermFlag: Integer;
    FBusy: Integer;
    FState: TDownloadState;
    FError: string;
    FLog: TStringList;

    FInfo: TTorrentInfo;
    FMagnet: TMagnet;
    FInfoHash: TBytes;
    FTrackers: TArray<string>;
    FPeerId: TBytes;

    FFiles: TArray<string>;
    FHandles: TArray<THandle>;
    FPieces: TArray<TPieceState>;
    FBytes: Int64;
    FSpeed: Int64;
    FSpeedBytes: Int64;
    FSpeedTick: UInt64;
    FPeers: Integer;
    FWorkers: TObjectList<TBTWorker>;
    FSupervisor: TBTBoss;
    FStartedAt, FFinishedAt: TDateTime;
    FDestPath: string;
    FStatePath: string;        // 断点状态文件
    FResumed: Boolean;         // 这次是从断点接上的
    FSaveTick: UInt64;         // 上次存状态的时间（节流）

    function GetCancelled: Boolean;
    procedure SetCancelled;
    procedure SetState(AState: TDownloadState);
    procedure SetError(const AMsg: string);
    procedure LogLine(const S: string);

    procedure SupervisorRun;
    procedure LoadSource;
    procedure FetchMetadata;
    procedure OpenDestination;
    procedure CloseDestination;
    procedure WriteAt(Pos: Int64; const Data: TBytes);

    function AllPiecesDone: Boolean;
    function DoneCount: Integer;
    procedure FinishDownload;
    function StateFilePath: string;
    procedure LoadResume;
    procedure SaveResume(AForce: Boolean);
    procedure DeleteResume;
    procedure StartWorkers(const APeers: TArray<TPeerAddr>);
    { 没有 tracker / tracker 不给 peer 时，用 DHT 按 info_hash 找 }
    function FindPeersViaDht(const AInfoHash: TBytes): TArray<TPeerAddr>;
    { 重新找一批 peer：有 tracker 就先问 tracker，否则走 DHT }
    function FindPeersAgain: TArray<TPeerAddr>;

  public
    constructor Create(const ASource, ADestDir: string; const AOpt: TDownloadOptions);
    destructor Destroy; override;

    procedure Start;
    procedure Pause;
    function IsBusy: Boolean;
    function WaitForIdle(ATimeoutMs: Integer): Boolean;

    function Snapshot: TDownloadSnapshot;
    function LogText: string;
    function SegmentViews: TArray<TSegmentView>;
    function SegmentCount: Integer;
    function SegmentReport: string;

    { --- 供 worker 使用（内部都加锁） --- }
    function ClaimPiece(AWorker: Integer; out APiece, ABlockCount: Integer): Boolean;
    procedure ReleasePiece(APiece, AWorker: Integer);
    function OwnedBy(APiece, AWorker: Integer): Boolean;
    function PieceSizeOf(APiece: Integer): Integer;
    function NextUnaskedBlock(APiece: Integer): Integer;
    procedure StoreBlock(APiece, ABlockBegin: Integer; const Data: TBytes);
    function PieceComplete(APiece: Integer): Boolean;
    function VerifyAndCommit(APiece: Integer): Boolean;
    procedure MarkDone(APiece: Integer);
    procedure CountPeer(ADelta: Integer);

    property Url: string read FSource;
    property DestPath: string read FDestPath;
    property InfoHash: TBytes read FInfoHash;
    property FileInfo: TTorrentInfo read FInfo;
    property PeerId: TBytes read FPeerId;
    property Cancelled: Boolean read GetCancelled;
  end;

function BTConnect(const AHost: string; APort: Word; ATimeoutMs: Integer): TSocket;
procedure BTClose(var S: TSocket);
function BTSendAll(S: TSocket; const Data: TBytes): Boolean;
function BTRecvExact(S: TSocket; var Buf: TBytes; AOffset, ALen: Integer): Boolean;

implementation

const
  BLOCK_SIZE = 16 * 1024;
  MAX_PIPELINE = 8;
  PEER_TIMEOUT_MS = 20000;
  METADATA_PIECE = 16 * 1024;

{ ---------------- 套接字 ---------------- }

var
  GWsaStarted: Boolean = False;

procedure EnsureWsa;
var
  Data: TWSAData;
begin
  if not GWsaStarted then
  begin
    if WSAStartup($0202, Data) <> 0 then
      raise Exception.Create('WSAStartup 失败');
    GWsaStarted := True;
  end;
end;

function BTConnect(const AHost: string; APort: Word; ATimeoutMs: Integer): TSocket;
var
  S: TSocket;
  Tv: Integer;
  Addr: TSockAddrIn;
  Host: AnsiString;
  HE: PHostEnt;
  P: PAnsiChar;
  Ip: Cardinal;
begin
  EnsureWsa;

  // 先用 inet_addr 直接解析（tracker 给的 compact peer 就是点分 IP）；
  // 不行再走 DNS。10.3 的 Winapi.WinSock 里没有 getaddrinfo。
  Host := AnsiString(AHost);
  Ip := inet_addr(PAnsiChar(Host));
  if Ip = INADDR_NONE then
  begin
    HE := gethostbyname(PAnsiChar(Host));
    if (HE = nil) or (HE^.h_addr_list = nil) then
      raise Exception.CreateFmt('无法解析 peer 地址 %s', [AHost]);
    P := HE^.h_addr_list^;
    if P = nil then
      raise Exception.CreateFmt('无法解析 peer 地址 %s', [AHost]);
    Move(P^, Ip, 4);
  end;

  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(APort);
  Addr.sin_addr.S_addr := Ip;

  S := Winapi.WinSock.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if S = INVALID_SOCKET then
    raise Exception.Create('创建 socket 失败');
  Tv := ATimeoutMs;
  setsockopt(S, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@Tv), SizeOf(Tv));
  setsockopt(S, SOL_SOCKET, SO_SNDTIMEO, PAnsiChar(@Tv), SizeOf(Tv));

  if Winapi.WinSock.connect(S, PSockAddr(@Addr)^, SizeOf(Addr)) <> 0 then
  begin
    closesocket(S);
    raise Exception.CreateFmt('连接 peer %s:%d 失败', [AHost, APort]);
  end;
  Result := S;
end;

procedure BTClose(var S: TSocket);
begin
  if S <> INVALID_SOCKET then
  begin
    closesocket(S);
    S := INVALID_SOCKET;
  end;
end;

function BTSendAll(S: TSocket; const Data: TBytes): Boolean;
var
  Sent, N: Integer;
begin
  Result := False;
  Sent := 0;
  while Sent < Length(Data) do
  begin
    N := send(S, Data[Sent], Length(Data) - Sent, 0);
    if N <= 0 then
      Exit;
    Inc(Sent, N);
  end;
  Result := True;
end;

function BTRecvExact(S: TSocket; var Buf: TBytes; AOffset, ALen: Integer): Boolean;
var
  Got, N: Integer;
begin
  Got := 0;
  while Got < ALen do
  begin
    N := recv(S, Buf[AOffset + Got], ALen - Got, 0);
    if N <= 0 then
      Exit(False);
    Inc(Got, N);
  end;
  Result := True;
end;

{ ---------------- 工具 ---------------- }

function U32(V: Int64): TBytes;
begin
  SetLength(Result, 4);
  Result[0] := Byte((V shr 24) and $FF);
  Result[1] := Byte((V shr 16) and $FF);
  Result[2] := Byte((V shr 8) and $FF);
  Result[3] := Byte(V and $FF);
end;

function ReadU32(const B: TBytes; Pos: Integer): Int64;
begin
  Result := (Int64(B[Pos]) shl 24) or (Int64(B[Pos + 1]) shl 16) or
            (Int64(B[Pos + 2]) shl 8) or Int64(B[Pos + 3]);
end;

function ConcatBytes(const Parts: array of TBytes): TBytes;
var
  I, Total, P: Integer;
begin
  Total := 0;
  for I := 0 to High(Parts) do
    Inc(Total, Length(Parts[I]));
  SetLength(Result, Total);
  P := 0;
  for I := 0 to High(Parts) do
  begin
    if Length(Parts[I]) > 0 then
      Move(Parts[I][0], Result[P], Length(Parts[I]));
    Inc(P, Length(Parts[I]));
  end;
end;

{ 文件长度；拿不到返回 -1 }
function FileLenOf(const APath: string): Int64;
var
  H: THandle;
  Hi, Lo: DWORD;
begin
  Result := -1;
  H := CreateFile(PChar(APath), GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE,
    nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if H = INVALID_HANDLE_VALUE then
    Exit;
  try
    Lo := GetFileSize(H, @Hi);
    Result := (Int64(Hi) shl 32) or Int64(Lo);
  finally
    CloseHandle(H);
  end;
end;

function Message(AId: Integer; const APayload: TBytes): TBytes;
begin
  Result := ConcatBytes([U32(1 + Length(APayload)), TBytes.Create(AId), APayload]);
end;

{ ---------------- TBTWorker ---------------- }

constructor TBTWorker.Create(AOwner: TBTDownload; AIndex: Integer;
  const AHost: string; APort: Word);
begin
  inherited Create(True);
  FOwner := AOwner;
  FIndex := AIndex;
  FPeerHost := AHost;
  FPeerPort := APort;
  FSock := -1;
  FreeOnTerminate := False;
end;

procedure TBTWorker.StopPeer;
var
  V: Int64;
begin
  Terminate;
  V := TInterlocked.Exchange(FSock, -1);
  if V >= 0 then
    closesocket(TSocket(V));
end;

procedure TBTWorker.Execute;
var
  S: TSocket;
  Handshake, Msg, Reserved, Chunk: TBytes;
  PeerChoking: Boolean;
  PieceIdx: Integer;
  BlockBegin, MsgLen: Int64;
  PieceSize, BlockCount, NextBlock: Integer;
  Outstanding: Integer;
  LastMsg: UInt64;

  function SendRequest(ABlockIdx: Integer): Boolean;
  var
    W: Integer;
  begin
    W := Min(BLOCK_SIZE, PieceSize - ABlockIdx * BLOCK_SIZE);
    Result := BTSendAll(S, Message(6, ConcatBytes([U32(PieceIdx),
      U32(Int64(ABlockIdx) * BLOCK_SIZE), U32(W)])));
    if Result then
      Inc(Outstanding);
  end;

  procedure ClaimAndFill;
  begin
    if not FOwner.ClaimPiece(FIndex, PieceIdx, BlockCount) then
    begin
      PieceIdx := -1;
      Exit;
    end;
    PieceSize := FOwner.PieceSizeOf(PieceIdx);
    Outstanding := 0;
    NextBlock := FOwner.NextUnaskedBlock(PieceIdx);
    while (NextBlock >= 0) and (Outstanding < MAX_PIPELINE) do
    begin
      if not SendRequest(NextBlock) then
        Break;
      NextBlock := FOwner.NextUnaskedBlock(PieceIdx);
    end;
  end;

begin
  S := INVALID_SOCKET;
  PieceIdx := -1;
  BlockCount := 0;
  PieceSize := 0;
  Outstanding := 0;
  try
    try
      S := BTConnect(FPeerHost, FPeerPort, PEER_TIMEOUT_MS);
      TInterlocked.Exchange(FSock, Int64(S));
      FOwner.CountPeer(+1);

      SetLength(Reserved, 8);
      Reserved[5] := $10;   // 扩展协议位
      Handshake := ConcatBytes([
        TBytes.Create(19), BytesOfText('BitTorrent protocol'), Reserved,
        FOwner.InfoHash, FOwner.PeerId
      ]);
      if not BTSendAll(S, Handshake) then
        raise Exception.Create('握手发送失败');

      SetLength(Handshake, 68);
      if not BTRecvExact(S, Handshake, 0, 68) then
        raise Exception.Create('握手没有回应');
      if not CompareMem(@Handshake[1], PAnsiChar('BitTorrent protocol'), 19) then
        raise Exception.Create('对端不是 BitTorrent');
      // TBytes 是 0 基：info_hash 在字节 28..47
      if not CompareMem(@Handshake[28], @FOwner.InfoHash[0], 20) then
        raise Exception.Create('对端 info_hash 不一致');

      FOwner.LogLine(Format('peer %s:%d 握手成功', [FPeerHost, FPeerPort]));

      if not BTSendAll(S, Message(2, nil)) then   // interested
        raise Exception.Create('发送 interested 失败');

      PeerChoking := True;

      while (not FOwner.Cancelled) and (not Terminated) do
      begin
        SetLength(Msg, 4);
        if not BTRecvExact(S, Msg, 0, 4) then
          Break;
        LastMsg := GetTickCount64;
        MsgLen := ReadU32(Msg, 0);
        if MsgLen = 0 then
          Continue;
        if (MsgLen < 1) or (MsgLen > 2 * 1024 * 1024) then
          Break;
        SetLength(Msg, MsgLen);
        if not BTRecvExact(S, Msg, 0, MsgLen) then
          Break;

        case Msg[0] of
          0: PeerChoking := True;
          1: PeerChoking := False;
          7:
            begin
              PieceIdx := ReadU32(Msg, 1);
              BlockBegin := ReadU32(Msg, 5);
              Chunk := Copy(Msg, 9, Length(Msg) - 9);
              Dec(Outstanding);
              if FOwner.OwnedBy(PieceIdx, FIndex) then
              begin
                FOwner.StoreBlock(PieceIdx, BlockBegin, Chunk);
                if FOwner.PieceComplete(PieceIdx) then
                begin
                  if FOwner.VerifyAndCommit(PieceIdx) then
                  begin
                    FOwner.MarkDone(PieceIdx);
                    // 马上认领下一块，接着干
                    ClaimAndFill;
                  end
                  else
                  begin
                    FOwner.ReleasePiece(PieceIdx, FIndex);
                    PieceIdx := -1;
                  end;
                end
                else if (not PeerChoking) and (Outstanding < MAX_PIPELINE) then
                begin
                  NextBlock := FOwner.NextUnaskedBlock(PieceIdx);
                  if NextBlock >= 0 then
                    SendRequest(NextBlock);
                end;
              end;
            end;
        end;

        // 空闲时认领新块
        if (not PeerChoking) and (PieceIdx < 0) then
          ClaimAndFill
        else if (not PeerChoking) and (PieceIdx >= 0) and (Outstanding < MAX_PIPELINE) then
        begin
          NextBlock := FOwner.NextUnaskedBlock(PieceIdx);
          if NextBlock >= 0 then
            SendRequest(NextBlock);
        end;

        if (PieceIdx < 0) and (PeerChoking or (FOwner.Cancelled)) then
        begin
          // 没有块可做，且要么被 choke 要么被取消：收工
          if FOwner.Cancelled then
            Break;
        end;

        if GetTickCount64 - LastMsg > UInt64(PEER_TIMEOUT_MS) then
          raise Exception.Create('peer 长时间没有消息');
      end;
    except
      on E: Exception do
        FOwner.LogLine(Format('peer %s:%d：%s', [FPeerHost, FPeerPort, E.Message]));
    end;
  finally
    if PieceIdx >= 0 then
      FOwner.ReleasePiece(PieceIdx, FIndex);
    FOwner.CountPeer(-1);
    // 连接可能是被 StopPeer 关的，只关一次
    if TInterlocked.Exchange(FSock, -1) >= 0 then
      BTClose(S);
  end;
end;

{ ---------------- TBTBoss ---------------- }

constructor TBTBoss.Create(AOwner: TBTDownload);
begin
  inherited Create(True);
  FOwner := AOwner;
  FreeOnTerminate := False;
end;

procedure TBTBoss.Execute;
begin
  TInterlocked.Exchange(FOwner.FBusy, 1);
  try
    FOwner.SupervisorRun;
  finally
    TInterlocked.Exchange(FOwner.FBusy, 0);
  end;
end;

{ ---------------- TBTDownload ---------------- }

constructor TBTDownload.Create(const ASource, ADestDir: string;
  const AOpt: TDownloadOptions);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FLog := TStringList.Create;
  FSource := Trim(ASource);
  FDestDir := ADestDir;
  FOpt := AOpt;
  FState := dsQueued;
  FPeerId := MakePeerId;
end;

destructor TBTDownload.Destroy;
var
  T: UInt64;
begin
  SetCancelled;
  TInterlocked.Exchange(FTermFlag, 1);
  if FSupervisor <> nil then
  begin
    T := GetTickCount64;
    while (FBusy <> 0) and (GetTickCount64 - T < 30000) do
      Sleep(20);
    if FBusy = 0 then
      FreeAndNil(FSupervisor);
  end;
  CloseDestination;
  FreeAndNil(FWorkers);
  FreeAndNil(FInfo);
  FreeAndNil(FLog);
  FLock.Free;
  inherited;
end;

function TBTDownload.GetCancelled: Boolean;
begin
  Result := TInterlocked.CompareExchange(FCancel, 0, 0) <> 0;
end;

procedure TBTDownload.SetCancelled;
begin
  TInterlocked.Exchange(FCancel, 1);
end;

function TBTDownload.IsBusy: Boolean;
begin
  Result := TInterlocked.CompareExchange(FBusy, 0, 0) <> 0;
end;

procedure TBTDownload.SetState(AState: TDownloadState);
begin
  FLock.Enter;
  try
    FState := AState;
  finally
    FLock.Leave;
  end;
end;

procedure TBTDownload.SetError(const AMsg: string);
begin
  FLock.Enter;
  try
    if FError = '' then
      FError := AMsg;
  finally
    FLock.Leave;
  end;
  LogLine('错误：' + AMsg);
  SetCancelled;
end;

procedure TBTDownload.LogLine(const S: string);
begin
  FLock.Enter;
  try
    if FLog.Count > 300 then
      FLog.Delete(0);
    FLog.Add(FormatDateTime('hh:nn:ss', Now) + '  ' + S);
  finally
    FLock.Leave;
  end;
end;

function TBTDownload.LogText: string;
begin
  FLock.Enter;
  try
    Result := FLog.Text;
  finally
    FLock.Leave;
  end;
end;

procedure TBTDownload.CountPeer(ADelta: Integer);
begin
  TInterlocked.Add(FPeers, ADelta);
end;

procedure TBTDownload.Start;
begin
  if IsBusy then
    Exit;
  if FSupervisor <> nil then
    FreeAndNil(FSupervisor);

  TInterlocked.Exchange(FCancel, 0);
  TInterlocked.Exchange(FTermFlag, 0);
  FError := '';
  FSpeed := 0;
  FSpeedBytes := 0;
  FBytes := 0;
  FPeers := 0;
  FreeAndNil(FWorkers);
  FPieces := nil;
  FStartedAt := Now;
  SetState(dsProbing);

  TInterlocked.Exchange(FBusy, 1);
  FSupervisor := TBTBoss.Create(Self);
  FSupervisor.Start;
end;

procedure TBTDownload.Pause;
begin
  SetCancelled;
end;

function TBTDownload.WaitForIdle(ATimeoutMs: Integer): Boolean;
var
  T: UInt64;
begin
  T := GetTickCount64;
  while IsBusy and (GetTickCount64 - T < UInt64(ATimeoutMs)) do
    Sleep(20);
  Result := not IsBusy;
end;

{ ---------------- 监督线程 ---------------- }

procedure TBTDownload.SupervisorRun;
var
  Answer: TTrackerAnswer;
  I, FailCount: Integer;
  Tick: UInt64;
  Delta: Double;
  More: TArray<TPeerAddr>;
begin
  try
    try
      LoadSource;
      if FInfo = nil then
        FetchMetadata;
      if FInfo = nil then
        raise Exception.Create('拿不到种子信息');

      OpenDestination;

      SetState(dsProbing);
      Answer.Ok := False;
      Answer.Peers := nil;
      for I := 0 to High(FTrackers) do
      begin
        LogLine('announce：' + FTrackers[I]);
        Answer := MDM.Tracker.Announce(FTrackers[I], FInfoHash, 6881, 0, 0,
          FInfo.TotalLength, FPeerId, 'started');
        if Answer.Ok then
          Break;
        LogLine('tracker 失败：' + Answer.Failure);
      end;

      // tracker 没给 peer（或者种子根本没有 tracker）→ 用 DHT
      if (not Answer.Ok) or (Length(Answer.Peers) = 0) then
      begin
        if Answer.Ok then
          LogLine('tracker 没有返回 peer，改用 DHT')
        else
          LogLine('没有可用的 tracker，改用 DHT');
        Answer.Peers := FindPeersViaDht(FInfoHash);
        Answer.Ok := Length(Answer.Peers) > 0;
      end;

      if not Answer.Ok then
        raise Exception.Create('tracker 和 DHT 都没找到 peer');

      LogLine(Format('拿到 %d 个 peer', [Length(Answer.Peers)]));

      SetState(dsDownloading);
      StartWorkers(Answer.Peers);

      FSpeedBytes := FBytes;
      FSpeedTick := GetTickCount64;
      FailCount := 0;

      while True do
      begin
        Sleep(200);

        Tick := GetTickCount64;
        if Tick - FSpeedTick >= 500 then
        begin
          Delta := (Tick - FSpeedTick) / 1000.0;
          FLock.Enter;
          try
            if Delta > 0 then
              FSpeed := Round(0.6 * FSpeed + 0.4 * ((FBytes - FSpeedBytes) / Delta));
          finally
            FLock.Leave;
          end;
          FSpeedBytes := FBytes;
          FSpeedTick := Tick;
        end;

        if AllPiecesDone then
          Break;
        if GetCancelled then
          Break;

        if (FWorkers <> nil) and (FPeers = 0) then
        begin
          Inc(FailCount);
          if FailCount > 3 then
            raise Exception.Create('所有 peer 都连不上，下载没能完成');
          LogLine('peer 都退出了，重新找 peer');
          for I := 0 to FWorkers.Count - 1 do
            WaitForSingleObject(FWorkers[I].Handle, 5000);
          FreeAndNil(FWorkers);

          // 注意：这里的种子可能**根本没有 tracker**（纯 magnet + DHT），
          // 所以不能直接写 FTrackers[0]——空数组会访问违例。
          More := FindPeersAgain;
          if Length(More) > 0 then
            StartWorkers(More)
          else
            Sleep(2000);
        end;
      end;

      if FWorkers <> nil then
      begin
        for I := 0 to FWorkers.Count - 1 do
          FWorkers[I].StopPeer;      // 别让 recv 拖 20 秒
        for I := 0 to FWorkers.Count - 1 do
          WaitForSingleObject(FWorkers[I].Handle, 5000);
      end;

      if AllPiecesDone then
        FinishDownload
      else if GetCancelled then
        SetState(dsStopped)
      else
      begin
        SetError('下载未完成');
        SetState(dsFailed);
      end;
    except
      on E: Exception do
      begin
        SetError(E.Message);
        SetState(dsFailed);
      end;
    end;
  finally
    CloseDestination;
    FreeAndNil(FWorkers);
    if AllPiecesDone then
      DeleteResume
    else
      SaveResume(True);   // 暂停/失败也要能接着下
    FLock.Enter;
    try
      FFinishedAt := Now;
    finally
      FLock.Leave;
    end;
  end;
end;

procedure TBTDownload.LoadSource;
var
  Data: TBytes;
begin
  FInfo := nil;
  if IsMagnet(FSource) then
  begin
    if not MDM_MAGNET_ENABLED then
      raise Exception.Create(L(sErrMagnetOff));
    FMagnet := ParseMagnet(FSource);
    FInfoHash := FMagnet.InfoHash;
    FTrackers := FMagnet.Trackers;
    FDestPath := TPath.Combine(FDestDir, FMagnet.DisplayName);
    LogLine(Format('magnet：info_hash=%s，%d 个 tracker，需要先取元数据',
      [ToHex(FInfoHash), Length(FTrackers)]));
    Exit;
  end;

  if not FileExists(FSource) then
    raise Exception.Create('种子文件不存在：' + FSource);
  Data := TFile.ReadAllBytes(FSource);
  FInfo := ParseTorrent(Data);
  FInfoHash := FInfo.InfoHash;
  FTrackers := FInfo.Trackers;
  if Length(FTrackers) = 0 then
    LogLine('种子没有 tracker，稍后用 DHT 找 peer');
  LogLine(Format('种子：%s，%d 字节，%d 块，%d 个 tracker',
    [FInfo.Name, FInfo.TotalLength, FInfo.PieceCount, Length(FTrackers)]));
end;

{ magnet：连 peer，用 ut_metadata 扩展把 info 字典拉下来 }
procedure TBTDownload.FetchMetadata;
var
  Answer: TTrackerAnswer;
  I: Integer;

  function TryPeer(const AHost: string; APort: Word): Boolean;
  var
    S: TSocket;
    Hs, Reserved, Msg, Payload, Data, Meta, Got: TBytes;
    Len: Int64;
    UtId, MetaSize, PieceCount, P, Consumed: Integer;
    Attempt: Integer;
    Root: TBValue;
    Head: TBValue;
    M: TBValue;
    Ha: THashSHA1;
  begin
    Result := False;
    S := INVALID_SOCKET;
    Meta := nil;
    try
      S := BTConnect(AHost, APort, PEER_TIMEOUT_MS);
      SetLength(Reserved, 8);
      Reserved[5] := $10;
      Hs := ConcatBytes([TBytes.Create(19), BytesOfText('BitTorrent protocol'),
        Reserved, FInfoHash, FPeerId]);
      if not BTSendAll(S, Hs) then
        Exit;
      SetLength(Hs, 68);
      if not BTRecvExact(S, Hs, 0, 68) then
        Exit;

      // 我们的扩展握手：{m:{ut_metadata:1}}
      Payload := BytesOfText('d1:md11:ut_metadatai1eee');
      Msg := ConcatBytes([U32(2 + Length(Payload)), TBytes.Create($14),
        TBytes.Create(0), Payload]);
      if not BTSendAll(S, Msg) then
        Exit;

      UtId := 0;
      MetaSize := 0;
      for Attempt := 0 to 30 do
      begin
        SetLength(Msg, 4);
        if not BTRecvExact(S, Msg, 0, 4) then
          Exit;
        Len := ReadU32(Msg, 0);
        if Len = 0 then
          Continue;
        if (Len < 1) or (Len > 1024 * 1024) then
          Exit;
        SetLength(Msg, Len);
        if not BTRecvExact(S, Msg, 0, Len) then
          Exit;
        if (Msg[0] = $14) and (Length(Msg) >= 2) and (Msg[1] = 0) then
        begin
          try
            Root := BencParse(Copy(Msg, 2, Length(Msg) - 2));
          except
            Root := nil;
          end;
          if Root <> nil then
          try
            M := Root.Get('m');
            if (M <> nil) and (M.Kind = bvDict) then
              UtId := Integer(M.GetInt('ut_metadata', 0));
            MetaSize := Integer(Root.GetInt('metadata_size', 0));
          finally
            Root.Free;
          end;
          if (UtId > 0) and (MetaSize > 0) then
            Break;
        end;
      end;

      if (UtId = 0) or (MetaSize <= 0) then
      begin
        LogLine(Format('peer %s:%d 不支持 ut_metadata', [AHost, APort]));
        Exit;
      end;

      LogLine(Format('peer %s:%d 有元数据 %d 字节', [AHost, APort, MetaSize]));
      PieceCount := (MetaSize + METADATA_PIECE - 1) div METADATA_PIECE;
      SetLength(Meta, MetaSize);
      SetLength(Got, PieceCount);

      for P := 0 to PieceCount - 1 do
      begin
        Payload := ConcatBytes([TBytes.Create(0),
          BytesOfText('d8:msg_typei0e5:piecei' + IntToStr(P) + 'ee')]);
        Msg := ConcatBytes([U32(2 + Length(Payload)), TBytes.Create($14),
          TBytes.Create(UtId), Payload]);
        if not BTSendAll(S, Msg) then
          Exit;

        for Attempt := 0 to 50 do
        begin
          SetLength(Msg, 4);
          if not BTRecvExact(S, Msg, 0, 4) then
            Exit;
          Len := ReadU32(Msg, 0);
          if Len = 0 then
            Continue;
          SetLength(Msg, Len);
          if not BTRecvExact(S, Msg, 0, Len) then
            Exit;
          if (Msg[0] = $14) and (Length(Msg) > 2) and (Msg[1] = UtId) then
          begin
            // 头部是一个 bencode 字典，之后紧跟原始元数据：
            // 用 BencParseAt 正确算出字典长度，不能靠找 'e'（数字里也有 e）
            Head := BencParseAt(Msg, 2, Consumed);
            try
              if (Head = nil) or (Head.Kind <> bvDict) then
                Exit;
              Data := Copy(Msg, 2 + Consumed, Length(Msg) - (2 + Consumed));
            finally
              Head.Free;
            end;
            Got[P] := 1;
            if Length(Data) > MetaSize - P * METADATA_PIECE then
              SetLength(Data, MetaSize - P * METADATA_PIECE);
            if Length(Data) > 0 then
              Move(Data[0], Meta[P * METADATA_PIECE], Length(Data));
            Break;
          end;
        end;
        if Got[P] = 0 then
          Exit;   // 没拿到这一片，换一个 peer
      end;

      Ha := THashSHA1.Create;
      Ha.Update(Meta);
      if ToHex(Ha.HashAsBytes) <> ToHex(FInfoHash) then
      begin
        LogLine('peer 给的元数据校验失败');
        Exit;
      end;

      Data := ConcatBytes([BytesOfText('d4:info'), Meta, BytesOfText('e')]);
      FInfo := ParseTorrent(Data);
      FDestPath := TPath.Combine(FDestDir, FInfo.Name);
      LogLine(Format('元数据到手：%s，%d 字节，%d 块',
        [FInfo.Name, FInfo.TotalLength, FInfo.PieceCount]));
      Result := True;
    except
      on E: Exception do
        LogLine(Format('从 peer %s:%d 取元数据失败：%s', [AHost, APort, E.Message]));
    end;
    BTClose(S);
  end;

begin
  LogLine('先向 tracker 问 peer');
  Answer.Ok := False;
  for I := 0 to High(FTrackers) do
  begin
    Answer := MDM.Tracker.Announce(FTrackers[I], FInfoHash, 6881, 0, 0, 0,
      FPeerId, 'started');
    if Answer.Ok then
      Break;
  end;
  if (not Answer.Ok) or (Length(Answer.Peers) = 0) then
  begin
    LogLine('tracker 没给 peer，改用 DHT 找元数据来源');
    Answer.Peers := FindPeersViaDht(FInfoHash);
    if Length(Answer.Peers) = 0 then
      raise Exception.Create('tracker 和 DHT 都没找到 peer（拿不到元数据）');
  end;

  for I := 0 to High(Answer.Peers) do
    if TryPeer(Answer.Peers[I].Host, Answer.Peers[I].Port) then
      Exit;
  raise Exception.Create('没有 peer 能提供元数据');
end;

procedure TBTDownload.OpenDestination;
var
  I: Integer;
  Path: string;
  CanResume: Boolean;
begin
  if FInfo = nil then
    Exit;
  TDirectory.CreateDirectory(FDestDir);
  FStatePath := StateFilePath;
  CanResume := FileExists(FStatePath);

  SetLength(FFiles, Length(FInfo.Files));
  SetLength(FHandles, Length(FInfo.Files));
  for I := 0 to High(FInfo.Files) do
  begin
    if FInfo.IsSingleFile then
      Path := TPath.Combine(FDestDir, TPath.GetFileName(FInfo.Files[I].Path))
    else
      Path := TPath.Combine(FDestDir, FInfo.Files[I].Path);
    FFiles[I] := Path;
    TDirectory.CreateDirectory(ExtractFileDir(Path));
    // 有用的旧文件就打开（不截断），否则新建
    if CanResume and FileExists(Path) and (FileLenOf(Path) = FInfo.Files[I].Length) then
      FHandles[I] := CreateFile(PChar(Path), GENERIC_READ or GENERIC_WRITE,
        FILE_SHARE_READ, nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0)
    else
      FHandles[I] := CreateFile(PChar(Path), GENERIC_READ or GENERIC_WRITE,
        FILE_SHARE_READ, nil, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
    if FHandles[I] = INVALID_HANDLE_VALUE then
      raise Exception.Create('无法创建文件：' + Path);
    if FInfo.Files[I].Length > 0 then
    begin
      SetFilePointerEx(FHandles[I], FInfo.Files[I].Length, nil, FILE_BEGIN);
      SetEndOfFile(FHandles[I]);
    end;
  end;

  if FInfo.IsSingleFile then
    FDestPath := FFiles[0]
  else
    FDestPath := TPath.Combine(FDestDir, FInfo.Name);

  SetLength(FPieces, FInfo.PieceCount);
  for I := 0 to High(FPieces) do
    FPieces[I].Owner := 0;
  FBytes := 0;

  if CanResume then
    LoadResume;

  LogLine(Format('建好 %d 个文件，共 %d 字节', [Length(FFiles), FInfo.TotalLength]));
end;

procedure TBTDownload.CloseDestination;
var
  I: Integer;
begin
  for I := 0 to High(FHandles) do
    if (FHandles[I] <> 0) and (FHandles[I] <> INVALID_HANDLE_VALUE) then
    begin
      FlushFileBuffers(FHandles[I]);
      CloseHandle(FHandles[I]);
      FHandles[I] := INVALID_HANDLE_VALUE;
    end;
  FHandles := nil;
end;

{ 把一段数据按文件边界切开写进去（一个块可能横跨两个文件） }
procedure TBTDownload.WriteAt(Pos: Int64; const Data: TBytes);
var
  I: Integer;
  FileStart, FileEnd, Rel, Take: Int64;
  Written: DWORD;
  OffsetInData: Integer;
begin
  OffsetInData := 0;
  for I := 0 to High(FInfo.Files) do
  begin
    if OffsetInData >= Length(Data) then
      Break;
    FileStart := FInfo.Files[I].Offset;
    FileEnd := FileStart + FInfo.Files[I].Length;
    if (Pos + OffsetInData >= FileEnd) or (Pos + Length(Data) <= FileStart) then
      Continue;

    Rel := Pos + OffsetInData - FileStart;
    if Rel < 0 then
      Rel := 0;
    Take := Min(FileEnd - FileStart - Rel, Length(Data) - OffsetInData);
    if Take <= 0 then
      Continue;

    FLock.Enter;
    try
      if not SetFilePointerEx(FHandles[I], Rel, nil, FILE_BEGIN) then
        raise Exception.Create('定位写位置失败');
      if not WriteFile(FHandles[I], Data[OffsetInData], DWORD(Take), Written, nil) then
        raise Exception.Create('写入文件失败');
    finally
      FLock.Leave;
    end;
    Inc(OffsetInData, Take);
  end;
end;

{ ---------------- 分块调度 ---------------- }

function TBTDownload.ClaimPiece(AWorker: Integer; out APiece, ABlockCount: Integer): Boolean;
var
  I, Size: Integer;
begin
  Result := False;
  APiece := -1;
  ABlockCount := 0;
  FLock.Enter;
  try
    for I := 0 to High(FPieces) do
      if FPieces[I].Owner = 0 then
      begin
        Size := Integer(FInfo.PieceSize(I));
        APiece := I;
        ABlockCount := (Size + BLOCK_SIZE - 1) div BLOCK_SIZE;
        FPieces[I].Owner := AWorker + 1;
        SetLength(FPieces[I].Buffer, Size);
        SetLength(FPieces[I].BlocksGot, ABlockCount);
        SetLength(FPieces[I].BlocksAsked, ABlockCount);
        FPieces[I].BlockCount := ABlockCount;
        FPieces[I].GotCount := 0;
        Inc(FPieces[I].Tries);
        Result := True;
        Exit;
      end;
  finally
    FLock.Leave;
  end;
end;

procedure TBTDownload.ReleasePiece(APiece, AWorker: Integer);
begin
  FLock.Enter;
  try
    if (APiece >= 0) and (APiece < Length(FPieces)) and
       (FPieces[APiece].Owner = AWorker + 1) then
    begin
      FPieces[APiece].Owner := 0;
      FPieces[APiece].Buffer := nil;
      FPieces[APiece].BlocksGot := nil;
      FPieces[APiece].BlocksAsked := nil;
    end;
  finally
    FLock.Leave;
  end;
  SaveResume(False);
end;

function TBTDownload.OwnedBy(APiece, AWorker: Integer): Boolean;
begin
  FLock.Enter;
  try
    Result := (APiece >= 0) and (APiece < Length(FPieces)) and
      (FPieces[APiece].Owner = AWorker + 1);
  finally
    FLock.Leave;
  end;
end;

function TBTDownload.PieceSizeOf(APiece: Integer): Integer;
begin
  if (APiece >= 0) and (FInfo <> nil) then
    Result := Integer(FInfo.PieceSize(APiece))
  else
    Result := 0;
end;

function TBTDownload.NextUnaskedBlock(APiece: Integer): Integer;
var
  I: Integer;
begin
  Result := -1;
  FLock.Enter;
  try
    if (APiece < 0) or (APiece >= Length(FPieces)) then
      Exit;
    for I := 0 to FPieces[APiece].BlockCount - 1 do
      if FPieces[APiece].BlocksAsked[I] = 0 then
      begin
        FPieces[APiece].BlocksAsked[I] := 1;
        Exit(I);
      end;
  finally
    FLock.Leave;
  end;
end;

procedure TBTDownload.StoreBlock(APiece, ABlockBegin: Integer; const Data: TBytes);
var
  BlockIdx: Integer;
begin
  BlockIdx := ABlockBegin div BLOCK_SIZE;
  FLock.Enter;
  try
    if (APiece < 0) or (APiece >= Length(FPieces)) then
      Exit;
    if (BlockIdx < 0) or (BlockIdx >= FPieces[APiece].BlockCount) then
      Exit;
    if (Length(Data) = 0) or (ABlockBegin + Length(Data) > Length(FPieces[APiece].Buffer)) then
      Exit;
    if FPieces[APiece].BlocksGot[BlockIdx] = 0 then
    begin
      Move(Data[0], FPieces[APiece].Buffer[ABlockBegin], Length(Data));
      FPieces[APiece].BlocksGot[BlockIdx] := 1;
      Inc(FPieces[APiece].GotCount);
    end;
  finally
    FLock.Leave;
  end;
end;

function TBTDownload.PieceComplete(APiece: Integer): Boolean;
begin
  FLock.Enter;
  try
    Result := (APiece >= 0) and (APiece < Length(FPieces)) and
      (FPieces[APiece].GotCount = FPieces[APiece].BlockCount);
  finally
    FLock.Leave;
  end;
end;

function TBTDownload.VerifyAndCommit(APiece: Integer): Boolean;
var
  H: THashSHA1;
  Expected, Actual, Buf: TBytes;
  Pos: Int64;
begin
  Result := False;
  Buf := nil;
  Expected := nil;
  FLock.Enter;
  try
    if (APiece < 0) or (APiece >= Length(FPieces)) then
      Exit;
    Buf := Copy(FPieces[APiece].Buffer, 0, Length(FPieces[APiece].Buffer));
    Expected := FInfo.PieceHash(APiece);
    Pos := Int64(APiece) * FInfo.PieceLength;
  finally
    FLock.Leave;
  end;

  H := THashSHA1.Create;
  H.Update(Buf);
  Actual := H.HashAsBytes;
  if ToHex(Actual) <> ToHex(Expected) then
  begin
    LogLine(Format('块 #%d 校验失败', [APiece]));
    Exit;
  end;

  WriteAt(Pos, Buf);
  Result := True;
end;

procedure TBTDownload.MarkDone(APiece: Integer);
begin
  FLock.Enter;
  try
    if (APiece >= 0) and (APiece < Length(FPieces)) then
    begin
      Inc(FBytes, Length(FPieces[APiece].Buffer));
      FPieces[APiece].Owner := -1;
      FPieces[APiece].Buffer := nil;
      FPieces[APiece].BlocksGot := nil;
      FPieces[APiece].BlocksAsked := nil;
    end;
  finally
    FLock.Leave;
  end;
  SaveResume(False);
end;

function TBTDownload.DoneCount: Integer;
var
  I: Integer;
begin
  Result := 0;
  FLock.Enter;
  try
    for I := 0 to High(FPieces) do
      if FPieces[I].Owner = -1 then
        Inc(Result);
  finally
    FLock.Leave;
  end;
end;

function TBTDownload.AllPiecesDone: Boolean;
begin
  Result := (FInfo <> nil) and (Length(FPieces) > 0) and
    (DoneCount = Length(FPieces));
end;

procedure TBTDownload.StartWorkers(const APeers: TArray<TPeerAddr>);
var
  I, N: Integer;
begin
  N := FOpt.MaxConnections;
  if N < 1 then
    N := 4;
  if N > Length(APeers) then
    N := Length(APeers);

  FWorkers := TObjectList<TBTWorker>.Create(True);
  for I := 0 to N - 1 do
    FWorkers.Add(TBTWorker.Create(Self, I, APeers[I].Host, APeers[I].Port));
  for I := 0 to FWorkers.Count - 1 do
    FWorkers[I].Start;
  LogLine(Format('启动 %d 条 peer 连接', [FWorkers.Count]));
end;

procedure TBTDownload.FinishDownload;
begin
  CloseDestination;
  SetState(dsCompleted);
  DeleteResume;   // 先删，别等 peer 线程慢慢退出

  LogLine(Format('完成：%s（%d 块，%d 字节）', [FDestPath, Length(FPieces), FBytes]));
end;

{ 重新找 peer。注意：纯 magnet（没有 tracker）时 FTrackers 是空的，
  以前这里直接写 FTrackers[0] 会访问违例，界面上就表现为「下载失败」。 }
function TBTDownload.FindPeersAgain: TArray<TPeerAddr>;
var
  Answer: TTrackerAnswer;
  I: Integer;
begin
  Result := nil;
  for I := 0 to High(FTrackers) do
  begin
    Answer := MDM.Tracker.Announce(FTrackers[I], FInfoHash, 6881, 0, FBytes,
      FInfo.TotalLength - FBytes, FPeerId, '');
    if Answer.Ok and (Length(Answer.Peers) > 0) then
    begin
      LogLine(Format('重新 announce 拿到 %d 个 peer', [Length(Answer.Peers)]));
      Exit(Answer.Peers);
    end;
  end;
  if Length(Result) = 0 then
  begin
    LogLine('没有 tracker 可用，重新走 DHT');
    Result := FindPeersViaDht(FInfoHash);
  end;
end;

{ 用 DHT 找 peer。FOpt.DhtNodes 里可以指定 bootstrap（测试用），否则用公共节点。 }
function TBTDownload.FindPeersViaDht(const AInfoHash: TBytes): TArray<TPeerAddr>;
var
  Dht: TDht;
  Crawled: Integer;
  Hosts: TArray<string>;
  Ports: TArray<Word>;
  Parts: TArray<string>;
  I, P: Integer;
  Spec, Host: string;
  Port: Word;
begin
  Result := nil;
  Hosts := nil;
  Ports := nil;

  if Trim(FOpt.DhtNodes) <> '' then
  begin
    Parts := Trim(FOpt.DhtNodes).Split([';']);
    for I := 0 to High(Parts) do
    begin
      Spec := Trim(Parts[I]);
      if Spec = '' then
        Continue;
      P := Spec.LastIndexOf(':');
      if P > 0 then
      begin
        Host := Copy(Spec, 1, P);
        Port := Word(StrToIntDef(Copy(Spec, P + 2, MaxInt), DHT_BOOTSTRAP_PORT));
      end
      else
      begin
        Host := Spec;
        Port := DHT_BOOTSTRAP_PORT;
      end;
      SetLength(Hosts, Length(Hosts) + 1);
      SetLength(Ports, Length(Ports) + 1);
      Hosts[High(Hosts)] := Host;
      Ports[High(Ports)] := Port;
    end;
  end
  else
  begin
    SetLength(Hosts, Length(DHT_BOOTSTRAP_HOSTS));
    SetLength(Ports, Length(DHT_BOOTSTRAP_HOSTS));
    for I := 0 to High(DHT_BOOTSTRAP_HOSTS) do
    begin
      Hosts[I] := DHT_BOOTSTRAP_HOSTS[I];
      Ports[I] := DHT_BOOTSTRAP_PORT;
    end;
  end;

  if Length(Hosts) = 0 then
    Exit;

  Dht := TDht.Create;
  try
    LogLine(Format('DHT：向 %d 个 bootstrap 节点查询', [Length(Hosts)]));
    // 同一端口的情况下一次 bootstrap；端口不同就逐个来
    if Length(Ports) = 1 then
      Dht.Bootstrap(Hosts, Ports[0], 8000)
    else
      for I := 0 to High(Hosts) do
        Dht.Bootstrap([Hosts[I]], Ports[I], 2000);

    // 只 bootstrap 一次通常只有几个节点，爬几轮把表滚大再查
    Crawled := Dht.Crawl(6000, 60);
    LogLine(Format('DHT：bootstrap 后 %d 个节点，爬完 %d 个（回复 %d 条）',
      [Dht.NodeCount, Crawled, Dht.ReplyCount]));
    Result := Dht.GetPeers(AInfoHash, 20000, 6);
    LogLine(Format('DHT：找到 %d 个 peer', [Length(Result)]));
  finally
    Dht.Free;
  end;
end;
{ ---------------- 断点续传 ---------------- }

function TBTDownload.StateFilePath: string;
begin
  Result := TPath.Combine(FDestDir, ToHex(FInfoHash) + '.mdm.bt.json');
end;

{ 读回已完成的块。文件长度或 info_hash 对不上就当作没有断点。 }
procedure TBTDownload.LoadResume;
var
  Obj: TJSONObject;
  Hex: string;
  I, N: Integer;
begin
  FResumed := False;
  try
    Obj := TJSONObject.ParseJSONValue(TFile.ReadAllText(FStatePath)) as TJSONObject;
  except
    Obj := nil;
  end;
  if Obj = nil then
  begin
    LogLine('断点文件读不了，从头开始');
    Exit;
  end;
  try
    if not SameText(Obj.GetValue<string>('info_hash'), ToHex(FInfoHash)) then
    begin
      LogLine('断点文件属于别的种子，忽略');
      DeleteResume;
      Exit;
    end;
    if Obj.GetValue<Int64>('size') <> FInfo.TotalLength then
    begin
      LogLine('断点文件的大小对不上，忽略');
      DeleteResume;
      Exit;
    end;
    Hex := Obj.GetValue<string>('done');
    N := 0;
    for I := 0 to High(FPieces) do
      if (I < Length(Hex)) and (Hex[I + 1] = '1') then
      begin
        FPieces[I].Owner := -1;      // -1 = 已完成
        Inc(FBytes, FInfo.PieceSize(I));
        Inc(N);
      end;
    FResumed := N > 0;
    if FResumed then
      LogLine(Format('接着上次继续：已完成 %d / %d 块（%s）',
        [N, Length(FPieces), FormatBytes(FBytes)]))
    else
      LogLine('断点文件里没有已完成的块');
  finally
    Obj.Free;
  end;
end;

procedure TBTDownload.SaveResume(AForce: Boolean);
var
  Obj: TJSONObject;
  Hex: TCharArray;
  I: Integer;
  Txt, Tmp: string;
  Data: TBytes;
begin
  if (FInfo = nil) or (Length(FPieces) = 0) then
    Exit;
  // 已经完成就别再写了：收尾时刚把断点文件删掉，
  // 万一最后一个 peer 线程这时才 MarkDone，会把文件又建回来。
  FLock.Enter;
  try
    if FState = dsCompleted then
      Exit;
  finally
    FLock.Leave;
  end;
  if (not AForce) and (GetTickCount64 - FSaveTick < 2000) then
    Exit;
  FSaveTick := GetTickCount64;

  // 每块一个字符：'1' 已完成，'0' 没完成（简单、可读，块数再大也不占什么地方）
  SetLength(Hex, Length(FPieces));
  for I := 0 to High(Hex) do
    Hex[I] := '0';
  for I := 0 to High(FPieces) do
    if FPieces[I].Owner = -1 then
      Hex[I] := '1';

  Obj := TJSONObject.Create;
  try
    Obj.AddPair('version', TJSONNumber.Create(1));
    Obj.AddPair('info_hash', ToHex(FInfoHash));
    Obj.AddPair('name', FInfo.Name);
    Obj.AddPair('size', TJSONNumber.Create(FInfo.TotalLength));
    Obj.AddPair('piece_length', TJSONNumber.Create(FInfo.PieceLength));
    Obj.AddPair('piece_count', TJSONNumber.Create(Length(FPieces)));
    Obj.AddPair('done', TJSONString.Create(string(Hex)));
    Txt := Obj.Format(2);
  finally
    Obj.Free;
  end;

  try
    Data := TEncoding.UTF8.GetBytes(Txt);
    Tmp := FStatePath + '.tmp';
    try
      TFile.WriteAllBytes(Tmp, Data);
      if FileExists(FStatePath) then
        TFile.Delete(FStatePath);
      TFile.Move(Tmp, FStatePath);
    except
      TFile.WriteAllBytes(FStatePath, Data);   // 杀毒/同步盘占用时直接覆盖
    end;
  except
    on E: Exception do
      LogLine('存断点失败：' + FStatePath + '：' + E.Message);
  end;
end;

procedure TBTDownload.DeleteResume;
begin
  if FileExists(FStatePath) then
  try
    TFile.Delete(FStatePath);
  except
    // 删不掉就留着，下次 LoadResume 会按 info_hash 判断
  end;
end;
{ ---------------- 对外快照 ---------------- }

function TBTDownload.SegmentCount: Integer;
begin
  Result := Length(FPieces);
end;

function TBTDownload.SegmentViews: TArray<TSegmentView>;
var
  I: Integer;
  Span, Filled: Int64;
begin
  SetLength(Result, Length(FPieces));
  FLock.Enter;
  try
    for I := 0 to High(FPieces) do
    begin
      Result[I].StartPos := Int64(I) * FInfo.PieceLength;
      Result[I].EndPos := Result[I].StartPos + FInfo.PieceSize(I);
      Span := Result[I].EndPos - Result[I].StartPos;
      if FPieces[I].Owner = -1 then
        Filled := Span
      else if FPieces[I].Owner > 0 then
        Filled := Span * FPieces[I].GotCount div Max(1, FPieces[I].BlockCount)
      else
        Filled := 0;
      Result[I].Cursor := Result[I].StartPos + Filled;
      if FPieces[I].Owner > 0 then
        Result[I].Worker := FPieces[I].Owner - 1
      else
        Result[I].Worker := -1;
    end;
  finally
    FLock.Leave;
  end;
end;

function TBTDownload.SegmentReport: string;
var
  I, Limit: Integer;
  V: TArray<TSegmentView>;
  Lines: TStringList;
begin
  V := SegmentViews;
  Lines := TStringList.Create;
  try
    if FInfo <> nil then
      Lines.Add(Format('  共 %d 块，每块 %s', [Length(V), FormatBytes(FInfo.PieceLength)]));
    Limit := Min(Length(V) - 1, 49);
    for I := 0 to Limit do
      Lines.Add(Format('  #%-3d %s – %s   已写 %s', [I + 1,
        FormatBytes(V[I].StartPos), FormatBytes(V[I].EndPos),
        FormatBytes(V[I].Cursor - V[I].StartPos)]));
    if Length(V) > Limit + 1 then
      Lines.Add(Format('  …… 还有 %d 块', [Length(V) - Limit - 1]));
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
end;

function TBTDownload.Snapshot: TDownloadSnapshot;
begin
  FLock.Enter;
  try
    Result.State := FState;
    Result.Size := 0;
    if FInfo <> nil then
      Result.Size := FInfo.TotalLength;
    Result.Downloaded := FBytes;
    Result.Speed := FSpeed;
    Result.Ranges := rsYes;
    Result.FinalUrl := FSource;
    Result.DestPath := FDestPath;
    if FDestPath <> '' then
      Result.FileName := ExtractFileName(FDestPath)
    else
      Result.FileName := FSource;
    Result.ErrorText := FError;
    Result.StartedAt := FStartedAt;
    Result.FinishedAt := FFinishedAt;
    Result.SecondsLeft := -1;
    if (Result.Size > 0) and (FSpeed > 0) then
      Result.SecondsLeft := (Result.Size - FBytes) div FSpeed;

    SetLength(Result.Conns, 0);
    Result.ActiveConnections := FPeers;
    if FPeers > 0 then
    begin
      SetLength(Result.Conns, 1);
      Result.Conns[0].Index := 0;
      Result.Conns[0].Phase := cpReceiving;
      Result.Conns[0].Downloaded := FBytes;
      Result.Conns[0].Status := Format('%d 个 peer', [FPeers]);
    end;
  finally
    FLock.Leave;
  end;
end;

end.
