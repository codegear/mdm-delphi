program EngineTest;
{ 引擎端到端测试（控制台）。配合 tools/range-server.js 使用：
   EngineTest.exe full    http://127.0.0.1:8731/big.bin <保存目录> <源文件> [连接数]
   EngineTest.exe norange http://127.0.0.1:8732/big.bin <保存目录> <源文件> [连接数]
   EngineTest.exe resume  http://127.0.0.1:8731/big.bin <保存目录> <源文件> [连接数]
   EngineTest.exe changed http://127.0.0.1:8731/big.bin <保存目录> <源文件> [连接数]

   full    : 多连接下载，校验 SHA-256
   norange : 服务器忽略 Range，应退回单连接并校验
   resume  : 下载 1 MB 后暂停、销毁对象，再按 .mdm.json 续传
   changed : 暂停后改动服务器上的文件，续传应失败并说明文件已改变 }

{$APPTYPE CONSOLE}

uses
  Winapi.Windows,
  System.Types,
  MDM.Http,
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.Hash,
  System.DateUtils,
  System.Math,
  System.Generics.Collections,
  Vcl.Forms, Vcl.ComCtrls, Vcl.Controls, Vcl.Graphics, Vcl.Imaging.pngimage,
  MDM.Types,
  MDM.Download,
  MDM.Format,
  MDM.Naming,
  MDM.State,
  MDM.Settings,
  MDM.Main,
  MDM.DetailsDialog,
  MDM.SegmentBar,
  MDM.Lang, MDM.BT, MDM.Torrent;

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

function HashFile(const APath: string): string;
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

function FileSizeOf(const APath: string): Int64;
var
  FS: TFileStream;
begin
  FS := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := FS.Size;
  finally
    FS.Free;
  end;
end;

function NowMs: UInt64;
begin
  Result := GetTickCount64;
end;

function MakeOptions(Threads: Integer): TDownloadOptions;
begin
  Result := DefaultDownloadOptions;
  Result.MaxConnections := Threads;
  Result.ConnectTimeoutMs := 5000;
  Result.ReceiveTimeoutMs := 5000;
  Result.RetryDelayMs := 200;
  Result.MaxRetries := 3;
  Result.SaveIntervalMs := 300;
end;

{ 轮询到结束，返回最后一个快照；PeakConns 记录观察到的最大活动连接数 }
function WaitDone(Dl: TDownload; TimeoutMs: Integer; out PeakConns: Integer;
  AQuiet: Boolean): TDownloadSnapshot;
var
  T: UInt64;
  LastPrint: UInt64;
begin
  PeakConns := 0;
  T := NowMs;
  LastPrint := 0;
  repeat
    Result := Dl.Snapshot;
    if Result.ActiveConnections > PeakConns then
      PeakConns := Result.ActiveConnections;
    if not AQuiet and (NowMs - LastPrint > 1200) then
    begin
      LastPrint := NowMs;
      Writeln(Format('    %s / %s  %s  %d 条连接',
        [FormatBytes(Result.Downloaded), FormatBytes(Result.Size),
         FormatSpeed(Result.Speed), Result.ActiveConnections]));
    end;
    if Result.State in [dsCompleted, dsFailed, dsPaused, dsStopped] then
      Break;
    Sleep(80);
  until NowMs - T > UInt64(TimeoutMs);

  // 超时没结束：把内部状态打出来，方便判断卡在哪
  if not (Result.State in [dsCompleted, dsFailed, dsPaused, dsStopped]) then
  begin
    Writeln('  --- 超时，引擎状态 ---');
    Writeln(Dl.Diagnostics);
    Writeln(Dl.LogText);
  end;
end;

function TestFull(const Url, DestDir, SrcFile: string; Threads: Integer;
  AExpectRanges: Boolean): Boolean;
var
  Opt: TDownloadOptions;
  Dl: TDownload;
  Snap: TDownloadSnapshot;
  Peak: Integer;
  T0: UInt64;
  SrcHash, DstHash: string;
