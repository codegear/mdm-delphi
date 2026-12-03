program Tests;
{ MDM Delphi 版的自测程序（控制台）。
  规划器的用例照搬 Rust 版 crates/engine/src/planner/tests.rs 的核心场景，
  另外覆盖命名、续传状态、格式化与 Content-Range 解析。 }

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.Math,
  System.Generics.Collections, System.NetEncoding,
  Winapi.Windows,
  Vcl.Forms, Vcl.ComCtrls, Vcl.Controls, Vcl.StdCtrls, Vcl.ExtCtrls,
  MDM.Main, MDM.AddDialog, MDM.OptionsDialog, MDM.Settings, MDM.DetailsDialog, MDM.SegmentBar, MDM.Lang,
  MDM.Bencode, MDM.Torrent, MDM.Dht, MDM.Tracker, Vcl.Clipbrd, Vcl.Menus,
  MDM.Types,
  MDM.Planner,
  MDM.Naming,
  MDM.State,
  MDM.Format,
  MDM.Url,
  MDM.Http,
  MDM.Download;

const
  MB = Int64(1024) * 1024;
  GB = Int64(1024) * MB;

var
  Passed: Integer = 0;
  Failed: Integer = 0;

procedure Check(ACond: Boolean; const AName: string);
begin
  if ACond then
  begin
    Inc(Passed);
    Writeln('  ok   ', AName);
  end
  else
  begin
    Inc(Failed);
    Writeln('  FAIL ', AName);
  end;
end;

procedure CheckEq(const AExpected, AActual: string; const AName: string);
begin
  Check(AExpected = AActual,
    Format('%s  (期望 "%s"，实际 "%s")', [AName, AExpected, AActual]));
end;

procedure CheckEqI(AExpected, AActual: Int64; const AName: string);
begin
  Check(AExpected = AActual,
    Format('%s  (期望 %d，实际 %d)', [AName, AExpected, AActual]));
end;

procedure Section(const S: string);
begin
  Writeln;
  Writeln('== ', S);
end;

function TestTempRoot: string;
begin
  Result := TPath.Combine(ExtractFilePath(ParamStr(0)), 'tmp');
  TDirectory.CreateDirectory(Result);
end;

{ ---------------- 规划器 ---------------- }

procedure CheckInvariants(P: TPlanner; const AWhere: string);
var
  R: string;
begin
  Check(P.CheckInvariants(R), '不变量（' + AWhere + '）' + R);
end;

procedure TestPlannerFirstSplit;
var
  P: TPlanner;
  A: TAssignment;
  After: Int64;
  S: TSegment;
begin
  Section('规划器：第一条连接拿整份，第二条对半切');
  P := TPlanner.Create(100 * MB, MB);
  try
    After := -1;
    Check(P.Assign(0, After, A), 'worker 0 领到任务');
    CheckEqI(0, A.FromPos, 'worker 0 从 0 开始');
    CheckEqI(100 * MB, A.ToPos, 'worker 0 拿到整份');
    CheckEqI(0, A.Written, 'worker 0 没有已写字节');

    After := -1;
    Check(P.Assign(1, After, A), 'worker 1 领到任务');
    CheckEqI(50 * MB, A.FromPos, 'worker 1 从一半开始');
    CheckEqI(100 * MB, A.ToPos, 'worker 1 到文件末尾');

    S := P.SegmentAt(0);
    CheckEqI(50 * MB, S.EndPos, '第一段被切成一半');
    CheckInvariants(P, '1 次拆分');
  finally
    P.Free;
  end;
end;

procedure TestPlannerReassign;
var
  P: TPlanner;
  A: TAssignment;
  After: Int64;
  C: TClaim;
begin
  Section('规划器：失败后重新分配，报告已在磁盘上的字节');
  P := TPlanner.Create(10 * MB, MB);
  try
    After := -1;
    P.Assign(0, After, A);
    C := P.Claim(0, 0, 3 * MB);
    Check((C.Kind = ckGranted) and (C.N = 3 * MB), '认领 3 MB');
    P.Commit(0, 3 * MB, After);
    P.Release(0);

    After := -1;
    Check(P.Assign(0, After, A), '重新分配');
    CheckEqI(3 * MB, A.FromPos, '从断点继续');
    CheckEqI(3 * MB, A.Written, '报告之前已写的字节');
    CheckInvariants(P, '重新分配');
  finally
    P.Free;
  end;
