unit MDM.Torrent;
{ .torrent 文件与 magnet 链接的解析。

  - info_hash 是 info 字典原始字节的 SHA-1（不是重新编码后的），解析时用 Bencode 记下的区间。
  - 多文件种子把各文件的 length 依次累加成整个数据流的偏移，写盘时按偏移拆回各文件。
  - magnet：支持 btih 的 40 位十六进制与 32 位 Base32；只认 tr= 里的 tracker
    （本实现没有 DHT，所以 magnet 必须带 tracker 才找得到 peer）。 }

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections, System.Math,
  System.IOUtils, System.Hash, System.NetEncoding, MDM.Bencode;

type
  ETorrent = class(Exception);

  TTorrentFile = record
    Path: string;     // 相对路径，用 \ 分隔
    Length: Int64;
    Offset: Int64;    // 在整个数据流里的起点
  end;

  TTorrentInfo = class
  private
    FInfoHash: TBytes;
    FName: string;
    FPieceLength: Int64;
    FPieces: TBytes;
    FFiles: TArray<TTorrentFile>;
    FTotalLength: Int64;
    FTrackers: TArray<string>;
    FComment: string;
    FCreatedBy: string;
    FIsPrivate: Boolean;
  public
    property InfoHash: TBytes read FInfoHash;
    property Name: string read FName;
    property PieceLength: Int64 read FPieceLength;
    property Pieces: TBytes read FPieces;
    property Files: TArray<TTorrentFile> read FFiles;
    property TotalLength: Int64 read FTotalLength;
    property Trackers: TArray<string> read FTrackers;
    property Comment: string read FComment;
    property CreatedBy: string read FCreatedBy;
    property IsPrivate: Boolean read FIsPrivate;

    function PieceCount: Integer;
    function PieceSize(AIndex: Integer): Int64;
    function PieceHash(AIndex: Integer): TBytes;
    function IsSingleFile: Boolean;
    function InfoHashHex: string;
  end;

  TMagnet = record
    Valid: Boolean;
    InfoHash: TBytes;
    DisplayName: string;
    Trackers: TArray<string>;
  end;

function ParseTorrent(const AData: TBytes): TTorrentInfo;
function LoadTorrentFile(const APath: string): TTorrentInfo;
function ParseMagnet(const AUrl: string): TMagnet;
function IsMagnet(const AUrl: string): Boolean;
{ 本地 .torrent 文件路径（不是 http/magnet） }
function IsTorrentPath(const AUrl: string): Boolean;

{ 生成一个单文件种子（测试和自造种子用）。返回 torrent 的字节 }
function BuildTorrent(const AName, AAnnounce: string; const AData: TBytes;
  APieceLength: Integer): TBytes;

implementation

{ ---------------- TTorrentInfo ---------------- }

function TTorrentInfo.PieceCount: Integer;
begin
  Result := Length(FPieces) div 20;
end;

function TTorrentInfo.PieceSize(AIndex: Integer): Int64;
var
  Left: Int64;
begin
  if (AIndex < 0) or (AIndex >= PieceCount) then
    Exit(0);
  Result := FPieceLength;
  Left := FTotalLength - Int64(AIndex) * FPieceLength;
  if Left < Result then
    Result := Left;
end;

function TTorrentInfo.PieceHash(AIndex: Integer): TBytes;
begin
  if (AIndex < 0) or (AIndex >= PieceCount) then
    Exit(nil);
  Result := Copy(FPieces, AIndex * 20, 20);
end;

function TTorrentInfo.IsSingleFile: Boolean;
begin
  Result := Length(FFiles) = 1;
end;

function TTorrentInfo.InfoHashHex: string;
begin
  Result := ToHex(FInfoHash);
end;

{ ---------------- 解析种子 ---------------- }

