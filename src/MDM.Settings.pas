unit MDM.Settings;
{ 应用设置与下载列表的持久化。
  位置：%APPDATA%\MDM-Delphi\settings.json 与 downloads.json
  两者都用 System.JSON 读写，写入采用「临时文件 + 改名」避免半截文件。 }

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.IOUtils,
  System.Generics.Collections, MDM.Types;

type
  TAppSettings = class
  public
    DownloadDir: string;
    MaxConnections: Integer;
    MaxRetries: Integer;
    MaxActiveDownloads: Integer;
    UserAgent: string;
    AutoStart: Boolean;
    OpenFolderWhenDone: Boolean;
    ConfirmOnDelete: Boolean;
    WindowLeft: Integer;
    WindowTop: Integer;
    WindowWidth: Integer;
    WindowHeight: Integer;
    LastAddDir: string;
    Language: string;   // 'auto' / 'zh' / 'en' / 'de'

    constructor Create;
    class function Default: TAppSettings;
    class function Load(const APath: string): TAppSettings;
    procedure Save(const APath: string);
  end;

  { 下载列表里的一行（持久化部分） }
  TDownloadRecord = class
  public
    Url: string;
    DestPath: string;
    FileName: string;
    Size: Int64;
    Downloaded: Int64;
    State: TDownloadState;
    AddedAt: TDateTime;
    FinishedAt: TDateTime;
    Error: string;
    Connections: Integer;
    Kind: string;        // 'http' 或 'bt'
    constructor Create;
  end;

  TDownloadStore = class
  private
    FItems: TObjectList<TDownloadRecord>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Load(const APath: string);
    procedure Save(const APath: string);
    function Add: TDownloadRecord;
    procedure Remove(ARec: TDownloadRecord);
    property Items: TObjectList<TDownloadRecord> read FItems;
  end;

function DataDir: string;
function SettingsPath: string;
function DownloadsPath: string;

implementation

function DataDir: string;
var
  Base: string;
begin
  Base := GetEnvironmentVariable('APPDATA');
  if Base = '' then
    Base := TPath.GetHomePath;
  Result := TPath.Combine(Base, 'MDM-Delphi');
  if not TDirectory.Exists(Result) then
    TDirectory.CreateDirectory(Result);
end;

function SettingsPath: string;
begin
  Result := TPath.Combine(DataDir, 'settings.json');
end;

function DownloadsPath: string;
begin
  Result := TPath.Combine(DataDir, 'downloads.json');
end;

{ ---------------- JSON 小工具 ---------------- }

function JStr(O: TJSONObject; const N: string; const D: string = ''): string;
var
  V: TJSONValue;
begin
  Result := D;
  if O = nil then
    Exit;
  V := O.GetValue(N);
  if V <> nil then
    Result := V.Value;
end;

function JInt(O: TJSONObject; const N: string; D: Int64): Int64;
var
  V: TJSONValue;
begin
  Result := D;
  if O = nil then
    Exit;
  V := O.GetValue(N);
  if V = nil then
    Exit;
  if not TryStrToInt64(V.Value, Result) then
    Result := D;
end;

function JBool(O: TJSONObject; const N: string; D: Boolean): Boolean;
var
  V: TJSONValue;
  S: string;
begin
  Result := D;
  if O = nil then
    Exit;
  V := O.GetValue(N);
  if V = nil then
    Exit;
  S := LowerCase(V.Value);
  Result := (S = 'true') or (S = '1');
end;

function JFloat(O: TJSONObject; const N: string; D: Double): Double;
var
  V: TJSONValue;
begin
  Result := D;
  if O = nil then
    Exit;
  V := O.GetValue(N);
  if V = nil then
    Exit;
  if not TryStrToFloat(V.Value, Result, TFormatSettings.Invariant) then
    Result := D;
end;

function ReadJsonFile(const APath: string): TJSONObject;
var
  V: TJSONValue;
  Txt: string;
begin
  Result := nil;
  if not TFile.Exists(APath) then
    Exit;
  try
    Txt := TFile.ReadAllText(APath, TEncoding.UTF8);
    V := TJSONObject.ParseJSONValue(Txt);
    if (V <> nil) and (V is TJSONObject) then
      Result := TJSONObject(V)
    else
      V.Free;
  except
    Result := nil;
  end;
end;

procedure WriteJsonFile(const APath: string; O: TJSONObject);
var
  Tmp: string;
  Data: TBytes;