end;

procedure TestPlannerRampUp;
var
  P: TPlanner;
  I: Integer;
  A: TAssignment;
  After: Int64;
  Starts: string;
  S: TSegment;
begin
  Section('规划器：逐步扩张总是切最大的那一段');
  P := TPlanner.Create(64 * MB, MB);
  try
    for I := 0 to 7 do
    begin
      After := -1;
      Check(P.Assign(I, After, A), Format('worker %d 领到任务', [I]));
      CheckInvariants(P, Format('第 %d 次分配', [I + 1]));
    end;
    Starts := '';
    for I := 0 to P.SegmentCount - 1 do
    begin
      S := P.SegmentAt(I);
      Starts := Starts + IntToStr(S.StartPos div MB) + ' ';
    end;
    CheckEq('0 8 16 24 32 40 48 56 ', Starts, '分段起点按 MB 递增');
  finally
    P.Free;
  end;
end;

procedure TestPlannerTakeover;
var
  P: TPlanner;
  A, A1: TAssignment;
  After: Int64;
  C: TClaim;
begin
  Section('规划器：完成的连接接管下一条还没开始收数据的连接');
  P := TPlanner.Create(10 * MB, MB);
  try
    After := -1;
    P.Assign(0, After, A);           // [0, 10)
    After := -1;
    P.Assign(1, After, A1);          // [5, 10)，worker 1 还没收到数据
    C := P.Claim(0, 0, 5 * MB);
    Check((C.Kind = ckGranted) and (C.N = 5 * MB), 'worker 0 认领 5 MB');
    Check(P.Commit(0, 5 * MB, After), 'worker 0 到达分段终点');

    After := 5 * MB;
    Check(P.Assign(0, After, A), 'worker 0 继续领任务');
    CheckEqI(A1.FromPos, A.FromPos, '接管了 worker 1 的分段');
    CheckEqI(1, A.Preempted, '报告被抢占的连接');
    C := P.Claim(1, A1.FromPos, 1);
    Check(C.Kind = ckLost, '被抢占的连接再认领会失败');
    CheckInvariants(P, '接管');
  finally
    P.Free;
  end;
end;

procedure TestPlannerGrace;
var
  P: TPlanner;
  A: TAssignment;
  After: Int64;
  C: TClaim;
begin
  Section('规划器：还没开始收数据的连接有抢占宽限');
  P := TPlanner.Create(10 * MB, MB);
  try
    P.PreemptAfterMs := 60;
    After := -1;
    P.Assign(0, After, A);
    After := -1;
    P.Assign(1, After, A);
    C := P.Claim(0, 0, 5 * MB);
    P.Commit(0, 5 * MB, After);

    After := 5 * MB;
    P.Assign(0, After, A);
    CheckEqI(-1, A.Preempted, '宽限期内不抢占（改为切分最大段）');
    CheckInvariants(P, '宽限期内');
  finally
    P.Free;
  end;

  P := TPlanner.Create(10 * MB, MB);
  try
    P.PreemptAfterMs := 20;
    After := -1;
    P.Assign(0, After, A);
    After := -1;
    P.Assign(1, After, A);
    C := P.Claim(0, 0, 5 * MB);
    P.Commit(0, 5 * MB, After);
    Sleep(40);
    After := 5 * MB;
    P.Assign(0, After, A);
    CheckEqI(1, A.Preempted, '超过宽限后可以抢占');
    CheckInvariants(P, '超过宽限');
  finally
    P.Free;
  end;
end;

procedure TestPlannerResumeAndSave;
var
  P: TPlanner;
  Saved: TArray<TSavedSegment>;
  Downloaded: Int64;
  A: TAssignment;
  After: Int64;
  C: TClaim;