begin
  Result := False;
  Writeln;
  Writeln(Format('== 完整下载（连接数上限 %d）', [Threads]));
  Opt := MakeOptions(Threads);
  Dl := TDownload.Create(Url, DestDir, '', Opt);
  try
    T0 := NowMs;
    Dl.Start;
    Snap := WaitDone(Dl, 25000, Peak, False);
    Writeln(Format('  耗时 %.2f 秒，峰值连接 %d，状态 %s',
      [(NowMs - T0) / 1000.0, Peak, StateText(Snap.State)]));
    if Snap.State <> dsCompleted then
    begin
      Writeln('  --- 引擎日志 ---');
      Writeln(Dl.LogText);
    end;
    Check(Snap.State = dsCompleted, '状态为已完成');
    if Snap.State <> dsCompleted then
    begin
      Writeln('  错误：', Snap.ErrorText);
      Exit;
    end;
    Check(Snap.Size = FileSizeOf(SrcFile), '大小与源文件一致');
    SrcHash := HashFile(SrcFile);
    DstHash := HashFile(Snap.DestPath);
    Check(SrcHash = DstHash, 'SHA-256 与源文件一致');
    if SrcHash <> DstHash then
      Writeln('  源：', SrcHash, sLineBreak, '  目标：', DstHash);
    if AExpectRanges then
      Check(Snap.Ranges = rsYes, '服务器支持分段')
    else
      Check(Snap.Ranges = rsNo, '服务器不支持分段（自动单连接）');
    Writeln('  --- 分段表 ---');
    Writeln(Dl.SegmentReport);
    Check(Snap.Downloaded = Snap.Size, '下载字节数等于文件大小');
    Check(not TFile.Exists(Snap.DestPath + '.mdm.json'), '完成后状态文件已删除');
    Check(not TFile.Exists(Snap.DestPath + '.mdm.part'), '完成后临时文件已消失');
    Result := Snap.State = dsCompleted;
  finally
    Dl.Free;
  end;
end;

function TestResume(const Url, DestDir, SrcFile: string; Threads: Integer): Boolean;
var
  Opt: TDownloadOptions;
  Dl, Dl2: TDownload;
  Snap, Snap2: TDownloadSnapshot;
  Peak: Integer;
  Dest, SrcHash, DstHash: string;
  T: UInt64;
  PausedAt: Int64;
  FirstTick: Int64;
begin
  Writeln;
  Writeln('== 暂停后续传');
  Opt := MakeOptions(Threads);

  Dl := TDownload.Create(Url, DestDir, '', Opt);
  try
    Dl.Start;
    // 等到下载了 1 MB 以上再暂停
    T := NowMs;
    repeat
      Snap := Dl.Snapshot;
      Sleep(50);
    until (Snap.Downloaded >= 512 * 1024) or (Snap.State in [dsCompleted, dsFailed]) or
      (NowMs - T > 60000);
    Dl.Pause;
    Check(Dl.WaitForIdle(15000), '暂停后连接线程全部退出');
    Snap := Dl.Snapshot;
    PausedAt := Snap.Downloaded;
    Dest := Snap.DestPath;
    Writeln(Format('  暂停于 %s / %s', [FormatBytes(PausedAt), FormatBytes(Snap.Size)]));
    Check(PausedAt > 0, '暂停时已有进度');
    Check(FileExists(Dest + '.mdm.json'), '状态文件存在');
    Check(FileExists(Dest + '.mdm.part'), '临时文件存在');
  finally
    Dl.Free;
  end;

  // 模拟重启：新的对象，按目标路径恢复
  Dl2 := TDownload.Create(Url, DestDir, Dest, Opt);
  try
    Dl2.Start;
    Sleep(400);
    Snap2 := Dl2.Snapshot;
    FirstTick := Snap2.Downloaded;
    Writeln(Format('  续传起点 %s（暂停时 %s）', [FormatBytes(FirstTick), FormatBytes(PausedAt)]));
    Check(FirstTick >= PausedAt - 1024, '没有从头开始，接着暂停处下载');
    Check(FirstTick > 0, '续传后进度为正');

    Snap2 := WaitDone(Dl2, 180000, Peak, False);
    Writeln(Format('  状态 %s，峰值连接 %d', [StateText(Snap2.State), Peak]));
    Check(Snap2.State = dsCompleted, '续传后完成');
    SrcHash := HashFile(SrcFile);
    DstHash := HashFile(Snap2.DestPath);
    Check(SrcHash = DstHash, '续传结果 SHA-256 正确');
    Result := Snap2.State = dsCompleted;
  finally
    Dl2.Free;
  end;
