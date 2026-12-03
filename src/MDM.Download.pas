unit MDM.Download;
{ 一个下载任务：探测、并发连接、按偏移直接写入 .part 文件、进度、断点续传。
  移植自 Rust 版 crates/engine/src/download.rs 的主干（去掉了 FTP、代理脚本、
  站点专用解析、速度限制、主机连接数学习等扩展功能）。

  流程：
   1. 探测：GET + Range: bytes=0-0
        - 206 → 支持分段，从 Content-Range 得到总大小
        - 200 → 不支持分段（按 Content-Length 得到大小；没有就单连接流式写入）
   2. 续传时探测请求带 If-Range；服务器回 200 说明文件已变，续传作废。
   3. 分段规划器把文件切成若干段，每条连接按 Range 取一段，
      写盘前 Claim、写完 Commit；空闲连接把最大段对半切开继续干。
   4. 每 2 秒：FlushFileBuffers → 分段表原子写入 <文件>.mdm.json。
   5. 全部完成：校验大小，重命名 .mdm.part 为最终文件，删除状态文件。

  线程模型：1 个监督线程 + N 个连接线程。对外只暴露 Snapshot（加锁拷贝），
  界面线程轮询即可，没有跨线程回调。 }


interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Math,
  System.Generics.Collections, System.IOUtils,
  Winapi.Windows, Winapi.WinHTTP, MDM.Types, MDM.Planner, MDM.Http, MDM.State, MDM.Naming,
  MDM.Url, MDM.Format, MDM.Lang;

type
  TDownload = class;

  TWorkerThread = class(TThread)
  private
    FOwner: TDownload;
    FIndex: Integer;
    FClient: THttpClient;
    FPhase: TConnPhase;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TDownload; AIndex: Integer);
    property Index: Integer read FIndex;
  end;

  TSupervisorThread = class(TThread)
  private
    FOwner: TDownload;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TDownload);
  end;

  TDownload = class
  private
    FLock: TCriticalSection;
    FOpt: TDownloadOptions;
    FUrl: string;
    FDestDir: string;
    FWantName: string;
    FDestPath: string;
    FPartPath: string;
    FStatePath: string;
    FCancel: Integer;
    FTermFlag: Integer;
    FPendingStart: Integer;  // 收尾期间被要求「再开始」
    FBusy: Integer;
    FState: TDownloadState;
    FPlanner: TPlanner;
    FSize: Int64;
    FRanges: TRangeSupport;
    FFinalUrl: string;
    FValidators: TValidators;
    FContentType: string;
    FLastModified: string;
    FFile: THandle;
    FBytes: Int64;
    FSpeed: Int64;
    FSpeedBytes: Int64;
    FSpeedTick: UInt64;
    FError: string;
    FErrorFatal: Boolean;
    FStreamDone: Boolean;
    FConns: TArray<TConnSnapshot>;
    FWorkers: TObjectList<TWorkerThread>;
    FSupervisor: TSupervisorThread;
    FStartedAt: TDateTime;
    FFinishedAt: TDateTime;
    FSingleStream: Boolean;
    FLastSaveTick: UInt64;
    FLog: TStringList;
    FStage: string;  // 调试：监督线程当前在做什么
    FIterations: Int64;
    FWorkersDone: Integer;   // 已退出的连接线程数
    FWorkersCount: Integer;  // 本次启动的连接线程数

    function GetCancelled: Boolean;
    function Halted: Boolean;
    procedure PrepareRun;
    function TakePendingStart: Boolean;
    procedure SetCancelled;
    procedure SetState(AState: TDownloadState);
    procedure SetError(const AMsg: string; AFatal: Boolean);
    procedure LogLine(const S: string);

    function PlannerAssign(W: Integer; var AfterPos: Int64; out A: TAssignment): Boolean;
    function PlannerClaim(W: Integer; Pos, Len: Int64): TClaim;
    function PlannerCommit(W: Integer; Upto: Int64): Int64;
    procedure PlannerRelease(W: Integer);
    function PlannerComplete: Boolean;
    function PlannerDownloaded: Int64;

    procedure InitConnSlots(Count: Integer);
    procedure SetConnPhase(W: Integer; APhase: TConnPhase; const AStatus: string);
    procedure AddConnBytes(W: Integer; N: Int64);
    function ConnBytes(W: Integer): Int64;

    procedure OpenPartFile;
    procedure ClosePartFile;
    procedure WriteBytes(Pos: Int64; const Buf; Len: Integer);
    function ReadDisk(Pos: Int64; Len: Integer): TBytes;
    procedure SaveStateNow;

    procedure SupervisorRun;
    procedure Prepare;
    procedure ProbeServer(const AUrl: string; WithIfRange: Boolean;
      out Resp: THttpResponse; out AClient: THttpClient);
    procedure ApplyProbe(const Resp: THttpResponse);
    function TryLoadResume: Boolean;
    procedure StartWorkers;
    procedure WorkerRun(W: TWorkerThread);
    function ReceiveSegment(W: TWorkerThread; const A: TAssignment;
      out SegEnd: Int64): Boolean;
    procedure StreamWhole(W: TWorkerThread);
    procedure CheckRangeAnswer(const Resp: THttpResponse; AskFrom: Int64);
    procedure FinishDownload;
    function RetryDelayMs(Failures: Integer): Integer;
    procedure SleepInterruptible(AMs: Integer);

  public
    constructor Create(const AUrl, ADestDir, AFileName: string;
      const AOpt: TDownloadOptions);
    destructor Destroy; override;

    procedure Start;
    procedure Pause;
    procedure StopNow;
    function WaitForIdle(ATimeoutMs: Integer): Boolean;
    function IsBusy: Boolean;

    function Snapshot: TDownloadSnapshot;
    function LogText: string;
    { 当前分了多少段、每段的区间与进度。用来直观看到「分了几块」 }
    function SegmentCount: Integer;
    function SegmentViews: TArray<TSegmentView>;
    function SegmentReport: string;
    { 调试用：状态、分段表、每条连接线程是否已结束 }
    function Diagnostics: string;

    property Url: string read FUrl;
    property DestPath: string read FDestPath;
    property Options: TDownloadOptions read FOpt write FOpt;
  end;

implementation

const
  MAX_RETRY_DELAY_MS = 30000;

function NowMs: UInt64;
begin
  Result := GetTickCount64;
end;

function IsFatalKind(Kind: TErrorKind): Boolean;
begin
  Result := Kind in [ekFileChanged, ekBadRange, ekBadUrl, ekDisk, ekCancelled, ekNoRanges];