begin
  Section('规划器：保存/恢复进度');
  P := TPlanner.Create(100 * MB, MB);
  try
    After := -1;
    P.Assign(0, After, A);
    C := P.Claim(0, 0, 7 * MB);
    P.Commit(0, 7 * MB, After);
    Saved := P.Save;
    Downloaded := P.Downloaded;
  finally
    P.Free;
  end;

  CheckEqI(7 * MB, Downloaded, '已下载 7 MB');
  CheckEqI(1, Length(Saved), '保存了 1 段');

  P := TPlanner.Resume(100 * MB, MB, Saved);
  try
    CheckEqI(7 * MB, P.Downloaded, '恢复后进度一致');
    Check(not P.IsComplete, '尚未完成');
    After := -1;
    Check(P.Assign(0, After, A), '恢复后能继续领任务');
    CheckEqI(7 * MB, A.FromPos, '从保存的位置继续');
    CheckEqI(7 * MB, A.Written, '报告可做重叠校验的字节');
  finally
    P.Free;
  end;

  // 分段表不铺满应被拒绝
  SetLength(Saved, 1);
  Saved[0].StartPos := 0;
  Saved[0].Cursor := 0;
  Saved[0].EndPos := 50 * MB;
  try
    P := TPlanner.Resume(100 * MB, MB, Saved);
    P.Free;
    Check(False, '分段未铺满时应拒绝');
  except
    Check(True, '分段未铺满时拒绝恢复');
  end;
end;

procedure TestPlannerFuzz;
var
  P: TPlanner;
  Step, W: Integer;
  A: TAssignment;
  After: Int64;
  C: TClaim;
  Pos: Int64;
  Size: Int64;
begin
  Section('规划器：随机操作后不变量仍然成立');
  RandSeed := 20261122;
  Size := 40 * MB;
  P := TPlanner.Create(Size, 64 * 1024);
  try
    for Step := 0 to 3000 do
    begin
      W := Random(12);
      case Random(4) of
        0:
          begin
            After := -1;
            if P.Assign(W, After, A) then
            begin
              Pos := A.FromPos;
              // 随便推进一点
              C := P.Claim(W, Pos, Random(200000) + 1);
              if C.Kind = ckGranted then
              begin
                Inc(Pos, C.N);
                P.Commit(W, Pos, After);
              end;
            end;
          end;
        1:
          begin
            C := P.Claim(W, 0, 1000);
            // 位置不对必然 Lost，不影响状态
            if C.Kind = ckGranted then
              P.Commit(W, C.N, After);
          end;
        2: P.Release(W);
        3: P.AbsorbNext(W);
      end;
      if (Step mod 100) = 0 then
        CheckInvariants(P, Format('第 %d 步', [Step]));
    end;
    Check(True, '3000 步随机操作未破坏不变量');
  finally
    P.Free;
  end;
end;

{ ---------------- 命名 ---------------- }

procedure TestNaming;
var
  Dir, P1, P2: string;
begin
  Section('文件名');
  CheckEq('report.pdf', FileNameFromDisposition('attachment; filename="report.pdf"'),
    '普通 filename');
  CheckEq('中文文档.zip',
    FileNameFromDisposition('attachment; filename*=UTF-8''%E4%B8%AD%E6%96%87%E6%96%87%E6%A1%A3.zip'),
    'RFC 5987 的 filename*');
  CheckEq('a_b_c_.zip', SanitizeFileName('a:b*c?.zip'), '非法字符被替换');
  CheckEq('_CON', SanitizeFileName('CON'), '保留设备名加前缀');
  CheckEq('干净的名字', SanitizeFileName('  干净的名字.  '), '去掉首尾空格和结尾的点');
  CheckEq('中.zip', UrlLastSegment('http://example.com/dir/%E4%B8%AD.zip?x=1'),
    '地址最后一段会百分号解码');
  CheckEq('C:\x\a.zip.mdm.part', PartPath('C:\x\a.zip'), '临时文件名');
  CheckEq('C:\x\a.zip.mdm.json', StatePath('C:\x\a.zip'), '状态文件名');
  CheckEq('clip.mp4', WithTypeExtension('clip.mp4', 'video/mp4'), '已有扩展名不改');
  CheckEq('stream.mp4', WithTypeExtension('stream.php', 'video/mp4; codecs=avc1'),
    '脚本名按类型补扩展名');

  Dir := TPath.Combine(TestTempRoot, 'naming_' + IntToStr(GetTickCount));
  TDirectory.CreateDirectory(Dir);
  try
    TFile.WriteAllText(TPath.Combine(Dir, 'a.zip'), 'x');
    P1 := UniquePath(Dir, 'a.zip');
    CheckEq('a (2).zip', ExtractFileName(P1), '重名时编号');
    TFile.WriteAllText(P1, 'x');
    P2 := UniquePath(Dir, 'a.zip');
    CheckEq('a (3).zip', ExtractFileName(P2), '再次重名继续编号');
  finally
    TDirectory.Delete(Dir, True);
  end;