end;

function TestChanged(const Url, DestDir, SrcFile: string; Threads: Integer): Boolean;
var
  Opt: TDownloadOptions;
  Dl: TDownload;
  Snap: TDownloadSnapshot;
  Peak: Integer;
  Dest: string;
  T: UInt64;
  FS: TFileStream;
  Buf: array[0..65535] of Byte;
  I: Integer;
begin
  Writeln;
  Writeln('== 续传时发现服务器文件已改变');
  Opt := MakeOptions(Threads);

  Dl := TDownload.Create(Url, DestDir, '', Opt);
  try
    Dl.Start;
    T := NowMs;
    repeat
      Snap := Dl.Snapshot;
      Sleep(50);
    until (Snap.Downloaded >= 256 * 1024) or (Snap.State in [dsCompleted, dsFailed]) or
      (NowMs - T > 60000);
    Dl.Pause;
    Dl.WaitForIdle(15000);
    Snap := Dl.Snapshot;
    Dest := Snap.DestPath;
    Writeln(Format('  暂停于 %s', [FormatBytes(Snap.Downloaded)]));
    Check(Snap.Downloaded > 0, '暂停时已有进度');
    Check(Snap.State <> dsCompleted, '暂停时尚未下载完');
  finally
    Dl.Free;
  end;

  // 改动服务器上的文件：同样的内容长度，不同的字节
  FS := TFileStream.Create(SrcFile, fmOpenReadWrite or fmShareDenyNone);
  try
    for I := 0 to High(Buf) do
      Buf[I] := Byte(Random(256));
    FS.Position := 0;
    FS.WriteBuffer(Buf, SizeOf(Buf));
  finally
    FS.Free;
  end;
  Sleep(1100); // 让 mtime 变化，ETag 随之改变

  Dl := TDownload.Create(Url, DestDir, Dest, Opt);
  try
    Dl.Start;
    Snap := WaitDone(Dl, 60000, Peak, True);
    Writeln(Format('  状态 %s，错误：%s', [StateText(Snap.State), Snap.ErrorText]));
    Check(Snap.State = dsFailed, '续传被拒绝');
    Check(Pos('改变', Snap.ErrorText) > 0, '错误信息说明文件已改变');
    Result := (Snap.State = dsFailed) and (Pos('改变', Snap.ErrorText) > 0);
  finally
    Dl.Free;
  end;
end;

{ 在列表里找到某个任务对应的行；找不到返回 nil }
function RowOf(AItem: TDownloadItem): TListItem;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to MainForm.DownloadList.Items.Count - 1 do
    if MainForm.DownloadList.Items[I].Data = Pointer(AItem) then
      Exit(MainForm.DownloadList.Items[I]);
end;

{ 界面刷新测试：真的把下载加进主窗体，然后像用户那样跑消息循环，
  每 300 ms 打印一次列表行，确认「大小 / 已下载 / 进度 / 速度 / 状态」在变。 }
function TestUIRefresh(const Url, DestDir: string; Threads: Integer): Boolean;
var
  I: Integer;
  LI: TListItem;
  It, Bad: TDownloadItem;
  Changed, Failed: Boolean;
  BadUrl: string;
  P: Integer;
  Dlg: TDetailsForm;
  Lns: TStringList;
