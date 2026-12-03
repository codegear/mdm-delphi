unit MDM.Planner;
{ 动态分段规划器 —— 纯逻辑，无 IO。
  逐条移植自 Rust 版 crates/engine/src/planner.rs。

  规则（IDM 文档中的做法）：当一条连接空闲时
  1. 先找一个尚未分配、尚未完成的分段（续传或重试之后）；
  2. 否则，若有连接刚取到相邻分段却还没收到任何字节（且已等待超过宽限），
     直接接管它；
  3. 否则，把剩下的最大分段对半切开，取上半部分，除非两半都会小于 MinSplit。

  连接必须先 Claim 再写盘，写完再 Commit；切分点从认领位置算起，
  所以切分永远不会切到正在写的字节。 }


interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections,
  Winapi.Windows, MDM.Types, MDM.Lang;

const
  { 切分点尽量对齐到 4 KB }
  PLAN_ALIGN = 4096;

type
  { Assign 的返回值 }
  TAssignment = record
    FromPos: Int64;
    ToPos: Int64;
    Written: Int64;    // 该位置之前已经在磁盘上的字节数（续传重叠校验用）
    Preempted: Integer;// 被抢占的连接编号，-1 表示没有
  end;

  TClaimKind = (ckGranted, ckLost);

  TClaim = record
    Kind: TClaimKind;
    N: Int64;
  end;

  TPlanner = class
  private
    FSize: Int64;
    FMinSplit: Int64;
    FPreemptAfterMs: UInt64;
    FSegs: TArray<TSegment>;
    function FindWorker(W: Integer): Integer;
    function Unclaimed(const S: TSegment): Int64;
    function Give(Index, W, Preempted: Integer): TAssignment;
    procedure InsertSegment(Index: Integer; const S: TSegment);
    procedure DeleteSegment(Index: Integer);
  public
    constructor Create(ASize, AMinSplit: Int64);
    { 用保存下来的分段恢复。分段必须正好铺满 [0, Size) }
    class function Resume(ASize, AMinSplit: Int64;
      const Saved: TArray<TSavedSegment>): TPlanner;
    function Save: TArray<TSavedSegment>;

    { 给空闲连接 W 分配工作。AfterPos 是它刚完成的分段终点，-1 表示没有。
      AfterPos 通过 var 传入并清零（等价于 Rust 的 after.take()） }
    function Assign(W: Integer; var AfterPos: Int64; out A: TAssignment): Boolean;

    { W 想从 Pos 写 Len 字节。返回授予的字节数，或 ckLost }
    function Claim(W: Integer; Pos, Len: Int64): TClaim;
    { W 已经写到 Upto。若它的分段完成，返回 True 并给出终点 }
    function Commit(W: Integer; Upto: Int64; out SegEnd: Int64): Boolean;
    { 连接失败/停止：分段回到空闲，未提交的认领作废 }
    procedure Release(W: Integer);
    { 下载暂停后恢复：清空所有连接的占用 }
    procedure ClearWorkers;

    function Room(W: Integer; AtPos: Int64): Int64;   // -1 表示不再持有分段
    function Holds(W: Integer): Boolean;
    function AbsorbNext(W: Integer): Boolean;

    function Size: Int64;
    function Downloaded: Int64;
    function IsComplete: Boolean;
    function ActiveWorkers: Integer;
    function ReceivingWorkers: Integer;
    function SegmentCount: Integer;
    function SegmentAt(Index: Integer): TSegment;
    { 调试/测试用：不变量检查 }
    function CheckInvariants(out Reason: string): Boolean;

    { 一条还没开始收数据的连接要被接管前，至少等这么久（毫秒）。
      默认 0：立刻可被接管。设为约两次首字节约时间可以避免请求已经发出又重发。 }
    property PreemptAfterMs: UInt64 read FPreemptAfterMs write FPreemptAfterMs;
  end;

implementation

function NowTickMs: UInt64;
begin
  Result := UInt64(GetTickCount64);
end;

function NewSegment(AStart, AEndPos: Int64; AWorker: Integer): TSegment;
begin
  Result.StartPos := AStart;
  Result.Cursor := AStart;
  Result.Reserved := AStart;
  Result.EndPos := AEndPos;
  Result.Worker := AWorker;
  Result.Receiving := False;
  if AWorker >= 0 then
    Result.GivenAt := NowTickMs
  else
    Result.GivenAt := 0;
