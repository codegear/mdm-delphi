unit MDM.OptionsDialog;
{ 选项对话框：界面语言、默认目录、默认连接数、同时下载数、重试次数、User-Agent。 }

interface

uses
  Winapi.Windows, System.SysUtils, System.UITypes, System.Classes, Vcl.Graphics,
  Vcl.Controls, Vcl.Forms, Vcl.StdCtrls, Vcl.ExtCtrls, Vcl.Dialogs,
  MDM.Types, MDM.Settings, MDM.Lang;

type
  TOptionsForm = class(TForm)
  private
    FDir: TEdit;
    FConns: TComboBox;
    FActive: TComboBox;
    FRetries: TComboBox;
    FAgent: TComboBox;
    FLang: TComboBox;
    FAutoStart: TCheckBox;
    FOpenFolder: TCheckBox;
    FConfirmDelete: TCheckBox;
    procedure BuildUI;
    procedure OkClick(Sender: TObject);
    procedure BrowseClick(Sender: TObject);
  public
    Settings: TAppSettings;
    constructor CreateNew(AOwner: TComponent; Dummy: Integer = 0); override;
    procedure LoadFrom(S: TAppSettings);
    procedure ApplyTo(S: TAppSettings);
  end;

const
  { 与 FLang.Items 一一对应 }
  LANG_CODES: array[0..3] of string = ('auto', 'zh', 'en', 'de');

implementation

constructor TOptionsForm.CreateNew(AOwner: TComponent; Dummy: Integer);
begin
  inherited;
  BuildUI;
end;

procedure TOptionsForm.BuildUI;
const
  PAD = 14;
var
  Y: Integer;
  Lb: TLabel;
  Browse: TButton;
  Btn: TButton;
  I: Integer;
begin
  Caption := L(sOptTitle);
  BorderStyle := bsDialog;
  ClientWidth := 540;
  ClientHeight := 400;
  Position := poMainFormCenter;
  Font.Name := 'Microsoft YaHei UI';
  Font.Height := -12;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, PAD + 3, 90, 18);
  Lb.Caption := L(sOptDir);

  FDir := TEdit.Create(Self);
  FDir.Parent := Self;
  FDir.SetBounds(PAD + 94, PAD, ClientWidth - PAD * 2 - 94 - 74, 26);

  Browse := TButton.Create(Self);
  Browse.Parent := Self;
  Browse.SetBounds(FDir.Left + FDir.Width + 6, PAD - 1, 68, 28);
  Browse.Caption := L(sBrowse);
  Browse.OnClick := BrowseClick;

  Y := PAD + 42;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, Y + 3, 120, 18);
  Lb.Caption := L(sOptConns);
  FConns := TComboBox.Create(Self);
  FConns.Parent := Self;
  FConns.SetBounds(PAD + 124, Y - 1, 70, 26);
  FConns.Style := csDropDownList;
  for I := 1 to 32 do
    FConns.Items.Add(IntToStr(I));

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(FConns.Left + FConns.Width + PAD, Y + 3, 120, 18);
  Lb.Caption := L(sOptActive);
  FActive := TComboBox.Create(Self);
  FActive.Parent := Self;
  FActive.SetBounds(Lb.Left + 104, Y - 1, 70, 26);
  FActive.Style := csDropDownList;
  for I := 1 to 10 do
    FActive.Items.Add(IntToStr(I));

  Y := Y + 38;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, Y + 3, 120, 18);
  Lb.Caption := L(sOptRetries);
  FRetries := TComboBox.Create(Self);
  FRetries.Parent := Self;
  FRetries.SetBounds(PAD + 124, Y - 1, 70, 26);
  FRetries.Style := csDropDownList;
  for I := 0 to 20 do
    FRetries.Items.Add(IntToStr(I));

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(FRetries.Left + FRetries.Width + PAD, Y + 3, 120, 18);
  Lb.Caption := L(sOptLanguage);
  FLang := TComboBox.Create(Self);
  FLang.Parent := Self;
  FLang.SetBounds(Lb.Left + 82, Y - 1, 140, 26);
  FLang.Style := csDropDownList;
  FLang.Items.Add(L(sLangAuto));
  FLang.Items.Add('中文');
  FLang.Items.Add('English');
  FLang.Items.Add('Deutsch');

  Y := Y + 38;

  Lb := TLabel.Create(Self);
  Lb.Parent := Self;
  Lb.SetBounds(PAD, Y + 3, 120, 18);
  Lb.Caption := L(sOptAgent);
  FAgent := TComboBox.Create(Self);
  FAgent.Parent := Self;
  FAgent.SetBounds(PAD + 124, Y - 1, ClientWidth - PAD * 2 - 124, 26);
  FAgent.Style := csDropDown;
  FAgent.Items.Add(DefaultUserAgent);
  FAgent.Items.Add('Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:133.0) Gecko/20100101 Firefox/133.0');
  FAgent.Items.Add('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0');
  FAgent.Items.Add('Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1');
  FAgent.Items.Add('Wget/1.21.4');

  Y := Y + 40;

  FAutoStart := TCheckBox.Create(Self);
  FAutoStart.Parent := Self;
  FAutoStart.SetBounds(PAD + 124, Y, 360, 20);
  FAutoStart.Caption := L(sOptAutoStart);

  FOpenFolder := TCheckBox.Create(Self);
  FOpenFolder.Parent := Self;
  FOpenFolder.SetBounds(PAD + 124, Y + 26, 360, 20);
  FOpenFolder.Caption := L(sOptOpenFolder);

  FConfirmDelete := TCheckBox.Create(Self);
  FConfirmDelete.Parent := Self;
  FConfirmDelete.SetBounds(PAD + 124, Y + 52, 360, 20);
  FConfirmDelete.Caption := L(sOptConfirmDelete);

  // 按钮放在右下角。注意不要写成 with TButton.Create(Self) do ... SetBounds(ClientWidth ...)，
  // with 里的 ClientWidth/ClientHeight 会解析成按钮自己的尺寸。
  Btn := TButton.Create(Self);
  Btn.Parent := Self;
  Btn.SetBounds(ClientWidth - PAD - 160, ClientHeight - 46, 76, 30);
  Btn.Caption := L(sOk);
  Btn.Default := True;
  Btn.OnClick := OkClick;

  Btn := TButton.Create(Self);
  Btn.Parent := Self;
  Btn.SetBounds(ClientWidth - PAD - 78, ClientHeight - 46, 76, 30);
  Btn.Caption := L(sCancel);
  Btn.Cancel := True;
  Btn.ModalResult := mrCancel;
