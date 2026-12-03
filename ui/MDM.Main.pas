unit MDM.Main;
{ 主窗口：工具条 + 下载列表 + 状态栏，控件全部用代码创建。
  「进度」列是纯文本的方块进度（见 MDM.Format.ProgressText），不做自绘。
  引擎进度由 300 ms 定时器轮询 Snapshot 获得：界面线程不与工作线程共享对象。 }

interface

uses
  Winapi.Windows, Winapi.Messages, Winapi.ShellAPI, Winapi.CommCtrl,
  System.SysUtils, System.UITypes, System.Classes, System.Generics.Collections, System.IOUtils,
  System.Math,
  Vcl.Graphics, Vcl.Controls, Vcl.Forms, Vcl.Dialogs, Vcl.StdCtrls,
  Vcl.ComCtrls, Vcl.ExtCtrls, Vcl.Menus, Vcl.Buttons, Vcl.Clipbrd,
  MDM.Types, MDM.Download, MDM.Settings, MDM.Format, MDM.Naming, MDM.Url,
  MDM.AddDialog, MDM.OptionsDialog, MDM.DetailsDialog, MDM.Lang,
  MDM.BT, MDM.Torrent;

type
  TDownloadItem = class
  public
    Rec: TDownloadRecord;
    Dl: TDownload;         // HTTP/HTTPS 任务
    Bt: TBTDownload;       // BitTorrent / magnet 任务
    Snap: TDownloadSnapshot;
    destructor Destroy; override;
    function IsBT: Boolean;
    function SnapshotNow: TDownloadSnapshot;
  end;

  TMainForm = class(TForm)
    procedure FormCreate(Sender: TObject);
    procedure FormCloseQuery(Sender: TObject; var CanClose: Boolean);
    procedure FormDestroy(Sender: TObject);
  private
    FSettings: TAppSettings;
    FStore: TDownloadStore;
    FItems: TObjectList<TDownloadItem>;
    FList: TListView;
    FStatus: TStatusBar;
    FBar: TProgressBar;
    FBarLabel: TLabel;
    FPopup: TPopupMenu;
    FButtons: array[0..6] of TSpeedButton;
    FTimer: TTimer;
    FClosing: Boolean;
    FLastMessage: string;
    FLastMessageAt: TDateTime;

    procedure BuildUI;
    procedure BuildMenu;
    procedure BuildPopup;
    procedure BuildToolbar;
    procedure RelabelToolbar;
    procedure RefreshRows;
    procedure RefreshItems;
    procedure ManageQueue;
    procedure UpdateStatus;
    procedure ShowMessage(const S: string);
    procedure DetailsClick(Sender: TObject);

    function SelectedItem: TDownloadItem;
    function ItemCaption(It: TDownloadItem): string;
    function StateColumnText(It: TDownloadItem): string;
    procedure RemoveItem(It: TDownloadItem; AAsk: Boolean);
    procedure StopAndFree(It: TDownloadItem);
    function MakeOptions(Conns: Integer): TDownloadOptions;

    procedure AddDownloads(Sender: TObject);
    procedure StartSelected(Sender: TObject);
    procedure PauseSelected(Sender: TObject);
    procedure RemoveSelected(Sender: TObject);
    procedure CopyUrlSelected(Sender: TObject);
    procedure OpenFileSelected(Sender: TObject);
    procedure OpenFolderSelected(Sender: TObject);
    procedure OptionsClick(Sender: TObject);
    procedure AboutClick(Sender: TObject);
    procedure ExitClick(Sender: TObject);
    procedure ListDblClick(Sender: TObject);
    procedure ListSelectItem(Sender: TObject; Item: TListItem; Selected: Boolean);
    procedure TimerTick(Sender: TObject);
    procedure LoadExisting;
    procedure SaveAll;
  public
    property Settings: TAppSettings read FSettings;
    property DownloadList: TListView read FList;
    property Downloads: TObjectList<TDownloadItem> read FItems;

    { 把一个地址加入列表（不弹对话框）。界面的「新建下载」和集成测试都走这里 }
    function AddDownload(const AUrl, ADestDir, AFileName: string;
      AConns: Integer; AStart: Boolean): TDownloadItem;

    { 按当前语言刷新界面标题（语言切换后调用） }
    procedure ApplyLanguage;

    { 重建列表行（界面测试也会用） }
    procedure RebuildList;

    { 开始/继续、暂停一个任务（工具栏、菜单和双击都走这两个） }
    procedure StartItem(It: TDownloadItem);
    procedure PauseItem(It: TDownloadItem);
  end;

var
  MainForm: TMainForm;

implementation

{$R *.dfm}

{ 'auto' / 'zh' / 'en' / 'de' → 设置当前语言 }
procedure ApplyLanguageSetting(const ACode: string);
begin
  if (ACode = '') or SameText(ACode, 'auto') then
    MDM.Lang.Current := SystemLanguage
  else
    SetLanguageByCode(ACode);
end;
{ TDownloadItem }

destructor TDownloadItem.Destroy;
begin
  FreeAndNil(Dl);
  FreeAndNil(Bt);
  inherited;