end;

function StatusIsRetryable(Code: Integer): Boolean;
begin
  Result := (Code = 408) or (Code = 425) or (Code = 429) or (Code >= 500);
end;

function IsStrongEtag(const S: string): Boolean;
begin
  Result := (Length(S) >= 2) and (S[1] = '"') and (S[Length(S)] = '"') and
    (Pos('"', Copy(S, 2, Length(S) - 2)) = 0);
end;

function HttpDateToLocalFileTime(const S: string; out FT: TFileTime): Boolean;
var
  ST: TSystemTime;
  Tmp: TFileTime;
begin
  Result := False;
  if S = '' then
    Exit;
  if not WinHttpTimeToSystemTime(PChar(S), ST) then
    Exit;
  if not SystemTimeToFileTime(ST, Tmp) then
    Exit;
  // SystemTimeToFileTime 给出 UTC，SetFileTime 需要本地时间
  if not FileTimeToLocalFileTime(Tmp, FT) then
    FT := Tmp;
  Result := True;
end;

{ TWorkerThread }

constructor TWorkerThread.Create(AOwner: TDownload; AIndex: Integer);
begin
  inherited Create(True);
  FOwner := AOwner;
  FIndex := AIndex;
  FPhase := cpIdle;
  FreeOnTerminate := False;
end;

procedure TWorkerThread.Execute;
begin
  try
    FClient := THttpClient.Create(FOwner.FOpt.UserAgent,
      FOwner.FOpt.ConnectTimeoutMs, FOwner.FOpt.ReceiveTimeoutMs);
    try
      FOwner.WorkerRun(Self);
    finally
      FreeAndNil(FClient);
      TInterlocked.Increment(FOwner.FWorkersDone);
    end;
  except
    on E: Exception do
      FOwner.SetError(E.Message, True);
  end;
end;

{ TSupervisorThread }

constructor TSupervisorThread.Create(AOwner: TDownload);
begin
  inherited Create(True);
  FOwner := AOwner;
  FreeOnTerminate := False;
end;

procedure TSupervisorThread.Execute;
var
  Again: Boolean;
begin
  TInterlocked.Exchange(FOwner.FBusy, 1);
  try
    repeat
      FOwner.SupervisorRun;
      // 收尾期间用户又点了「开始」：复位状态后再跑一轮（就是续传）
      Again := FOwner.TakePendingStart;
      if Again then
        FOwner.PrepareRun;
    until not Again;
  finally
    TInterlocked.Exchange(FOwner.FBusy, 0);
  end;
end;

{ TDownload }

