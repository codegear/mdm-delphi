unit MDM.AddDialog;
{ 「新建下载」对话框：一行一个地址，可选保存目录、文件名、连接数。 }

interface

uses
  Winapi.Windows, System.SysUtils, System.UITypes, System.Classes, System.StrUtils,
  System.Generics.Collections, Vcl.Graphics, Vcl.Controls, Vcl.Forms,
  Vcl.StdCtrls, Vcl.ComCtrls, Vcl.ExtCtrls, Vcl.Dialogs,
  MDM.Types, MDM.Settings, MDM.Url, MDM.Lang, MDM.Torrent;

type
  TAddForm = class(TForm)
  private
    FMemo: TMemo;
    FDir: TEdit;
    FName: TEdit;
    FConns: TComboBox;
    FStart: TCheckBox;
    FOk: TButton;
    FCancel: TButton;
    FHint: TLabel;
    procedure BuildUI;
    procedure OkClick(Sender: TObject);
    procedure BrowseClick(Sender: TObject);
  public
    Urls: TArray<string>;
    DestDir: string;
    FileName: string;
    Connections: Integer;
    StartNow: Boolean;
    constructor CreateNew(AOwner: TComponent; Dummy: Integer = 0); override;
    procedure Prepare(const ADir: string; AConns: Integer; AStartNow: Boolean);
  end;

implementation

constructor TAddForm.CreateNew(AOwner: TComponent; Dummy: Integer);
begin
  inherited;
  BuildUI;
end;

procedure TAddForm.Prepare(const ADir: string; AConns: Integer; AStartNow: Boolean);
begin
  FDir.Text := ADir;
  FConns.ItemIndex := FConns.Items.IndexOf(IntToStr(AConns));
  if FConns.ItemIndex < 0 then
    FConns.ItemIndex := FConns.Items.IndexOf(IntToStr(MDM_DEFAULT_CONNECTIONS));
  FStart.Checked := AStartNow;
  if Showing and FMemo.CanFocus then
    FMemo.SetFocus;
end;

procedure TAddForm.BuildUI;
const
  PAD = 12;
var
  Y: Integer;
  Lb: TLabel;
  Browse: TButton;
begin
  Caption := L(sAddTitle);
  BorderStyle := bsDialog;
  ClientWidth := 560;
  ClientHeight := 336;
  Position := poMainFormCenter;
  Font.Name := 'Microsoft YaHei UI';
  Font.Height := -12;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, PAD, 500, 18);
  Lb.Caption := L(sAddUrls);

  FMemo := TMemo.Create(Self);
  FMemo.Parent := Self;
  FMemo.SetBounds(PAD, PAD + 22, ClientWidth - PAD * 2, 110);
  FMemo.ScrollBars := ssVertical;
  FMemo.WordWrap := False;

  Y := FMemo.Top + FMemo.Height + PAD;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, Y + 3, 60, 18);
  Lb.Caption := L(sAddSaveTo);

  FDir := TEdit.Create(Self);
  FDir.Parent := Self;
  FDir.SetBounds(PAD + 62, Y, ClientWidth - PAD * 2 - 62 - 74, 26);

  Browse := TButton.Create(Self);
  Browse.Parent := Self;
  Browse.SetBounds(FDir.Left + FDir.Width + 6, Y - 1, 68, 28);
  Browse.Caption := L(sBrowse);
  Browse.OnClick := BrowseClick;

  Y := Y + 38;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, Y + 3, 60, 18);
  Lb.Caption := L(sAddFileName);

  FName := TEdit.Create(Self);
  FName.Parent := Self;
  FName.SetBounds(PAD + 62, Y, 220, 26);
  FName.TextHint := L(sAddFileNameHint);

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(FName.Left + FName.Width + PAD, Y + 3, 52, 18);
  Lb.Caption := L(sAddConns);

  FConns := TComboBox.Create(Self);
  FConns.Parent := Self;
  FConns.SetBounds(Lb.Left + 52, Y - 1, 70, 26);
  FConns.Style := csDropDownList;
  FConns.Items.Add('1');
  FConns.Items.Add('2');
  FConns.Items.Add('4');
  FConns.Items.Add('8');
  FConns.Items.Add('16');
  FConns.Items.Add('32');

  Y := Y + 38;

  FStart := TCheckBox.Create(Self);
  FStart.Parent := Self;
  FStart.SetBounds(PAD + 62, Y, 200, 20);
  FStart.Caption := L(sAddStartNow);
  FStart.Checked := True;

  FHint := TLabel.Create(Self);
  FHint.Parent := Self;
  FHint.SetBounds(PAD, Y + 26, ClientWidth - PAD * 2, 20);
  FHint.Font.Color := clGrayText;
  FHint.Caption := L(sAddHint);

  FOk := TButton.Create(Self);
  FOk.Parent := Self;
  FOk.SetBounds(ClientWidth - PAD - 160, ClientHeight - 44, 76, 30);
  FOk.Caption := L(sAddButton);
  FOk.Default := True;
  FOk.ModalResult := mrNone;
  FOk.OnClick := OkClick;

  FCancel := TButton.Create(Self);
  FCancel.Parent := Self;
  FCancel.SetBounds(ClientWidth - PAD - 78, ClientHeight - 44, 76, 30);
  FCancel.Caption := L(sCancel);
  FCancel.Cancel := True;
  FCancel.ModalResult := mrCancel;