end;

{ TPlanner }

constructor TPlanner.Create(ASize, AMinSplit: Int64);
begin
  inherited Create;
  FSize := ASize;
  if AMinSplit < 1 then
    AMinSplit := 1;
  FMinSplit := AMinSplit;
  FPreemptAfterMs := 0;
  if ASize > 0 then
  begin
    SetLength(FSegs, 1);
    FSegs[0] := NewSegment(0, ASize, -1);
  end
  else
    SetLength(FSegs, 0);
end;

class function TPlanner.Resume(ASize, AMinSplit: Int64;
  const Saved: TArray<TSavedSegment>): TPlanner;
var
  I: Integer;
  Expect: Int64;
  S: TSavedSegment;
begin
  Expect := 0;
  for I := 0 to High(Saved) do
  begin
    S := Saved[I];
    if (S.StartPos <> Expect) or (S.Cursor < S.StartPos) or
       (S.Cursor > S.EndPos) or (S.EndPos <= S.StartPos) then
      raise EArgumentException.Create(L(sErrBadSavedSegments));
    Expect := S.EndPos;
  end;
  if Expect <> ASize then
    raise EArgumentException.Create(L(sErrSavedSizeMismatch));

  Result := TPlanner.Create(ASize, AMinSplit);
  SetLength(Result.FSegs, Length(Saved));
  for I := 0 to High(Saved) do
  begin
    Result.FSegs[I] := NewSegment(Saved[I].StartPos, Saved[I].EndPos, -1);
    Result.FSegs[I].Cursor := Saved[I].Cursor;
    Result.FSegs[I].Reserved := Saved[I].Cursor;
  end;
end;

function TPlanner.Save: TArray<TSavedSegment>;
var
  I: Integer;
begin
  SetLength(Result, Length(FSegs));
  for I := 0 to High(FSegs) do
  begin
    Result[I].StartPos := FSegs[I].StartPos;
    Result[I].Cursor := FSegs[I].Cursor;
    Result[I].EndPos := FSegs[I].EndPos;
  end;
end;

function TPlanner.Size: Int64;
begin
  Result := FSize;
end;

function TPlanner.SegmentCount: Integer;
begin
  Result := Length(FSegs);
end;

function TPlanner.SegmentAt(Index: Integer): TSegment;
begin
  Result := FSegs[Index];
end;

function TPlanner.FindWorker(W: Integer): Integer;
var
  I: Integer;
begin
  for I := 0 to High(FSegs) do
    if FSegs[I].Worker = W then
      Exit(I);
  Result := -1;
end;

function TPlanner.Unclaimed(const S: TSegment): Int64;
begin
  Result := S.EndPos - S.Reserved;
end;

function TPlanner.Downloaded: Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(FSegs) do
    Inc(Result, FSegs[I].Cursor - FSegs[I].StartPos);
end;

function TPlanner.IsComplete: Boolean;
var
  I: Integer;
begin
  for I := 0 to High(FSegs) do
    if FSegs[I].Cursor <> FSegs[I].EndPos then
      Exit(False);
  Result := True;
end;

function TPlanner.ActiveWorkers: Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(FSegs) do
    if FSegs[I].Worker >= 0 then
      Inc(Result);
end;

function TPlanner.ReceivingWorkers: Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(FSegs) do
    if (FSegs[I].Worker >= 0) and FSegs[I].Receiving then
      Inc(Result);
end;

function TPlanner.Holds(W: Integer): Boolean;
begin
  Result := FindWorker(W) >= 0;
end;

procedure TPlanner.InsertSegment(Index: Integer; const S: TSegment);
var
  I, N: Integer;
begin
  N := Length(FSegs);
  SetLength(FSegs, N + 1);
  for I := N downto Index + 1 do
    FSegs[I] := FSegs[I - 1];
  FSegs[Index] := S;
end;

procedure TPlanner.DeleteSegment(Index: Integer);
var
  I, N: Integer;
begin
  N := Length(FSegs);
  for I := Index to N - 2 do
    FSegs[I] := FSegs[I + 1];
  SetLength(FSegs, N - 1);