constructor TDownload.Create(const AUrl, ADestDir, AFileName: string;
  const AOpt: TDownloadOptions);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FOpt := AOpt;
  FUrl := Trim(AUrl);
  FSize := -1;
  FRanges := rsUnknown;
  FFile := THandle(INVALID_HANDLE_VALUE);
  FState := dsQueued;
  FSingleStream := False;
  FLastSaveTick := 0;
  FLog := TStringList.Create;

  if ADestDir = '' then
    FDestDir := TPath.GetDownloadsPath
  else
    FDestDir := ADestDir;

  // AFileName 里带路径 → 视为完整目标路径（重启后按下载列表恢复时就是这样）
  if (Pos('\', AFileName) > 0) or (Pos('/', AFileName) > 0) or
     (Pos(':', AFileName) > 0) then
  begin
    FDestPath := AFileName;
    FDestDir := ExtractFileDir(FDestPath);
    FWantName := ExtractFileName(FDestPath);
  end
  else
    FWantName := Trim(AFileName);
end;

destructor TDownload.Destroy;
var
  T: UInt64;
begin
  SetCancelled;
  TInterlocked.Exchange(FTermFlag, 1);
  TInterlocked.Exchange(FPendingStart, 0);
  if FSupervisor <> nil then
  begin
    FSupervisor.Terminate;
    T := NowMs;
    while (FBusy <> 0) and (NowMs - T < 30000) do
      Sleep(20);
    if FBusy = 0 then
      FreeAndNil(FSupervisor);
  end;
  ClosePartFile;
  FreeAndNil(FWorkers);
  FreeAndNil(FPlanner);
  FreeAndNil(FLog);
  FLock.Free;
  inherited;
end;

function TDownload.GetCancelled: Boolean;
begin
  Result := TInterlocked.CompareExchange(FCancel, 0, 0) <> 0;
end;

function TDownload.Halted: Boolean;
begin
  Result := GetCancelled or (TInterlocked.CompareExchange(FTermFlag, 0, 0) <> 0);
end;

procedure TDownload.SetCancelled;
begin
  TInterlocked.Exchange(FCancel, 1);
end;

function TDownload.IsBusy: Boolean;
begin
  Result := TInterlocked.CompareExchange(FBusy, 0, 0) <> 0;
end;

procedure TDownload.SetState(AState: TDownloadState);
begin
  FLock.Enter;
  try
    FState := AState;
  finally
    FLock.Leave;
  end;
end;

procedure TDownload.SetError(const AMsg: string; AFatal: Boolean);
begin
  FLock.Enter;
  try
    if FError = '' then
      FError := AMsg;
    if AFatal then
      FErrorFatal := True;
  finally
    FLock.Leave;
  end;
  if AFatal then
    SetCancelled;
  LogLine(Format(L(sLogError), [AMsg]));
end;

procedure TDownload.LogLine(const S: string);
begin
  FLock.Enter;
  try
    if FLog.Count > 200 then
      FLog.Delete(0);
    FLog.Add(FormatDateTime('hh:nn:ss', Now) + '  ' + S);
  finally
    FLock.Leave;
  end;
end;

function TDownload.LogText: string;
begin
  FLock.Enter;
  try
    Result := FLog.Text;
  finally
    FLock.Leave;
  end;
end;

{ --- 规划器封装（所有访问都在 FLock 内） --- }

function TDownload.PlannerAssign(W: Integer; var AfterPos: Int64;
  out A: TAssignment): Boolean;
begin
  FLock.Enter;
  try
    Result := (FPlanner <> nil) and FPlanner.Assign(W, AfterPos, A);
  finally
    FLock.Leave;
  end;
end;

function TDownload.PlannerClaim(W: Integer; Pos, Len: Int64): TClaim;
begin
  FLock.Enter;
  try
    Result := FPlanner.Claim(W, Pos, Len);
  finally
    FLock.Leave;
  end;
end;

function TDownload.PlannerCommit(W: Integer; Upto: Int64): Int64;
var
  SegEnd: Int64;
begin
  Result := -1;
  FLock.Enter;
  try
    if FPlanner.Commit(W, Upto, SegEnd) then
      Result := SegEnd;
  finally
    FLock.Leave;
  end;
end;

procedure TDownload.PlannerRelease(W: Integer);
begin
  FLock.Enter;
  try
    FPlanner.Release(W);
  finally
    FLock.Leave;
  end;
end;

function TDownload.PlannerComplete: Boolean;
begin
  FLock.Enter;
  try
    Result := (FPlanner <> nil) and FPlanner.IsComplete;
  finally
    FLock.Leave;
  end;
end;

function TDownload.PlannerDownloaded: Int64;
begin
  FLock.Enter;
  try
    if FPlanner = nil then
      Result := 0
    else
      Result := FPlanner.Downloaded;
  finally
    FLock.Leave;
  end;
end;

{ --- 连接状态 --- }

procedure TDownload.InitConnSlots(Count: Integer);
var
  I: Integer;
begin
  FLock.Enter;
  try
    SetLength(FConns, Count);
    for I := 0 to Count - 1 do
    begin
      FConns[I].Index := I;
      FConns[I].Phase := cpIdle;
      FConns[I].Downloaded := 0;
      FConns[I].Speed := 0;
      FConns[I].Status := '';
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TDownload.SetConnPhase(W: Integer; APhase: TConnPhase;
  const AStatus: string);
begin
  FLock.Enter;
  try
    if (W >= 0) and (W < Length(FConns)) then
    begin
      FConns[W].Phase := APhase;
      FConns[W].Status := AStatus;
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TDownload.AddConnBytes(W: Integer; N: Int64);
begin
  FLock.Enter;
  try
    if (W >= 0) and (W < Length(FConns)) then
      Inc(FConns[W].Downloaded, N);
    Inc(FBytes, N);
  finally
    FLock.Leave;
  end;
end;

function TDownload.ConnBytes(W: Integer): Int64;
begin
  FLock.Enter;
  try
    if (W >= 0) and (W < Length(FConns)) then
      Result := FConns[W].Downloaded
    else
      Result := 0;
  finally
    FLock.Leave;
  end;
end;

{ --- 文件 --- }

procedure TDownload.OpenPartFile;
begin
  if FFile <> THandle(INVALID_HANDLE_VALUE) then
    Exit;

  FPartPath := PartPath(FDestPath);
  FStatePath := StatePath(FDestPath);

  FFile := CreateFile(PChar(FPartPath), GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_ALWAYS,
    FILE_ATTRIBUTE_NORMAL, 0);
  if FFile = THandle(INVALID_HANDLE_VALUE) then
    raise TDownloadError.CreateFmtKind(ekDisk, L(sErrCreatePart),
      [FPartPath, GetLastError]);

  // 预分配：.part 一开始就是最终大小，后续写入只改内容
  if FSize > 0 then
  begin
    if not SetFilePointerEx(FFile, FSize, nil, FILE_BEGIN) then
      raise TDownloadError.CreateFmtKind(ekDisk, L(sErrSeekPart), [GetLastError]);
    if not SetEndOfFile(FFile) then
      raise TDownloadError.CreateFmtKind(ekDisk, L(sErrPreallocPart), [GetLastError]);
  end;
end;

procedure TDownload.ClosePartFile;
begin
  if FFile <> THandle(INVALID_HANDLE_VALUE) then
  begin
    FlushFileBuffers(FFile);
    CloseHandle(FFile);
    FFile := THandle(INVALID_HANDLE_VALUE);
  end;
end;

procedure TDownload.WriteBytes(Pos: Int64; const Buf; Len: Integer);
var
  P: PByte;
  Left: Integer;
  Written: DWORD;
begin
  if Len <= 0 then
    Exit;
  FLock.Enter;
  try
    if FFile = THandle(INVALID_HANDLE_VALUE) then
      raise TDownloadError.Create(ekDisk, L(sErrPartNotOpen));
    if not SetFilePointerEx(FFile, Pos, nil, FILE_BEGIN) then
      raise TDownloadError.CreateFmtKind(ekDisk, L(sErrSeekWrite), [GetLastError]);
    P := @Buf;
    Left := Len;
    while Left > 0 do
    begin
      if not WriteFile(FFile, P^, DWORD(Left), Written, nil) then
        raise TDownloadError.CreateFmtKind(ekDisk, L(sErrWrite), [GetLastError]);
      if Written = 0 then
        raise TDownloadError.Create(ekDisk, L(sErrWriteZero));
      Inc(P, Written);
      Dec(Left, Integer(Written));
    end;
  finally
    FLock.Leave;
  end;
end;

function TDownload.ReadDisk(Pos: Int64; Len: Integer): TBytes;
var
  Got: DWORD;
begin
  SetLength(Result, Len);
  if Len <= 0 then
    Exit;
  FLock.Enter;
  try
    if FFile = THandle(INVALID_HANDLE_VALUE) then
      raise TDownloadError.Create(ekDisk, L(sErrPartNotOpen));
    if not SetFilePointerEx(FFile, Pos, nil, FILE_BEGIN) then
      raise TDownloadError.Create(ekDisk, L(sErrSeekRead));
    if not ReadFile(FFile, Result[0], DWORD(Len), Got, nil) then
      raise TDownloadError.CreateFmtKind(ekDisk, L(sErrRead), [GetLastError]);
    if Integer(Got) <> Len then
      raise TDownloadError.Create(ekDisk, L(sErrReadShort));
  finally
    FLock.Leave;
  end;
end;

procedure TDownload.SaveStateNow;
var
  Segs: TArray<TSavedSegment>;
  St: TResumeState;
  LocalValidators: TValidators;
  LocalSize: Int64;
  LocalUrl, LocalFinalUrl, LocalDest, LocalType: string;
begin
  if (FDestPath = '') or (FPlanner = nil) then
    Exit;
  if FFile = THandle(INVALID_HANDLE_VALUE) then
    Exit;

  // 先让磁盘上真的有了这些字节，状态才敢记下来
  FlushFileBuffers(FFile);

  // 只在锁内取数据：写文件（可能被磁盘/杀毒/同步盘拖慢）放在锁外，
  // 否则界面每 300 ms 取一次快照会被卡住，看起来就像"没有实时数据"。
  FLock.Enter;
  try
    Segs := FPlanner.Save;
    LocalValidators := FValidators;
    LocalSize := FSize;
    LocalUrl := FUrl;
    LocalFinalUrl := FFinalUrl;
    LocalDest := FDestPath;
    LocalType := FContentType;
  finally
    FLock.Leave;
  end;

  St := TResumeState.Create;
  try
    St.Url := LocalUrl;
    St.FinalUrl := LocalFinalUrl;
    St.Dest := LocalDest;
    St.Size := LocalSize;
    St.Validators := LocalValidators;
    St.Segments := Segs;
    St.ContentType := LocalType;
    St.Save(FStatePath);
  finally
    St.Free;
  end;
  FLastSaveTick := NowMs;
end;

{ --- 探测 --- }

procedure TDownload.ProbeServer(const AUrl: string; WithIfRange: Boolean;
  out Resp: THttpResponse; out AClient: THttpClient);
var
  Extra: TStringPairs;
  V: string;
begin
  AClient := THttpClient.Create(FOpt.UserAgent, FOpt.ConnectTimeoutMs,
    FOpt.ReceiveTimeoutMs);
  Extra := TStringPairs.Create(TPair<string, string>.Create('Range', 'bytes=0-0'));
  if WithIfRange then
  begin
    V := FValidators.IfRange(HostOf(AUrl));
    if V <> '' then
      Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('If-Range', V));
  end;
  if FOpt.Referer <> '' then
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Referer', FOpt.Referer));
  if FOpt.Cookie <> '' then
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Cookie', FOpt.Cookie));
  Resp := AClient.Get(AUrl, Extra);
end;

procedure TDownload.ApplyProbe(const Resp: THttpResponse);
var
  CD, Name, Etag, LM, Date, Host: string;
  RS, RE, Total: Int64;
begin
  FFinalUrl := Resp.Url;
  CD := Resp.Headers.Get('Content-Disposition');
  FContentType := Resp.Headers.Get('Content-Type');
  Etag := Trim(Resp.Headers.Get('ETag'));
  LM := Trim(Resp.Headers.Get('Last-Modified'));
  Date := Trim(Resp.Headers.Get('Date'));
  Host := HostOf(FFinalUrl);

  case Resp.Status of
    206:
      begin
        FRanges := rsYes;
        if not ParseContentRange(Resp.Headers.Get('Content-Range'), RS, RE, Total) then
          raise TDownloadError.Create(ekBadRange,
            Format(L(sErrCannotParseRange), [Resp.Headers.Get('Content-Range')]));
        FSize := Total;
      end;
    200:
      begin
        // 对 Range 请求回 200：服务器不分段
        FRanges := rsNo;
        FSize := Resp.Headers.GetInt64('Content-Length', -1);
        if FSize < 0 then
          FSingleStream := True;
      end;
  else
    if StatusIsRetryable(Resp.Status) then
      raise TDownloadError.CreateFmtKind(ekNetwork, L(sErrServerBusy), [Resp.Status], Resp.Status)
    else
      raise TDownloadError.CreateFmtKind(ekStatus, L(sErrServerRefused), [Resp.Status], Resp.Status);
  end;

  // 校验器：只接受强 ETag；否则用 Last-Modified（需要响应里有 Date）
  FValidators.Etag := '';
  FValidators.EtagHost := '';
  FValidators.LastModified := '';
  FLastModified := LM;
  if (Etag <> '') and IsStrongEtag(Etag) then
  begin
    FValidators.Etag := Etag;
    FValidators.EtagHost := Host;
  end
  else if (LM <> '') and (Date <> '') then
    FValidators.LastModified := LM;

  LogLine(Format(L(sLogProbe), [Resp.Status,
    FormatBytes(FSize), BoolToStr(FRanges = rsYes, True)]));

  if FDestPath = '' then
  begin
    Name := FWantName;
    if Name = '' then
      Name := FileNameFromResponse(CD, FContentType, FFinalUrl);
    Name := SanitizeFileName(Name);
    if ExtractFileExt(Name) = '' then
      Name := WithTypeExtension(Name, FContentType);
    FDestPath := UniquePath(FDestDir, Name);
    FPartPath := PartPath(FDestPath);
    FStatePath := StatePath(FDestPath);
  end;
end;

function TDownload.TryLoadResume: Boolean;
var
  St: TResumeState;
  Downloaded: Int64;
  I: Integer;
begin
  Result := False;
  if FDestPath = '' then
    Exit;
  if not FileExists(PartPath(FDestPath)) then
    Exit;
  if not TResumeState.Load(StatePath(FDestPath), St) then
    Exit;
  try
    if not SameText(St.Dest, FDestPath) then
      Exit;
    if St.Size <= 0 then
      Exit;

    Downloaded := 0;
    for I := 0 to High(St.Segments) do
      Inc(Downloaded, Max(0, St.Segments[I].Cursor - St.Segments[I].StartPos));
    if Downloaded <= 0 then
      Exit;

    try
      FPlanner := TPlanner.Resume(St.Size, FOpt.MinSplit, St.Segments);
    except
      Exit;
    end;

    FSize := St.Size;
    FFinalUrl := St.FinalUrl;
    FValidators := St.Validators;
    FContentType := St.ContentType;
    FRanges := rsYes;
    Result := True;
    LogLine(Format(L(sLogResumeFound), [FormatBytes(Downloaded)]));
  finally
    St.Free;
  end;
end;

procedure TDownload.Prepare;
var
  Resp: THttpResponse;
  C: THttpClient;
  Resumed: Boolean;
  Total, RS, RE: Int64;
begin
  if FPlanner = nil then
    TryLoadResume;
  Resumed := FPlanner <> nil;

  if (not Resumed) and (FDestPath <> '') then
  begin
    // 目标已定但没有状态文件：残留的 .part 是垃圾
    if FileExists(FPartPath) and (not FileExists(FStatePath)) then
      System.SysUtils.DeleteFile(FPartPath);
  end;

  C := nil;
  Resp := nil;
  try
    ProbeServer(FUrl, Resumed, Resp, C);
    if (not Resumed) and (Resp.Status = 416) then
    begin
      // Range 无法满足（空文件或奇怪的服务器）：退回普通 GET
      FreeAndNil(Resp);
      FreeAndNil(C);
      C := THttpClient.Create(FOpt.UserAgent, FOpt.ConnectTimeoutMs,
        FOpt.ReceiveTimeoutMs);
      Resp := C.Get(FUrl, nil);
    end;

    if Resumed then
    begin
      if Resp.Status = 200 then
        raise TDownloadError.Create(ekFileChanged,
          L(sErrFileChanged));
      if Resp.Status <> 206 then
        raise TDownloadError.CreateFmtKind(ekStatus, L(sErrResumeFailed), [Resp.Status], Resp.Status);
      if not ParseContentRange(Resp.Headers.Get('Content-Range'), RS, RE, Total) then
        raise TDownloadError.Create(ekBadRange, L(sErrResumeBadRange));
      if Total <> FSize then
        raise TDownloadError.Create(ekFileChanged,
          Format(L(sErrSizeChanged), [FSize, Total]));
      FRanges := rsYes;
      FFinalUrl := Resp.Url;
    end
    else
      ApplyProbe(Resp);
  finally
    Resp.Free;
    C.Free;
  end;

  if not Resumed then
  begin
    if FSize >= 0 then
      FPlanner := TPlanner.Create(FSize, FOpt.MinSplit)
    else
      FPlanner := nil;
    FStartedAt := Now;
  end;

  if (FDestPath <> '') and (not Resumed) and FileExists(FDestPath) then
    FDestPath := UniquePath(FDestDir, ExtractFileName(FDestPath));

  OpenPartFile;
  LogLine(Format(L(sLogSaveTo), [FDestPath]));

  if (FPlanner <> nil) and (not Resumed) then
    SaveStateNow;
end;

{ --- 对外操作 --- }

{ 复位一次运行需要的状态（取消标志、错误、速度、连接计数）。
  Start 和「收尾期间又点了开始」都会用到。 }
procedure TDownload.PrepareRun;
begin
  TInterlocked.Exchange(FCancel, 0);
  FError := '';
  FErrorFatal := False;
  FStreamDone := False;
  FFinishedAt := 0;
  FSpeed := 0;
  FSpeedBytes := 0;
  FWorkersDone := 0;
  FWorkersCount := 0;
  if FPlanner <> nil then
    FPlanner.ClearWorkers;
  SetState(dsProbing);
end;

function TDownload.TakePendingStart: Boolean;
begin
  Result := TInterlocked.Exchange(FPendingStart, 0) <> 0;
end;

procedure TDownload.Start;
begin
  if IsBusy then
  begin
    // 上一轮还在收尾（暂停后连接线程可能要几秒才退出）。
    // 以前这里直接 Exit，界面看着就是「点了没反应」；现在记下来，收尾后自动继续。
    TInterlocked.Exchange(FPendingStart, 1);
    Exit;
  end;

  if FSupervisor <> nil then
    FreeAndNil(FSupervisor);

  PrepareRun;

  // 先占住 FBusy：否则线程还没真正跑起来的那一瞬间再点一次「开始」，
  // 会把正在运行的监督线程 Free 掉（Destroy 里 WaitFor 会卡住界面）。
  TInterlocked.Exchange(FPendingStart, 0);
  TInterlocked.Exchange(FBusy, 1);
  FSupervisor := TSupervisorThread.Create(Self);
  FSupervisor.Start;
end;

procedure TDownload.Pause;
begin
  SetCancelled;
end;

procedure TDownload.StopNow;
begin
  SetCancelled;
end;

function TDownload.WaitForIdle(ATimeoutMs: Integer): Boolean;
var
  T: UInt64;
begin
  T := NowMs;
  while IsBusy and (NowMs - T < UInt64(ATimeoutMs)) do
    Sleep(20);
  Result := not IsBusy;
end;

procedure TDownload.StartWorkers;
var
  N, I: Integer;
  BySize: Int64;
begin
  if FSingleStream or (FRanges = rsNo) then
    N := 1
  else
  begin
    N := FOpt.MaxConnections;
    if N < 1 then
      N := 1;
    if N > MDM_MAX_CONNECTIONS then
      N := MDM_MAX_CONNECTIONS;
    if FSize > 0 then
    begin
      BySize := (FSize + MDM_INITIAL_PIECE - 1) div MDM_INITIAL_PIECE;
      if BySize < 1 then
        BySize := 1;
      if BySize < N then
        N := Integer(BySize);
    end;
  end;

  InitConnSlots(N);
  FWorkersCount := N;
  FWorkers := TObjectList<TWorkerThread>.Create(True);
  for I := 0 to N - 1 do
    FWorkers.Add(TWorkerThread.Create(Self, I));
  for I := 0 to N - 1 do
    FWorkers[I].Start;
end;

{ --- 监督线程 --- }

procedure TDownload.SupervisorRun;
var
  I: Integer;
  AllDone: Boolean;
  BytesNow: Int64;
  Dt: Double;
  Tick: UInt64;
  JoinDeadline: UInt64;
begin
  try
    Prepare;

    // 续传时已有进度，先记到总数里
    FBytes := PlannerDownloaded;

    SetState(dsDownloading);
    StartWorkers;
    LogLine(Format(L(sLogWorkers),
      [Length(FConns), FormatBytes(FSize), BoolToStr(FRanges = rsYes, True)]));

    FSpeedBytes := FBytes;
    FSpeedTick := NowMs;
    FLastSaveTick := NowMs;

    while True do
    begin
      FLock.Enter;
      FStage := 'loop';
      Inc(FIterations);
      FLock.Leave;

      // 完成判定看两件事：所有字节已落盘，或所有连接线程都已退出。
      // 不直接依赖 TThread.Finished（它对即将退出的线程并不可靠），
      // 线程自己在 Execute 的 finally 里把计数器加一。
      AllDone := PlannerComplete or
        ((FWorkersCount > 0) and (FWorkersDone >= FWorkersCount));

      Tick := NowMs;
      if Tick - FSpeedTick >= 250 then
      begin
        BytesNow := PlannerDownloaded;
        Dt := (Tick - FSpeedTick) / 1000.0;
        if Dt > 0 then
        begin
          FLock.Enter;
          try
            FSpeed := Round(0.6 * FSpeed + 0.4 * ((BytesNow - FSpeedBytes) / Dt));
            if FSpeed < 0 then
              FSpeed := 0;
          finally
            FLock.Leave;
          end;
        end;
        FSpeedBytes := BytesNow;
        FSpeedTick := Tick;
      end;

      if AllDone then
      begin
        LogLine(L(sLogAllDataIn));
        Break;
      end;
      if GetCancelled or Halted then
      begin
        LogLine(L(sLogStopRequest));
        Break;
      end;

      if (FPlanner <> nil) and (Tick - FLastSaveTick >= UInt64(FOpt.SaveIntervalMs)) then
      begin
        FLock.Enter; FStage := 'save-state'; FLock.Leave;
        SaveStateNow;
        FLock.Enter; FStage := 'loop'; FLock.Leave;
      end;

      Sleep(50);
    end;

    FLock.Enter; FStage := 'joining-workers'; FLock.Leave;
    // 等连接线程收尾，但整批共享一个 10 秒上限：卡在 WinHTTP 读里的线程
    // 不该把暂停拖成 N×10 秒（8 条连接就是 80 秒，用户会以为按钮失灵）。
    if FWorkers <> nil then
    begin
      JoinDeadline := NowMs + 10000;
      for I := 0 to FWorkers.Count - 1 do
      begin
        if NowMs >= JoinDeadline then
        begin
          LogLine(Format(L(sLogJoinTimeout), [FWorkers.Count - I]));
          Break;
        end;
        if WaitForSingleObject(FWorkers[I].Handle, UInt64(JoinDeadline - NowMs)) <> WAIT_OBJECT_0 then
          LogLine(Format(L(sLogWorkerTimedOut), [I + 1]));
      end;
    end;

    if GetCancelled then
    begin
      // 先刷盘并写状态，再关文件：SaveStateNow 需要打开的句柄才能保证先落盘
      if (FPlanner <> nil) and (not FSingleStream) then
        SaveStateNow;
      ClosePartFile;
      if FErrorFatal then
        SetState(dsFailed)
      else if FError <> '' then
        SetState(dsFailed)
      else
        SetState(dsStopped);
    end
    else if (FPlanner <> nil) and PlannerComplete then
    begin
      FLock.Enter; FStage := 'finish'; FLock.Leave;
      FinishDownload;
    end
    else if FSingleStream and (not GetCancelled) then
      FinishDownload
    else
    begin
      if (FPlanner <> nil) and (not FSingleStream) then
        SaveStateNow;
      ClosePartFile;
      if FError = '' then
        SetError(L(sErrNoConnectionLeft), True);
      SetState(dsFailed);
    end;
  except
    on E: Exception do
    begin
      try
        if (FPlanner <> nil) and (not FSingleStream) and (FDestPath <> '') then
          SaveStateNow;
        ClosePartFile;
      except
        // 保存失败不掩盖原始错误
      end;
      SetError(E.Message, True);
      SetState(dsFailed);
    end;
  end;

  FLock.Enter;
  try
    FFinishedAt := Now;
  finally
    FLock.Leave;
  end;
  FreeAndNil(FWorkers);
end;

procedure TDownload.FinishDownload;
var
  Dest: string;
  FT: TFileTime;
  H: THandle;
begin
  if FFile <> THandle(INVALID_HANDLE_VALUE) then
    FlushFileBuffers(FFile);
  ClosePartFile;

  if (FPlanner <> nil) and (not FSingleStream) and (PlannerDownloaded <> FSize) then
    raise TDownloadError.CreateFmtKind(ekShortBody, L(sErrSizeMismatch),
      [PlannerDownloaded, FSize]);

  Dest := FDestPath;
  if FileExists(Dest) then
    Dest := UniquePath(FDestDir, ExtractFileName(Dest));

  if not MoveFileRobust(FPartPath, Dest) then
    raise TDownloadError.CreateFmtKind(ekDisk, L(sErrRenamePart), [GetLastError]);

  FDestPath := Dest;
  System.SysUtils.DeleteFile(FStatePath);

  if FOpt.ServerTime and (FLastModified <> '') and HttpDateToLocalFileTime(FLastModified, FT) then
  begin
    H := FileOpen(Dest, fmOpenReadWrite or fmShareDenyNone);
    if H <> THandle(INVALID_HANDLE_VALUE) then
    try
      SetFileTime(H, nil, nil, @FT);
    finally
      FileClose(H);
    end;
  end;

  SetState(dsCompleted);
  LogLine(Format(L(sLogFinished), [Dest]));
end;

{ --- 连接线程 --- }

procedure TDownload.WorkerRun(W: TWorkerThread);
var
  After, SegEnd: Int64;
  A: TAssignment;
  Failures, AtLastFailure: Integer;
  Cur: Int64;
begin
  After := -1;
  Failures := 0;
  AtLastFailure := 0;

  if FSingleStream then
  begin
    try
      StreamWhole(W);
      SetConnPhase(W.Index, cpDone, L(sCpDone));
    except
      on Ex: TDownloadError do
      begin
        if GetCancelled then
          SetConnPhase(W.Index, cpIdle, L(sStStopped))
        else
        begin
          SetError(Ex.Message, True);
          SetConnPhase(W.Index, cpFailed, Ex.Message);
        end;
      end;
      on Ex: Exception do
      begin
        if GetCancelled then
          SetConnPhase(W.Index, cpIdle, L(sStStopped))
        else
        begin
          SetError(Ex.Message, True);
          SetConnPhase(W.Index, cpFailed, Ex.Message);
        end;
      end;
    end;
    Exit;
  end;

  while (not GetCancelled) and (not Halted) do
  begin
    if not PlannerAssign(W.Index, After, A) then
    begin
      SetConnPhase(W.Index, cpDone, L(sCpDone));
      LogLine(Format(L(sLogWorkerDone),
        [W.Index + 1, FormatBytes(ConnBytes(W.Index))]));
      Break;
    end;

    SetConnPhase(W.Index, cpConnecting, L(sCpConnecting));
    try
      if ReceiveSegment(W, A, SegEnd) then
      begin
        After := SegEnd;
        Failures := 0;
      end
      else
        After := -1; // 被抢占：重新领任务
    except
      on Ex: TDownloadError do
      begin
        PlannerRelease(W.Index);
        After := -1;
        if GetCancelled then
          Break;

        if IsFatalKind(Ex.Kind) or
           ((Ex.Kind = ekStatus) and (Ex.Status >= 400) and (Ex.Status < 500) and
            (Ex.Status <> 408) and (Ex.Status <> 429)) then
        begin
          SetError(Ex.Message, True);
          SetConnPhase(W.Index, cpFailed, Ex.Message);
          Break;
        end;

        // 上次失败之后有进展就重置重试预算
        Cur := ConnBytes(W.Index);
        if Cur > AtLastFailure then
          Failures := 0;
        AtLastFailure := Cur;
        Inc(Failures);
        if Failures > FOpt.MaxRetries then
        begin
          SetError(Ex.Message, True);
          SetConnPhase(W.Index, cpFailed, Ex.Message);
          Break;
        end;

        SetConnPhase(W.Index, cpRetrying, Format(L(sLogRetry), [W.Index + 1, Ex.Message, Failures]));
        LogLine(Format(L(sLogRetry), [W.Index + 1, Ex.Message, Failures]));
        SleepInterruptible(RetryDelayMs(Failures));
      end;
      on Ex: Exception do
      begin
        PlannerRelease(W.Index);
        After := -1;
        if GetCancelled then
          Break;
        SetError(Ex.Message, True);
        SetConnPhase(W.Index, cpFailed, Ex.Message);
        Break;
      end;
    end;
  end;

  if GetCancelled then
    SetConnPhase(W.Index, cpIdle, L(sStStopped));
end;

function TDownload.RetryDelayMs(Failures: Integer): Integer;
var
  D: Int64;
  I: Integer;
begin
  D := FOpt.RetryDelayMs;
  for I := 2 to Failures do
  begin
    D := D * 2;
    if D >= MAX_RETRY_DELAY_MS then
    begin
      D := MAX_RETRY_DELAY_MS;
      Break;
    end;
  end;
  Result := Integer(D);
end;

procedure TDownload.SleepInterruptible(AMs: Integer);
var
  T: UInt64;
begin
  T := NowMs;
  while (not GetCancelled) and (not Halted) and (NowMs - T < UInt64(AMs)) do
    Sleep(20);
end;

procedure TDownload.CheckRangeAnswer(const Resp: THttpResponse; AskFrom: Int64);
var
  RS, RE, Total: Int64;
  H: string;
begin
  H := Resp.Headers.Get('Content-Range');
  case Resp.Status of
    206:
      begin
        if not ParseContentRange(H, RS, RE, Total) then
          raise TDownloadError.Create(ekBadRange, Format(L(sErrCannotParseRange), [H]));
        if RS <> AskFrom then
          raise TDownloadError.CreateFmtKind(ekBadRange, L(sErrAskedWrongRange), [AskFrom, RS]);
        if (Total >= 0) and (FSize >= 0) and (Total <> FSize) then
          raise TDownloadError.Create(ekFileChanged, L(sErrSizeChangedShort));
      end;
    200:
      begin
        if (FSize >= 0) and (Resp.Headers.GetInt64('Content-Length', -1) = FSize) then
          raise TDownloadError.Create(ekNoRanges, L(sErrServerIgnoredRange))
        else
          raise TDownloadError.Create(ekFileChanged, L(sErrFileChangedShort));
      end;
  else
    if StatusIsRetryable(Resp.Status) then
      raise TDownloadError.CreateFmtKind(ekNetwork, 'HTTP %d', [Resp.Status], Resp.Status)
    else
      raise TDownloadError.CreateFmtKind(ekStatus, 'HTTP %d', [Resp.Status], Resp.Status);
  end;
end;

function TDownload.ReceiveSegment(W: TWorkerThread; const A: TAssignment;
  out SegEnd: Int64): Boolean;
var
  Pos, ToPos, AskFrom, Verify, VerifyLeft, K: Int64;
  Extra: TStringPairs;
  Resp: THttpResponse;
  Buf: TBytes;
  N, Want, Grant: Integer;
  Claim: TClaim;
  Disk: TBytes;
  V: string;
begin
  Result := False;
  SegEnd := 0;
  Pos := A.FromPos;
  ToPos := A.ToPos;
  Verify := 0;
  if (FRanges = rsYes) and (A.Written > 0) then
    Verify := Min(A.Written, FOpt.VerifyOverlap);
  AskFrom := Pos - Verify;

  Extra := nil;
  if FRanges = rsYes then
  begin
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Range',
      Format('bytes=%d-%d', [AskFrom, ToPos - 1])));
    V := FValidators.IfRange(HostOf(FFinalUrl));
    if V <> '' then
      Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('If-Range', V));
  end;
  if FOpt.Referer <> '' then
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Referer', FOpt.Referer));
  if FOpt.Cookie <> '' then
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Cookie', FOpt.Cookie));

  Resp := W.FClient.Get(FFinalUrl, Extra);
  try
    if FRanges = rsYes then
      CheckRangeAnswer(Resp, AskFrom)
    else
    begin
      if Resp.Status <> 200 then
      begin
        if StatusIsRetryable(Resp.Status) then
          raise TDownloadError.CreateFmtKind(ekNetwork, 'HTTP %d', [Resp.Status], Resp.Status)
        else
          raise TDownloadError.CreateFmtKind(ekStatus, 'HTTP %d', [Resp.Status], Resp.Status);
      end;
      if (FSize >= 0) and (Resp.Headers.GetInt64('Content-Length', FSize) <> FSize) then
        raise TDownloadError.Create(ekFileChanged, L(sErrSizeChangedShort));
    end;

    SetConnPhase(W.Index, cpReceiving, L(sCpReceiving));
    SetLength(Buf, MDM_BATCH_SIZE);
    VerifyLeft := Verify;

    while (not GetCancelled) and (not Halted) do
    begin
      N := W.FClient.Read(Buf[0], MDM_BATCH_SIZE);
      if N < 0 then
        raise TDownloadError.Create(ekTimeout, L(sErrReadFailed));
      if N = 0 then
        Break;

      // 续传重叠校验：先把磁盘上已有的最后几十字节与服务器重发的做比对
      if VerifyLeft > 0 then
      begin
        K := VerifyLeft;
        if K > N then
          K := N;
        Disk := ReadDisk(Pos - VerifyLeft, Integer(K));
        if not CompareMem(@Disk[0], @Buf[0], K) then
          raise TDownloadError.Create(ekFileChanged, L(sErrOverlapCheck));
        Dec(VerifyLeft, K);
        if K = N then
          Continue;
        Want := N - Integer(K);
        Move(Buf[K], Buf[0], Want);
      end
      else
        Want := N;

      Claim := PlannerClaim(W.Index, Pos, Want);
      if Claim.Kind = ckLost then
        Exit; // 分段被其它连接接管，回去重新领任务

      Grant := Integer(Claim.N);
      if Grant > 0 then
      begin
        WriteBytes(Pos, Buf[0], Grant);
        Inc(Pos, Grant);
        AddConnBytes(W.Index, Grant);
        SegEnd := PlannerCommit(W.Index, Pos);
        if SegEnd >= 0 then
        begin
          Result := True;
          Exit;
        end;
      end;

      if Grant < Want then
        Exit; // 分段被切走一部分，剩下的归别人

      if Pos >= ToPos then
        Break;
    end;

    if GetCancelled or Halted then
      raise TDownloadError.Create(ekCancelled, L(sErrPaused));

    if Pos < ToPos then
      raise TDownloadError.Create(ekShortBody, L(sErrShortBody));
  finally
    Resp.Free;
  end;
