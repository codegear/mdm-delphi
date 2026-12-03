unit MDM.Tracker;
{ HTTP tracker 的 announce（BEP-3 / BEP-23 的 compact 格式）。
  只支持 http/https tracker（udp:// 的 tracker 不支持，会在结果里说明）。 }

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections,
  MDM.Types, MDM.Bencode, MDM.Url, MDM.Http;

type
  TPeerAddr = record
    Host: string;
    Port: Word;
  end;

  TTrackerAnswer = record
    Ok: Boolean;
    Peers: TArray<TPeerAddr>;
    Interval: Integer;
    Warning: string;
    Failure: string;
  end;

{ 把二进制字节按 URL 规则转义（info_hash / peer_id 是原始字节） }
function PercentEncodeBytes(const B: TBytes): string;
{ announce 一次。失败时 Ok=False，Failure 里是原因 }
function Announce(const ATrackerUrl: string; const AInfoHash: TBytes;
  APort: Word; AUploaded, ADownloaded, ALeft: Int64;
  const APeerId: TBytes; AEvent: string): TTrackerAnswer;
{ 20 字节的 peer id：-MD0100- 加 12 个十六进制数字 }
function MakePeerId: TBytes;

implementation

function PercentEncodeBytes(const B: TBytes): string;
const
  HEX: array[0..15] of Char = ('0', '1', '2', '3', '4', '5', '6', '7',
    '8', '9', 'A', 'B', 'C', 'D', 'E', 'F');
var
  I: Integer;
  C: Byte;
  function Unreserved(Bt: Byte): Boolean;
  begin
    Result := ((Bt >= Ord('A')) and (Bt <= Ord('Z'))) or
              ((Bt >= Ord('a')) and (Bt <= Ord('z'))) or
              ((Bt >= Ord('0')) and (Bt <= Ord('9'))) or
              (Bt = Ord('-')) or (Bt = Ord('_')) or (Bt = Ord('.')) or (Bt = Ord('~'));
  end;
begin
  Result := '';
  for I := 0 to High(B) do
  begin
    C := B[I];
    if Unreserved(C) then
      Result := Result + Char(C)
    else
      Result := Result + '%' + HEX[C shr 4] + HEX[C and $0F];
  end;
end;

function MakePeerId: TBytes;
var
  S: string;
  I: Integer;
begin
  // -MD0100- 是 8 字节前缀，后面 12 字节用十六进制（总长 20）
  Randomize;
  S := '-MD0100-';
  for I := 1 to 12 do
    S := S + IntToHex(Random(16), 1);
  Result := BytesOfLatin1(LowerCase(S));
end;

function Announce(const ATrackerUrl: string; const AInfoHash: TBytes;
  APort: Word; AUploaded, ADownloaded, ALeft: Int64;
  const APeerId: TBytes; AEvent: string): TTrackerAnswer;
var
  Url, Sep: string;
  Client: THttpClient;
  Resp: THttpResponse;
  Root: TBValue;
  PeersNode: TBValue;
  Compact: TBytes;
  I, Count: Integer;
  List: TList<TPeerAddr>;
  Item: TBValue;
  Ip: string;
  Buf: TBytes;
  Total, N: Integer;
  Addr: TPeerAddr;
begin
  Result.Ok := False;
  Result.Peers := nil;
  Result.Interval := 1800;
  Result.Warning := '';
  Result.Failure := '';

  if SameText(Copy(ATrackerUrl, 1, 6), 'udp://') then
  begin
    Result.Failure := 'UDP tracker 不支持（只支持 http/https）';
    Exit;
  end;
  if not (SameText(Copy(ATrackerUrl, 1, 7), 'http://') or
          SameText(Copy(ATrackerUrl, 1, 8), 'https://')) then
  begin
    Result.Failure := '不认识的 tracker 协议：' + ATrackerUrl;
    Exit;
  end;

  if Pos('?', ATrackerUrl) > 0 then
    Sep := '&'
  else
    Sep := '?';

  Url := ATrackerUrl + Sep +
    'info_hash=' + PercentEncodeBytes(AInfoHash) +
    '&peer_id=' + PercentEncodeBytes(APeerId) +
    '&port=' + IntToStr(APort) +
    '&uploaded=' + IntToStr(AUploaded) +
    '&downloaded=' + IntToStr(ADownloaded) +
    '&left=' + IntToStr(ALeft) +
    '&compact=1&numwant=50';
  if AEvent <> '' then
    Url := Url + '&event=' + AEvent;

  Client := THttpClient.Create('MDM-BT/1.0', 15000, 30000);
  try
    try
      Resp := Client.Get(Url, nil);
    except
      on E: Exception do
      begin
        Result.Failure := '连接 tracker 失败：' + E.Message;
        Exit;
      end;
    end;
    try
      if Resp.Status <> 200 then
      begin
        Result.Failure := Format('tracker 返回 HTTP %d', [Resp.Status]);
        Exit;
      end;
      // 正文只能是 bencode；这里借 Read 把整个响应读进来
      SetLength(Buf, 64 * 1024);
      Total := 0;
      repeat
        N := Client.Read(Buf[Total], Length(Buf) - Total);
        if N < 0 then
          Break;
        if N = 0 then
          Break;
        Inc(Total, N);
        if Total = Length(Buf) then
          SetLength(Buf, Length(Buf) * 2);
      until False;
      SetLength(Buf, Total);

      if Total = 0 then
      begin
        Result.Failure := 'tracker 返回了空响应';
        Exit;
      end;

      try
        Root := BencParse(Buf);
      except
        on E: Exception do
        begin
          Result.Failure := 'tracker 响应不是有效 bencode：' + E.Message;
          Exit;
        end;
      end;
      try
        Result.Failure := Root.GetText('failure reason');
        Result.Warning := Root.GetText('warning message');
        Result.Interval := Integer(Root.GetInt('interval', 1800));
        if Result.Failure <> '' then
          Exit;

        PeersNode := Root.Get('peers');
        List := TList<TPeerAddr>.Create;
        try
          if PeersNode = nil then
            Result.Failure := 'tracker 响应里没有 peers'
          else if PeersNode.Kind = bvStr then
          begin
            // compact: 每 6 字节 = 4 字节 IP + 2 字节端口（大端）
            Compact := PeersNode.StrVal;
            Count := Length(Compact) div 6;
            for I := 0 to Count - 1 do
            begin
              Ip := Format('%d.%d.%d.%d', [Compact[I * 6], Compact[I * 6 + 1],
                Compact[I * 6 + 2], Compact[I * 6 + 3]]);
              Addr.Host := Ip;
              Addr.Port := Word((Compact[I * 6 + 4] shl 8) or Compact[I * 6 + 5]);
              List.Add(Addr);
            end;
          end
          else if PeersNode.Kind = bvList then
          begin
            for I := 0 to PeersNode.Count - 1 do
            begin
              Item := PeersNode.Item(I);
              if (Item <> nil) and (Item.Kind = bvDict) then
                Addr.Host := Item.GetText('ip');
                Addr.Port := Word(Item.GetInt('port', 0));
                List.Add(Addr);
            end;
          end
          else
            Result.Failure := 'tracker 的 peers 格式无法识别';

          Result.Peers := List.ToArray;
          Result.Ok := Result.Failure = '';
        finally
          List.Free;
        end;
      finally
        Root.Free;
      end;
    finally
      Resp.Free;
    end;
  finally
    Client.Free;
  end;
end;

end.