begin
  Result := False;
  Changed := False;
  Writeln;
  Writeln('== 界面 + 真实下载');

  // 测试必须自洁：清掉上次运行留下的列表，否则 Downloads[0] 会是旧任务
  if FileExists(SettingsPath) then
    System.SysUtils.DeleteFile(SettingsPath);
  if FileExists(DownloadsPath) then
    System.SysUtils.DeleteFile(DownloadsPath);

  Application.Initialize;
  Application.CreateForm(TMainForm, MainForm);
  SetLanguageByCode('zh');   // 这个用例按中文文案断言
  MainForm.ApplyLanguage;
  try
    It := MainForm.AddDownload(Url, DestDir, '', Threads, True);
    Writeln('  已添加任务，观察列表刷新：');

    for I := 1 to 60 do
    begin
      Sleep(300);
      Application.ProcessMessages;

      LI := RowOf(It);
      if LI = nil then
      begin
        Check(False, '列表行存在');
        Exit;
      end;

      if It.Dl <> nil then
        Writeln(Format('  %2d) 行：[%s] 大小=%s 已下载=%s 进度=%s 速度=%s 状态=%s  || 引擎：%s/%s %s 连接=%d',
          [I, LI.Caption, LI.SubItems[0], LI.SubItems[1], LI.SubItems[2],
           LI.SubItems[3], LI.SubItems[5],
           FormatBytes(It.Snap.Downloaded), FormatBytes(It.Snap.Size),
           StateText(It.Snap.State), It.Snap.ActiveConnections]));

      if (LI.SubItems[1] <> '') and (LI.SubItems[1] <> '0 B') then
        Changed := True;

      if It.Snap.State in [dsCompleted, dsFailed] then
        Break;
    end;

    if (It.Snap.State <> dsCompleted) and (It.Dl <> nil) then
    begin
      Writeln('  --- 未完成，引擎日志 ---');
      Writeln(It.Dl.LogText);
    end;
    Check(Changed, '列表的「已下载」在下载过程中变化过（实时刷新生效）');
    Check(It.Snap.State = dsCompleted, '界面驱动的下载完成');

    // 详情窗口能构造、能绑定
    Dlg := TDetailsForm.CreateNew(nil);
    try
      if It.Dl <> nil then
        Dlg.Attach(It.Dl, '详情测试');
      Check(True, '详情窗口可以打开');
      if It.Dl <> nil then
      begin
        Check(Pos('分段 ', Dlg.SummaryText) > 0, '摘要行里有分段数量');
        Check(Dlg.SegmentRows > 0, '分块表格有行（' + IntToStr(Dlg.SegmentRows) + ' 行）');
        Writeln('  摘要：', Dlg.SummaryText);
        Writeln('  --- 详情正文前 22 行 ---');
        Lns := TStringList.Create;
        try
          Lns.Text := Dlg.Content;
          for I := 0 to Min(21, Lns.Count - 1) do
            Writeln(Lns[I]);
        finally
          Lns.Free;
        end;
      end;
    finally
      Dlg.Free;
    end;

    // 再添一个必然失败的地址：错误必须显示在「状态」列里
    BadUrl := Url;
    P := LastDelimiter('/', BadUrl);
    if P > 0 then
      BadUrl := Copy(BadUrl, 1, P) + 'no-such-file-404.bin';

    Bad := MainForm.AddDownload(BadUrl, DestDir, '', 2, True);
    Failed := False;
    for I := 1 to 50 do
    begin
      Sleep(200);
      Application.ProcessMessages;
      if Bad.Snap.State = dsFailed then
      begin
        LI := RowOf(Bad);
        if LI <> nil then
        begin
          Writeln('  失败任务的状态列：', LI.SubItems[5]);
          Failed := Pos('失败', LI.SubItems[5]) > 0;
        end;
        Break;
      end;
    end;
    Check(Failed, '失败任务的「状态」列显示了原因');

    Result := Changed and (It.Snap.State = dsCompleted) and Failed;
  finally
    MainForm.Free;
  end;
end;

{ 把「整文件分块图」单独画到位图上（窗口在本环境画不出来时也能看效果） }
procedure RenderSegmentBar(const APath: string);
const
  TOTAL = Int64(1000) * 1000 * 1000;
