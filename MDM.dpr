program MDM;

{ MDM Delphi 版 —— 多连接下载管理器（VCL / Win32，Delphi 10.3 Rio 及以上）。
  编译：build.ps1，或在 RAD Studio 中打开 MDM.dproj。
  单元搜索路径：src 与 ui。

  界面构造与刷新逻辑由控制台测试 tests\Tests.exe --ui 覆盖。 }

uses
  Vcl.Forms,
  MDM.Main in 'ui\MDM.Main.pas',
  MDM.AddDialog in 'ui\MDM.AddDialog.pas',
  MDM.OptionsDialog in 'ui\MDM.OptionsDialog.pas',
  MDM.DetailsDialog in 'ui\MDM.DetailsDialog.pas',
  MDM.SegmentBar in 'ui\MDM.SegmentBar.pas',
  MDM.Types in 'src\MDM.Types.pas',
  MDM.Planner in 'src\MDM.Planner.pas',
  MDM.Http in 'src\MDM.Http.pas',
  MDM.Naming in 'src\MDM.Naming.pas',
  MDM.State in 'src\MDM.State.pas',
  MDM.Download in 'src\MDM.Download.pas',
  MDM.Settings in 'src\MDM.Settings.pas',
  MDM.Format in 'src\MDM.Format.pas',
  MDM.Url in 'src\MDM.Url.pas',
  MDM.Bencode in 'src\MDM.Bencode.pas',
  MDM.Torrent in 'src\MDM.Torrent.pas',
  MDM.Tracker in 'src\MDM.Tracker.pas',
  MDM.BT in 'src\MDM.BT.pas';

{$R 'res\app.res'}

begin
  Application.Initialize;
  Application.MainFormOnTaskbar := True;
  Application.Title := 'MDM 下载管理器';
  Application.CreateForm(TMainForm, MainForm);
  Application.Run;
end.