end;

procedure TDownload.StreamWhole(W: TWorkerThread);
var
  Resp: THttpResponse;
  Extra: TStringPairs;
  Buf: TBytes;
  N: Integer;
  Pos: Int64;
begin
  Extra := nil;
  if FOpt.Referer <> '' then
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Referer', FOpt.Referer));
  if FOpt.Cookie <> '' then
    Extra := Extra + TStringPairs.Create(TPair<string, string>.Create('Cookie', FOpt.Cookie));

  Resp := W.FClient.Get(FFinalUrl, Extra);
  try
    if Resp.Status <> 200 then
    begin
      if StatusIsRetryable(Resp.Status) then
        raise TDownloadError.CreateFmtKind(ekNetwork, 'HTTP %d', [Resp.Status], Resp.Status)
      else
        raise TDownloadError.CreateFmtKind(ekStatus, 'HTTP %d', [Resp.Status], Resp.Status);
    end;

    SetConnPhase(W.Index, cpReceiving, L(sCpReceiving));
    SetLength(Buf, MDM_BATCH_SIZE);
    Pos := 0;
    while (not GetCancelled) and (not Halted) do
    begin
      N := W.FClient.Read(Buf[0], MDM_BATCH_SIZE);
      if N < 0 then
        raise TDownloadError.Create(ekTimeout, L(sErrReadFailed));
      if N = 0 then
        Break;
      WriteBytes(Pos, Buf[0], N);
      Inc(Pos, N);
      AddConnBytes(W.Index, N);
    end;

    if GetCancelled or Halted then
      raise TDownloadError.Create(ekCancelled, L(sErrPaused));

    FSize := Pos;
  finally
    Resp.Free;
  end;