end;

{ ---------------- 续传状态 ---------------- }

procedure TestState;
var
  Dir, P: string;
  S, L: TResumeState;
  V: TValidators;
  RS, RE, Total: Int64;
begin
  Section('续传状态');
  Check(ParseContentRange('bytes 0-0/12345', RS, RE, Total), '解析 Content-Range');
  CheckEqI(0, RS, '起点');
  CheckEqI(12345, Total, '总大小');
  Check(not ParseContentRange('bytes 0-0/*', RS, RE, Total) or (Total = -1), '通配总大小');
  Check(not ParseContentRange('garbage', RS, RE, Total), '垃圾输入被拒绝');

  V.Etag := '"abc"';
  V.EtagHost := 'cdn1';
  V.LastModified := 'Wed, 21 Oct 2015 07:28:00 GMT';
  CheckEq('"abc"', V.IfRange('cdn1'), 'ETag 只给签发主机');
  CheckEq(V.LastModified, V.IfRange('cdn2'), '别的主机用日期');

  Dir := TPath.Combine(TestTempRoot, 'state_' + IntToStr(GetTickCount));
  Writeln('  [stage] dir=', Dir);
  TDirectory.CreateDirectory(Dir);
  try
    P := TPath.Combine(Dir, 'a.zip.mdm.json');
    S := TResumeState.Create;
    try
      S.Url := 'http://example.com/a.zip';
      S.FinalUrl := 'http://cdn.example.com/a.zip';
      S.Dest := TPath.Combine(Dir, 'a.zip');
      S.Size := 123456789;
      S.Validators := V;
      SetLength(S.Segments, 2);
      S.Segments[0].StartPos := 0;  S.Segments[0].Cursor := 1000; S.Segments[0].EndPos := 5000;
      S.Segments[1].StartPos := 5000; S.Segments[1].Cursor := 5000; S.Segments[1].EndPos := 123456789;
      S.ContentType := 'application/zip';
      Writeln('  [stage] saving');
      S.Save(P);
      Writeln('  [stage] saved');
    finally
      S.Free;
    end;

    Writeln('  [stage] loading');
    Check(TResumeState.Load(P, L), '能读回来');
    try
      CheckEqI(123456789, L.Size, '大小');
      CheckEq('"abc"', L.Validators.Etag, 'ETag');
      CheckEqI(2, Length(L.Segments), '分段数');
      CheckEqI(1000, L.Segments[0].Cursor, '分段进度');
      CheckEq('http://cdn.example.com/a.zip', L.FinalUrl, '最终地址');
    finally
      L.Free;
    end;

    // 版本号不对应被拒绝
    Writeln('  [stage] rewrite');
    TFile.WriteAllText(P, '{"version":99}', TEncoding.UTF8);
    Check(not TResumeState.Load(P, L), '拒绝其它版本');
    Writeln('  [stage] delete dir');
  finally
    TDirectory.Delete(Dir, True);
  end;
end;

{ ---------------- URL 与格式化 ---------------- }

procedure TestUrl;
var
  P: TUrlParts;
begin
  Section('URL');
  Check(SplitUrl('https://example.com/a/b.zip?x=1', P), '解析 https');
  CheckEq('example.com', P.Host, '主机');
  CheckEqI(443, P.Port, '端口');
  CheckEq('/a/b.zip?x=1', P.PathAndQuery, '路径与查询');
  Check(P.Secure, 'https 标记');

  Check(SplitUrl('example.com/x', P), '裸地址补 http');
  CheckEq('http', P.Scheme, '默认 scheme');
  CheckEqI(80, P.Port, '默认端口');
  CheckEq('/x', P.PathAndQuery, '路径');

  Check(SplitUrl('http://h:8080/p', P), '带端口');
  CheckEqI(8080, P.Port, '端口 8080');
  CheckEq('example.com', HostOf('https://example.com/x'), 'HostOf');
  CheckEq('https://a.com/b/c.zip', ResolveUrl('https://a.com/b/d.html', 'c.zip'),
    '相对地址解析');