end;

function TDownloadItem.IsBT: Boolean;
begin
  Result := SameText(Rec.Kind, 'bt');
end;

function TDownloadItem.SnapshotNow: TDownloadSnapshot;
begin
  if IsBT then
  begin
    if Bt <> nil then
      Result := Bt.Snapshot
    else
      Result := Snap;
  end
  else if Dl <> nil then
    Result := Dl.Snapshot
  else
    Result := Snap;
end;

{ TMainForm }

procedure TMainForm.FormCreate(Sender: TObject);
begin
  FSettings := TAppSettings.Load(SettingsPath);
  ApplyLanguageSetting(FSettings.Language);
  FStore := TDownloadStore.Create;
  FStore.Load(DownloadsPath);
  FItems := TObjectList<TDownloadItem>.Create(True);

  Caption := L(sAppTitle);
  Font.Name := 'Microsoft YaHei UI';
  Font.Height := -12;
  Color := $00F5F5F5;
  DoubleBuffered := True;

  if (FSettings.WindowWidth >= 640) and (FSettings.WindowHeight >= 400) then
  begin
    Left := FSettings.WindowLeft;
    Top := FSettings.WindowTop;
    Width := FSettings.WindowWidth;
    Height := FSettings.WindowHeight;
    if (Left < -10000) or (Top < -10000) then
      Position := poScreenCenter;
  end
  else
    Position := poScreenCenter;

  BuildUI;
  LoadExisting;
  RebuildList;
  UpdateStatus;

  FTimer := TTimer.Create(Self);
  FTimer.Interval := 300;
  FTimer.OnTimer := TimerTick;
  FTimer.Enabled := True;
end;


function AddMenuItem(APopup: TPopupMenu; const ACaption: string;
  AHandler: TNotifyEvent): TMenuItem;
begin
  Result := TMenuItem.Create(APopup);
  Result.Caption := ACaption;
  if Assigned(AHandler) then
    Result.OnClick := AHandler;
  APopup.Items.Add(Result);
end;

procedure TMainForm.BuildUI;
var
  P: TPanel;
begin
  BuildMenu;
  BuildToolbar;

  // 状态栏在最底
  FStatus := TStatusBar.Create(Self);
  FStatus.Parent := Self;
  FStatus.SimplePanel := False;
  FStatus.Panels.Add.Width := 460;
  FStatus.Panels.Add.Width := 220;
  FStatus.Panels.Add.Width := 220;
  FStatus.Panels[0].Text := L(sReady);
  FStatus.Font.Name := 'Microsoft YaHei UI';
  FStatus.Font.Height := -12;

  // 选中任务的进度条（在状态栏上方）
  P := TPanel.Create(Self);
  P.Parent := Self;
  P.Align := alBottom;
  P.Height := 32;
  P.BevelOuter := bvNone;
  P.Color := $00F5F5F5;

  FBarLabel := TLabel.Create(Self);
  FBarLabel.Parent := P;
  FBarLabel.SetBounds(10, 8, 400, 18);
  FBarLabel.AutoSize := False;
  FBarLabel.Caption := '';

  FBar := TProgressBar.Create(Self);
  FBar.Parent := P;
  FBar.SetBounds(418, 6, 300, 20);
  FBar.Min := 0;
  FBar.Max := 1000;
  FBar.Position := 0;

  // 列表最后建，占满剩余空间
  FList := TListView.Create(Self);
  FList.Parent := Self;
  FList.Align := alClient;
  FList.ViewStyle := vsReport;
  FList.RowSelect := True;
  FList.ReadOnly := True;
  FList.HideSelection := False;
  FList.GridLines := False;
  FList.MultiSelect := True;
  // 不要开 OwnerDraw：VCL 在 OwnerDraw=True 时的默认绘制只画第一列 Caption，
  // 后面的 SubItems 全部不画（Vcl.ComCtrls 的 TCustomListView.DrawItem 就两行：
  // FillRect + TextOut(Item.Caption)）。本界面不做任何自绘，进度列是纯文本。
  FList.OwnerDraw := False;
  FList.DoubleBuffered := True;
  FList.ParentDoubleBuffered := True;
  FList.BorderStyle := bsNone;
  FList.OnDblClick := ListDblClick;
  FList.OnSelectItem := ListSelectItem;

  BuildPopup;

  with FList.Columns.Add do begin Caption := L(sColFile); Width := 260; end;
  with FList.Columns.Add do begin Caption := L(sColSize); Width := 90;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sColDownloaded); Width := 100; Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sColProgress); Width := 150; end;
  with FList.Columns.Add do begin Caption := L(sColSpeed); Width := 90;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sColEta); Width := 90;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sColStatus); Width := 110; end;
  with FList.Columns.Add do begin Caption := L(sColUrl); Width := 280; end;
end;

{ 右键菜单：常用操作都放这儿，免得找不到。
  注意不能写成 with TMenuItem.Create(...) do ... Items.Add(Self)：
  with 里的 Self 还是窗体，加进去的就是窗体本身。 }