end;

procedure TAddForm.BrowseClick(Sender: TObject);
var
  Dlg: TFileOpenDialog;
begin
  Dlg := TFileOpenDialog.Create(Self);
  try
    Dlg.Options := [fdoPickFolders, fdoPathMustExist, fdoForceFileSystem];
    Dlg.Title := L(sPickDir);
    if Dlg.Execute then
      FDir.Text := Dlg.FileName;
  finally
    Dlg.Free;
  end;
end;

procedure TAddForm.OkClick(Sender: TObject);
var
  I: Integer;
  Lines: TStringList;
  S: string;
  Bad: TStringList;
  MagnetBlocked: Boolean;
begin
  SetLength(Urls, 0);
  MagnetBlocked := False;
  Lines := TStringList.Create;
  Bad := TStringList.Create;
  try
    Lines.Text := FMemo.Text;
    for I := 0 to Lines.Count - 1 do
    begin
      S := Trim(Lines[I]);
      if S = '' then
        Continue;
      // 支持三种：http/https 地址、magnet:、本地 .torrent 文件
      if IsMagnet(S) then
      begin
        // 当前网络环境下 magnet 先屏蔽：提示一次，然后跳过这一条
        if not MDM_MAGNET_ENABLED then
        begin
          MagnetBlocked := True;
          Continue;
        end;
        // 有没有 tr= 都行：没有 tracker 时引擎会走 DHT
        try
          ParseMagnet(S);
        except
          Bad.Add(S);
          Continue;
        end;
      end
      else if IsTorrentPath(S) then
      begin
        if not FileExists(S) then
        begin
          Bad.Add(S);
          Continue;
        end;
      end
      else if not IsHttpUrl(S) then
      begin
        Bad.Add(S);
        Continue;
      end;
      SetLength(Urls, Length(Urls) + 1);
      Urls[High(Urls)] := S;
    end;

    // 全是 magnet 的时候只提示一次「暂时不可用」，不要再叠一个「请填写地址」
    if MagnetBlocked then
      MessageDlg(L(sMsgMagnetOff), mtInformation, [mbOK], 0);

    if Length(Urls) = 0 then
    begin
      if not MagnetBlocked then
        MessageDlg(L(sAddNeedUrl), mtWarning, [mbOK], 0);
      Exit;
    end;

    if Bad.Count > 0 then
    begin
      MessageDlg(L(sAddBadUrls) + sLineBreak +
        Bad.Text, mtWarning, [mbOK], 0);
    end;

    DestDir := Trim(FDir.Text);
    if DestDir = '' then
    begin
      MessageDlg(L(sAddNeedDir), mtWarning, [mbOK], 0);
      Exit;
    end;
    FileName := Trim(FName.Text);
    if Length(Urls) > 1 then
      FileName := ''; // 多个地址时不能共用一个文件名
    if FConns.ItemIndex >= 0 then
      Connections := StrToIntDef(FConns.Text, MDM_DEFAULT_CONNECTIONS)
    else
      Connections := MDM_DEFAULT_CONNECTIONS;
    StartNow := FStart.Checked;
    ModalResult := mrOk;
  finally
    Lines.Free;
    Bad.Free;
  end;
end;

end.
