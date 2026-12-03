unit MDM.DetailsDialog;
{ 下载详情窗口。
  布局：
    标题 / 状态   进度条   一行关键数据
    整文件分块图（每块一种颜色，浅色=整块，深色=已写入）
    分块表格（块号、区间、大小、已写、进度、连接）
    引擎日志（可复制）
  每 500 ms 自动刷新；只在内容真变了时才重写，避免滚动位置被重置。 }

interface

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.Math,
  Vcl.Graphics, Vcl.Controls, Vcl.Forms, Vcl.StdCtrls, Vcl.ComCtrls,
  Vcl.ExtCtrls, Vcl.Clipbrd,
  MDM.Types, MDM.Download, MDM.BT, MDM.Format, MDM.SegmentBar, MDM.Lang;

type
  TDetailsForm = class(TForm)
  private
    FDl: TDownload;
    FBt: TBTDownload;
    FCaption: string;
    FTitle: TLabel;
    FState: TLabel;
    FBar: TProgressBar;
    FInfo: TLabel;
    FSegCaption: TLabel;
    FSegPaint: TPaintBox;
    FList: TListView;
    FLogCaption: TLabel;
    FMemo: TMemo;
    FBtnCopy: TButton;
    FBtnClose: TButton;
    FTimer: TTimer;
    FSegs: TArray<TSegmentView>;
    FTotal: Int64;
    FLogText: string;
    procedure BuildUI;
    procedure RefreshAll(Sender: TObject);
    procedure PaintSegments(Sender: TObject);
    procedure CopyClick(Sender: TObject);
    procedure FillSegments;
  public
    constructor CreateNew(AOwner: TComponent; Dummy: Integer = 0); override;
    destructor Destroy; override;
    procedure Attach(ADl: TDownload; const ACaption: string);
    procedure AttachBT(ABt: TBTDownload; const ACaption: string);
    { 测试用 }
    function Content: string;        // 日志
    function SummaryText: string;    // 关键数据那一行
    function SegmentRows: Integer;   // 分块表行数
  end;

implementation

const
  PAD = 16;

constructor TDetailsForm.CreateNew(AOwner: TComponent; Dummy: Integer);
begin
  inherited;
  BuildUI;
end;

destructor TDetailsForm.Destroy;
begin
  if FTimer <> nil then
    FTimer.Enabled := False;
  inherited;
end;