procedure TMainForm.BuildPopup;
begin
  FPopup := TPopupMenu.Create(Self);
  AddMenuItem(FPopup, L(sMenuStart), StartSelected);
  AddMenuItem(FPopup, L(sMenuPause), PauseSelected);
  AddMenuItem(FPopup, '-', nil);
  AddMenuItem(FPopup, L(sMenuDetails), DetailsClick);
  AddMenuItem(FPopup, L(sMenuOpenFile), OpenFileSelected);
  AddMenuItem(FPopup, L(sMenuOpenFolder), OpenFolderSelected);
  AddMenuItem(FPopup, L(sMenuCopyUrl), CopyUrlSelected);
  AddMenuItem(FPopup, '-', nil);
  AddMenuItem(FPopup, L(sMenuRemove), RemoveSelected);
  FList.PopupMenu := FPopup;
end;

procedure TMainForm.BuildMenu;
var
  M: TMainMenu;

  function NewItem(AParent: TMenuItem; const ACaption: string;
    AHandler: TNotifyEvent; ASC: TShortCut): TMenuItem;
  begin
    Result := TMenuItem.Create(AParent);
    Result.Caption := ACaption;
    if Assigned(AHandler) then
      Result.OnClick := AHandler;
    if ASC <> 0 then
      Result.ShortCut := ASC;
    AParent.Add(Result);
  end;

  function NewGroup(const ACaption: string): TMenuItem;
  begin
    Result := TMenuItem.Create(M);
    Result.Caption := ACaption;
    M.Items.Add(Result);
  end;

begin
  M := TMainMenu.Create(Self);

  NewItem(NewGroup(L(sMenuFile)), L(sMenuNew), AddDownloads,
    ShortCut(Ord('N'), [ssCtrl]));
  NewItem(M.Items[0], '-', nil, 0);
  NewItem(M.Items[0], L(sMenuExit), ExitClick, 0);

  NewItem(NewGroup(L(sMenuDownload)), L(sMenuStart), StartSelected, 0);
  NewItem(M.Items[1], L(sMenuPause), PauseSelected, 0);
  NewItem(M.Items[1], L(sMenuRemove), RemoveSelected, ShortCut(VK_DELETE, []));
  NewItem(M.Items[1], '-', nil, 0);
  NewItem(M.Items[1], L(sMenuOpenFile), OpenFileSelected, 0);
  NewItem(M.Items[1], L(sMenuOpenFolder), OpenFolderSelected, 0);
  NewItem(M.Items[1], '-', nil, 0);
  NewItem(M.Items[1], L(sMenuDetails), DetailsClick, 0);
  NewItem(M.Items[1], L(sMenuOptions), OptionsClick, 0);

  NewItem(NewGroup(L(sMenuHelp)), L(sMenuAbout), AboutClick, 0);

  Menu := M;
end;

procedure TMainForm.BuildToolbar;
var
  P: TPanel;
  X: Integer;

  function AddBtn(AKey: TStrKey; AWidth: Integer; AHandler: TNotifyEvent): TSpeedButton;
  begin
    Result := TSpeedButton.Create(P);
    Result.Parent := P;
    Result.SetBounds(X, 9, AWidth, 30);
    Result.Caption := L(AKey);
    Result.Flat := True;
    Result.Font.Name := 'Microsoft YaHei UI';
    Result.Font.Height := -12;
    Result.OnClick := AHandler;
    Inc(X, AWidth + 4);
  end;

begin
  P := TPanel.Create(Self);
  P.Parent := Self;
  P.Align := alTop;
  P.Height := 48;
  P.BevelOuter := bvNone;
  P.Color := $00FFFFFF;

  X := 8;
  FButtons[0] := AddBtn(sTbNew, 112, AddDownloads);
  FButtons[1] := AddBtn(sTbStart, 62, StartSelected);
  FButtons[2] := AddBtn(sTbPause, 62, PauseSelected);
  FButtons[3] := AddBtn(sTbRemove, 62, RemoveSelected);
  FButtons[4] := AddBtn(sTbDetails, 62, DetailsClick);
  FButtons[5] := AddBtn(sTbOpenFolder, 96, OpenFolderSelected);
  FButtons[6] := AddBtn(sTbOptions, 62, OptionsClick);
end;

{ 语言切换后只改标题，不重建控件 }
procedure TMainForm.RelabelToolbar;
const
  KEYS: array[0..6] of TStrKey = (sTbNew, sTbStart, sTbPause, sTbRemove,
    sTbDetails, sTbOpenFolder, sTbOptions);
var
  I: Integer;
begin
  for I := 0 to High(KEYS) do
    if FButtons[I] <> nil then
      FButtons[I].Caption := L(KEYS[I]);
end;

{ 应用当前语言：标题、工具栏、列、菜单、右键菜单、状态栏 }
procedure TMainForm.ApplyLanguage;
const
  COL_KEYS: array[0..7] of TStrKey = (sColFile, sColSize, sColDownloaded,
    sColProgress, sColSpeed, sColEta, sColStatus, sColUrl);
var
  I: Integer;
  OldMenu: TMainMenu;
