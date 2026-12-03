unit MDM.Bencode;
{ Bencode 编解码（BEP-3）。
  种子文件、tracker 响应、DHT/元数据都是这个格式。

  注意：bencode 的字符串是**字节串**，不是文本。info 字典的哈希就是对它的原始字节算的，
  所以解析时记下每个值在原始数据里的 [RawStart, RawEnd)，算 info_hash 时直接切这段。
  字典的键按字节处理，这里用 Latin-1 一一映射成 Delphi 的 string（无损往返）。 }

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections, System.Hash;

type
  EBencode = class(Exception);

  TBValueKind = (bvInt, bvStr, bvList, bvDict);

  TBValue = class
  private
    FKind: TBValueKind;
    FInt: Int64;
    FStr: TBytes;
    FList: TObjectList<TBValue>;
    FDict: TDictionary<string, TBValue>;
  public
    RawStart: Integer;   // 在原始数据里的起点
    RawEnd: Integer;     // 终点（不含）
    constructor Create(AKind: TBValueKind);
    destructor Destroy; override;

    property Kind: TBValueKind read FKind;
    property IntVal: Int64 read FInt write FInt;
    property StrVal: TBytes read FStr write FStr;

    function AsText: string;                 // StrVal 按 UTF-8 解码（失败则按 Latin-1）
    function AsBytes: TBytes;
    function Get(const AKey: string): TBValue;
    function GetInt(const AKey: string; ADefault: Int64 = 0): Int64;
    function GetText(const AKey: string): string;
    function Item(AIndex: Integer): TBValue;
    function Count: Integer;
    function Has(const AKey: string): Boolean;
  end;

{ 编码辅助：字符串 / 整数 / 拼接（字典的键要调用方自己按字节序排好） }
function BencStr(const ABytes: TBytes): TBytes;
function BencInt(AValue: Int64): TBytes;
function BencCat(const AParts: array of TBytes): TBytes;

{ 解析一段 bencode 数据；失败抛 EBencode }
function BencParse(const AData: TBytes): TBValue;
{ 从 AOffset 解析一个值，AConsumed 返回消耗的字节数。
  用于「bencode 字典后面紧跟原始数据」的协议（比如 ut_metadata）。 }
function BencParseAt(const AData: TBytes; AOffset: Integer; out AConsumed: Integer): TBValue;
{ 原始字节里从 AStart 到 AEnd（不含）的 SHA-1，用于 info_hash }
function Sha1Of(const AData: TBytes; AStart, AEnd: Integer): TBytes;
function ToHex(const B: TBytes): string;
function BytesOfHex(const S: string): TBytes;
{ Latin-1 一一映射：字节 ↔ 字符，无损 }
function Latin1Of(const B: TBytes): string;
function BytesOfLatin1(const S: string): TBytes;
function BytesOfText(const S: string): TBytes;
function TextOfBytes(const B: TBytes): string;

implementation

{ ---------------- 编码 ---------------- }

function BencCat(const AParts: array of TBytes): TBytes;
var
  I, Total, P: Integer;
begin
  Total := 0;
  for I := 0 to High(AParts) do
    Inc(Total, Length(AParts[I]));
  SetLength(Result, Total);
  P := 0;
  for I := 0 to High(AParts) do
  begin
    if Length(AParts[I]) > 0 then
      Move(AParts[I][0], Result[P], Length(AParts[I]));
    Inc(P, Length(AParts[I]));
  end;
end;

function BencStr(const ABytes: TBytes): TBytes;
begin
  Result := BencCat([BytesOfText(IntToStr(Length(ABytes)) + ':'), ABytes]);
end;

function BencInt(AValue: Int64): TBytes;
begin
  Result := BytesOfText('i' + IntToStr(AValue) + 'e');
end;
{ ---------------- 字节与文本 ---------------- }

function Latin1Of(const B: TBytes): string;
var
  I: Integer;
begin
  SetLength(Result, Length(B));
  for I := 0 to High(B) do
    Result[I + 1] := Char(B[I]);
end;

function BytesOfLatin1(const S: string): TBytes;
var
  I: Integer;
begin
  SetLength(Result, Length(S));
  for I := 1 to Length(S) do
    Result[I - 1] := Byte(Ord(S[I]) and $FF);
end;

