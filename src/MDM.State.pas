unit MDM.State;
{ 续传状态：<文件>.mdm.json，与 Rust 版 crates/engine/src/state.rs 的格式一致
  （version 1）。因此两边的状态文件可以互相识别，方便对照测试。
  出于安全考虑，Cookie / Authorization 等请求头不写入状态文件。 }

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.IOUtils, System.Generics.Collections,
  MDM.Types, MDM.Naming, MDM.Lang;

type
  TValidators = record
    Etag: string;
    EtagHost: string;
    LastModified: string;
    function IfRange(const Host: string): string;
    function IsEmpty: Boolean;
  end;

  TResumeState = class
  public
    Version: Integer;
    Url: string;
    FinalUrl: string;
    Dest: string;
    Size: Int64;
    Validators: TValidators;
    Segments: TArray<TSavedSegment>;
    ContentType: string;

    constructor Create;
    class function Load(const Path: string; out S: TResumeState): Boolean;
    { 原子写入：先写 .tmp 再替换。调用前应已 FlushFileBuffers(part) }
    procedure Save(const Path: string);
  end;

function ParseContentRange(const Value: string; out RangeStart, RangeEnd, Total: Int64): Boolean;

implementation

const
  STATE_VERSION = 1;

{ TValidators }

function TValidators.IsEmpty: Boolean;
begin
  Result := (Etag = '') and (LastModified = '');
end;

function TValidators.IfRange(const Host: string): string;
begin
  { ETag 只在签发给它的那台主机上使用（CDN 各节点 ETag 可能不同），否则用日期 }
  if (Etag <> '') and SameText(EtagHost, Host) then
    Result := Etag
  else
    Result := LastModified;
end;

function ParseContentRange(const Value: string; out RangeStart, RangeEnd, Total: Int64): Boolean;
var
  S: string;
  P, Q: Integer;
  A, B, C: string;
begin
  Result := False;
  RangeStart := 0;
  RangeEnd := 0;
  Total := -1;
  S := Trim(Value);
  // 形如 "bytes 0-0/12345" 或 "bytes 0-0/*"
  if LowerCase(Copy(S, 1, 6)) <> 'bytes ' then
    Exit;
  Delete(S, 1, 6);
  P := Pos('/', S);
  if P = 0 then
    Exit;
  C := Trim(Copy(S, P + 1, MaxInt));
  S := Trim(Copy(S, 1, P - 1));
  P := Pos('-', S);
  if P = 0 then
    Exit;
  A := Trim(Copy(S, 1, P - 1));
  B := Trim(Copy(S, P + 1, MaxInt));
  Q := Pos(' ', B);
  if Q > 0 then
    B := Copy(B, 1, Q - 1);
  if not TryStrToInt64(A, RangeStart) then
    Exit;
  if not TryStrToInt64(B, RangeEnd) then
    Exit;
  if (C = '*') or (C = '') then
    Total := -1
  else if not TryStrToInt64(C, Total) then
    Exit;
  Result := True;
end;

{ TResumeState }

constructor TResumeState.Create;
begin
  inherited Create;
  Version := STATE_VERSION;
  Size := -1;
end;

function JsonStr(Obj: TJSONObject; const Name: string): string;
var
  V: TJSONValue;
begin
  Result := '';
  V := Obj.GetValue(Name);
  if V <> nil then
    Result := V.Value;
end;

function JsonInt64(Obj: TJSONObject; const Name: string; ADefault: Int64): Int64;
var
  V: TJSONValue;
begin
  Result := ADefault;
  V := Obj.GetValue(Name);
  if V <> nil then
  begin
    if not TryStrToInt64(V.Value, Result) then
      Result := ADefault;
  end;
end;

class function TResumeState.Load(const Path: string; out S: TResumeState): Boolean;
var
  Txt: string;
  Root, Vals, Seg: TJSONObject;
  Segs: TJSONArray;
  V: TJSONValue;
  I: Integer;
  Elem: TJSONValue;
  SS: TSavedSegment;