begin
  Caption := L(sAppTitle);
  RelabelToolbar;
  for I := 0 to FList.Columns.Count - 1 do
    FList.Columns[I].Caption := L(COL_KEYS[I]);

  // Menu 是只读属性，不能直接 FreeAndNil：先摘下来再释放
  if Menu <> nil then
  begin
    OldMenu := Menu;
    Menu := nil;
    OldMenu.Free;
  end;
  BuildMenu;

  if FPopup <> nil then
    FreeAndNil(FPopup);
  BuildPopup;

  UpdateStatus;
  RefreshRows;
end;

{ ---------------- 列表 ---------------- }

function TMainForm.ItemCaption(It: TDownloadItem): string;
begin
  Result := It.Rec.FileName;
  if Result = '' then
    Result := It.Snap.FileName;
  if Result = '' then
    Result := UrlLastSegment(It.Rec.Url);
  if Result = '' then
    Result := It.Rec.Url;
end;

{ 「状态」列：失败时带上原因（完整内容在「详情 / 日志」里），
  连接阶段显示已等待秒数，卡住时一眼能看出来。 }
function TMainForm.StateColumnText(It: TDownloadItem): string;
var
  Secs: Int64;
  Reason: string;
begin
  case It.Snap.State of
    dsFailed:
      begin
        Reason := Trim(It.Snap.ErrorText);
        Reason := StringReplace(Reason, sLineBreak, ' ', [rfReplaceAll]);
        if Reason = '' then
          Result := L(sStFailed)
        else
          Result := Format(L(sStFailedReason), [Reason]);
      end;
    dsProbing:
      begin
        Secs := Round((Now - It.Rec.AddedAt) * 86400);
        if Secs >= 3 then
          Result := Format(L(sStConnectingSecs), [Secs])
        else
          Result := L(sStProbing);
      end;
  else
    Result := StateText(It.Snap.State);
  end;
end;

procedure TMainForm.RebuildList;
var
  I, J: Integer;
  LI: TListItem;
  It: TDownloadItem;
begin
  FList.Items.BeginUpdate;
  try
    FList.Items.Clear;
    for I := 0 to FItems.Count - 1 do
    begin
      It := FItems[I];
      LI := FList.Items.Add;
      LI.Caption := ItemCaption(It);
      LI.Data := It;
      for J := 1 to 7 do
        LI.SubItems.Add('');
    end;
  finally
    FList.Items.EndUpdate;
  end;
  RefreshRows;
end;

procedure TMainForm.RefreshRows;
var
  I, J: Integer;
  It: TDownloadItem;
  LI: TListItem;
  S: TArray<string>;
  Name: string;
begin
  if FList.Items.Count <> FItems.Count then
  begin
    RebuildList;
    Exit;
  end;

  SetLength(S, 7);
  FList.Items.BeginUpdate;
  try
    for I := 0 to FItems.Count - 1 do
    begin
      It := FItems[I];
      LI := FList.Items[I];
      if LI.Data <> Pointer(It) then
        LI.Data := It;

      Name := ItemCaption(It);
      if It.Snap.Size > 0 then
        S[0] := FormatBytes(It.Snap.Size)
      else if It.Rec.Size > 0 then
        S[0] := FormatBytes(It.Rec.Size)
      else
        S[0] := L(sUnknown);
      S[1] := FormatBytes(It.Snap.Downloaded);
      S[2] := ProgressText(It.Snap.Downloaded, It.Snap.Size);
      S[3] := FormatSpeed(It.Snap.Speed);
      S[4] := FormatEta(It.Snap.SecondsLeft);
      S[5] := StateColumnText(It);
      S[6] := It.Rec.Url;

      if LI.Caption <> Name then
        LI.Caption := Name;
      for J := 0 to 6 do
        if LI.SubItems[J] <> S[J] then
          LI.SubItems[J] := S[J];
    end;
  finally
    FList.Items.EndUpdate;
  end;
  FList.Invalidate;
end;


procedure TMainForm.ListSelectItem(Sender: TObject; Item: TListItem;
  Selected: Boolean);
begin
  UpdateStatus;
end;

procedure TMainForm.ListDblClick(Sender: TObject);
var
  It: TDownloadItem;
begin
  It := SelectedItem;
  if It = nil then
    Exit;
  if It.Snap.State = dsCompleted then
    OpenFileSelected(nil)
  else
    DetailsClick(nil);         // 运行中也能看：分段表、每条连接、日志
end;

{ ---------------- 状态栏 ---------------- }

procedure TMainForm.ShowMessage(const S: string);
begin
  FLastMessage := S;
  FLastMessageAt := Now;
  FStatus.Panels[0].Text := S;
end;

procedure TMainForm.UpdateStatus;
var
  I, Active, Total: Integer;
  Speed, Downloaded, Size: Int64;
  It: TDownloadItem;
  Sel: TDownloadItem;