end;

procedure TestFormat;
begin
  Section('格式化');
  CheckEq('1.50 KB', FormatBytes(1536), 'KB');
  CheckEq('1.00 MB', FormatBytes(1024 * 1024), 'MB');
  CheckEq('512 B', FormatBytes(512), 'B');
  CheckEq('1 秒', FormatEta(1), 'ETA 秒');
  CheckEq('1 分 1 秒', FormatEta(61), 'ETA 分');
  CheckEq('1 小时 1 分', FormatEta(3661), 'ETA 小时');
  CheckEq('已完成', StateText(dsCompleted), '状态文字');
  CheckEq('████░░░░░░ 40.0%', ProgressText(400, 1000), '进度文本');
  CheckEq('██████████ 100.0%', ProgressText(50, 50), '完成时进度文本');
  CheckEq('░░░░░░░░░░ —', ProgressText(0, 0), '未知大小时的进度文本');
end;

function FindButton(AOwner: TComponent; const ACaption: string): TButton;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to AOwner.ComponentCount - 1 do
    if (AOwner.Components[I] is TButton) and
       (TButton(AOwner.Components[I]).Caption = ACaption) then
      Exit(TButton(AOwner.Components[I]));
end;

{ 按钮必须落在窗体下半部分、右侧：回归测试曾经因为 with TButton.Create 里
  ClientWidth/ClientHeight 解析成按钮自身尺寸，按钮跑到左上角。 }
procedure CheckButtonPlacement(ABtn: TButton; AForm: TCustomForm;
  const AName: string);
begin
  Check(ABtn <> nil, AName + ' 存在');
  if ABtn = nil then
    Exit;
  Check(ABtn.Top > AForm.ClientHeight div 2, AName + ' 在窗体下半部分');
  Check(ABtn.Left > AForm.ClientWidth div 2, AName + ' 在窗体右侧');
  Check(ABtn.Left + ABtn.Width <= AForm.ClientWidth, AName + ' 没有超出右边界');
  Check(ABtn.Top + ABtn.Height <= AForm.ClientHeight, AName + ' 没有超出下边界');
end;

procedure TestUI;
var
  F: TMainForm;
  Dlg: TAddForm;
  Opt: TOptionsForm;
  ItB, ItH, ItC: TDownloadItem;
  CmdItem: TMenuItem;
  I, J: Integer;
