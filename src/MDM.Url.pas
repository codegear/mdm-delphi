unit MDM.Url;
{ 极简 URL 解析（http/https）。不用 TURI，避免它对 IDN、畸形地址的意外行为，
   也便于移植 Rust 版 url crate 里用到的几件事：scheme / host / port / path+query。 }

interface

uses
  System.SysUtils, System.NetEncoding;

type
  TUrlParts = record
    Scheme: string;      // 'http' / 'https'
    Host: string;        // 不含端口，已转小写
    Port: Word;
    Secure: Boolean;
    PathAndQuery: string;// 以 / 开头的路径与查询串，直接交给 WinHTTP
    Path: string;        // 仅路径（未解码）
    Query: string;
    Valid: Boolean;
  end;

function SplitUrl(const AUrl: string; out P: TUrlParts): Boolean;
function IsHttpUrl(const AUrl: string): Boolean;
function UrlDecode(const S: string): string;
{ 地址最后一段（百分号解码后），没有则返回空串 }
function UrlLastSegment(const AUrl: string): string;
{ 合并相对地址（重定向的 Location 可能相对） }
function ResolveUrl(const Base, Ref: string): string;
{ 显示用：去掉查询串中的敏感参数？本版本保留原样 }
function HostOf(const AUrl: string): string;

implementation

function UrlDecode(const S: string): string;
begin
  if S = '' then
    Exit('');
  try
    Result := TNetEncoding.URL.Decode(S);
  except
    Result := S;
  end;
end;

function SplitUrl(const AUrl: string; out P: TUrlParts): Boolean;
var
  S, Rest, Authority, PathQ: string;
  P1, P2: Integer;
  PortStr: string;
begin
  // 所有失败分支都 Exit(False)、成功在末尾赋值，所以不先写 Result := False
  P.Scheme := '';
  P.Host := '';
  P.Port := 0;
  P.Secure := False;
  P.PathAndQuery := '';
  P.Path := '';
  P.Query := '';
  P.Valid := False;

  S := Trim(AUrl);
  // 容忍裸地址（用户常常粘贴 example.com/file.zip）
  if (Pos('://', S) = 0) then
    S := 'http://' + S;

  P1 := Pos('://', S);
  P.Scheme := LowerCase(Copy(S, 1, P1 - 1));
  if (P.Scheme <> 'http') and (P.Scheme <> 'https') then
    Exit(False);
  P.Secure := P.Scheme = 'https';

  Rest := Copy(S, P1 + 3, MaxInt);

  // 去掉 #fragment（不发给服务器）
  P2 := Pos('#', Rest);
  if P2 > 0 then
    Rest := Copy(Rest, 1, P2 - 1);

  // authority 与 path 的分界
  P1 := Pos('/', Rest);
  if P1 = 0 then
  begin
    Authority := Rest;
    PathQ := '/';
  end
  else
  begin
    Authority := Copy(Rest, 1, P1 - 1);
    PathQ := Copy(Rest, P1, MaxInt);
  end;

  // user[:pass]@host:port —— 认证信息不在这里处理
  P1 := LastDelimiter('@', Authority);
  if P1 > 0 then
    Authority := Copy(Authority, P1 + 1, MaxInt);

  PortStr := '';
  if Authority <> '' then
  begin
    if Authority[1] = '[' then
    begin
      // IPv6 字面量
      P1 := Pos(']', Authority);
      if P1 = 0 then
        Exit(False);
      P.Host := Copy(Authority, 2, P1 - 2);
      if (P1 < Length(Authority)) and (Authority[P1 + 1] = ':') then
        PortStr := Copy(Authority, P1 + 2, MaxInt);
    end
    else
    begin
      P1 := LastDelimiter(':', Authority);
      if P1 > 0 then
      begin
        P.Host := Copy(Authority, 1, P1 - 1);
        PortStr := Copy(Authority, P1 + 1, MaxInt);
      end
      else
        P.Host := Authority;
    end;
  end;

  if P.Host = '' then
    Exit(False);

  if PortStr <> '' then
  begin
    if not TryStrToInt(PortStr, P1) then
      Exit(False);
    if (P1 <= 0) or (P1 > 65535) then
      Exit(False);
    P.Port := Word(P1);
  end
  else if P.Secure then
    P.Port := 443
  else
    P.Port := 80;

  P.PathAndQuery := PathQ;
  if P.PathAndQuery = '' then
    P.PathAndQuery := '/';

  P1 := Pos('?', P.PathAndQuery);
  if P1 > 0 then
  begin
    P.Path := Copy(P.PathAndQuery, 1, P1 - 1);
    P.Query := Copy(P.PathAndQuery, P1 + 1, MaxInt);
  end
  else
  begin
    P.Path := P.PathAndQuery;
    P.Query := '';
  end;

  P.Valid := True;
  Result := True;
end;

function IsHttpUrl(const AUrl: string): Boolean;
var
  P: TUrlParts;
begin
  Result := SplitUrl(AUrl, P);
end;

function UrlLastSegment(const AUrl: string): string;
var
  P: TUrlParts;
  S: string;
  I: Integer;
begin
  Result := '';
  if not SplitUrl(AUrl, P) then
    Exit;
  S := P.Path;
  // 去掉结尾的 /
  while (S <> '') and (S[Length(S)] = '/') do
    Delete(S, Length(S), 1);
  I := LastDelimiter('/', S);
  if I > 0 then
    S := Copy(S, I + 1, MaxInt);
  // 去掉 ;jsessionid= 之类的路径参数
  I := Pos(';', S);
  if I > 0 then
    S := Copy(S, 1, I - 1);
  Result := UrlDecode(S);
end;

function PortSuffix(const P: TUrlParts): string;
begin
  if ((P.Scheme = 'http') and (P.Port = 80)) or
     ((P.Scheme = 'https') and (P.Port = 443)) or (P.Port = 0) then
    Result := ''
  else
    Result := ':' + IntToStr(P.Port);
end;

function ResolveUrl(const Base, Ref: string): string;
var
  P: TUrlParts;
  R: string;
begin
  R := Trim(Ref);
  if R = '' then
    Exit(Base);
  if (Pos('://', R) > 0) then
    Exit(R);
  if not SplitUrl(Base, P) then
    Exit(R);

  if R[1] = '/' then
  begin
    if (Length(R) > 1) and (R[2] = '/') then
      Result := P.Scheme + ':' + R                       // //host/path
    else
      Result := P.Scheme + '://' + P.Host + PortSuffix(P) + R;
  end
  else
  begin
    // 相对于当前目录
    if R[1] = '?' then
      Result := P.Scheme + '://' + P.Host + PortSuffix(P) + P.Path + R
    else
      Result := P.Scheme + '://' + P.Host + PortSuffix(P) +
        Copy(P.Path, 1, LastDelimiter('/', P.Path)) + R;
  end;
end;

function HostOf(const AUrl: string): string;
var
  P: TUrlParts;
begin
  if SplitUrl(AUrl, P) then
    Result := P.Host
  else
    Result := '';
end;

end.