var
  Bmp: TBitmap;
  Png: TPngImage;
  Segs: TArray<TSegmentView>;
  I: Integer;
  Part: Int64;
begin
  SetLength(Segs, 8);
  Part := TOTAL div 8;
  for I := 0 to 7 do
  begin
    Segs[I].StartPos := I * Part;
    Segs[I].EndPos := (I + 1) * Part;
    Segs[I].Worker := I;
    Segs[I].Cursor := Segs[I].StartPos + Round(Part * (0.25 + 0.09 * I));
  end;

  Bmp := TBitmap.Create;
  try
    Bmp.PixelFormat := pf24bit;
    Bmp.Width := 828;
    Bmp.Height := 72;
    DrawSegmentBar(Bmp.Canvas, Rect(0, 0, 828, 72), Segs, TOTAL);
    Bmp.Canvas.Brush.Style := bsClear;
    Bmp.Canvas.Pen.Color := TColor($00C0C0C0);
    Bmp.Canvas.Rectangle(0, 0, 828, 72);
    Bmp.Canvas.Brush.Style := bsSolid;
    Png := TPngImage.Create;
    try
      Png.Assign(Bmp);
      Png.SaveToFile(APath);
    finally
      Png.Free;
    end;
  finally
    Bmp.Free;
  end;
end;
{ 把窗口（含子控件）离屏渲染成 PNG：验证「画出来」而不只是「数据对」。
  TListView 关掉 OwnerDraw 之后所有列都应该有字，进度列应该有一条进度条。 }
const
  WM_PRINT_MSG = $0317;
  PRF_NONCLIENT = $00000002;
  PRF_CLIENT = $00000004;
  PRF_ERASEBKGND = $00000008;
  PRF_CHILDREN = $00000010;

procedure RenderToPng(AWin: TWinControl; const APath: string);
var
  Bmp: TBitmap;
  Png: TPngImage;
  DC: HDC;
begin
  // 窗口必须「真的在显示」才会走绘制流程：挪到屏幕外再用 SWP_SHOWWINDOW。
  SetWindowPos(AWin.Handle, 0, -3000, -3000, AWin.Width, AWin.Height,
    SWP_NOZORDER or SWP_NOACTIVATE or SWP_SHOWWINDOW);
  Application.ProcessMessages;
  Sleep(250);
  RedrawWindow(AWin.Handle, nil, 0, RDW_INVALIDATE or RDW_UPDATENOW or RDW_ALLCHILDREN);
  Application.ProcessMessages;

  Bmp := TBitmap.Create;
  try
    Bmp.PixelFormat := pf24bit;
    Bmp.Width := AWin.Width;
    Bmp.Height := AWin.Height;
    DC := Bmp.Canvas.Handle;
    FillRect(DC, Rect(0, 0, Bmp.Width, Bmp.Height), GetStockObject(WHITE_BRUSH));
    SendMessage(AWin.Handle, WM_PRINT_MSG, WPARAM(DC),
      LPARAM(PRF_CLIENT or PRF_CHILDREN or PRF_ERASEBKGND or PRF_NONCLIENT));
    Png := TPngImage.Create;
    try
      Png.Assign(Bmp);
      Png.SaveToFile(APath);
    finally
      Png.Free;
    end;
  finally
    Bmp.Free;
  end;
end;

{ 渲染测试：造三条不同状态的任务（下载中 / 已完成 / 失败），把列表画成 PNG。
  用来防止「数据对但画不出来」这类问题（OwnerDraw 就是个坑）。 }
function TestRender(const OutDir: string): Boolean;
var
  A, B, C: TDownloadItem;
  LI: TListItem;