begin
  Section('界面构造');
  Application.Initialize;
  Application.CreateForm(TMainForm, F);
  // 窗体创建时会按设置/系统语言定语言，这里固定回中文再断言
  SetLanguageByCode('zh');
  F.ApplyLanguage;
  try
    Check(F <> nil, '主窗口创建成功');
    Check(F.DownloadList.Columns.Count = 8, '列表有 8 列');
    Check(F.DownloadList.ViewStyle = vsReport, '列表为报表视图');
    Check(not Assigned(F.DownloadList.OnCustomDrawSubItem), '列表不做自绘（避免画布状态泄漏到其它列）');
    Check(not F.DownloadList.OwnerDraw, '没有开 OwnerDraw（否则 VCL 只画第一列）');

  // magnet 目前是关闭的（MDM_MAGNET_ENABLED = False）：加不进去，并且有明确提示
  ItB := F.AddDownload('magnet:?xt=urn:btih:aaf4c2a23f9a31b195710c9ad5bb17ffee8abeea' +
    '&tr=http%3A%2F%2F127.0.0.1%3A8801%2Fannounce',
    TPath.Combine(TestTempRoot, 'btkind'), '', 4, False);
  if MDM_MAGNET_ENABLED then
  begin
    Check(ItB <> nil, '能加入 magnet 任务');
    if ItB <> nil then
      CheckEq('bt', ItB.Rec.Kind, 'magnet 任务被标成 bt');
  end
  else
    Check(ItB = nil, 'magnet 关闭时加不进去');
  // 右键菜单里有「复制下载链接地址」，点了能把地址放进剪贴板
  ItC := F.AddDownload('http://example.com/copy-me.zip', TPath.Combine(TestTempRoot, 'btkind'), '', 2, False);
  Check(ItC <> nil, '能加一个用于复制地址的任务');
  if ItC <> nil then
  begin
    F.RebuildList;
    I := -1;
    for J := 0 to F.DownloadList.Items.Count - 1 do
      if F.DownloadList.Items[J].Data = ItC then
        I := J;
    Check(I >= 0, '列表里能找到这个任务');
    if I >= 0 then
    begin
      F.DownloadList.Selected := F.DownloadList.Items[I];
      CmdItem := nil;
      if F.DownloadList.PopupMenu <> nil then
        for J := 0 to F.DownloadList.PopupMenu.Items.Count - 1 do
          if F.DownloadList.PopupMenu.Items[J].Caption = L(sMenuCopyUrl) then
            CmdItem := F.DownloadList.PopupMenu.Items[J];
      Check(CmdItem <> nil, '右键菜单有「复制下载链接地址」');
      if CmdItem <> nil then
      begin
        CmdItem.Click;
        try
          CheckEq('http://example.com/copy-me.zip', Clipboard.AsText, '剪贴板里是任务的地址');
        except
          on E: Exception do
            Writeln('    （跳过剪贴板断言：', E.Message, '）');
        end;
      end;
    end;
  end;
  ItH := F.AddDownload('http://127.0.0.1:8731/x.bin',
    TPath.Combine(TestTempRoot, 'btkind'), '', 4, False);
  if ItH <> nil then
    CheckEq('http', ItH.Rec.Kind, '普通地址还是 http');
    Check(F.Settings <> nil, '设置已加载');
    Application.ProcessMessages;

    Dlg := TAddForm.CreateNew(nil);
    try
      Dlg.Prepare('C:\Windows', 8, True);
      Check(Dlg.Connections = 0, '新建对话框的字段可读写');
      CheckButtonPlacement(FindButton(Dlg, '下载'), Dlg, '「下载」按钮');
      CheckButtonPlacement(FindButton(Dlg, '取消'), Dlg, '「取消」按钮');
    finally
      Dlg.Free;
    end;

    Opt := TOptionsForm.CreateNew(nil);
    try
      Opt.LoadFrom(F.Settings);
      Opt.ApplyTo(F.Settings);
      Check(F.Settings.MaxConnections >= 1, '选项对话框读回默认连接数');
      CheckButtonPlacement(FindButton(Opt, '确定'), Opt, '「确定」按钮');
      CheckButtonPlacement(FindButton(Opt, '取消'), Opt, '「取消」按钮');
    finally
      Opt.Free;
    end;

    Sleep(400);
    Application.ProcessMessages;
    Check(F.DownloadList.Items.Count = F.Downloads.Count, '列表行数与任务数一致');
  finally
    F.Free;
  end;
end;

{ 三种语言：标题、列头、对话框按钮都要跟着变；并且每个键在每种语言下都非空。 }
procedure TestLanguages;
const
  CODES: array[0..2] of string = ('zh', 'en', 'de');
  TITLE: array[0..2] of string = ('MDM 下载管理器', 'MDM Download Manager', 'MDM Download-Manager');
  COLFILE: array[0..2] of string = ('文件', 'File', 'Datei');
  ADD: array[0..2] of string = ('下载', 'Download', 'Herunterladen');
  OKCAP: array[0..2] of string = ('确定', 'OK', 'OK');
  CANCEL: array[0..2] of string = ('取消', 'Cancel', 'Abbrechen');
var
  I: Integer;
  K: TStrKey;
  F: TMainForm;
  Dlg: TAddForm;
  Opt: TOptionsForm;
  Empty: Integer;