begin
  Active := 0;
  Speed := 0;
  Downloaded := 0;
  Size := 0;
  Total := FItems.Count;
  for I := 0 to FItems.Count - 1 do
  begin
    It := FItems[I];
    if It.Snap.State in [dsProbing, dsDownloading] then
      Inc(Active);
    if It.Snap.State <> dsCompleted then
    begin
      Inc(Speed, It.Snap.Speed);
      Inc(Downloaded, It.Snap.Downloaded);
      if It.Snap.Size > 0 then
        Inc(Size, It.Snap.Size);
    end;
  end;

  // 完成 / 失败的消息停留 8 秒，别被每 300 ms 的常规统计立刻盖掉
  if (FLastMessage <> '') and ((Now - FLastMessageAt) * 86400 < 8) then
    FStatus.Panels[0].Text := FLastMessage
  else
  begin
    FLastMessage := '';
    FStatus.Panels[0].Text := Format(L(sTaskCount), [Total, Active]);
  end;
  FStatus.Panels[1].Text := Format(L(sTotalSpeed), [FormatSpeed(Speed)]);
  if Size > 0 then
    FStatus.Panels[2].Text := Format(L(sTotalProgress), [FormatPercent(Downloaded, Size)])
  else
    FStatus.Panels[2].Text := '';

  Sel := SelectedItem;
  if (Sel <> nil) and (Sel.Snap.Size > 0) then
  begin
    FBar.Position := Round(Sel.Snap.Downloaded * 1000 / Sel.Snap.Size);
    FBarLabel.Caption := ItemCaption(Sel) + '：' +
      FormatPercent(Sel.Snap.Downloaded, Sel.Snap.Size) + '，' +
      FormatBytes(Sel.Snap.Downloaded) + ' / ' + FormatBytes(Sel.Snap.Size);
  end
  else
  begin
    FBar.Position := 0;
    FBarLabel.Caption := '';
  end;
end;

{ ---------------- 引擎交互 ---------------- }

function TMainForm.MakeOptions(Conns: Integer): TDownloadOptions;
begin
  Result := DefaultDownloadOptions;
  if Conns < 1 then
    Conns := FSettings.MaxConnections;
  if Conns < 1 then
    Conns := MDM_DEFAULT_CONNECTIONS;
  if Conns > MDM_MAX_CONNECTIONS then
    Conns := MDM_MAX_CONNECTIONS;
  Result.MaxConnections := Conns;
  Result.MaxRetries := FSettings.MaxRetries;
  Result.UserAgent := FSettings.UserAgent;
end;

procedure TMainForm.StartItem(It: TDownloadItem);
var
  NameParam: string;
begin
  if It.Rec.State = dsCompleted then
    Exit;

  if not TDirectory.Exists(FSettings.DownloadDir) then
  begin
    try
      TDirectory.CreateDirectory(FSettings.DownloadDir);
    except
      MessageDlg(Format(L(sMsgNoDir), [FSettings.DownloadDir]), mtError, [mbOK], 0);
      Exit;
    end;
  end;

  if It.IsBT then
  begin
    if It.Bt = nil then
      It.Bt := TBTDownload.Create(It.Rec.Url, FSettings.DownloadDir,
        MakeOptions(It.Rec.Connections));
    It.Bt.Start;
    It.Rec.State := dsProbing;
    It.Rec.Error := '';
    RefreshRows;
    Exit;
  end;

  if It.Dl = nil then
  begin
    if It.Rec.DestPath <> '' then
      NameParam := It.Rec.DestPath
    else
      NameParam := It.Rec.FileName;
    It.Dl := TDownload.Create(It.Rec.Url, FSettings.DownloadDir, NameParam,
      MakeOptions(It.Rec.Connections));
  end;

  It.Dl.Start;
  It.Rec.State := dsProbing;
  It.Rec.Error := '';

  // 上一轮还在收尾时，引擎会把「再开始」记下来，收尾后自动继续；
  // 这里给个提示，免得用户以为按钮没反应。
  if It.Dl.IsBusy and (It.Snap.State in [dsPaused, dsStopped]) then
    ShowMessage(L(sMsgDeferStart));

  RefreshRows;
end;

procedure TMainForm.PauseItem(It: TDownloadItem);
begin
  if It.IsBT then
  begin
    if It.Bt <> nil then
    begin
      It.Bt.Pause;
      It.Rec.State := dsPaused;
      It.Snap.State := dsPaused;
    end;
    Exit;
  end;
  if It.Dl <> nil then
  begin
    It.Dl.Pause;
    It.Rec.State := dsPaused;
    It.Snap.State := dsPaused;
  end;
end;

procedure TMainForm.StopAndFree(It: TDownloadItem);
begin
  if It.IsBT then
  begin
    if It.Bt <> nil then
    begin
      It.Bt.Pause;
      It.Bt.WaitForIdle(8000);
      It.Snap := It.Bt.Snapshot;
      if It.Snap.DestPath <> '' then
        It.Rec.DestPath := It.Snap.DestPath;
      FreeAndNil(It.Bt);
    end;
    Exit;
  end;
  if It.Dl <> nil then
  begin
    It.Dl.Pause;
    It.Dl.WaitForIdle(8000);
    It.Snap := It.Dl.Snapshot;
    if It.Snap.DestPath <> '' then
      It.Rec.DestPath := It.Snap.DestPath;
    FreeAndNil(It.Dl);
  end;