begin
  Writeln;
  Writeln('== 列表渲染（离屏截图）');

  if FileExists(SettingsPath) then
    System.SysUtils.DeleteFile(SettingsPath);
  if FileExists(DownloadsPath) then
    System.SysUtils.DeleteFile(DownloadsPath);

  Application.Initialize;
  Application.CreateForm(TMainForm, MainForm);
  try
    A := MainForm.AddDownload('http://ftp.nl.freebsd.org/pub/pub/test/1000mb.bin',
      OutDir, '', 8, False);
    A.Rec.FileName := '1000mb.bin';
    A.Rec.State := dsDownloading;
    A.Snap.State := dsDownloading;
    A.Snap.Size := 1048576000;
    A.Snap.Downloaded := 452984832;
    A.Snap.Speed := 4400000;
    A.Snap.SecondsLeft := 135;
    A.Snap.Ranges := rsYes;
    A.Snap.ActiveConnections := 8;
    A.Rec.Size := A.Snap.Size;
    A.Rec.Downloaded := A.Snap.Downloaded;

    B := MainForm.AddDownload('http://example.com/video.mp4', OutDir, '', 8, False);
    B.Rec.FileName := 'video.mp4';
    B.Rec.State := dsCompleted;
    B.Snap.State := dsCompleted;
    B.Snap.Size := 734003200;
    B.Snap.Downloaded := 734003200;

    C := MainForm.AddDownload('http://example.com/archive.zip', OutDir, '', 4, False);
    C.Rec.FileName := 'archive.zip';
    C.Rec.State := dsFailed;
    C.Snap.State := dsFailed;
    C.Snap.Size := 10485760;
    C.Snap.Downloaded := 0;
    C.Snap.ErrorText := '服务器拒绝请求（HTTP 403）';

    // 让定时器把行刷新一次
    Sleep(500);
    Application.ProcessMessages;
    Sleep(300);
    Application.ProcessMessages;

    for LI in MainForm.DownloadList.Items do
      Writeln(Format('  行 [%s] -> %s | %s | %s | %s | %s | %s',
        [LI.Caption, LI.SubItems[0], LI.SubItems[1], LI.SubItems[2],
         LI.SubItems[3], LI.SubItems[4], LI.SubItems[5]]));

    RenderSegmentBar(TPath.Combine(OutDir, 'segbar.png'));
    Writeln('  已生成 ', TPath.Combine(OutDir, 'segbar.png'));

    RenderToPng(MainForm.DownloadList, TPath.Combine(OutDir, 'list.png'));
    Writeln('  已生成 ', TPath.Combine(OutDir, 'list.png'));

    Check(MainForm.DownloadList.Items.Count = 3, '三条任务都在列表里');
    Check(MainForm.DownloadList.Items[0].SubItems[3] <> '', '进度列有内容（%s）');
    Result := True;
  finally
    MainForm.Free;
  end;
end;


{ 暂停 → 再开始：模拟用户点工具栏两个按钮，确认恢复后进度继续前进。 }
function TestPauseResume(const Url, DestDir: string; Threads: Integer): Boolean;
var
  It: TDownloadItem;
  T: UInt64;
  PausedAt, Baseline: Int64;
  ResumedOK, Completed: Boolean;
