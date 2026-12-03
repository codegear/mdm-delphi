program BTTEst;
{ BitTorrent 端到端测试（配合 tools/bt-swarm.js 的本地 tracker + seeder）。

  用法：
    BTTEst.exe <torrent 文件 或 magnet> <保存目录> [源文件]
  源文件给出时会比较下载结果与源文件的 SHA-256。 }

{$APPTYPE CONSOLE}

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils, System.Hash,
  System.Math, MDM.Types, MDM.Download, MDM.BT, MDM.Format, MDM.Torrent, MDM.Bencode,
  MDM.Dht, MDM.Tracker;

var
  Failures: Integer = 0;

procedure Check(ACond: Boolean; const AName: string);
begin
  if ACond then
    Writeln('  ok   ', AName)
  else
  begin
    Inc(Failures);
    Writeln('  FAIL ', AName);
  end;
end;

function HashOfFile(const APath: string): string;
var
  FS: TFileStream;
begin
  FS := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := THashSHA2.GetHashString(FS);
  finally
    FS.Free;
  end;
end;

{ 断点续传：先下一部分就暂停，再用一个全新的引擎接着下。
  要求「一开始就有进度」（真的是接着下，不是从头来）并且最终内容正确。 }
procedure TestResume(const ATorrent, ADestDir, ASrcFile: string);
var
  Opt: TDownloadOptions;
  Dl: TBTDownload;
  Snap: TDownloadSnapshot;
  T: UInt64;
  StateFile: string;
  StartBytes, PausedBytes: Int64;
begin
  TDirectory.CreateDirectory(ADestDir);
  Opt := DefaultDownloadOptions;
  Opt.MaxConnections := 2;

  // 第一轮：下一部分，暂停
  StateFile := '';
  Dl := TBTDownload.Create(ATorrent, ADestDir, Opt);
  try
    Dl.Start;
    T := GetTickCount64;
    repeat
      Sleep(120);
      Snap := Dl.Snapshot;
    until (Snap.Downloaded > Snap.Size div 3) or (Snap.State in [dsCompleted, dsFailed]) or
      (GetTickCount64 - T > 60000);
    Dl.Pause;
    Dl.WaitForIdle(20000);
    Snap := Dl.Snapshot;
    PausedBytes := Snap.Downloaded;
    Writeln(Format('  暂停时：%s / %s，状态 %s', [FormatBytes(Snap.Downloaded),
      FormatBytes(Snap.Size), StateText(Snap.State)]));
    Check(Snap.State <> dsCompleted, '暂停前没有下完（否则测不出续传）');
    Check(PausedBytes > 0, '暂停时已有进度');

    StateFile := TPath.Combine(ADestDir, ToHex(Dl.InfoHash) + '.mdm.bt.json');
    Writeln('    断点文件路径：', StateFile);
    Check(FileExists(StateFile), '生成了断点文件');
  finally
    Dl.Free;
  end;

  // 第二轮：新引擎，应该从断点接着下
  Dl := TBTDownload.Create(ATorrent, ADestDir, Opt);
  try
    Dl.Start;
    Sleep(400);
    StartBytes := Dl.Snapshot.Downloaded;
    Writeln(Format('  新引擎一开始就有 %s', [FormatBytes(StartBytes)]));
    Check(StartBytes > 0, '新引擎读到了断点进度');
    Check(StartBytes + 1024 >= PausedBytes, '续传起点不低于暂停时的进度');

    T := GetTickCount64;
    repeat
      Sleep(150);
      Snap := Dl.Snapshot;
    until (Snap.State in [dsCompleted, dsFailed]) or (GetTickCount64 - T > 120000);
    Check(Snap.State = dsCompleted, '续传后完成');
    if FileExists(ASrcFile) and FileExists(Snap.DestPath) then
      Check(HashOfFile(ASrcFile) = HashOfFile(Snap.DestPath), '续传结果内容正确');
    // 收尾是在另一个线程里做的，给它一点时间
    T := GetTickCount64;
    while FileExists(StateFile) and (GetTickCount64 - T < 3000) do
      Sleep(50);
    Check(not FileExists(StateFile), '完成后断点文件被删掉');
  finally
    Writeln;
    Writeln('--- 引擎日志 ---');
    Writeln(Dl.LogText);
    Dl.Free;
  end;
end;

{ 只做 DHT 查询：给 info_hash（十六进制或 magnet），打印真实 DHT 上找到的 peer。
  用来判断「找不到 peer」到底卡在 DHT、tracker 还是 TCP 连接。 }
procedure TestDhtOnly(const ASource: string);
var
  Dht: TDht;
  Hash: TBytes;
  M: TMagnet;
  Peers: TArray<TPeerAddr>;
  I: Integer;
  T: UInt64;
