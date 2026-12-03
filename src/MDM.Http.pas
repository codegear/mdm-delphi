unit MDM.Http;
{ 一层很薄的 WinHTTP 封装。
  选 WinHTTP 而不是 Indy 的原因：
    * 系统自带，走 SChannel，不需要随程序分发 OpenSSL DLL；
    * 原生支持 Range / 断点、HTTP/1.1 长连接、系统代理（IE 设置）、TLS 1.2/1.3；
    * 每个连接线程持有一个 THttpClient，同步读，逻辑与 Rust 版「一条连接一个请求」一致。

  说明：同步 WinHttpReadData 在暂停时最多要等一个接收超时（默认 30 秒）才返回。
  worker 每读一块都会检查取消标志，因此正常传输时暂停是即时的；
  只有服务器长时间不发数据时，暂停会等到超时。 }

interface

uses
  System.SysUtils, System.Classes, Winapi.Windows, Winapi.WinHTTP,
  MDM.Types, MDM.Url, MDM.Lang;

type
  THttpHeaders = class
  private
    FNames: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Clear;
    procedure Add(const AName, AValue: string);
    procedure ParseRaw(const ARaw: string);
    function Get(const AName: string): string;
    function GetInt64(const AName: string; ADefault: Int64): Int64;
    function Exists(const AName: string): Boolean;
    function Count: Integer;
    function NameAt(Index: Integer): string;
    function ValueAt(Index: Integer): string;
  end;

  THttpResponse = class
  public
    Status: Integer;
    Url: string;
    Headers: THttpHeaders;
    constructor Create;
    destructor Destroy; override;
  end;

  THttpClient = class
  private
    FSession: HINTERNET;
    FConnect: HINTERNET;
    FRequest: HINTERNET;
    FHost: string;
    FPort: Word;
    FSecure: Boolean;
    FUserAgent: string;
    FReceiveTimeoutMs: Integer;
    procedure CloseRequest;
    procedure CloseConnect;
    function EnsureConnect(const P: TUrlParts): Boolean;
    function QueryRawHeaders: string;
    function QueryFinalUrl: string;
    function QueryStatus: Integer;
    procedure RaiseWinHttpError(const What: string);
  public
    constructor Create(const AUserAgent: string; AConnectTimeoutMs,
      AReceiveTimeoutMs: Integer);
    destructor Destroy; override;
    { 发起 GET 并读到响应头为止。请求头由 Extra 给出（Range、If-Range 等） }
    function Get(const AUrl: string; const Extra: TStringPairs): THttpResponse;
    { 读最多 Len 字节。返回实际字节数；0 表示正文结束；-1 表示错误（超时/中断） }
    function Read(var Buf; Len: Integer): Integer;
    { 放弃当前正文（不再读完），保留连接池 }
    procedure CloseBody;
    function ResponseHeader(const AName: string): string;
  end;

implementation

{ THttpHeaders }

constructor THttpHeaders.Create;
begin
  inherited Create;
  FNames := TStringList.Create;
  FNames.CaseSensitive := False;
  FNames.NameValueSeparator := ':';
end;

destructor THttpHeaders.Destroy;
begin
  FNames.Free;
  inherited;
end;

procedure THttpHeaders.Clear;
begin
  FNames.Clear;
end;

procedure THttpHeaders.Add(const AName, AValue: string);
begin
  FNames.Values[AName] := Trim(AValue);
end;

procedure THttpHeaders.ParseRaw(const ARaw: string);
var
  Lines: TStringList;
  I, P: Integer;
  S, Name, Value: string;
