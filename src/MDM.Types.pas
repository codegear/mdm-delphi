unit MDM.Types;
{ 公共类型与常量。
  移植自 Rust 版 crates/engine/src/download.rs 中的 Options / State / ConnStatus /
  Snapshot 等定义，去掉本版本不实现的部分（FTP、代理脚本、站点登录等）。 }


interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections;

const
  { 连接数量上限：与 Rust 版 MAX_CONNECTIONS 一致（IDM 的上限也是 32） }
  MDM_MAX_CONNECTIONS     = 32;
  MDM_DEFAULT_CONNECTIONS = 8;
  { 一次分段拆分后，两半中较小的一半不得小于此值（IDM 实测拆到 12.6 KB） }
  MDM_MIN_SPLIT           = 12 * 1024;
  { 文件按每 64 KB 一块起步决定初始连接数，避免小文件被切成碎片 }
  MDM_INITIAL_PIECE       = 64 * 1024;
  { 每次从网络读、往磁盘写的块大小 }
  MDM_BATCH_SIZE          = 64 * 1024;
  MDM_VERIFY_OVERLAP      = 64;
  MDM_MAX_RETRIES         = 5;
  MDM_RETRY_DELAY_MS      = 1000;
  MDM_SAVE_INTERVAL_MS    = 2000;

  MDM_PART_SUFFIX  = '.mdm.part';
  MDM_STATE_SUFFIX = '.mdm.json';

  { magnet 下载开关：当前网络环境（UDP / DHT 不可靠）下先关掉。
    恢复时把 False 改成 True 重新编译即可，其它代码不用动。
    注意：.torrent 文件下载不受这个开关影响。 }
  MDM_MAGNET_ENABLED = False;

type
  { 一个下载任务的整体状态 }
  TDownloadState = (
    dsQueued,       // 排队，等待开始
    dsProbing,      // 探测文件大小 / 是否支持分段
    dsDownloading,  // 传输中
    dsPaused,       // 已暂停（保留进度）
    dsStopped,      // 已停止（保留进度，可续传）
    dsCompleted,    // 已完成
    dsFailed        // 失败
  );

  { 单条连接的状态 }
  TConnPhase = (
    cpIdle,
    cpConnecting,
    cpReceiving,
    cpRetrying,
    cpDone,
    cpFailed
  );

  { 服务器是否支持 Range 分段 }
  TRangeSupport = (rsUnknown, rsYes, rsNo);

  { 规划器中的一个分段。区间为半开区间 [StartPos, EndPos) }
  TSegment = record
    StartPos: Int64;   // 分段起点
    Cursor: Int64;     // [StartPos, Cursor) 已经落盘
    Reserved: Int64;   // [Cursor, Reserved) 已被连接认领、正在写
    EndPos: Int64;     // 终点（被拆分时下移）
    Worker: Integer;   // 持有它的连接编号，-1 表示空闲
    Receiving: Boolean;// 该连接是否已经收到数据（收到后不可被抢占）
    GivenAt: UInt64;   // 分配给连接的时刻（毫秒 tick），用于抢占宽限
  end;

  { 供界面查看的一段（只读快照） }
  TSegmentView = record
    StartPos: Int64;
    EndPos: Int64;
    Cursor: Int64;
    Worker: Integer;
  end;

  { 持久化到 <文件>.mdm.json 的分段 }
  TSavedSegment = record
    StartPos: Int64;
    Cursor: Int64;
    EndPos: Int64;
  end;

  { 界面/外部看到的一条连接 }
  TConnSnapshot = record
    Index: Integer;
    Phase: TConnPhase;
    Downloaded: Int64;
    Speed: Int64;
    Status: string;
  end;

  { 一次进度快照。由 TDownload.Snapshot 在锁内拷贝，界面线程可安全读取 }
  TDownloadSnapshot = record
    State: TDownloadState;
    Size: Int64;            // -1 表示未知
    Downloaded: Int64;
    Speed: Int64;           // 字节/秒
    ActiveConnections: Integer;
    Ranges: TRangeSupport;
    FinalUrl: string;
    FileName: string;
    DestPath: string;
    ErrorText: string;
    SecondsLeft: Int64;     // -1 表示未知
    Conns: TArray<TConnSnapshot>;
    StartedAt: TDateTime;
    FinishedAt: TDateTime;
  end;

  { 单个下载的参数。等价于 Rust Options 的一个子集 }
  TDownloadOptions = record
    MaxConnections: Integer;   // 1..MDM_MAX_CONNECTIONS
    MinSplit: Int64;
    MaxRetries: Integer;
    RetryDelayMs: Integer;
    ConnectTimeoutMs: Integer;
    ReceiveTimeoutMs: Integer;
    SaveIntervalMs: Integer;
    VerifyOverlap: Int64;
    UserAgent: string;
    Referer: string;
    Cookie: string;
    ServerTime: Boolean;       // 完成后使用服务器的 Last-Modified 作为文件时间
    DhtNodes: string;          // DHT bootstrap，'host:port;host:port'，空则用内置公共节点
  end;

  { 失败类别。Fatal 的错误不再重试，直接结束整个下载 }
  TErrorKind = (
    ekNone,
    ekNetwork,      // 连接/读取失败，可重试
    ekTimeout,
    ekStatus,       // 服务器返回非 2xx/206
    ekNoRanges,     // 服务器不支持分段（且当前无法单连接完成）
    ekFileChanged,  // 文件在服务器上已改变，续传作废
    ekBadRange,     // 返回的区间与请求不符
    ekShortBody,    // 连接提前结束
    ekDisk,         // 磁盘写入失败
    ekCancelled,    // 用户暂停/停止
    ekBadUrl
  );

  TDownloadError = class(Exception)
  private
    FKind: TErrorKind;
    FStatus: Integer;
  public
    constructor Create(AKind: TErrorKind; const AMsg: string; AStatus: Integer = 0);
    constructor CreateFmtKind(AKind: TErrorKind; const AFmt: string;
      const Args: array of const; AStatus: Integer = 0);
    property Kind: TErrorKind read FKind;
    property Status: Integer read FStatus;
  end;

  TStringPairs = TArray<TPair<string, string>>;