function CleanPathPart(const S: string): string;
begin
  Result := S;
  Result := StringReplace(Result, '/', '_', [rfReplaceAll]);
  Result := StringReplace(Result, '\', '_', [rfReplaceAll]);
  Result := StringReplace(Result, ':', '_', [rfReplaceAll]);
  if (Result = '..') or (Result = '.') then
    Result := '_';
  Result := Trim(Result);
end;

function ParseTorrent(const AData: TBytes): TTorrentInfo;
var
  Root, Info: TBValue;
  FilesNode, FileNode, PathNode: TBValue;
  PiecesNode: TBValue;
  I, J: Integer;
  Offset: Int64;
  RelPath: string;
  AnnounceList: TBValue;
  Trackers: TList<string>;
  SingleLength: Int64;

  procedure AddTracker(const S: string);
  begin
    if (Trim(S) <> '') and (Trackers.IndexOf(Trim(S)) < 0) then
      Trackers.Add(Trim(S));
  end;

begin
  Root := BencParse(AData);
  try
    if Root.Kind <> bvDict then
      raise ETorrent.Create('种子文件根节点不是字典');
    Info := Root.Get('info');
    if (Info = nil) or (Info.Kind <> bvDict) then
      raise ETorrent.Create('种子文件缺少 info 字典');

    Result := TTorrentInfo.Create;
    try
      // info_hash 用 info 字典的原始字节
      if (Info.RawStart < 0) or (Info.RawEnd <= Info.RawStart) then
        raise ETorrent.Create('无法定位 info 字典的原始字节');
      Result.FInfoHash := Sha1Of(AData, Info.RawStart, Info.RawEnd);
      if Length(Result.FInfoHash) <> 20 then
        raise ETorrent.Create('info_hash 计算失败');

      Result.FName := CleanPathPart(Info.GetText('name'));
      if Result.FName = '' then
        raise ETorrent.Create('种子缺少 name');

      Result.FPieceLength := Info.GetInt('piece length', 0);
      if Result.FPieceLength <= 0 then
        raise ETorrent.Create('种子缺少 piece length');

      PiecesNode := Info.Get('pieces');
      if (PiecesNode = nil) or (PiecesNode.Kind <> bvStr) then
        raise ETorrent.Create('种子缺少 pieces');
      Result.FPieces := PiecesNode.StrVal;
      if (Length(Result.FPieces) mod 20) <> 0 then
        raise ETorrent.Create('pieces 长度不是 20 的倍数');

      Result.FIsPrivate := Info.GetInt('private', 0) = 1;
      Result.FComment := Root.GetText('comment');
      Result.FCreatedBy := Root.GetText('created by');

      // 单文件：info.length；多文件：info.files
      FilesNode := Info.Get('files');
      if FilesNode = nil then
      begin
        SingleLength := Info.GetInt('length', -1);
        if SingleLength < 0 then
          raise ETorrent.Create('种子既没有 length 也没有 files');
        SetLength(Result.FFiles, 1);
        Result.FFiles[0].Path := Result.FName;
        Result.FFiles[0].Length := SingleLength;
        Result.FFiles[0].Offset := 0;
        Result.FTotalLength := SingleLength;
      end
      else
      begin
        if FilesNode.Kind <> bvList then
          raise ETorrent.Create('files 不是列表');
        SetLength(Result.FFiles, FilesNode.Count);
        Offset := 0;
        for I := 0 to FilesNode.Count - 1 do
        begin
          FileNode := FilesNode.Item(I);
          if (FileNode = nil) or (FileNode.Kind <> bvDict) then
            raise ETorrent.Create('files 里有非字典项');
          PathNode := FileNode.Get('path');
          if (PathNode = nil) or (PathNode.Kind <> bvList) or (PathNode.Count = 0) then
            raise ETorrent.Create('files 项缺少 path');
          RelPath := '';
          for J := 0 to PathNode.Count - 1 do
          begin
            if J > 0 then
              RelPath := RelPath + '\';
            RelPath := RelPath + CleanPathPart(PathNode.Item(J).AsText);
          end;
          Result.FFiles[I].Path := RelPath;
          Result.FFiles[I].Length := FileNode.GetInt('length', 0);
          Result.FFiles[I].Offset := Offset;
          Inc(Offset, Result.FFiles[I].Length);
        end;
        Result.FTotalLength := Offset;
      end;

      if Result.FTotalLength <= 0 then
        raise ETorrent.Create('种子里的文件总长度为 0');
      if Result.PieceCount <> (Result.FTotalLength + Result.FPieceLength - 1) div Result.FPieceLength then
        raise ETorrent.CreateFmt('pieces 数量与文件长度不符（%d 块 / %d 字节）',
          [Result.PieceCount, Result.FTotalLength]);

      // tracker：announce + announce-list
      Trackers := TList<string>.Create;
      try
        AddTracker(Root.GetText('announce'));
        AnnounceList := Root.Get('announce-list');
        if (AnnounceList <> nil) and (AnnounceList.Kind = bvList) then
          for I := 0 to AnnounceList.Count - 1 do
            if (AnnounceList.Item(I) <> nil) and (AnnounceList.Item(I).Kind = bvList) then
              for J := 0 to AnnounceList.Item(I).Count - 1 do
                AddTracker(AnnounceList.Item(I).Item(J).AsText)
            else
              AddTracker(AnnounceList.Item(I).AsText);
        Result.FTrackers := Trackers.ToArray;
      finally
        Trackers.Free;
      end;

      // 注意：这里不强制要求 tracker。magnet 取到的元数据只有 info 字典，
      // tracker 来自 magnet 的 tr=；调用方自己判断有没有可用 tracker。
    except
      Result.Free;
      raise;
    end;
  finally
    Root.Free;
  end;
end;

function LoadTorrentFile(const APath: string): TTorrentInfo;
var
  Data: TBytes;
begin
  Data := TFile.ReadAllBytes(APath);
  Result := ParseTorrent(Data);
end;

{ ---------------- magnet ---------------- }

function IsMagnet(const AUrl: string): Boolean;
begin
  Result := SameText(Copy(Trim(AUrl), 1, 7), 'magnet:');
end;

function IsTorrentPath(const AUrl: string): Boolean;
var
  S: string;
begin
  S := Trim(AUrl);
  Result := (Pos('://', S) = 0) and SameText(ExtractFileExt(S), '.torrent');
end;

function Base32Decode(const S: string): TBytes;
const
  ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
var
  I, Bits, Value: Integer;
  C: Char;
  Idx: Integer;
  OutLen: Integer;
begin
  Bits := 0;
  Value := 0;
  OutLen := 0;
  SetLength(Result, Length(S) * 5 div 8 + 1);
  for I := 1 to Length(S) do
  begin
    C := UpCase(S[I]);
    Idx := Pos(C, ALPHABET);
    if Idx = 0 then
    begin
      if C = '=' then
        Break;
      raise ETorrent.Create('magnet 的 btih Base32 无效');
    end;
    Value := (Value shl 5) or (Idx - 1);
    Inc(Bits, 5);
    if Bits >= 8 then
    begin
      Dec(Bits, 8);
      Result[OutLen] := Byte((Value shr Bits) and $FF);
      Inc(OutLen);
    end;
  end;
  SetLength(Result, OutLen);
end;

function UrlDecode(const S: string): string;
begin
  try
    Result := TNetEncoding.URL.Decode(S);
  except
    Result := S;
  end;
end;

function ParseMagnet(const AUrl: string): TMagnet;
var
  S, Params, PairStr: string;
  Pairs: TStringList;
  I, P, Eq: Integer;
  Key, Val: string;
  Trackers: TList<string>;
  BTIH: string;
begin
  Result.Valid := False;
  Result.InfoHash := nil;
  Result.DisplayName := '';
  Result.Trackers := nil;

  S := Trim(AUrl);
  if not IsMagnet(S) then
    Exit;

  P := Pos('?', S);
  if P = 0 then
    Exit;
  Params := Copy(S, P + 1, MaxInt);
  // 去掉 fragment
  P := Pos('#', Params);
  if P > 0 then
    Params := Copy(Params, 1, P - 1);

  Trackers := TList<string>.Create;
  Pairs := TStringList.Create;
  try
    Pairs.Delimiter := '&';
    Pairs.StrictDelimiter := True;
    Pairs.DelimitedText := Params;

    for I := 0 to Pairs.Count - 1 do
    begin
      PairStr := Pairs[I];
      Eq := Pos('=', PairStr);
      if Eq = 0 then
        Continue;
      Key := LowerCase(Copy(PairStr, 1, Eq - 1));
      Val := Copy(PairStr, Eq + 1, MaxInt);

      if Key = 'xt' then
      begin
        Val := UrlDecode(Val);
        if SameText(Copy(Val, 1, 9), 'urn:btih:') then
        begin
          BTIH := Copy(Val, 10, MaxInt);
          if Length(BTIH) = 40 then
            Result.InfoHash := BytesOfHex(LowerCase(BTIH))
          else if Length(BTIH) = 32 then
            Result.InfoHash := Base32Decode(BTIH)
          else
            raise ETorrent.CreateFmt('magnet 的 btih 长度不对（%d）', [Length(BTIH)]);
        end;
      end
      else if Key = 'dn' then
        Result.DisplayName := UrlDecode(Val)
      else if Key = 'tr' then
      begin
        Val := UrlDecode(Val);
        if (Val <> '') and (Trackers.IndexOf(Val) < 0) then
          Trackers.Add(Val);
      end;
    end;

    Result.Trackers := Trackers.ToArray;
  finally
    Pairs.Free;
    Trackers.Free;
  end;

  if Length(Result.InfoHash) <> 20 then
    raise ETorrent.Create('magnet 缺少 xt=urn:btih');
  // 没有 tr= 也行：引擎会退到 DHT 找 peer
  Result.Valid := True;
end;

{ ---------------- 生成种子（测试用） ---------------- }

function BencStr(const S: string): TBytes;
var
  B: TBytes;
begin
  B := BytesOfText(S);
  Result := BytesOfText(IntToStr(Length(B)) + ':') + B;
end;

function BencStrRaw(const B: TBytes): TBytes;
begin
  Result := BytesOfText(IntToStr(Length(B)) + ':') + B;
end;

function Concat(const Parts: array of TBytes): TBytes;
var
  I, Total, Pos: Integer;
begin
  Total := 0;
  for I := 0 to High(Parts) do
    Inc(Total, Length(Parts[I]));
  SetLength(Result, Total);
  Pos := 0;
  for I := 0 to High(Parts) do
  begin
    if Length(Parts[I]) > 0 then
      Move(Parts[I][0], Result[Pos], Length(Parts[I]));
    Inc(Pos, Length(Parts[I]));
  end;
end;

function BuildTorrent(const AName, AAnnounce: string; const AData: TBytes;
  APieceLength: Integer): TBytes;
var
  Pieces: TBytes;
  PieceCount, I: Integer;
  Hash: TBytes;
  H1: THashSHA1;
  Info: TBytes;
begin
  PieceCount := (Length(AData) + APieceLength - 1) div APieceLength;
  SetLength(Pieces, PieceCount * 20);
  for I := 0 to PieceCount - 1 do
  begin
    H1 := THashSHA1.Create;
    H1.Update(Copy(AData, I * APieceLength, APieceLength));
    Hash := H1.HashAsBytes;
    Move(Hash[0], Pieces[I * 20], 20);
  end;

  Info := Concat([
    BencStr('name'), BencStr(AName),
    BencStr('piece length'), BytesOfText('i' + IntToStr(APieceLength) + 'e'),
    BencStr('length'), BytesOfText('i' + IntToStr(Length(AData)) + 'e'),
    BencStr('pieces'), BencStrRaw(Pieces)
  ]);
  Info := Concat([BytesOfText('d'), Info, BytesOfText('e')]);

  Result := Concat([
    BytesOfText('d'),
    BencStr('announce'), BencStr(AAnnounce),
    BencStr('info'), Info,
    BytesOfText('e')
  ]);
end;

end.