begin
  Clear;
  Lines := TStringList.Create;
  try
    Lines.Text := StringReplace(ARaw, #10, sLineBreak, [rfReplaceAll]);
    for I := 0 to Lines.Count - 1 do
    begin
      S := Lines[I];
      if S = '' then
        Continue;
      if (S[1] = ' ') or (S[1] = #9) then
        Continue; // 折行续行，本版本忽略
      P := Pos(':', S);
      if P <= 0 then
        Continue;
      Name := Trim(Copy(S, 1, P - 1));
      Value := Trim(Copy(S, P + 1, MaxInt));
      if (Name <> '') and (Name <> 'HTTP/1.1') and (Name <> 'HTTP/1.0') then
        Add(Name, Value);
    end;
  finally
    Lines.Free;
  end;
end;

function THttpHeaders.Get(const AName: string): string;
begin
  Result := FNames.Values[AName];
end;

function THttpHeaders.Exists(const AName: string): Boolean;
begin
  Result := FNames.IndexOfName(AName) >= 0;
end;

function THttpHeaders.Count: Integer;
begin
  Result := FNames.Count;
end;

function THttpHeaders.NameAt(Index: Integer): string;
begin
  Result := FNames.Names[Index];
end;

function THttpHeaders.ValueAt(Index: Integer): string;
begin
  Result := FNames.ValueFromIndex[Index];
end;

function THttpHeaders.GetInt64(const AName: string; ADefault: Int64): Int64;
var
  S: string;
begin
  S := Trim(Get(AName));
  if not TryStrToInt64(S, Result) then
    Result := ADefault;
end;

{ THttpResponse }

constructor THttpResponse.Create;
begin
  inherited Create;
  Headers := THttpHeaders.Create;
end;

destructor THttpResponse.Destroy;
begin
  Headers.Free;
  inherited;
end;

{ THttpClient }

constructor THttpClient.Create(const AUserAgent: string;
  AConnectTimeoutMs, AReceiveTimeoutMs: Integer);
var
  Policy: DWORD;
begin
  inherited Create;
  FUserAgent := AUserAgent;
  if AReceiveTimeoutMs <= 0 then
    AReceiveTimeoutMs := 30000;
  FReceiveTimeoutMs := AReceiveTimeoutMs;

  FSession := WinHttpOpen(PChar(FUserAgent), WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
    WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
  if FSession = nil then
    RaiseWinHttpError('WinHttpOpen');

  WinHttpSetTimeouts(FSession, 15000, AConnectTimeoutMs, 30000, AReceiveTimeoutMs);

  Policy := WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS;
  WinHttpSetOption(FSession, WINHTTP_OPTION_REDIRECT_POLICY, @Policy, SizeOf(Policy));
end;

destructor THttpClient.Destroy;
begin
  CloseRequest;
  CloseConnect;
  if FSession <> nil then
    WinHttpCloseHandle(FSession);
  inherited;
end;

procedure THttpClient.RaiseWinHttpError(const What: string);
var
  Code: Integer;
begin
  Code := Integer(GetLastError);
  raise TDownloadError.CreateFmtKind(ekNetwork, L(sErrWinHttp), [What, Code]);
end;

procedure THttpClient.CloseRequest;
begin
  if FRequest <> nil then
  begin
    WinHttpCloseHandle(FRequest);
    FRequest := nil;
  end;
end;

procedure THttpClient.CloseConnect;
begin
  CloseRequest;
  if FConnect <> nil then
  begin
    WinHttpCloseHandle(FConnect);
    FConnect := nil;
  end;
end;

function THttpClient.EnsureConnect(const P: TUrlParts): Boolean;
begin
  Result := True;
  if (FConnect <> nil) and SameText(FHost, P.Host) and (FPort = P.Port) and
     (FSecure = P.Secure) then
    Exit;
  CloseConnect;
  FHost := P.Host;
  FPort := P.Port;
  FSecure := P.Secure;
  FConnect := WinHttpConnect(FSession, PChar(P.Host), P.Port, 0);
  Result := FConnect <> nil;
end;

function THttpClient.QueryRawHeaders: string;
var
  Len: DWORD;
  Buf: PWideChar;
  P: PWideChar;
  S: string;
begin
  Result := '';
  Len := 0;
  WinHttpQueryHeaders(FRequest, WINHTTP_QUERY_RAW_HEADERS,
    WINHTTP_HEADER_NAME_BY_INDEX, nil, Len, WINHTTP_NO_HEADER_INDEX);
  if Len < 4 then
    Exit;
  GetMem(Buf, Len + 4);
  try
    ZeroMemory(Buf, Len + 4);
    if not WinHttpQueryHeaders(FRequest, WINHTTP_QUERY_RAW_HEADERS,
      WINHTTP_HEADER_NAME_BY_INDEX, Buf, Len, WINHTTP_NO_HEADER_INDEX) then
      Exit;
    P := Buf;
    while P^ <> #0 do
    begin
      S := P;
      Result := Result + S + #10;
      Inc(P, Length(S) + 1);
    end;
  finally
    FreeMem(Buf);
  end;
end;

function THttpClient.QueryFinalUrl: string;
var
  Len: DWORD;
  Buf: PWideChar;
begin
  Result := '';
  Len := 8192 * SizeOf(WideChar);
  GetMem(Buf, Len);
  try
    ZeroMemory(Buf, Len);
    if WinHttpQueryOption(FRequest, WINHTTP_OPTION_URL, Buf^, Len) then
      Result := Buf;
  finally
    FreeMem(Buf);
  end;
end;

function THttpClient.QueryStatus: Integer;
var
  Code: DWORD;
  Len: DWORD;
begin
  Result := 0;
  Code := 0;
  Len := SizeOf(Code);
  if WinHttpQueryHeaders(FRequest, WINHTTP_QUERY_STATUS_CODE or
    WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, @Code, Len,
    WINHTTP_NO_HEADER_INDEX) then
    Result := Integer(Code);
end;

function THttpClient.Get(const AUrl: string; const Extra: TStringPairs): THttpResponse;
var
  P: TUrlParts;
  Flags: DWORD;
  HdrText: string;
  I: Integer;
  Resp: THttpResponse;
begin
  CloseRequest;

  if not SplitUrl(AUrl, P) then
    raise TDownloadError.Create(ekBadUrl, Format(L(sErrBadAddress), [AUrl]));

  if not EnsureConnect(P) then
    RaiseWinHttpError('WinHttpConnect');

  Flags := 0;
  if P.Secure then
    Flags := WINHTTP_FLAG_SECURE;

  FRequest := WinHttpOpenRequest(FConnect, 'GET', PChar(P.PathAndQuery), nil,
    WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, Flags);
  if FRequest = nil then
    RaiseWinHttpError('WinHttpOpenRequest');

  HdrText := 'Accept: */*'#13#10 +
             'Accept-Encoding: identity'#13#10 +
             'Connection: keep-alive'#13#10;
  for I := 0 to High(Extra) do
    HdrText := HdrText + Extra[I].Key + ': ' + Extra[I].Value + #13#10;

  WinHttpAddRequestHeaders(FRequest, PChar(HdrText), DWORD(Length(HdrText)),
    WINHTTP_ADDREQ_FLAG_ADD or WINHTTP_ADDREQ_FLAG_REPLACE);

  if not WinHttpSendRequest(FRequest, WINHTTP_NO_ADDITIONAL_HEADERS, 0, nil, 0, 0, 0) then
    RaiseWinHttpError('WinHttpSendRequest');

  if not WinHttpReceiveResponse(FRequest, nil) then
    RaiseWinHttpError('WinHttpReceiveResponse');

  Resp := THttpResponse.Create;
  try
    Resp.Status := QueryStatus;
    Resp.Url := QueryFinalUrl;
    if Resp.Url = '' then
      Resp.Url := AUrl;
    Resp.Headers.ParseRaw(QueryRawHeaders);
    Result := Resp;
  except
    Resp.Free;
    raise;
  end;
end;

function THttpClient.Read(var Buf; Len: Integer): Integer;
var
  Got: DWORD;
begin
  Got := 0;
  if FRequest = nil then
    Exit(-1);
  if not WinHttpReadData(FRequest, Buf, DWORD(Len), @Got) then
  begin
    // 超时、连接断开等：交给 worker 当作可重试错误
    Exit(-1);
  end;
  Result := Integer(Got);
end;

procedure THttpClient.CloseBody;
begin
  CloseRequest;
end;

function THttpClient.ResponseHeader(const AName: string): string;
begin
  Result := '';
end;

end.
