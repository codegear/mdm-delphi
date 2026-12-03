unit MDM.Format;
{ 界面上的数字与状态文字。 }

interface

uses
  System.SysUtils, System.Math, MDM.Types, MDM.Lang;

function FormatBytes(B: Int64): string;
function FormatSpeed(Bps: Int64): string;
function FormatEta(Secs: Int64): string;
function FormatPercent(Done, Total: Int64): string;
function StateText(S: TDownloadState): string;
function ConnPhaseText(P: TConnPhase): string;

{ 「进度」列的文本：十个方块 + 百分比，例如 "████░░░░░░ 40.0%"。
  用纯文本而不是自绘进度条：TListView 的自绘会改动共享的画布状态，
  容易被 comctl32 带到后面的子列上（字体颜色泄漏、画到相邻列）。 }
function ProgressText(Done, Total: Int64): string;

implementation

function FormatBytes(B: Int64): string;
const
  UNITS: array[0..4] of string = ('B', 'KB', 'MB', 'GB', 'TB');
var
  V: Double;
  U: Integer;
begin
  if B < 0 then
    Exit(L(sUnknown));
  V := B;
  U := 0;
  while (V >= 1024) and (U < High(UNITS)) do
  begin
    V := V / 1024;
    Inc(U);
  end;
  if U = 0 then
    Result := Format('%d %s', [B, UNITS[U]])
  else if V >= 100 then
    Result := Format('%.0f %s', [V, UNITS[U]])
  else if V >= 10 then
    Result := Format('%.1f %s', [V, UNITS[U]])
  else
    Result := Format('%.2f %s', [V, UNITS[U]]);
end;

function FormatSpeed(Bps: Int64): string;
begin
  if Bps <= 0 then
    Result := '—'
  else
    Result := FormatBytes(Bps) + '/s';
end;

function FormatEta(Secs: Int64): string;
begin
  if Secs < 0 then
    Exit('—');
  if Secs < 60 then
    Result := Format(L(sEtaSecs), [Secs])
  else if Secs < 3600 then
    Result := Format(L(sEtaMinSecs), [Secs div 60, Secs mod 60])
  else if Secs < 86400 then
    Result := Format(L(sEtaHourMin), [Secs div 3600, (Secs mod 3600) div 60])
  else
    Result := Format(L(sEtaDayHour), [Secs div 86400, (Secs mod 86400) div 3600]);
end;

function FormatPercent(Done, Total: Int64): string;
begin
  if Total <= 0 then
    Exit('—');
  Result := Format('%.1f%%', [Done * 100.0 / Total]);
end;

function StateText(S: TDownloadState): string;
begin
  case S of
    dsQueued:      Result := L(sStQueued);
    dsProbing:     Result := L(sStProbing);
    dsDownloading: Result := L(sStDownloading);
    dsPaused:      Result := L(sStPaused);
    dsStopped:     Result := L(sStStopped);
    dsCompleted:   Result := L(sStCompleted);
    dsFailed:      Result := L(sStFailed);
  else
    Result := '';
  end;
end;

function ConnPhaseText(P: TConnPhase): string;
begin
  case P of
    cpIdle:       Result := L(sCpIdle);
    cpConnecting: Result := L(sCpConnecting);
    cpReceiving:  Result := L(sCpReceiving);
    cpRetrying:   Result := L(sCpRetrying);
    cpDone:       Result := L(sCpDone);
    cpFailed:     Result := L(sCpFailed);
  else
    Result := '';
  end;
end;

function ProgressText(Done, Total: Int64): string;
const
  BLOCKS = 10;
var
  Pct: Double;
  N, I: Integer;
  Bar: string;
begin
  if Total <= 0 then
    Exit('░░░░░░░░░░ —');

  Pct := Done / Total;
  if Pct < 0 then
    Pct := 0;
  if Pct > 1 then
    Pct := 1;

  N := Round(Pct * BLOCKS);
  Bar := '';
  for I := 1 to BLOCKS do
    if I <= N then
      Bar := Bar + '█'
    else
      Bar := Bar + '░';

  Result := Bar + ' ' + FormatPercent(Done, Total);
end;

end.