end;

procedure TMainForm.RemoveItem(It: TDownloadItem; AAsk: Boolean);
var
  Part, St: string;
  Idx: Integer;
begin
  if AAsk and FSettings.ConfirmOnDelete then
  begin
    if MessageDlg(Format(L(sMsgDelete), [ItemCaption(It)]),
      mtConfirmation, [mbYes, mbNo], 0) <> mrYes then
      Exit;
  end;

  StopAndFree(It);

  if It.Rec.DestPath <> '' then
  begin
    Part := PartPath(It.Rec.DestPath);
    St := StatePath(It.Rec.DestPath);
    System.SysUtils.DeleteFile(Part);
    System.SysUtils.DeleteFile(St);
  end;

  if FStore.Items.IndexOf(It.Rec) >= 0 then
    FStore.Remove(It.Rec);

  Idx := FItems.IndexOf(It);
  if Idx >= 0 then
    FItems.Delete(Idx);

  SaveAll;
  RebuildList;
  UpdateStatus;
end;

procedure TMainForm.RefreshItems;
var
  I: Integer;
  It: TDownloadItem;
  OldState: TDownloadState;
  NewState: TDownloadState;
begin
  for I := 0 to FItems.Count - 1 do
  begin
    It := FItems[I];
    if (not It.IsBT) and (It.Dl = nil) then
      Continue;
    if It.IsBT and (It.Bt = nil) then
      Continue;

    OldState := It.Snap.State;
    It.Snap := It.SnapshotNow;

    // 引擎把「暂停」报告为 dsStopped，界面上统一显示为已暂停
    NewState := It.Snap.State;
    if NewState = dsStopped then
      NewState := dsPaused;
    It.Snap.State := NewState;
    It.Rec.State := NewState;

    It.Rec.Size := It.Snap.Size;
    It.Rec.Downloaded := It.Snap.Downloaded;
    if It.Snap.DestPath <> '' then
      It.Rec.DestPath := It.Snap.DestPath;
    if It.Snap.FileName <> '' then
      It.Rec.FileName := It.Snap.FileName;
    It.Rec.Error := It.Snap.ErrorText;

    if (OldState <> dsCompleted) and (NewState = dsCompleted) then
    begin
      It.Rec.FinishedAt := Now;
      It.Rec.Size := It.Snap.Size;
      It.Rec.Downloaded := It.Snap.Size;
      ShowMessage(Format(L(sMsgDone), [ItemCaption(It)]));
      if FSettings.OpenFolderWhenDone and (It.Rec.DestPath <> '') then
        ShellExecute(Handle, 'open', PChar(ExtractFileDir(It.Rec.DestPath)),
          nil, nil, SW_SHOWNORMAL);
      SaveAll;
    end
    else if (OldState <> dsFailed) and (NewState = dsFailed) then
    begin
      ShowMessage(Format(L(sMsgFailed), [ItemCaption(It), It.Rec.Error]));
      SaveAll;
    end;
  end;
end;

procedure TMainForm.ManageQueue;
var
  Active, I: Integer;
  It: TDownloadItem;
begin
  Active := 0;
  for I := 0 to FItems.Count - 1 do
    if FItems[I].Rec.State in [dsProbing, dsDownloading] then
      Inc(Active);

  for I := 0 to FItems.Count - 1 do
  begin
    if Active >= FSettings.MaxActiveDownloads then
      Break;
    It := FItems[I];
    if It.Rec.State = dsQueued then
    begin
      StartItem(It);
      Inc(Active);
    end;
  end;
end;

procedure TMainForm.TimerTick(Sender: TObject);
begin
  if FClosing then
    Exit;
  RefreshItems;
  ManageQueue;
  RefreshRows;
  UpdateStatus;
end;

{ ---------------- 动作 ---------------- }

function TMainForm.SelectedItem: TDownloadItem;
begin
  Result := nil;
  if (FList <> nil) and (FList.Selected <> nil) and
     (FList.Selected.Data <> nil) then
    Result := TDownloadItem(FList.Selected.Data);
end;

procedure TMainForm.AddDownloads(Sender: TObject);
var
  Dlg: TAddForm;
  I: Integer;
  Dir: string;
begin
  Dlg := TAddForm.CreateNew(Self);
  try
    Dir := FSettings.LastAddDir;
    if (Dir = '') or (not TDirectory.Exists(Dir)) then
      Dir := FSettings.DownloadDir;
    Dlg.Prepare(Dir, FSettings.MaxConnections, FSettings.AutoStart);

    if Dlg.ShowModal <> mrOk then
      Exit;

    FSettings.LastAddDir := Dlg.DestDir;
    if TDirectory.Exists(Dlg.DestDir) then
      FSettings.DownloadDir := Dlg.DestDir;

    for I := 0 to High(Dlg.Urls) do
      AddDownload(Dlg.Urls[I], Dlg.DestDir, Dlg.FileName, Dlg.Connections,
        Dlg.StartNow);

    RebuildList;
    SaveAll;
    UpdateStatus;
  finally
    Dlg.Free;
  end;