end;

{ --- 对外快照 --- }

function TDownload.Snapshot: TDownloadSnapshot;
var
  I: Integer;
  Left: Int64;
begin
  FLock.Enter;
  try
    Result.State := FState;
    Result.Size := FSize;
    Result.Downloaded := FBytes;
    Result.Speed := FSpeed;
    Result.ActiveConnections := 0;
    Result.Ranges := FRanges;
    Result.FinalUrl := FFinalUrl;
    Result.DestPath := FDestPath;
    if FDestPath <> '' then
      Result.FileName := ExtractFileName(FDestPath)
    else
      Result.FileName := FWantName;
    if Result.FileName = '' then
      Result.FileName := UrlLastSegment(FUrl);
    if Result.FileName = '' then
      Result.FileName := FUrl;
    Result.ErrorText := FError;
    Result.StartedAt := FStartedAt;
    Result.FinishedAt := FFinishedAt;
    Result.Conns := Copy(FConns);
    for I := 0 to High(Result.Conns) do
      if Result.Conns[I].Phase in [cpConnecting, cpReceiving, cpRetrying] then
        Inc(Result.ActiveConnections);

    Result.SecondsLeft := -1;
    if (FSize > 0) and (FSpeed > 0) then
    begin
      Left := FSize - FBytes;
      if Left < 0 then
        Left := 0;
      Result.SecondsLeft := Left div FSpeed;
    end;
  finally
    FLock.Leave;
  end;