begin
  if IsMagnet(ASource) then
  begin
    M := ParseMagnet(ASource);
    Hash := M.InfoHash;
  end
  else
    Hash := BytesOfHex(ASource);

  Writeln('info_hash: ', ToHex(Hash));
  Dht := TDht.Create;
  try
    T := GetTickCount64;
    Writeln('bootstrap（真实公共节点）…');
    Writeln('  拿到节点: ', Dht.Bootstrap(DHT_BOOTSTRAP_HOSTS, DHT_BOOTSTRAP_PORT, 8000),
      ' 个（回复 ', Dht.ReplyCount, ' 条），用时 ', (GetTickCount64 - T), ' ms');

    T := GetTickCount64;
    Peers := Dht.GetPeers(Hash, 25000, 6);
    Writeln('get_peers: ', Length(Peers), ' 个 peer，用时 ', (GetTickCount64 - T), ' ms');
    for I := 0 to High(Peers) do
      Writeln('  ', Peers[I].Host, ':', Peers[I].Port);
    Check(Length(Peers) > 0, 'DHT 找到了 peer');
  finally
    Dht.Free;
  end;
end;
var
  Mode, Source, DestDir, SrcFile: string;
  Opt: TDownloadOptions;
  Dl: TBTDownload;
  Snap: TDownloadSnapshot;
  T: UInt64;
  LastPrint: UInt64;
  PeakSpeed: Int64;
  OK: Boolean;
begin
  SetConsoleOutputCP(CP_UTF8);
  TTextRec(Output).CodePage := CP_UTF8;

  if ParamCount < 2 then
  begin
    Writeln('用法：BTTEst <torrent 或 magnet> <保存目录> [源文件]');
    ExitCode := 2;
    Exit;
  end;

  Mode := LowerCase(ParamStr(1));
  if Mode = 'dht' then
  begin
    TestDhtOnly(ParamStr(2));
    ExitCode := IfThen(Failures = 0, 0, 1);
    Exit;
  end;

  if Mode = 'resume' then
  begin
    // resume <torrent> <目录> [源文件]：下一半就暂停，换一个新引擎接着下
    if ParamCount < 3 then
    begin
      Writeln('用法：BTTEst resume <torrent> <目录> [源文件]');
      ExitCode := 2;
      Exit;
    end;
    Source := ParamStr(2);
    DestDir := ParamStr(3);
    if ParamCount >= 4 then
      SrcFile := ParamStr(4)
    else
      SrcFile := '';
    TestResume(Source, DestDir, SrcFile);
    Exit;
  end;

  Source := ParamStr(1);
  DestDir := ParamStr(2);
  if ParamCount >= 3 then
    SrcFile := ParamStr(3)
  else
    SrcFile := '';

  TDirectory.CreateDirectory(DestDir);

  Writeln('MDM BitTorrent 测试');
  Writeln('  来源  : ', Source);
  Writeln('  目录  : ', DestDir);

  Opt := DefaultDownloadOptions;
  Opt.MaxConnections := 4;
  // 测试可以指定 DHT bootstrap（真实使用留空，走公共节点）
  Opt.DhtNodes := GetEnvironmentVariable('MDM_DHT_NODES');

  Dl := TBTDownload.Create(Source, DestDir, Opt);
  try
    Dl.Start;

    LastPrint := 0;
    PeakSpeed := 0;
    T := GetTickCount64;
    repeat
      Sleep(150);
      Snap := Dl.Snapshot;
      if Snap.Speed > PeakSpeed then
        PeakSpeed := Snap.Speed;
      if GetTickCount64 - LastPrint > 700 then
      begin
        LastPrint := GetTickCount64;
        Writeln(Format('    %s / %s  %s  %s  peer=%d',
          [FormatBytes(Snap.Downloaded), FormatBytes(Snap.Size),
           FormatSpeed(Snap.Speed), StateText(Snap.State), Snap.ActiveConnections]));
      end;
    until (Snap.State in [dsCompleted, dsFailed, dsStopped]) or
      (GetTickCount64 - T > 120000);

    Writeln;
    Writeln(Format('  状态：%s，下载 %s / %s，峰值速度 %s',
      [StateText(Snap.State), FormatBytes(Snap.Downloaded),
       FormatBytes(Snap.Size), FormatSpeed(PeakSpeed)]));
    if Snap.ErrorText <> '' then
      Writeln('  错误：', Snap.ErrorText);

    Check(Snap.State = dsCompleted, '下载完成');

    if (SrcFile <> '') and FileExists(SrcFile) and FileExists(Snap.DestPath) then
    begin
      Writeln('  源  : ', HashOfFile(SrcFile));
      Writeln('  目标: ', HashOfFile(Snap.DestPath));
      Check(HashOfFile(SrcFile) = HashOfFile(Snap.DestPath), '内容与源文件一致（SHA-256）');
    end
    else if SrcFile <> '' then
      Check(False, '找不到下载结果或源文件：' + Snap.DestPath);

    OK := Snap.State = dsCompleted;
  finally
    Writeln;
    Writeln('--- 引擎日志 ---');
    Writeln(Dl.LogText);
    Dl.Free;
  end;

  if (Failures = 0) and OK then
  begin
    Writeln('结果：通过');
    ExitCode := 0;
  end
  else
  begin
    Writeln(Format('结果：失败（%d 项）', [Failures]));
    ExitCode := 1;
  end;
end.