end;

function TMainForm.AddDownload(const AUrl, ADestDir, AFileName: string;
  AConns: Integer; AStart: Boolean): TDownloadItem;
var
  Rec: TDownloadRecord;
begin
  Rec := FStore.Add;
  Rec.Url := AUrl;
  if IsMagnet(AUrl) and (not MDM_MAGNET_ENABLED) then
  begin
    ShowMessage(L(sMsgMagnetOff));
    Exit(nil);
  end;
  if IsMagnet(AUrl) or IsTorrentPath(AUrl) then
    Rec.Kind := 'bt'
  else
    Rec.Kind := 'http';
  Rec.DestPath := '';
  Rec.FileName := AFileName;
  Rec.Connections := AConns;
  Rec.State := dsQueued;
  Rec.AddedAt := Now;

  Result := TDownloadItem.Create;
  Result.Rec := Rec;
  Result.Snap.State := dsQueued;
  Result.Snap.Size := -1;
  Result.Snap.Downloaded := 0;
  Result.Snap.FileName := Rec.FileName;
  FItems.Add(Result);

  // 「保存到」可能是每个下载各自的目录，记在这里的选项里
  if (ADestDir <> '') and (ADestDir <> FSettings.DownloadDir) then
  begin
    FSettings.DownloadDir := ADestDir;
    FSettings.Save(SettingsPath);
  end;

  if AStart then
    StartItem(Result);
end;

procedure TMainForm.StartSelected(Sender: TObject);
var
  It: TDownloadItem;
begin
  It := SelectedItem;
  if It = nil then
  begin
    // 以前这里直接 Exit，看起来就是「按钮没反应」
    ShowMessage(L(sMsgSelectFirst));
    Exit;
  end;
  if It.Rec.State = dsCompleted then
  begin
    ShowMessage(L(sMsgAlreadyDone));
    Exit;
  end;
  StartItem(It);
  UpdateStatus;
end;

procedure TMainForm.PauseSelected(Sender: TObject);
var
  It: TDownloadItem;
begin
  It := SelectedItem;
  if It = nil then
  begin
    ShowMessage(L(sMsgSelectFirst));
    Exit;
  end;
  if not (It.Snap.State in [dsProbing, dsDownloading]) then
  begin
    ShowMessage(L(sMsgNotDownloading));
    Exit;
  end;
  PauseItem(It);
  UpdateStatus;
end;

procedure TMainForm.RemoveSelected(Sender: TObject);
var
  It: TDownloadItem;
begin
  It := SelectedItem;
  if It = nil then
  begin
    ShowMessage(L(sMsgSelectFirst));
    Exit;
  end;
  RemoveItem(It, True);
end;

{ 右键「复制下载链接地址」：BT 任务复制的是 magnet / 种子路径，普通任务是原始地址 }
procedure TMainForm.CopyUrlSelected(Sender: TObject);
var
  It: TDownloadItem;
begin
  It := SelectedItem;
  if It = nil then
  begin
    ShowMessage(L(sMsgSelectFirst));
    Exit;
  end;
  if It.Rec.Url = '' then
    Exit;
  try
    Clipboard.AsText := It.Rec.Url;
    ShowMessage(L(sMsgCopied));
  except
    on E: Exception do
      ShowMessage('复制失败：' + E.Message);
  end;
end;

procedure TMainForm.OpenFileSelected(Sender: TObject);
var
  It: TDownloadItem;
begin
  It := SelectedItem;
  if It = nil then
    Exit;
  if (It.Rec.DestPath = '') or (not TFile.Exists(It.Rec.DestPath)) then
  begin
    MessageDlg(L(sMsgFileNotReady), mtInformation, [mbOK], 0);
    Exit;
  end;
  ShellExecute(Handle, 'open', PChar(It.Rec.DestPath), nil, nil, SW_SHOWNORMAL);
end;

procedure TMainForm.OpenFolderSelected(Sender: TObject);
var
  It: TDownloadItem;
  Dir, Params: string;
begin
  It := SelectedItem;
  if It = nil then
    Exit;
  if It.Rec.DestPath <> '' then
    Dir := ExtractFileDir(It.Rec.DestPath)
  else
    Dir := FSettings.DownloadDir;
  if not TDirectory.Exists(Dir) then
  begin
    MessageDlg(Format(L(sMsgDirMissing), [Dir]), mtInformation, [mbOK], 0);
    Exit;
  end;
  if (It.Rec.DestPath <> '') and TFile.Exists(It.Rec.DestPath) then
  begin
    Params := '/select,"' + It.Rec.DestPath + '"';
    ShellExecute(Handle, 'open', 'explorer.exe', PChar(Params), nil, SW_SHOWNORMAL);
  end
  else
    ShellExecute(Handle, 'open', PChar(Dir), nil, nil, SW_SHOWNORMAL);
end;

procedure TMainForm.DetailsClick(Sender: TObject);
var
  It: TDownloadItem;
  Dlg: TDetailsForm;
