unit MDM.Naming;
{ 文件名规则。移植并简化自 Rust 版 crates/engine/src/naming.rs：
   优先 Content-Disposition，其次地址最后一段，再做 Windows 合法化。
   另外提供 .mdm.part / .mdm.json 的命名与防重名（a.zip -> a (2).zip）。 }

interface

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils, MDM.Url;

{ 服务器给出的文件名：Content-Disposition 的 filename* / filename，否则地址最后一段 }
function FileNameFromResponse(const ContentDisposition, ContentType, AUrl: string): string;
{ RFC 5987 的 filename* 与普通 filename }
function FileNameFromDisposition(const Value: string): string;
{ 变成一个可安全用作文件名的单段名称（不含目录分隔符） }
function SanitizeFileName(const S: string): string;
{ 已知类型补扩展名（仅当原名没有扩展名或扩展名是脚本/网页时） }
function WithTypeExtension(const Name, ContentType: string): string;

function PartPath(const Dest: string): string;
function StatePath(const Dest: string): string;

{ 在目录中找一个不冲突的完整路径；Name 已去掉非法字符 }
function UniquePath(const Dir, Name: string): string;
{ 改名：杀毒 / OneDrive 可能短暂占用新文件，会重试；还不行就复制 + 删源 }
function MoveFileRobust(const ASrc, ADst: string): Boolean;

implementation