begin
  Section('多语言');
  Application.Initialize;
  Application.CreateForm(TMainForm, F);
  try
    for I := 0 to 2 do
    begin
      Check(SetLanguageByCode(CODES[I]), '切换到 ' + CODES[I]);
      F.ApplyLanguage;
      CheckEq(TITLE[I], F.Caption, '窗口标题(' + CODES[I] + ')');
      CheckEq(COLFILE[I], F.DownloadList.Columns[0].Caption, '列标题(' + CODES[I] + ')');

      Dlg := TAddForm.CreateNew(nil);
      try
        Check(FindButton(Dlg, ADD[I]) <> nil, '「下载」按钮(' + CODES[I] + ')');
        Check(FindButton(Dlg, CANCEL[I]) <> nil, '「取消」按钮(' + CODES[I] + ')');
      finally
        Dlg.Free;
      end;

      Opt := TOptionsForm.CreateNew(nil);
      try
        Check(FindButton(Opt, OKCAP[I]) <> nil, '「确定」按钮(' + CODES[I] + ')');
        Check(FindButton(Opt, CANCEL[I]) <> nil, '「取消」按钮(' + CODES[I] + ')');
      finally
        Opt.Free;
      end;
    end;

    Empty := 0;
    for K := Low(TStrKey) to High(TStrKey) do
      for I := 0 to 2 do
      begin
        SetLanguageByCode(CODES[I]);
        if Trim(L(K)) = '' then
          Inc(Empty);
      end;
    Check(Empty = 0, Format('所有文案键在三种语言下都非空（空 %d 个）', [Empty]));

    for I := 0 to 2 do
    begin
      SetLanguageByCode(CODES[I]);
      Writeln('    ', CODES[I], ' 状态：', StateText(dsCompleted), ' / ',
        StateText(dsDownloading), ' / ', StateText(dsFailed));
    end;
    SetLanguageByCode('zh');
  finally
    F.Free;
  end;
end;

{ ---------------- bencode 与种子 ---------------- }

procedure TestBencode;
var
  V: TBValue;
  Payload, TorrentData: TBytes;
  Tor: TTorrentInfo;
  M: TMagnet;
  Dir, Fn: string;
  I: Integer;
  HashHex: string;
begin
  Section('bencode / 种子解析');

  V := BencParse(BytesOfText('d3:bar4:spam3:fooi42ee'));
  try
    CheckEqI(42, V.GetInt('foo'), '字典里的整数');
    CheckEq('spam', V.GetText('bar'), '字典里的字符串');
    Check(V.Get('nope') = nil, '缺失的键返回 nil');
  finally
    V.Free;
  end;

  V := BencParse(BytesOfText('l4:spami7ee'));
  try
    CheckEqI(2, V.Count, '列表长度');
    CheckEq('spam', V.Item(0).AsText, '列表元素 0');
    CheckEqI(7, V.Item(1).IntVal, '列表元素 1');
  finally
    V.Free;
  end;

  try
    V := BencParse(BytesOfText('d3:bar'));   // 数据被截断
    V.Free;
    Check(False, '截断的 bencode 应报错');
  except
    on E: EBencode do
      Check(True, '截断的 bencode 报错');
  end;

  // 造一个 100 KB 的载荷，切成 32 KB 的块
  SetLength(Payload, 100 * 1024);
  RandSeed := 4242;
  for I := 0 to High(Payload) do
    Payload[I] := Byte(Random(256));

  TorrentData := BuildTorrent('payload.bin', 'http://127.0.0.1:8801/announce',
    Payload, 32 * 1024);

  Dir := TPath.Combine(TestTempRoot, 'bt');
  TDirectory.CreateDirectory(Dir);
  Fn := TPath.Combine(Dir, 'payload.torrent');
  TFile.WriteAllBytes(Fn, TorrentData);

  Tor := ParseTorrent(TorrentData);
  try
    CheckEq('payload.bin', Tor.Name, '种子里的文件名');
    CheckEqI(Length(Payload), Tor.TotalLength, '种子里的总长度');
    CheckEqI(32 * 1024, Tor.PieceLength, '块大小');
    CheckEqI(4, Tor.PieceCount, '块数量（100KB / 32KB 向上取整）');
    CheckEqI(20, Length(Tor.InfoHash), 'info_hash 长度');
    CheckEqI(1, Length(Tor.Trackers), 'tracker 数量');
    CheckEq('http://127.0.0.1:8801/announce', Tor.Trackers[0], 'tracker 地址');
    Check(Tor.IsSingleFile, '单文件种子');
    CheckEq('payload.bin', Tor.Files[0].Path, '单文件路径');
    CheckEqI(Length(Payload), Tor.PieceSize(0) + Tor.PieceSize(1) + Tor.PieceSize(2) +
      Tor.PieceSize(3), '各块大小之和等于总长度');
    CheckEqI(4096, Tor.PieceSize(3), '最后一块是剩余的 4096 字节');

    HashHex := Tor.InfoHashHex;
    Writeln('    info_hash = ', HashHex);

    // magnet：40 位十六进制
    M := ParseMagnet('magnet:?xt=urn:btih:' + HashHex +
      '&dn=a%20b.bin&tr=' + TNetEncoding.URL.Encode('http://127.0.0.1:8801/announce'));
    Check(M.Valid, 'magnet 解析成功（hex）');
    CheckEq('a b.bin', M.DisplayName, 'magnet 显示名会做 URL 解码');
    CheckEq(HashHex, ToHex(M.InfoHash), 'magnet 的 info_hash 与种子一致');
    CheckEqI(1, Length(M.Trackers), 'magnet 的 tracker');
  finally
    Tor.Free;
  end;