function BytesOfText(const S: string): TBytes;
begin
  Result := TEncoding.UTF8.GetBytes(S);
end;

function TextOfBytes(const B: TBytes): string;
begin
  if Length(B) = 0 then
    Exit('');
  try
    Result := TEncoding.UTF8.GetString(B);
  except
    Result := Latin1Of(B);
  end;
end;

function ToHex(const B: TBytes): string;
const
  HEX = '0123456789abcdef';
var
  I: Integer;
begin
  SetLength(Result, Length(B) * 2);
  for I := 0 to High(B) do
  begin
    Result[I * 2 + 1] := HEX[(B[I] shr 4) + 1];
    Result[I * 2 + 2] := HEX[(B[I] and $0F) + 1];
  end;
end;

function BytesOfHex(const S: string): TBytes;
var
  I, H: Integer;
begin
  if Odd(Length(S)) then
    raise EBencode.Create('十六进制串长度必须是偶数');
  SetLength(Result, Length(S) div 2);
  for I := 0 to High(Result) do
  begin
    H := StrToIntDef('$' + Copy(S, I * 2 + 1, 2), -1);
    if H < 0 then
      raise EBencode.Create('十六进制串无效');
    Result[I] := Byte(H);
  end;
end;

function Sha1Of(const AData: TBytes; AStart, AEnd: Integer): TBytes;
var
  Slice: TBytes;
  H: THashSHA1;
begin
  if (AStart < 0) or (AEnd > Length(AData)) or (AEnd < AStart) then
    raise EBencode.Create('SHA-1 区间无效');
  Slice := Copy(AData, AStart, AEnd - AStart);
  H := THashSHA1.Create;   // THashSHA1 是记录（record），不需要释放
  H.Update(Slice);
  Result := H.HashAsBytes;
end;

{ ---------------- TBValue ---------------- }

constructor TBValue.Create(AKind: TBValueKind);
begin
  inherited Create;
  FKind := AKind;
  case AKind of
    bvList: FList := TObjectList<TBValue>.Create(True);
    bvDict:
      begin
        FDict := TDictionary<string, TBValue>.Create;
      end;
  end;
  RawStart := -1;
  RawEnd := -1;
end;

destructor TBValue.Destroy;
begin
  FList.Free;
  FDict.Free;
  inherited;
end;

function TBValue.AsBytes: TBytes;
begin
  Result := FStr;
end;

function TBValue.AsText: string;
begin
  Result := TextOfBytes(FStr);
end;

function TBValue.Get(const AKey: string): TBValue;
var
  V: TBValue;
begin
  Result := nil;
  if (FKind <> bvDict) or (FDict = nil) then
    Exit;
  if FDict.TryGetValue(AKey, V) then
    Result := V;
end;

function TBValue.Has(const AKey: string): Boolean;
begin
  Result := (FKind = bvDict) and (FDict <> nil) and FDict.ContainsKey(AKey);
end;

function TBValue.GetInt(const AKey: string; ADefault: Int64): Int64;
var
  V: TBValue;
begin
  V := Get(AKey);
  if (V <> nil) and (V.Kind = bvInt) then
    Result := V.IntVal
  else
    Result := ADefault;
end;

function TBValue.GetText(const AKey: string): string;
var
  V: TBValue;
begin
  V := Get(AKey);
  if (V <> nil) and (V.Kind = bvStr) then
    Result := V.AsText
  else
    Result := '';
end;

function TBValue.Item(AIndex: Integer): TBValue;
begin
  if (FKind = bvList) and (AIndex >= 0) and (AIndex < FList.Count) then
    Result := FList[AIndex]
  else
    Result := nil;
end;

function TBValue.Count: Integer;
begin
  case FKind of
    bvList: Result := FList.Count;
    bvDict: Result := FDict.Count;
  else
    Result := 0;
  end;
end;

{ ---------------- 解析 ---------------- }

type
  TParser = record
    Data: TBytes;
    Pos: Integer;
  end;

function IsDigit(C: Char): Boolean;
begin
  Result := (C >= '0') and (C <= '9');
end;