const
  RESERVED_NAMES: array[0..21] of string = (
    'CON', 'PRN', 'AUX', 'NUL',
    'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
    'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9');

  SCRIPT_EXT: array[0..11] of string = (
    'php', 'asp', 'aspx', 'jsp', 'cgi', 'do', 'action', 'ashx', 'asmx',
    'pl', 'py', 'html');

  TYPE_MAP: array[0..24, 0..1] of string = (
    ('application/zip', 'zip'), ('application/x-7z-compressed', '7z'),
    ('application/x-rar-compressed', 'rar'), ('application/vnd.rar', 'rar'),
    ('application/x-tar', 'tar'), ('application/gzip', 'gz'),
    ('application/pdf', 'pdf'), ('application/x-msdownload', 'exe'),
    ('application/vnd.microsoft.portable-executable', 'exe'),
    ('application/x-iso9660-image', 'iso'),
    ('application/vnd.android.package-archive', 'apk'),
    ('application/msword', 'doc'),
    ('application/vnd.openxmlformats-officedocument.wordprocessingml.document', 'docx'),
    ('application/vnd.ms-excel', 'xls'),
    ('application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'xlsx'),
    ('application/vnd.ms-powerpoint', 'ppt'),
    ('application/vnd.openxmlformats-officedocument.presentationml.presentation', 'pptx'),
    ('image/jpeg', 'jpg'), ('image/png', 'png'), ('image/gif', 'gif'),
    ('image/webp', 'webp'), ('image/svg+xml', 'svg'),
    ('video/mp4', 'mp4'), ('video/x-matroska', 'mkv'), ('audio/mpeg', 'mp3'));

procedure SplitStemExt(const Name: string; out Stem, Ext: string);
var
  I: Integer;
begin
  Stem := Name;
  Ext := '';
  I := LastDelimiter('.', Name);
  if (I <= 1) or (I = Length(Name)) then
    Exit; // .profile / 无扩展名 / 结尾是点
  // "Mr. Smith" 这种：点后有空格就不当作扩展名
  if Pos(' ', Copy(Name, I + 1, MaxInt)) > 0 then
    Exit;
  Stem := Copy(Name, 1, I - 1);
  Ext := Copy(Name, I + 1, MaxInt);
end;

function IsScriptExt(const Ext: string): Boolean;
var
  I: Integer;
  E: string;
begin
  E := LowerCase(Ext);
  for I := Low(SCRIPT_EXT) to High(SCRIPT_EXT) do
    if E = SCRIPT_EXT[I] then
      Exit(True);
  Result := False;
end;

function ExtForType(const ContentType: string): string;
var
  I: Integer;
  T: string;
begin
  Result := '';
  T := LowerCase(Trim(ContentType));
  I := Pos(';', T);
  if I > 0 then
    T := Trim(Copy(T, 1, I - 1));
  for I := Low(TYPE_MAP) to High(TYPE_MAP) do
    if T = TYPE_MAP[I, 0] then
      Exit(TYPE_MAP[I, 1]);
end;

function FileNameFromDisposition(const Value: string): string;
var
  S, Part, Key: string;
  P, I: Integer;

  function Unquote(const X: string): string;
  begin
    Result := Trim(X);
    if (Length(Result) >= 2) and (Result[1] = '"') and
       (Result[Length(Result)] = '"') then
      Result := Copy(Result, 2, Length(Result) - 2);
  end;

begin
  Result := '';
  S := Trim(Value);
  if S = '' then
    Exit;

  // 先找 RFC 5987 的 filename*=UTF-8''%E4%B8%AD.zip
  I := Pos('filename*=', LowerCase(S));
  if I > 0 then
  begin
    Part := Copy(S, I + Length('filename*='), MaxInt);
    P := Pos(';', Part);
    if P > 0 then
      Part := Copy(Part, 1, P - 1);
    Part := Unquote(Trim(Part));
    // 去掉 charset'lang'
    P := Pos('''', Part);
    if P > 0 then
    begin
      Part := Copy(Part, P + 1, MaxInt);
      P := Pos('''', Part);
      if P > 0 then
        Part := Copy(Part, P + 1, MaxInt);
    end;
    Result := UrlDecode(Part);
    if Result <> '' then
      Exit;
  end;

  // 再找普通的 filename=
  S := Value;
  I := Pos('filename=', LowerCase(S));
  if I > 0 then
  begin
    Part := Copy(S, I + Length('filename='), MaxInt);
    P := Pos(';', Part);
    if P > 0 then
      Part := Copy(Part, 1, P - 1);
    Result := Unquote(Part);
  end;

  // Content-Disposition 里可能带路径（老服务器），只取最后一段
  if Result <> '' then
  begin
    Key := StringReplace(Result, '/', '\', [rfReplaceAll]);
    P := LastDelimiter('\', Key);
    if P > 0 then
      Result := Copy(Key, P + 1, MaxInt);
  end;
end;

function SanitizeFileName(const S: string): string;
var
  I: Integer;
  C: Char;
  Stem, Ext, Base: string;
begin
  Result := '';
  Stem := '';
  Ext := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    case C of
      '\', '/', ':', '*', '?', '"', '<', '>', '|':
        Result := Result + '_';
      #0..#31:
        Result := Result + '_';
    else
      Result := Result + C;
    end;
  end;

  Result := Trim(Result);
  // Windows 不允许结尾的点和空格
  while (Result <> '') and ((Result[Length(Result)] = '.') or
        (Result[Length(Result)] = ' ')) do
    Delete(Result, Length(Result), 1);

  SplitStemExt(Result, Stem, Ext);
  Base := UpperCase(Stem);
  for I := Low(RESERVED_NAMES) to High(RESERVED_NAMES) do
    if Base = RESERVED_NAMES[I] then
    begin
      Result := '_' + Result;
      Break;
    end;

  // 太长的名字会撞上 260 字符路径限制：截断主名，保留扩展名
  if Length(Result) > 150 then
  begin
    if Ext <> '' then
      Result := Copy(Stem, 1, 150 - Length(Ext) - 1) + '.' + Ext
    else
      Result := Copy(Result, 1, 150);
  end;

  if Result = '' then
    Result := 'download';
end;

function WithTypeExtension(const Name, ContentType: string): string;
var
  Stem, Ext, T: string;
begin
  Result := Name;
  SplitStemExt(Name, Stem, Ext);
  if (Ext = '') or IsScriptExt(Ext) then
  begin
    T := ExtForType(ContentType);
    if T <> '' then
    begin
      if Ext <> '' then
        Result := Stem + '.' + T
      else
        Result := Name + '.' + T;
    end;
  end;
end;

function FileNameFromResponse(const ContentDisposition, ContentType, AUrl: string): string;
var
  N: string;
begin
  N := FileNameFromDisposition(ContentDisposition);
  if N = '' then
    N := UrlLastSegment(AUrl);
  N := SanitizeFileName(N);
  Result := WithTypeExtension(N, ContentType);
  if Result = '' then
    Result := 'download';
end;

function PartPath(const Dest: string): string;
begin
  Result := Dest + '.mdm.part';
end;

function StatePath(const Dest: string): string;
begin
  Result := Dest + '.mdm.json';
end;

function UniquePath(const Dir, Name: string): string;
var
  Base, Ext, Candidate: string;
  N: Integer;
  Stem: string;
begin
  if not TDirectory.Exists(Dir) then
    TDirectory.CreateDirectory(Dir);

  Result := TPath.Combine(Dir, Name);
  if not TFile.Exists(Result) and not TFile.Exists(PartPath(Result)) then
    Exit;

  SplitStemExt(Name, Stem, Ext);
  if Ext <> '' then
    Base := Stem
  else
    Base := Name;
  N := 2;
  while True do
  begin
    if Ext <> '' then
      Candidate := Format('%s (%d).%s', [Base, N, Ext])
    else
      Candidate := Format('%s (%d)', [Base, N]);
    Result := TPath.Combine(Dir, Candidate);
    if not TFile.Exists(Result) and not TFile.Exists(PartPath(Result)) then
      Exit;
    Inc(N);
    if N > 10000 then
      Break;
  end;
end;

{ 改名：短暂占用（杀毒、OneDrive、索引服务）会返回 access denied，重试几次；
  仍然不行就退回到「复制 + 删源」，保证下载结果能落到最终文件名上。 }
function MoveFileRobust(const ASrc, ADst: string): Boolean;
var
  I: Integer;
begin
  for I := 0 to 19 do
  begin
    if Winapi.Windows.MoveFile(PChar(ASrc), PChar(ADst)) then
      Exit(True);
    Sleep(60);
  end;
  Result := Winapi.Windows.CopyFile(PChar(ASrc), PChar(ADst), False);
  if Result then
  begin
    // 删不掉源文件也不算失败：目标文件已经好了
    System.SysUtils.DeleteFile(ASrc);
  end;
end;

end.