procedure TDetailsForm.BuildUI;
begin
  Caption := L(sDetTitle);
  BorderStyle := bsSizeable;
  ClientWidth := 880;
  ClientHeight := 680;
  Position := poMainFormCenter;
  Font.Name := 'Microsoft YaHei UI';
  Font.Height := -12;
  Color := $00F7F7F7;
  Constraints.MinWidth := 640;
  Constraints.MinHeight := 520;

  FTitle := TLabel.Create(Self);
  FTitle.Parent := Self;
  FTitle.SetBounds(PAD, 14, 560, 26);
  FTitle.Anchors := [akLeft, akTop];
  FTitle.AutoSize := False;
  FTitle.EllipsisPosition := epPathEllipsis;
  FTitle.Font.Size := 12;
  FTitle.Font.Style := [fsBold];
  FTitle.Caption := '';

  FState := TLabel.Create(Self);
  FState.Parent := Self;
  FState.SetBounds(ClientWidth - PAD - 264, 16, 264, 22);
  FState.Anchors := [akRight, akTop];
  FState.AutoSize := False;
  FState.Alignment := taRightJustify;
  FState.Font.Size := 10;
  FState.Font.Style := [fsBold];
  FState.Caption := '';

  FBar := TProgressBar.Create(Self);
  FBar.Parent := Self;
  FBar.SetBounds(PAD, 48, ClientWidth - PAD * 2, 18);
  FBar.Anchors := [akLeft, akTop, akRight];
  FBar.Min := 0;
  FBar.Max := 1000;
  FBar.Smooth := True;

  FInfo := TLabel.Create(Self);
  FInfo.Parent := Self;
  FInfo.SetBounds(PAD, 72, ClientWidth - PAD * 2, 20);
  FInfo.Anchors := [akLeft, akTop, akRight];
  FInfo.AutoSize := False;
  FInfo.Font.Color := clGrayText;
  FInfo.Caption := '';

  FSegCaption := TLabel.Create(Self);
  FSegCaption.Parent := Self;
  FSegCaption.SetBounds(PAD, 102, ClientWidth - PAD * 2, 18);
  FSegCaption.Anchors := [akLeft, akTop, akRight];
  FSegCaption.AutoSize := False;
  FSegCaption.Font.Style := [fsBold];
  FSegCaption.Caption := L(sDetSegCaption);

  FSegPaint := TPaintBox.Create(Self);
  FSegPaint.Parent := Self;
  FSegPaint.SetBounds(PAD, 122, ClientWidth - PAD * 2, 72);
  FSegPaint.Anchors := [akLeft, akTop, akRight];
  FSegPaint.OnPaint := PaintSegments;

  FList := TListView.Create(Self);
  FList.Parent := Self;
  FList.SetBounds(PAD, 204, ClientWidth - PAD * 2, 244);
  FList.Anchors := [akLeft, akTop, akRight, akBottom];
  FList.ViewStyle := vsReport;
  FList.ReadOnly := True;
  FList.RowSelect := True;
  FList.HideSelection := False;
  FList.GridLines := True;
  FList.BorderStyle := bsSingle;
  FList.DoubleBuffered := True;
  FList.ParentDoubleBuffered := True;
  FList.Font.Height := -12;
  with FList.Columns.Add do begin Caption := L(sDetColBlock);   Width := 50;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sDetColRange);   Width := 210; end;
  with FList.Columns.Add do begin Caption := L(sDetColSize);    Width := 90;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sDetColWritten); Width := 90;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sDetColPercent); Width := 90;  Alignment := taRightJustify; end;
  with FList.Columns.Add do begin Caption := L(sDetColConn);    Width := 60;  Alignment := taRightJustify; end;

  FLogCaption := TLabel.Create(Self);
  FLogCaption.Parent := Self;
  FLogCaption.SetBounds(PAD, ClientHeight - PAD - 30 - 8 - 130 - 20, 400, 18);
  FLogCaption.Anchors := [akLeft, akBottom];
  FLogCaption.AutoSize := False;
  FLogCaption.Font.Style := [fsBold];
  FLogCaption.Caption := L(sDetLog);

  FMemo := TMemo.Create(Self);
  FMemo.Parent := Self;
  FMemo.SetBounds(PAD, ClientHeight - PAD - 30 - 8 - 130, ClientWidth - PAD * 2, 130);
  FMemo.Anchors := [akLeft, akRight, akBottom];
  FMemo.ScrollBars := ssBoth;
  FMemo.WordWrap := False;
  FMemo.ReadOnly := True;
  FMemo.Font.Name := 'Consolas';
  FMemo.Font.Height := -13;
  FMemo.BorderStyle := bsSingle;

  FBtnCopy := TButton.Create(Self);
  FBtnCopy.Parent := Self;
  FBtnCopy.SetBounds(ClientWidth - PAD - 170, ClientHeight - PAD - 30, 80, 30);
  FBtnCopy.Anchors := [akRight, akBottom];
  FBtnCopy.Caption := L(sCopy);
  FBtnCopy.OnClick := CopyClick;

  FBtnClose := TButton.Create(Self);
  FBtnClose.Parent := Self;
  FBtnClose.SetBounds(ClientWidth - PAD - 84, ClientHeight - PAD - 30, 80, 30);
  FBtnClose.Anchors := [akRight, akBottom];
  FBtnClose.Caption := L(sClose);
  FBtnClose.Cancel := True;
  FBtnClose.ModalResult := mrClose;

  FTimer := TTimer.Create(Self);
  FTimer.Interval := 500;
  FTimer.OnTimer := RefreshAll;
  FTimer.Enabled := False;
end;

procedure TDetailsForm.AttachBT(ABt: TBTDownload; const ACaption: string);
begin
  FBt := ABt;
  FDl := nil;
  FCaption := ACaption;
  Caption := L(sDetTitle) + ' - ' + ACaption;
  FTitle.Caption := ACaption;
  RefreshAll(nil);
  FTimer.Enabled := True;
end;

procedure TDetailsForm.Attach(ADl: TDownload; const ACaption: string);
begin
  FDl := ADl;
  FCaption := ACaption;
  Caption := L(sDetTitle) + ' - ' + ACaption;
  FTitle.Caption := ACaption;
  RefreshAll(nil);
  FTimer.Enabled := True;
end;

procedure TDetailsForm.RefreshAll(Sender: TObject);
var
  S: TDownloadSnapshot;
  Pct: Double;
  Txt, Curr: string;