begin
  Tmp := APath + '.tmp';
  // 不带 BOM 的 UTF-8：与其它工具（含 Rust 版）交换文件时更省事
  Data := TEncoding.UTF8.GetBytes(O.Format(2));
  try
    TFile.WriteAllBytes(Tmp, Data);
    if TFile.Exists(APath) then
      TFile.Delete(APath);
    TFile.Move(Tmp, APath);
  except
    // 删除/改名被占用时退回直接覆盖写（见 MDM.State 里的说明）
    TFile.WriteAllBytes(APath, Data);
    if TFile.Exists(Tmp) then
      TFile.Delete(Tmp);
  end;
end;

{ ---------------- TAppSettings ---------------- }

constructor TAppSettings.Create;
begin
  inherited;
  DownloadDir := TPath.GetDownloadsPath;
  MaxConnections := MDM_DEFAULT_CONNECTIONS;
  MaxRetries := MDM_MAX_RETRIES;
  MaxActiveDownloads := 3;
  UserAgent := DefaultUserAgent;
  AutoStart := True;
  OpenFolderWhenDone := False;
  ConfirmOnDelete := True;
  WindowLeft := 200;
  WindowTop := 120;
  WindowWidth := 1040;
  WindowHeight := 620;
  LastAddDir := '';
  Language := 'auto';
end;

class function TAppSettings.Default: TAppSettings;
begin
  Result := TAppSettings.Create;
end;

class function TAppSettings.Load(const APath: string): TAppSettings;
var
  O: TJSONObject;
begin
  Result := TAppSettings.Create;
  O := ReadJsonFile(APath);
  if O = nil then
    Exit;
  try
    Result.DownloadDir := JStr(O, 'download_dir', Result.DownloadDir);
    Result.MaxConnections := Integer(JInt(O, 'max_connections', Result.MaxConnections));
    Result.MaxRetries := Integer(JInt(O, 'max_retries', Result.MaxRetries));
    Result.MaxActiveDownloads := Integer(JInt(O, 'max_active', Result.MaxActiveDownloads));
    Result.UserAgent := JStr(O, 'user_agent', Result.UserAgent);
    Result.AutoStart := JBool(O, 'auto_start', Result.AutoStart);
    Result.OpenFolderWhenDone := JBool(O, 'open_folder_when_done', Result.OpenFolderWhenDone);
    Result.ConfirmOnDelete := JBool(O, 'confirm_on_delete', Result.ConfirmOnDelete);
    Result.WindowLeft := Integer(JInt(O, 'window_left', Result.WindowLeft));
    Result.WindowTop := Integer(JInt(O, 'window_top', Result.WindowTop));
    Result.WindowWidth := Integer(JInt(O, 'window_width', Result.WindowWidth));
    Result.WindowHeight := Integer(JInt(O, 'window_height', Result.WindowHeight));
    Result.LastAddDir := JStr(O, 'last_add_dir', Result.LastAddDir);
    Result.Language := JStr(O, 'language', Result.Language);
  finally
    O.Free;
  end;

  if Result.MaxConnections < 1 then
    Result.MaxConnections := 1;
  if Result.MaxConnections > MDM_MAX_CONNECTIONS then
    Result.MaxConnections := MDM_MAX_CONNECTIONS;
  if Result.MaxActiveDownloads < 1 then
    Result.MaxActiveDownloads := 1;
  if Result.MaxRetries < 0 then
    Result.MaxRetries := 0;
  if Result.UserAgent = '' then
    Result.UserAgent := DefaultUserAgent;
  if (Result.DownloadDir = '') or (not TDirectory.Exists(Result.DownloadDir)) then
    Result.DownloadDir := TPath.GetDownloadsPath;
end;

procedure TAppSettings.Save(const APath: string);
var
  O: TJSONObject;
begin
  O := TJSONObject.Create;
  try
    O.AddPair('download_dir', DownloadDir);
    O.AddPair('max_connections', TJSONNumber.Create(MaxConnections));
    O.AddPair('max_retries', TJSONNumber.Create(MaxRetries));
    O.AddPair('max_active', TJSONNumber.Create(MaxActiveDownloads));
    O.AddPair('user_agent', UserAgent);
    O.AddPair('auto_start', TJSONBool.Create(AutoStart));
    O.AddPair('open_folder_when_done', TJSONBool.Create(OpenFolderWhenDone));
    O.AddPair('confirm_on_delete', TJSONBool.Create(ConfirmOnDelete));
    O.AddPair('window_left', TJSONNumber.Create(WindowLeft));
    O.AddPair('window_top', TJSONNumber.Create(WindowTop));
    O.AddPair('window_width', TJSONNumber.Create(WindowWidth));
    O.AddPair('window_height', TJSONNumber.Create(WindowHeight));
    O.AddPair('last_add_dir', LastAddDir);
    O.AddPair('language', Language);
    try
      WriteJsonFile(APath, O);
    except
      // 设置保存失败不该让程序崩掉
    end;
  finally
    O.Free;
  end;