begin
  Writeln;
  Writeln('== 暂停 → 再开始');

  if FileExists(SettingsPath) then
    System.SysUtils.DeleteFile(SettingsPath);
  if FileExists(DownloadsPath) then
    System.SysUtils.DeleteFile(DownloadsPath);

  Application.Initialize;
  Application.CreateForm(TMainForm, MainForm);
  SetLanguageByCode('zh');   // 这个用例按中文文案断言
  MainForm.ApplyLanguage;
  try
    It := MainForm.AddDownload(Url, DestDir, '', Threads, True);

    T := NowMs;
    repeat
      Sleep(100);
      Application.ProcessMessages;
    until (It.Snap.Downloaded >= 1024 * 1024) or
      (It.Snap.State in [dsCompleted, dsFailed]) or (NowMs - T > 60000);
    Check(It.Snap.Downloaded >= 1024 * 1024, '暂停前已下载 1 MB 以上');

    // 服务器太快时，暂停还没落地文件就下完了：这时跳过，别误报
    if It.Snap.State = dsCompleted then
    begin
      Writeln('  （下载在暂停生效前就完成了，跳过暂停/继续断言）');
      Exit(True);
    end;

    // 像用户那样：点「暂停」后马上点「开始」（此时上一轮连接可能还在收尾）
    MainForm.PauseItem(It);
    Writeln('  暂停后引擎忙吗：', BoolToStr(It.Dl.IsBusy, True), '（True 说明走的是「收尾后自动继续」这条路）');
    MainForm.StartItem(It);
    Sleep(400);
    Application.ProcessMessages;
    PausedAt := It.Snap.Downloaded;
    Writeln(Format('  暂停后立刻点开始：状态=%s，%s',
      [StateText(It.Snap.State), FormatBytes(PausedAt)]));
    Check(True, '暂停/开始不会抛异常');

    Baseline := It.Snap.Downloaded;
    Writeln('  已等到 1 MB，暂停后立刻再开始时进度=', FormatBytes(Baseline));
    T := NowMs;
    repeat
      Sleep(200);
      Application.ProcessMessages;
    until (It.Snap.Downloaded > Baseline + 262144) or
      (NowMs - T > 20000) or (It.Snap.State = dsFailed);

    ResumedOK := It.Snap.Downloaded > Baseline + 262144;
    Check(ResumedOK, '继续后进度在前进（' + FormatBytes(It.Snap.Downloaded) + '）');
    if not ResumedOK then
    begin
      Writeln('  --- 没有前进，引擎状态 ---');
      if It.Dl <> nil then
      begin
        Writeln(It.Dl.Diagnostics);
        Writeln(It.Dl.LogText);
      end
      else
        Writeln('  Dl = nil');
    end;

    T := NowMs;
    repeat
      Sleep(200);
      Application.ProcessMessages;
    until (It.Snap.State in [dsCompleted, dsFailed]) or (NowMs - T > 180000);
    Completed := It.Snap.State = dsCompleted;
    Check(Completed, '最终完成');
    Result := ResumedOK and Completed;
  finally
    MainForm.Free;
  end;
end;
{ 界面里加一个 magnet 任务并等它下完：验证「新建下载 → 开始 → 列表刷新」整条链路
  （引擎本身在 BTTEst 里单独测过，这里测的是 UI 的接线）。 }
procedure TestUIBT(const AMagnet, ADestDir, ASrcFile: string);
var
  MainForm: TMainForm;
  It: TDownloadItem;
  T: UInt64;
  Snap: TDownloadSnapshot;
begin
  Application.Initialize;
  Application.CreateForm(TMainForm, MainForm);
  SetLanguageByCode('zh');
  MainForm.ApplyLanguage;
  try
    It := MainForm.AddDownload(AMagnet, ADestDir, '', 4, True);
    if not MDM_MAGNET_ENABLED then
    begin
      Check(It = nil, 'magnet 关闭时界面加不进去');
      Exit;
    end;
    Check(It <> nil, '界面能加入 magnet 任务');
    if It = nil then
      Exit;
    Check(It.Rec.Kind = 'bt', '任务类型是 bt');
    Check(It.Bt <> nil, '按「开始」后创建了 BT 引擎');

    T := GetTickCount64;
    repeat
      Sleep(200);
      Snap := It.SnapshotNow;
    until (Snap.State in [dsCompleted, dsFailed]) or (GetTickCount64 - T > 120000);

    Writeln('    状态：', StateText(Snap.State), '  下载 ', FormatBytes(Snap.Downloaded),
      ' / ', FormatBytes(Snap.Size));
    Check(Snap.State = dsCompleted, '列表里的 BT 任务完成');
    Check(MainForm.DownloadList.Items.Count > 0, '列表里有行');
    if FileExists(ASrcFile) and FileExists(Snap.DestPath) then
      Check(HashFile(ASrcFile) = HashFile(Snap.DestPath), '下载内容正确');
  finally
    MainForm.Free;
  end;
end;

var
  Mode, Url, DestDir, SrcFile: string;
  Threads: Integer;
  Ok: Boolean;
  Opt: TDownloadOptions;
  Dl: TDownload;
  Snap: TDownloadSnapshot;
  T: UInt64;