function ParseValue(var P: TParser): TBValue;

  function Peek: Char;
  begin
    if P.Pos >= Length(P.Data) then
      raise EBencode.Create('bencode 数据提前结束');
    Result := Char(P.Data[P.Pos]);
  end;

  function ReadIntUntil(ADelim: Char): Int64;
  var
    StartPos: Integer;
    S: string;
  begin
    StartPos := P.Pos;
    while (P.Pos < Length(P.Data)) and (Char(P.Data[P.Pos]) <> ADelim) do
      Inc(P.Pos);
    if P.Pos >= Length(P.Data) then
      raise EBencode.Create('bencode 数字没有结束符');
    S := Latin1Of(Copy(P.Data, StartPos, P.Pos - StartPos));
    Inc(P.Pos); // 跳过结束符
    if S = '' then
      raise EBencode.Create('bencode 数字为空');
    Result := StrToInt64(S);
  end;

var
  V: TBValue;
  Key: string;
  Len: Integer;
begin
  if P.Pos >= Length(P.Data) then
    raise EBencode.Create('bencode 数据为空');

  case Peek of
    'i':
      begin
        Inc(P.Pos);
        V := TBValue.Create(bvInt);
        V.RawStart := P.Pos - 1;
        V.IntVal := ReadIntUntil('e');
        V.RawEnd := P.Pos;
      end;
    'l':
      begin
        V := TBValue.Create(bvList);
        V.RawStart := P.Pos;
        Inc(P.Pos);
        while Peek <> 'e' do
          V.FList.Add(ParseValue(P));
        Inc(P.Pos);
        V.RawEnd := P.Pos;
      end;
    'd':
      begin
        V := TBValue.Create(bvDict);
        V.RawStart := P.Pos;
        Inc(P.Pos);
        while Peek <> 'e' do
        begin
          // 键必须是字符串
          if not IsDigit(Peek) then
            raise EBencode.Create('bencode 字典键必须是字符串');
          Len := 0;
          while (P.Pos < Length(P.Data)) and IsDigit(Char(P.Data[P.Pos])) do
          begin
            Len := Len * 10 + (Byte(P.Data[P.Pos]) - Ord('0'));
            Inc(P.Pos);
          end;
          if (P.Pos >= Length(P.Data)) or (Char(P.Data[P.Pos]) <> ':') then
            raise EBencode.Create('bencode 字符串缺少冒号');
          Inc(P.Pos);
          if P.Pos + Len > Length(P.Data) then
            raise EBencode.Create('bencode 字符串越界');
          Key := Latin1Of(Copy(P.Data, P.Pos, Len));
          Inc(P.Pos, Len);
          V.FDict.AddOrSetValue(Key, ParseValue(P));
        end;
        Inc(P.Pos);
        V.RawEnd := P.Pos;
      end;
  else
    if IsDigit(Peek) then
    begin
      V := TBValue.Create(bvStr);
      V.RawStart := P.Pos;
      Len := 0;
      while (P.Pos < Length(P.Data)) and IsDigit(Char(P.Data[P.Pos])) do
      begin
        Len := Len * 10 + (Byte(P.Data[P.Pos]) - Ord('0'));
        Inc(P.Pos);
      end;
      if (P.Pos >= Length(P.Data)) or (Char(P.Data[P.Pos]) <> ':') then
        raise EBencode.Create('bencode 字符串缺少冒号');
      Inc(P.Pos);
      if P.Pos + Len > Length(P.Data) then
        raise EBencode.Create('bencode 字符串越界');
      V.StrVal := Copy(P.Data, P.Pos, Len);
      Inc(P.Pos, Len);
      V.RawEnd := P.Pos;
    end
    else
      raise EBencode.CreateFmt('bencode 无法识别的字符 %s', [Peek]);
  end;

  Result := V;
end;

function BencParseAt(const AData: TBytes; AOffset: Integer;
  out AConsumed: Integer): TBValue;
var
  P: TParser;
begin
  P.Data := AData;
  P.Pos := AOffset;
  Result := ParseValue(P);
  AConsumed := P.Pos - AOffset;
end;

function BencParse(const AData: TBytes): TBValue;
var
  P: TParser;
begin
  P.Data := AData;
  P.Pos := 0;
  Result := ParseValue(P);
  // 允许尾部空白；但多余数据说明格式不对，还是严格一点
  if P.Pos <> Length(AData) then
  begin
    Result.Free;
    raise EBencode.CreateFmt('bencode 尾部有多余数据（位置 %d / %d）', [P.Pos, Length(AData)]);
  end;
end;

end.