end;

{ ---------------- TDownloadRecord ---------------- }

constructor TDownloadRecord.Create;
begin
  inherited;
  Size := -1;
  Downloaded := 0;
  State := dsQueued;
  Kind := 'http';
  AddedAt := Now;
end;

{ ---------------- TDownloadStore ---------------- }

constructor TDownloadStore.Create;
begin
  inherited;
  FItems := TObjectList<TDownloadRecord>.Create(True);
end;

destructor TDownloadStore.Destroy;
begin
  FItems.Free;
  inherited;
end;

function TDownloadStore.Add: TDownloadRecord;
begin
  Result := TDownloadRecord.Create;
  FItems.Add(Result);
end;

procedure TDownloadStore.Remove(ARec: TDownloadRecord);
begin
  FItems.Remove(ARec);
end;

procedure TDownloadStore.Load(const APath: string);
var
  O: TJSONObject;
  V: TJSONValue;
  Arr: TJSONArray;
  I: Integer;
  E: TJSONValue;
  Rec: TDownloadRecord;
begin
  FItems.Clear;
  O := ReadJsonFile(APath);
  if O = nil then
    Exit;
  try
    V := O.GetValue('downloads');
    if not (V is TJSONArray) then
      Exit;
    Arr := TJSONArray(V);
    for I := 0 to Arr.Count - 1 do
    begin
      E := Arr.Items[I];
      if not (E is TJSONObject) then
        Continue;
      Rec := Add;
      Rec.Url := JStr(TJSONObject(E), 'url');
      Rec.DestPath := JStr(TJSONObject(E), 'dest');
      Rec.FileName := JStr(TJSONObject(E), 'name');
      Rec.Size := JInt(TJSONObject(E), 'size', -1);
      Rec.Downloaded := JInt(TJSONObject(E), 'downloaded', 0);
      Rec.State := TDownloadState(JInt(TJSONObject(E), 'state', Ord(dsQueued)));
      Rec.Error := JStr(TJSONObject(E), 'error');
      Rec.Connections := Integer(JInt(TJSONObject(E), 'connections', MDM_DEFAULT_CONNECTIONS));
      Rec.Kind := JStr(TJSONObject(E), 'kind', 'http');
      Rec.AddedAt := JFloat(TJSONObject(E), 'added', Now);
      Rec.FinishedAt := JFloat(TJSONObject(E), 'finished', 0);
      if Rec.Url = '' then
        FItems.Delete(FItems.Count - 1);
    end;
  finally
    O.Free;
  end;
end;

procedure TDownloadStore.Save(const APath: string);
var
  O, R: TJSONObject;
  Arr: TJSONArray;
  I: Integer;
  Rec: TDownloadRecord;
begin
  O := TJSONObject.Create;
  try
    Arr := TJSONArray.Create;
    for I := 0 to FItems.Count - 1 do
    begin
      Rec := FItems[I];
      R := TJSONObject.Create;
      R.AddPair('url', Rec.Url);
      R.AddPair('dest', Rec.DestPath);
      R.AddPair('name', Rec.FileName);
      R.AddPair('size', TJSONNumber.Create(IntToStr(Rec.Size)));
      R.AddPair('downloaded', TJSONNumber.Create(IntToStr(Rec.Downloaded)));
      R.AddPair('state', TJSONNumber.Create(Ord(Rec.State)));
      R.AddPair('connections', TJSONNumber.Create(Rec.Connections));
      R.AddPair('kind', Rec.Kind);
      if Rec.Error <> '' then
        R.AddPair('error', Rec.Error);
      R.AddPair('added', TJSONNumber.Create(FormatFloat('0.############', Rec.AddedAt, TFormatSettings.Invariant)));
      R.AddPair('finished', TJSONNumber.Create(FormatFloat('0.############', Rec.FinishedAt, TFormatSettings.Invariant)));
      Arr.AddElement(R);
    end;
    O.AddPair('version', TJSONNumber.Create(1));
    O.AddPair('downloads', Arr);
    try
      WriteJsonFile(APath, O);
    except
      // 列表保存失败不致命
    end;
  finally
    O.Free;
  end;
end;

end.