end;

function TDownload.SegmentCount: Integer;
begin
  FLock.Enter;
  try
    if FPlanner = nil then
      Result := 0
    else
      Result := FPlanner.SegmentCount;
  finally
    FLock.Leave;
  end;
end;

function TDownload.SegmentViews: TArray<TSegmentView>;
var
  I: Integer;
  S: TSegment;
begin
  SetLength(Result, 0);
  FLock.Enter;
  try
    if FPlanner = nil then
      Exit;
    SetLength(Result, FPlanner.SegmentCount);
    for I := 0 to FPlanner.SegmentCount - 1 do
    begin
      S := FPlanner.SegmentAt(I);
      Result[I].StartPos := S.StartPos;
      Result[I].EndPos := S.EndPos;
      Result[I].Cursor := S.Cursor;
      Result[I].Worker := S.Worker;
    end;
  finally
    FLock.Leave;
  end;
end;

function TDownload.SegmentReport: string;
var
  I: Integer;
  S: TSegment;
  Lines: TStringList;
  Done: Int64;
  Pct: string;
begin
  Lines := TStringList.Create;
  try
    FLock.Enter;
    try
      if FPlanner = nil then
        Lines.Add(L(sSegEmpty))
      else
      begin
        Lines.Add(Format(L(sSegHeader), [FPlanner.SegmentCount, FormatBytes(FSize)]));
        for I := 0 to FPlanner.SegmentCount - 1 do
        begin
          S := FPlanner.SegmentAt(I);
          Done := S.Cursor - S.StartPos;
          if S.EndPos > S.StartPos then
            Pct := Format('%.0f%%', [Done * 100.0 / (S.EndPos - S.StartPos)])
          else
            Pct := '-';
          if S.Worker >= 0 then
            Lines.Add(Format(L(sSegRowConn),
              [I + 1, FormatBytes(S.StartPos), FormatBytes(S.EndPos),
               FormatBytes(Done), Pct, S.Worker + 1]))
          else
            Lines.Add(Format(L(sSegRow),
              [I + 1, FormatBytes(S.StartPos), FormatBytes(S.EndPos),
               FormatBytes(Done), Pct]));
        end;
      end;
    finally
      FLock.Leave;
    end;
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
end;