begin
  Result := False;
  S := nil;
  if not TFile.Exists(Path) then
    Exit;
  try
    Txt := TFile.ReadAllText(Path, TEncoding.UTF8);
    V := TJSONObject.ParseJSONValue(Txt);
    if (V = nil) or not (V is TJSONObject) then
    begin
      V.Free;
      Exit;
    end;
    Root := TJSONObject(V);
    try
      if JsonInt64(Root, 'version', -1) <> STATE_VERSION then
        Exit;

      S := TResumeState.Create;
      S.Url := JsonStr(Root, 'url');
      S.FinalUrl := JsonStr(Root, 'final_url');
      S.Dest := JsonStr(Root, 'dest');
      S.Size := JsonInt64(Root, 'size', -1);
      S.ContentType := JsonStr(Root, 'content_type');

      V := Root.GetValue('validators');
      if V is TJSONObject then
      begin
        Vals := TJSONObject(V);
        S.Validators.Etag := JsonStr(Vals, 'etag');
        S.Validators.EtagHost := JsonStr(Vals, 'etag_host');
        S.Validators.LastModified := JsonStr(Vals, 'last_modified');
      end
      else
      begin
        // 兼容更老的单一 validator 字段
        S.Validators.Etag := JsonStr(Root, 'validator');
      end;

      V := Root.GetValue('segments');
      if V is TJSONArray then
      begin
        Segs := TJSONArray(V);
        SetLength(S.Segments, Segs.Count);
        for I := 0 to Segs.Count - 1 do
        begin
          Elem := Segs.Items[I];
          if Elem is TJSONObject then
          begin
            Seg := TJSONObject(Elem);
            SS.StartPos := JsonInt64(Seg, 'start', 0);
            SS.Cursor := JsonInt64(Seg, 'cursor', 0);
            SS.EndPos := JsonInt64(Seg, 'end', 0);
            S.Segments[I] := SS;
          end
          else
            Exit(False);
        end;
      end;

      Result := (S.Size >= 0) and (S.FinalUrl <> '');
    finally
      Root.Free;
    end;
  except
    Result := False;
  end;
  if not Result then
    FreeAndNil(S);
end;

procedure TResumeState.Save(const Path: string);
var
  Root, Vals, Seg: TJSONObject;
  Segs: TJSONArray;
  I: Integer;
  Txt, Tmp: string;
  Data: TBytes;
begin
  Root := TJSONObject.Create;
  try
    Root.AddPair('version', TJSONNumber.Create(STATE_VERSION));
    Root.AddPair('url', Url);
    Root.AddPair('final_url', FinalUrl);
    Root.AddPair('dest', Dest);
    Root.AddPair('size', TJSONNumber.Create(IntToStr(Size)));
    if ContentType <> '' then
      Root.AddPair('content_type', ContentType);

    Vals := TJSONObject.Create;
    if Validators.Etag <> '' then
      Vals.AddPair('etag', Validators.Etag);
    if Validators.EtagHost <> '' then
      Vals.AddPair('etag_host', Validators.EtagHost);
    if Validators.LastModified <> '' then
      Vals.AddPair('last_modified', Validators.LastModified);
    Root.AddPair('validators', Vals);

    Segs := TJSONArray.Create;
    for I := 0 to High(Segments) do
    begin
      Seg := TJSONObject.Create;
      Seg.AddPair('start', TJSONNumber.Create(IntToStr(Segments[I].StartPos)));
      Seg.AddPair('cursor', TJSONNumber.Create(IntToStr(Segments[I].Cursor)));
      Seg.AddPair('end', TJSONNumber.Create(IntToStr(Segments[I].EndPos)));
      Segs.AddElement(Seg);
    end;
    Root.AddPair('segments', Segs);

    Txt := Root.Format(2);

    Tmp := Path + '.tmp';
    // 不写 BOM：与 Rust 版的 serde_json 兼容
    Data := TEncoding.UTF8.GetBytes(Txt);
    try
      TFile.WriteAllBytes(Tmp, Data);
      if TFile.Exists(Path) then
        TFile.Delete(Path);
      TFile.Move(Tmp, Path);
    except
      // 某些环境（杀毒、OneDrive、受限权限）不让删除/改名，或文件被短暂占用：
      // 退回直接覆盖写。丢掉的只是「原子性」，总比状态存不下来好。
      try
        TFile.WriteAllBytes(Path, Data);
        TFile.Delete(Tmp);
      except
        on E2: Exception do
          raise Exception.CreateFmt(L(sErrSaveState),
            [Path, E2.ClassName, E2.Message]);
      end;
    end;
  finally
    Root.Free;
  end;
end;

end.