function DefaultDownloadOptions: TDownloadOptions;
function DefaultUserAgent: string;
function ErrorKindText(Kind: TErrorKind): string;

implementation

function DefaultUserAgent: string;
begin
  { 与 Rust 版 agent::automatic 的意图一致：说浏览器的话，
    很多站点只按 User-Agent 判断是不是浏览器。
    WinHTTP 默认的 "WinHttp" 标识很容易被拒绝。 }
  Result := 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
            '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
end;

function DefaultDownloadOptions: TDownloadOptions;
begin
  Result.MaxConnections   := MDM_DEFAULT_CONNECTIONS;
  Result.MinSplit         := MDM_MIN_SPLIT;
  Result.MaxRetries       := MDM_MAX_RETRIES;
  Result.RetryDelayMs     := MDM_RETRY_DELAY_MS;
  Result.ConnectTimeoutMs := 30000;
  Result.ReceiveTimeoutMs := 30000;
  Result.SaveIntervalMs   := MDM_SAVE_INTERVAL_MS;
  Result.VerifyOverlap    := MDM_VERIFY_OVERLAP;
  Result.UserAgent        := DefaultUserAgent;
  Result.Referer          := '';
  Result.Cookie           := '';
  Result.ServerTime       := False;
end;

function ErrorKindText(Kind: TErrorKind): string;
begin
  case Kind of
    ekNone:       Result := '';
    ekNetwork:    Result := '网络错误';
    ekTimeout:    Result := '连接超时';
    ekStatus:     Result := '服务器拒绝';
    ekNoRanges:   Result := '服务器不支持断点续传';
    ekFileChanged:Result := '服务器上的文件已改变';
    ekBadRange:   Result := '服务器返回了错误的区间';
    ekShortBody:  Result := '数据未接收完整';
    ekDisk:       Result := '磁盘写入失败';
    ekCancelled:  Result := '已取消';
    ekBadUrl:     Result := '地址无效';
  else
    Result := '未知错误';
  end;
end;

{ TDownloadError }

constructor TDownloadError.Create(AKind: TErrorKind; const AMsg: string; AStatus: Integer);
begin
  inherited Create(AMsg);
  FKind := AKind;
  FStatus := AStatus;
end;

constructor TDownloadError.CreateFmtKind(AKind: TErrorKind; const AFmt: string;
  const Args: array of const; AStatus: Integer);
begin
  inherited CreateFmt(AFmt, Args);
  FKind := AKind;
  FStatus := AStatus;
end;

end.