begin
  SetConsoleOutputCP(CP_UTF8);
  TTextRec(Output).CodePage := CP_UTF8;
  TTextRec(ErrOutput).CodePage := CP_UTF8;
  if ParamCount < 4 then
  begin
    Writeln('用法：EngineTest <full|norange|resume|changed> <url> <保存目录> <源文件> [连接数]');
    ExitCode := 2;
    Exit;
  end;

  Mode := LowerCase(ParamStr(1));
  Url := ParamStr(2);
  DestDir := ParamStr(3);
  SrcFile := ParamStr(4);
  Threads := StrToIntDef(ParamStr(5), 8);

  TDirectory.CreateDirectory(DestDir);
  Writeln('MDM 引擎端到端测试');
  Writeln('  URL   : ', Url);
  Writeln('  目录  : ', DestDir);
  Writeln('  源文件: ', SrcFile, '（', FormatBytes(FileSizeOf(SrcFile)), '）');

  Randomize;
  Ok := False;
  try
    if Mode = 'full' then
      Ok := TestFull(Url, DestDir, SrcFile, Threads, True)
    else if Mode = 'norange' then
      Ok := TestFull(Url, DestDir, SrcFile, Threads, False)
    else if Mode = 'resume' then
      Ok := TestResume(Url, DestDir, SrcFile, Threads)
    else if Mode = 'pause' then
    begin
      Opt := MakeOptions(Threads);
      Dl := TDownload.Create(Url, DestDir, '', Opt);
      try
        Dl.Start;
        T := NowMs;
        repeat
          Snap := Dl.Snapshot;
          Sleep(50);
        until (Snap.Downloaded >= 512 * 1024) or (Snap.State in [dsCompleted, dsFailed]) or
          (NowMs - T > 60000);
        Dl.Pause;
        Dl.WaitForIdle(15000);
        Snap := Dl.Snapshot;
        Writeln('暂停于 ', FormatBytes(Snap.Downloaded), ' / ', FormatBytes(Snap.Size));
        Writeln('目标：', Snap.DestPath);
        Writeln('--- 引擎日志 ---');
        Writeln(Dl.LogText);
        if FileExists(Snap.DestPath + '.mdm.json') then
          Writeln(TFile.ReadAllText(Snap.DestPath + '.mdm.json', TEncoding.UTF8))
        else
          Writeln('（没有状态文件！）');
      finally
        Dl.Free;
      end;
      Ok := True;
    end
    else if Mode = 'headers' then
    begin
      var C: THttpClient;
      var R: THttpResponse;
      var Extra: TStringPairs;
      var I2: Integer;
      C := THttpClient.Create('test', 5000, 5000);
      try
        Extra := TStringPairs.Create(TPair<string, string>.Create('Range', 'bytes=0-0'));
        R := C.Get(Url, Extra);
        try
          Writeln('状态：', R.Status, '  最终地址：', R.Url);
          for I2 := 0 to R.Headers.Count - 1 do
            Writeln('  ', R.Headers.NameAt(I2), ': ', R.Headers.ValueAt(I2));
        finally
          R.Free;
        end;
      finally
        C.Free;
      end;
      Ok := True;
    end
    else if Mode = 'changed' then
      Ok := TestChanged(Url, DestDir, SrcFile, Threads)
    else if Mode = 'ui' then
      Ok := TestUIRefresh(Url, DestDir, Threads)
    else if Mode = 'render' then
      Ok := TestRender(DestDir)
    else if Mode = 'btui' then
  begin
    TestUIBT(Url, DestDir, SrcFile);
    Halt(Ord(Failures <> 0));
  end
  else if Mode = 'ui2' then
      Ok := TestPauseResume(Url, DestDir, Threads)
    else
    begin
      Writeln('未知模式：', Mode);
      ExitCode := 2;
      Exit;
    end;
  except
    on E: Exception do
    begin
      Writeln('异常：', E.ClassName, ': ', E.Message);
      Inc(Failures);
    end;
  end;

  Writeln;
  if (Failures = 0) and Ok then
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