end;

function TPlanner.Assign(W: Integer; var AfterPos: Int64; out A: TAssignment): Boolean;
var
  I, Best, Pre: Integer;
  BestUnclaimed, Half, Mid, Aligned, EndPos: Int64;
  S: TSegment;
begin
  // 注意：这里的每条出口都会给 Result 赋值（Exit(True)/Exit(False)/末尾的 True），
  // 所以不要先写 Result := False，否则编译器会提示 H2077。
  A.FromPos := 0;
  A.ToPos := 0;
  A.Written := 0;
  A.Preempted := -1;

  Release(W);

  // 1. 尚未分配、尚未完成的分段；优先接在自己刚结束的位置
  Best := -1;
  if AfterPos >= 0 then
  begin
    for I := 0 to High(FSegs) do
      if (FSegs[I].Worker < 0) and (Unclaimed(FSegs[I]) > 0) and
         (FSegs[I].StartPos = AfterPos) then
      begin
        Best := I;
        Break;
      end;
  end;
  if Best < 0 then
    for I := 0 to High(FSegs) do
      if (FSegs[I].Worker < 0) and (Unclaimed(FSegs[I]) > 0) then
      begin
        Best := I;
        Break;
      end;
  if Best >= 0 then
  begin
    A := Give(Best, W, -1);
    AfterPos := -1;
    Exit(True);
  end;

  // 2. 相邻分段上的连接还没开始收数据：接管它
  if AfterPos >= 0 then
  begin
    for I := 0 to High(FSegs) do
      if (FSegs[I].StartPos = AfterPos) and (FSegs[I].Worker >= 0) and
         (not FSegs[I].Receiving) and (Unclaimed(FSegs[I]) > 0) and
         ((FSegs[I].GivenAt = 0) or
          (NowTickMs - FSegs[I].GivenAt >= FPreemptAfterMs)) then
      begin
        Pre := FSegs[I].Worker;
        A := Give(I, W, Pre);
        AfterPos := -1;
        Exit(True);
      end;
  end;

  // 3. 把最大的剩余分段对半切开（同样大时取位置靠前的）
  Best := -1;
  BestUnclaimed := 0;
  for I := 0 to High(FSegs) do
  begin
    if Unclaimed(FSegs[I]) > BestUnclaimed then
    begin
      BestUnclaimed := Unclaimed(FSegs[I]);
      Best := I;
    end;
  end;
  if Best < 0 then
  begin
    AfterPos := -1;
    Exit(False);
  end;

  Half := BestUnclaimed div 2;
  if Half < FMinSplit then
  begin
    AfterPos := -1;
    Exit(False);
  end;

  S := FSegs[Best];
  Mid := S.Reserved + Half;
  Aligned := Mid - (Mid mod PLAN_ALIGN);
  if Aligned >= S.Reserved + FMinSplit then
    Mid := Aligned;
  EndPos := S.EndPos;

  FSegs[Best].EndPos := Mid;
  InsertSegment(Best + 1, NewSegment(Mid, EndPos, W));

  A.FromPos := Mid;
  A.ToPos := EndPos;
  A.Written := 0;
  A.Preempted := -1;
  AfterPos := -1;
  Result := True;
end;

function TPlanner.Give(Index, W, Preempted: Integer): TAssignment;
var
  S: TSegment;
begin
  S := FSegs[Index];
  S.Worker := W;
  S.Receiving := False;
  S.GivenAt := NowTickMs;
  S.Reserved := S.Cursor;
  FSegs[Index] := S;

  Result.FromPos := S.Cursor;
  Result.ToPos := S.EndPos;
  Result.Written := S.Cursor - S.StartPos;
  Result.Preempted := Preempted;
end;

function TPlanner.Room(W: Integer; AtPos: Int64): Int64;
var
  I: Integer;
begin
  I := FindWorker(W);
  if I < 0 then
    Exit(-1);
  Result := FSegs[I].EndPos - AtPos;
  if Result < 0 then
    Result := 0;
end;

function TPlanner.Claim(W: Integer; Pos, Len: Int64): TClaim;
var
  I: Integer;
  S: TSegment;
  N: Int64;