end;

procedure TOptionsForm.LoadFrom(S: TAppSettings);
var
  I: Integer;
begin
  FDir.Text := S.DownloadDir;
  FConns.ItemIndex := FConns.Items.IndexOf(IntToStr(S.MaxConnections));
  if FConns.ItemIndex < 0 then
    FConns.ItemIndex := FConns.Items.IndexOf(IntToStr(MDM_DEFAULT_CONNECTIONS));
  FActive.ItemIndex := FActive.Items.IndexOf(IntToStr(S.MaxActiveDownloads));
  if FActive.ItemIndex < 0 then
    FActive.ItemIndex := 2;
  FRetries.ItemIndex := FRetries.Items.IndexOf(IntToStr(S.MaxRetries));
  if FRetries.ItemIndex < 0 then
    FRetries.ItemIndex := MDM_MAX_RETRIES;
  FAgent.Text := S.UserAgent;
  FAutoStart.Checked := S.AutoStart;
  FOpenFolder.Checked := S.OpenFolderWhenDone;
  FConfirmDelete.Checked := S.ConfirmOnDelete;

  FLang.ItemIndex := 0;
  for I := 0 to High(LANG_CODES) do
    if SameText(S.Language, LANG_CODES[I]) then
      FLang.ItemIndex := I;
end;

procedure TOptionsForm.ApplyTo(S: TAppSettings);
begin
  S.DownloadDir := Trim(FDir.Text);
  S.MaxConnections := StrToIntDef(FConns.Text, MDM_DEFAULT_CONNECTIONS);
  S.MaxActiveDownloads := StrToIntDef(FActive.Text, 3);
  S.MaxRetries := StrToIntDef(FRetries.Text, MDM_MAX_RETRIES);
  S.UserAgent := Trim(FAgent.Text);
  if S.UserAgent = '' then
    S.UserAgent := DefaultUserAgent;
  S.AutoStart := FAutoStart.Checked;
  S.OpenFolderWhenDone := FOpenFolder.Checked;
  S.ConfirmOnDelete := FConfirmDelete.Checked;
  if (FLang.ItemIndex >= 0) and (FLang.ItemIndex <= High(LANG_CODES)) then
    S.Language := LANG_CODES[FLang.ItemIndex];
end;

procedure TOptionsForm.BrowseClick(Sender: TObject);
var
  Dlg: TFileOpenDialog;
begin
  Dlg := TFileOpenDialog.Create(Self);
  try
    Dlg.Options := [fdoPickFolders, fdoPathMustExist, fdoForceFileSystem];
    Dlg.Title := L(sOptPickDir);
    if Dlg.Execute then
      FDir.Text := Dlg.FileName;
  finally
    Dlg.Free;
  end;
end;

procedure TOptionsForm.OkClick(Sender: TObject);
begin
  if Trim(FDir.Text) = '' then
  begin
    MessageDlg(L(sOptNeedDir), mtWarning, [mbOK], 0);
    Exit;
  end;
  ModalResult := mrOk;
end;

end.
