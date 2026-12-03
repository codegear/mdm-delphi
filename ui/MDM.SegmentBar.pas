unit MDM.SegmentBar;
{ 「整文件分块图」的绘制。
  把文件画成一条：每个分段一个色块（浅色=整段范围，深色=已经写入的部分），
  颜色按连接编号循环，和下面的表格对应。

  单独成一个单元，是为了能脱离窗口直接画到位图上检查（见 EngineTest 的 render 模式）。 }

interface

uses
  Winapi.Windows, System.Types, System.SysUtils, System.Math, Vcl.Graphics, MDM.Types;

const
  SEGMENT_COLORS: array[0..7] of TColor = (
    TColor($00D6631F),  // 蓝
    TColor($005ACC57),  // 绿
    TColor($00008CD6),  // 橙
    TColor($00B05AC8),  // 紫
    TColor($00B8A600),  // 青
    TColor($00605FD6),  // 红
    TColor($0000A0B0),  // 黄
    TColor($00408080)   // 灰绿
  );

function SegmentColor(AWorker: Integer): TColor;
{ 浅色底：把颜色向白色混合 }
function Lighten(AColor: TColor; AAmount: Byte): TColor;

{ R 是画布上的目标矩形；ATotal 是文件总大小，<=0 时只画底色。
  连不上/还没分的区间画成浅灰。 }
procedure DrawSegmentBar(C: TCanvas; const R: TRect;
  const Segs: TArray<TSegmentView>; ATotal: Int64);

implementation

function SegmentColor(AWorker: Integer): TColor;
begin
  if AWorker < 0 then
    Result := TColor($00C8C8C8)
  else
    Result := SEGMENT_COLORS[AWorker mod Length(SEGMENT_COLORS)];
end;

function Lighten(AColor: TColor; AAmount: Byte): TColor;
var
  R, G, B: Byte;
begin
  R := GetRValue(AColor);
  G := GetGValue(AColor);
  B := GetBValue(AColor);
  R := R + MulDiv(255 - R, AAmount, 255);
  G := G + MulDiv(255 - G, AAmount, 255);
  B := B + MulDiv(255 - B, AAmount, 255);
  Result := RGB(R, G, B);
end;

procedure DrawSegmentBar(C: TCanvas; const R: TRect;
  const Segs: TArray<TSegmentView>; ATotal: Int64);
var
  I: Integer;
  S: TSegmentView;
  Full, Part: TRect;
  L, Rr, W: Integer;
  Base: TColor;
begin
  // 轨道
  C.Brush.Color := TColor($00E9E9E9);
  C.FillRect(R);

  if (ATotal <= 0) or (Length(Segs) = 0) then
    Exit;

  W := R.Right - R.Left;
  if W <= 0 then
    Exit;

  for I := 0 to High(Segs) do
  begin
    S := Segs[I];
    if S.EndPos <= S.StartPos then
      Continue;

    // 整段的范围
    L := R.Left + Round(W * (S.StartPos / ATotal));
    Rr := R.Left + Round(W * (S.EndPos / ATotal));
    if Rr <= L then
      Rr := L + 1;
    if Rr > R.Right then
      Rr := R.Right;

    Full := Rect(L, R.Top, Rr, R.Bottom);
    Base := SegmentColor(S.Worker);

    // 浅色：这段还没写到的部分
    C.Brush.Color := Lighten(Base, 200);
    C.FillRect(Full);

    // 深色：已经写入的部分
    if S.Cursor > S.StartPos then
    begin
      Rr := R.Left + Round(W * (Min(S.Cursor, S.EndPos) / ATotal));
      if Rr > Full.Right then
        Rr := Full.Right;
      if Rr > L then
      begin
        Part := Rect(L, R.Top, Rr, R.Bottom);
        C.Brush.Color := Base;
        C.FillRect(Part);
      end;
    end;

    // 段与段之间的细分隔线
    C.Pen.Color := clWhite;
    C.MoveTo(Full.Left, R.Top);
    C.LineTo(Full.Left, R.Bottom);
  end;
end;

end.