begin
  I := FindWorker(W);
  if I < 0 then
  begin
    Result.Kind := ckLost;
    Result.N := 0;
    Exit;
  end;
  S := FSegs[I];
  if Pos <> S.Reserved then
  begin
    Result.Kind := ckLost;
    Result.N := 0;
    Exit;
  end;
  N := Len;
  if N > Unclaimed(S) then
    N := Unclaimed(S);
  S.Reserved := S.Reserved + N;
  if N > 0 then
    S.Receiving := True;
  FSegs[I] := S;
  Result.Kind := ckGranted;
  Result.N := N;
end;

function TPlanner.Commit(W: Integer; Upto: Int64; out SegEnd: Int64): Boolean;
var
  I: Integer;
  S: TSegment;
begin
  Result := False;
  SegEnd := 0;
  I := FindWorker(W);
  if I < 0 then
    Exit;
  S := FSegs[I];
  if Upto < S.Cursor then
    Upto := S.Cursor;
  if Upto > S.Reserved then
    Upto := S.Reserved;
  S.Cursor := Upto;
  if S.Cursor = S.EndPos then
  begin
    S.Worker := -1;
    S.Receiving := False;
    FSegs[I] := S;
    SegEnd := S.EndPos;
    Exit(True);
  end;
  FSegs[I] := S;
end;

procedure TPlanner.Release(W: Integer);
var
  I: Integer;
  S: TSegment;
begin
  I := FindWorker(W);
  if I < 0 then
    Exit;
  S := FSegs[I];
  S.Worker := -1;
  S.Reserved := S.Cursor;
  S.Receiving := False;
  S.GivenAt := 0;
  FSegs[I] := S;
end;

procedure TPlanner.ClearWorkers;
var
  I: Integer;
begin
  for I := 0 to High(FSegs) do
  begin
    if FSegs[I].Worker >= 0 then
    begin
      FSegs[I].Worker := -1;
      FSegs[I].Reserved := FSegs[I].Cursor;
      FSegs[I].Receiving := False;
      FSegs[I].GivenAt := 0;
    end;
  end;
end;

function TPlanner.AbsorbNext(W: Integer): Boolean;
var
  I: Integer;
  Cur, Nxt: TSegment;
begin
  Result := False;
  I := FindWorker(W);
  if I < 0 then
    Exit;
  if I + 1 > High(FSegs) then
    Exit;
  Cur := FSegs[I];
  Nxt := FSegs[I + 1];
  if Nxt.StartPos <> Cur.EndPos then
    Exit;
  if Nxt.Reserved > Nxt.StartPos then
    Exit;
  Cur.EndPos := Nxt.EndPos;
  FSegs[I] := Cur;
  DeleteSegment(I + 1);
  Result := True;
end;

function TPlanner.CheckInvariants(out Reason: string): Boolean;
var
  I: Integer;
  Expect: Int64;
  Workers: TList<Integer>;
  S: TSegment;
begin
  Result := True;
  Reason := '';
  Expect := 0;
  Workers := TList<Integer>.Create;
  try
    for I := 0 to High(FSegs) do
    begin
      S := FSegs[I];
      if S.StartPos <> Expect then
      begin
        Reason := Format('分段不连续：第 %d 段起点 %d，应为 %d', [I, S.StartPos, Expect]);
        Exit(False);
      end;
      if not ((S.StartPos <= S.Cursor) and (S.Cursor <= S.Reserved) and
              (S.Reserved <= S.EndPos)) then
      begin
        Reason := Format('第 %d 段位置顺序错误', [I]);
        Exit(False);
      end;
      if S.StartPos >= S.EndPos then
      begin
        Reason := Format('第 %d 段为空段', [I]);
        Exit(False);
      end;
      if S.Worker >= 0 then
      begin
        if Workers.Contains(S.Worker) then
        begin
          Reason := Format('连接 %d 同时持有两个分段', [S.Worker]);
          Exit(False);
        end;
        Workers.Add(S.Worker);
      end;
      Expect := S.EndPos;
    end;
    if Expect <> FSize then
    begin
      Reason := Format('分段表未铺满文件：结尾 %d，大小 %d', [Expect, FSize]);
      Exit(False);
    end;
  finally
    Workers.Free;
  end;
end;

end.