end;

{ DHT 的 KRPC 回复解析：8 个节点要一个不少，values 里的 peer 要能取出来 }
procedure TestDht;
var
  D: TDht;
  Nodes, Reply, Val: TBytes;
  I: Integer;
  Peers: TArray<TPeerAddr>;
begin
  Section('DHT 回复解析');
  D := TDht.Create;
  try
    // 合成 find_node 回复：8 个 26 字节节点
    SetLength(Nodes, 8 * 26);
    for I := 0 to 7 do
    begin
      FillChar(Nodes[I * 26], 20, Byte(I + 1));          // 节点 ID
      Nodes[I * 26 + 20] := 10;                          // 10.0.0.(I+1)
      Nodes[I * 26 + 21] := 0;
      Nodes[I * 26 + 22] := 0;
      Nodes[I * 26 + 23] := Byte(I + 1);
      Nodes[I * 26 + 24] := $1A;
      Nodes[I * 26 + 25] := $E1;                         // 6881
    end;
    Reply := BencCat([
      BytesOfText('d1:rd2:id'), BencStr(D.Id),
      BytesOfText('5:nodes'), BencStr(Nodes),
      BytesOfText('e1:t2:aa1:y1:re')
    ]);
    D.FeedReply(Reply);
    CheckEqI(8, D.NodeCount, '8 个节点全部解析出来');

    // 合成 get_peers 回复：2 个 peer
    // d1:r d2:id<id> 6:values l <peer1> <peer2> e 1:t2:aa 1:y1:r e e
    Val := BencCat([
      BytesOfText('d1:rd2:id'), BencStr(D.Id),
      BytesOfText('6:valuesl'),
      BencStr(TBytes.Create(192, 168, 0, 1, $1A, $E1)),
      BencStr(TBytes.Create(192, 168, 0, 2, $1A, $E2)),
      BytesOfText('ee1:t2:aa1:y1:re')   // 关列表、关内层字典，再写 t/y，最后关外层
    ]);
    D.FeedReply(Val);
    CheckEqI(2, D.ReplyCount, '两条回复都解析成功');
    Peers := D.FoundPeers;
    CheckEqI(2, Length(Peers), 'values 里的 2 个 peer');
    if Length(Peers) = 2 then
    begin
      CheckEq('192.168.0.1', Peers[0].Host, '第一个 peer 地址');
      CheckEqI(6881, Peers[0].Port, '第一个 peer 端口');
    end;
  finally
    D.Free;
  end;
end;
begin
  try
    SetConsoleOutputCP(CP_UTF8);
  TTextRec(Output).CodePage := CP_UTF8;
  TTextRec(ErrOutput).CodePage := CP_UTF8;
    Writeln('MDM Delphi 自测');
    TestPlannerFirstSplit;
    TestPlannerReassign;
    TestPlannerRampUp;
    TestPlannerTakeover;
    TestPlannerGrace;
    TestPlannerResumeAndSave;
    TestPlannerFuzz;
    TestNaming;
    TestState;
    TestUrl;
    TestFormat;
    TestBencode;
    TestDht;
    if (ParamCount >= 1) and SameText(ParamStr(1), '--ui') then
    begin
      TestUI;
      TestLanguages;
    end;

    Writeln;
    Writeln(Format('结果：%d 通过，%d 失败', [Passed, Failed]));
    if Failed > 0 then
      ExitCode := 1
    else
      ExitCode := 0;
  except
    on E: Exception do
    begin
      Writeln('异常：', E.ClassName, ': ', E.Message);
      ExitCode := 2;
    end;
  end;
end.