begin
  It := SelectedItem;
  if It = nil then
  begin
    ShowMessage(L(sMsgSelectFirst));
    Exit;
  end;
  if It.IsBT then
  begin
    if It.Bt = nil then
    begin
      MessageDlg(L(sMsgNoLog), mtInformation, [mbOK], 0);
      Exit;
    end;
    Dlg := TDetailsForm.CreateNew(Self);
    try
      Dlg.AttachBT(It.Bt, ItemCaption(It));
      Dlg.ShowModal;
    finally
      Dlg.Free;
    end;
    Exit;
  end;

  if It.Dl = nil then
  begin
    MessageDlg(L(sMsgNoLog), mtInformation, [mbOK], 0);
    Exit;
  end;
  Dlg := TDetailsForm.CreateNew(Self);
  try
    Dlg.Attach(It.Dl, ItemCaption(It));
    Dlg.ShowModal;
  finally
    Dlg.Free;
  end;
end;

procedure TMainForm.OptionsClick(Sender: TObject);
var
  Dlg: TOptionsForm;
  OldCode: string;
begin
  Dlg := TOptionsForm.CreateNew(Self);
  try
    Dlg.LoadFrom(FSettings);
    if Dlg.ShowModal = mrOk then
    begin
      OldCode := FSettings.Language;
      Dlg.ApplyTo(FSettings);
      FSettings.Save(SettingsPath);
      // 语言变了就立刻换过来，不用重启
      if not SameText(OldCode, FSettings.Language) then
      begin
        ApplyLanguageSetting(FSettings.Language);
        ApplyLanguage;
      end;
    end;
  finally
    Dlg.Free;
  end;
end;

procedure TMainForm.AboutClick(Sender: TObject);
begin
  MessageDlg(L(sAboutText), mtInformation, [mbOK], 0);
end;

procedure TMainForm.ExitClick(Sender: TObject);
begin
  Close;
end;

{ ---------------- 生命周期 ---------------- }

procedure TMainForm.LoadExisting;
var
  I: Integer;
  Rec: TDownloadRecord;
  It: TDownloadItem;
begin
  for I := 0 to FStore.Items.Count - 1 do
  begin
    Rec := FStore.Items[I];
    if Rec.State in [dsProbing, dsDownloading] then
      Rec.State := dsPaused;

    It := TDownloadItem.Create;
    It.Rec := Rec;
    It.Snap.State := Rec.State;
    It.Snap.Size := Rec.Size;
    It.Snap.Downloaded := Rec.Downloaded;
    It.Snap.FileName := Rec.FileName;
    It.Snap.DestPath := Rec.DestPath;
    It.Snap.ErrorText := Rec.Error;
    FItems.Add(It);
  end;
end;

procedure TMainForm.SaveAll;
var
  I: Integer;
  It: TDownloadItem;
begin
  for I := 0 to FItems.Count - 1 do
  begin
    It := FItems[I];
    if (It.Rec.DestPath = '') and (It.Snap.DestPath <> '') then
      It.Rec.DestPath := It.Snap.DestPath;
    if (It.Rec.FileName = '') and (It.Snap.FileName <> '') then
      It.Rec.FileName := It.Snap.FileName;
  end;
  FStore.Save(DownloadsPath);
end;

procedure TMainForm.FormCloseQuery(Sender: TObject; var CanClose: Boolean);
var
  I, Active: Integer;
begin
  Active := 0;
  for I := 0 to FItems.Count - 1 do
    if FItems[I].Snap.State in [dsProbing, dsDownloading] then
      Inc(Active);
  if (Active > 0) and (not FClosing) then
  begin
    if MessageDlg(Format(L(sMsgActiveExit), [Active]),
      mtConfirmation, [mbYes, mbNo], 0) <> mrYes then
    begin
      CanClose := False;
      Exit;
    end;
  end;
  CanClose := True;
end;

procedure TMainForm.FormDestroy(Sender: TObject);
var
  I: Integer;
  It: TDownloadItem;
begin
  FClosing := True;
  if FTimer <> nil then
    FTimer.Enabled := False;

  for I := 0 to FItems.Count - 1 do
  begin
    It := FItems[I];
    if It.Dl <> nil then
    begin
      It.Dl.Pause;
      It.Dl.WaitForIdle(8000);
      It.Snap := It.Dl.Snapshot;
      It.Rec.Size := It.Snap.Size;
      It.Rec.Downloaded := It.Snap.Downloaded;
      if It.Snap.DestPath <> '' then
        It.Rec.DestPath := It.Snap.DestPath;
      It.Rec.State := dsPaused;
    end;
  end;

  if FSettings <> nil then
  begin
    if WindowState = wsNormal then
    begin
      FSettings.WindowLeft := Left;
      FSettings.WindowTop := Top;
      FSettings.WindowWidth := Width;
      FSettings.WindowHeight := Height;
    end;
    FSettings.Save(SettingsPath);
  end;
  if FStore <> nil then
    FStore.Save(DownloadsPath);

  FreeAndNil(FItems);
  FreeAndNil(FStore);
  FreeAndNil(FSettings);
end;

end.