begin
  if (FDl = nil) and (FBt = nil) then
    Exit;

  if FBt <> nil then
  begin
    S := FBt.Snapshot;
    FSegs := FBt.SegmentViews;
  end
  else
  begin
    S := FDl.Snapshot;
    FSegs := FDl.SegmentViews;
  end;
  FTotal := S.Size;

  // 标题、状态
  FTitle.Caption := FCaption;
  case S.State of
    dsCompleted:
      begin
        FState.Caption := L(sStCompleted);
        FState.Font.Color := TColor($00229B27);
      end;
    dsFailed:
      begin
        FState.Caption := L(sStFailed);
        FState.Font.Color := clRed;
      end;
    dsPaused, dsStopped:
      begin
        FState.Caption := L(sStPaused);
        FState.Font.Color := clGrayText;
      end;
    dsProbing:
      begin
        FState.Caption := L(sStProbing);
        FState.Font.Color := TColor($00C06000);
      end;
    dsDownloading:
      begin
        FState.Caption := L(sStDownloading);
        FState.Font.Color := TColor($00C06000);
      end;
  else
    FState.Caption := StateText(S.State);
    FState.Font.Color := clWindowText;
  end;

  // 进度条
  if S.Size > 0 then
  begin
    Pct := S.Downloaded / S.Size;
    if Pct > 1 then
      Pct := 1;
    FBar.Position := Round(Pct * 1000);
  end
  else
    FBar.Position := 0;

  // 关键数据
  Txt := Format(L(sDetInfo),
    [FormatBytes(S.Downloaded), FormatBytes(S.Size),
     FormatPercent(S.Downloaded, S.Size), FormatSpeed(S.Speed),
     FormatEta(S.SecondsLeft), Length(FSegs), S.ActiveConnections]);
  if S.ErrorText <> '' then
    Txt := Txt + '      ' + S.ErrorText;
  FInfo.Caption := Txt;

  // 分块图
  FSegPaint.Invalidate;

  // 分块表格
  FillSegments;

  // 日志：内容变了才写，避免每 500ms 重置滚动条
  if FBt <> nil then
    Curr := FBt.LogText
  else
    Curr := FDl.LogText;
  if Curr <> FLogText then
  begin
    FLogText := Curr;
    FMemo.Lines.Text := FLogText;
  end;
end;

procedure TDetailsForm.FillSegments;
var
  I: Integer;
  LI: TListItem;
  S: TSegmentView;
  Done, Len: Int64;
  Pct: string;
begin
  if FList.Items.Count <> Length(FSegs) then
  begin
    FList.Items.BeginUpdate;
    try
      FList.Items.Clear;
      for I := 0 to High(FSegs) do
      begin
        LI := FList.Items.Add;
        LI.Caption := IntToStr(I + 1);
        LI.SubItems.Add('');
        LI.SubItems.Add('');
        LI.SubItems.Add('');
        LI.SubItems.Add('');
        LI.SubItems.Add('');
      end;
    finally
      FList.Items.EndUpdate;
    end;
  end;

  FList.Items.BeginUpdate;
  try
    for I := 0 to High(FSegs) do
    begin
      if I >= FList.Items.Count then
        Break;
      S := FSegs[I];
      LI := FList.Items[I];
      Len := S.EndPos - S.StartPos;
      Done := S.Cursor - S.StartPos;
      if Len > 0 then
        Pct := FormatPercent(Done, Len)
      else
        Pct := '-';

      LI.SubItems[0] := Format('%s – %s', [FormatBytes(S.StartPos), FormatBytes(S.EndPos)]);
      LI.SubItems[1] := FormatBytes(Len);
      LI.SubItems[2] := FormatBytes(Done);
      LI.SubItems[3] := Pct;
      if S.Worker >= 0 then
        LI.SubItems[4] := IntToStr(S.Worker + 1)
      else
        LI.SubItems[4] := '—';
    end;
  finally
    FList.Items.EndUpdate;
  end;
end;

procedure TDetailsForm.PaintSegments(Sender: TObject);
var
  R: TRect;
begin
  R := Rect(0, 0, FSegPaint.Width, FSegPaint.Height);
  DrawSegmentBar(FSegPaint.Canvas, R, FSegs, FTotal);
  // 外框
  FSegPaint.Canvas.Brush.Style := bsClear;
  FSegPaint.Canvas.Pen.Color := TColor($00C0C0C0);
  FSegPaint.Canvas.Rectangle(0, 0, FSegPaint.Width, FSegPaint.Height);
  FSegPaint.Canvas.Brush.Style := bsSolid;
end;

function TDetailsForm.Content: string;
begin
  Result := FMemo.Lines.Text;
end;

function TDetailsForm.SummaryText: string;
begin
  Result := FInfo.Caption;
end;

function TDetailsForm.SegmentRows: Integer;
begin
  Result := FList.Items.Count;
end;

procedure TDetailsForm.CopyClick(Sender: TObject);
var
  Txt: TStringList;
  I: Integer;
begin
  Txt := TStringList.Create;
  try
    Txt.Add(FTitle.Caption);
    Txt.Add(FState.Caption + '    ' + FInfo.Caption);
    Txt.Add('');
    Txt.Add(L(sDetColBlock) + #9 + L(sDetColRange) + #9 + L(sDetColSize) + #9 + L(sDetColWritten) + #9 + L(sDetColPercent) + #9 + L(sDetColConn));
    for I := 0 to FList.Items.Count - 1 do
      with FList.Items[I] do
        Txt.Add(Format('%s	%s	%s	%s	%s	%s',
          [Caption, SubItems[0], SubItems[1], SubItems[2], SubItems[3], SubItems[4]]));
    Txt.Add('');
    Txt.Add(FMemo.Lines.Text);
    Clipboard.AsText := Txt.Text;
  finally
    Txt.Free;
  end;
end;

end.