function TDownload.Diagnostics: string;
var
  I: Integer;
  S: TSegment;
begin
  FLock.Enter;
  try
    if FWorkers <> nil then I := FWorkers.Count else I := 0;
    Result := Format('state=%s stage=%s iters=%d threads=%d busy=%d size=%d bytes=%d plannerComplete=%s ranges=%d',
      [StateText(FState), FStage, FIterations, I, FBusy, FSize, FBytes,
       BoolToStr((FPlanner <> nil) and FPlanner.IsComplete, True), Ord(FRanges)]);
    if FPlanner <> nil then
      for I := 0 to FPlanner.SegmentCount - 1 do
      begin
        S := FPlanner.SegmentAt(I);
        Result := Result + Format(#13#10'  段 %d: %d..%d cur=%d res=%d worker=%d recv=%s',
          [I, S.StartPos, S.EndPos, S.Cursor, S.Reserved, S.Worker,
           BoolToStr(S.Receiving, True)]);
      end;
    if FWorkers <> nil then
      for I := 0 to FWorkers.Count - 1 do
        Result := Result + Format(#13#10'  线程 %d: finished=%s', [I,
          BoolToStr(FWorkers[I].Finished, True)])
    else
      Result := Result + #13#10'  (没有连接线程对象)';
  finally
    FLock.Leave;
  end;
end;

end.
