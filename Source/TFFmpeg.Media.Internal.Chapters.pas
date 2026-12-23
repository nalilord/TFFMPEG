unit TFFmpeg.Media.Internal.Chapters;

interface

uses
  libavformat,
  TFFmpeg.Media.Types;

function ReadChapters(AContext: PAVFormatContext): TMediaChapters;
procedure ValidateChapters(const AChapters: TMediaChapters);
// Before the header is written. Containers without chapters ignore them.
procedure AddChapters(AContext: PAVFormatContext; const AChapters: TMediaChapters);
// The chapters of a range, played at another speed, from time zero. Without a
// known total the last chapter keeps its end.
function CutChapters(const AChapters: TMediaChapters; const AStart, ADuration: TMediaTime; ASpeed: Double): TMediaChapters;

implementation

uses
  libavutil,
  libavutil_dict,
  libavutil_mathematics,
  libavutil_mem,
  libavutil_rational,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors;

function MicroBase: TAVRational;
begin
  Result.num:=1;
  Result.den:=1000000;
end;

function ReadChapters(AContext: PAVFormatContext): TMediaChapters;
var
  Source: PAVChapter;
  Entry: PAVDictionaryEntry;
  Origin: Int64;
  I: Integer;

  function Time(AValue: Int64): TMediaTime;
  var
    Value: Int64;
  begin
    if AValue = AV_NOPTS_VALUE then
      Exit(TMediaTime.Unknown);
    Value:=av_rescale_q(AValue, Source.time_base, MicroBase) - Origin;
    if Value < 0 then
      Value:=0;
    Result:=TMediaTime.FromMicroseconds(Value);
  end;

begin
  Result:=nil;
  Origin:=0;
  if (AContext.start_time <> AV_NOPTS_VALUE) AND (AContext.start_time > 0) then
    Origin:=AContext.start_time;
  SetLength(Result, AContext.nb_chapters);
  for I:=0 to Length(Result) - 1 do
  begin
    Source:=PPAVChapter(NativeUInt(AContext.chapters) + NativeUInt(I) * SizeOf(Pointer))^;
    Result[I]:=TMediaChapter.Create('', Time(Source.start), Time(Source.eend));
    Entry:=av_dict_get(Source.metadata, 'title', nil, 0);
    if Assigned(Entry) then
      Result[I].Title:=UTF8PtrToString(Entry.value);
  end;
end;

procedure ValidateChapters(const AChapters: TMediaChapters);
var
  I: Integer;
begin
  for I:=0 to Length(AChapters) - 1 do
  begin
    if NOT AChapters[I].StartTime.Valid OR (AChapters[I].StartTime.Microseconds < 0) OR (Pos(#0, AChapters[I].Title) > 0) OR
      (AChapters[I].EndTime.Valid AND (AChapters[I].EndTime.Compare(AChapters[I].StartTime) < 0)) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Chapters', 'Every chapter requires a nonnegative start, no earlier end and a title without NUL');
    if (I > 0) AND (AChapters[I].StartTime.Compare(AChapters[I - 1].StartTime) <= 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Chapters', 'Chapters must be sorted and start at different times');
  end;
end;

procedure AddChapters(AContext: PAVFormatContext; const AChapters: TMediaChapters);
var
  Chapter: PAVChapter;
  Title: UTF8String;
  EndTime: Int64;
  I: Integer;
begin
  if (Length(AChapters) = 0) OR Assigned(AContext.chapters) then
    Exit;
  // The output context owns this array and frees it with av_free.
  AContext.chapters:=av_calloc(Length(AChapters), SizeOf(Pointer));
  if NOT Assigned(AContext.chapters) then
    raise EFFmpegMediaError.Create(mecEncode, 'Write chapters', 'Cannot allocate chapters');
  for I:=0 to Length(AChapters) - 1 do
  begin
    Chapter:=av_mallocz(SizeOf(TAVChapter));
    if NOT Assigned(Chapter) then
      raise EFFmpegMediaError.Create(mecEncode, 'Write chapters', 'Cannot allocate chapter');
    PPAVChapter(NativeUInt(AContext.chapters) + NativeUInt(I) * SizeOf(Pointer))^:=Chapter;
    AContext.nb_chapters:=I + 1;
    Chapter.id:=I + 1;
    Chapter.time_base:=MicroBase;
    Chapter.start:=AChapters[I].StartTime.Microseconds;
    // Players only use the start; an invented long end could prolong the file.
    EndTime:=Chapter.start + 1000;
    if AChapters[I].EndTime.Valid then
      EndTime:=AChapters[I].EndTime.Microseconds
    else
    if I < Length(AChapters) - 1 then
      EndTime:=AChapters[I + 1].StartTime.Microseconds;
    Chapter.eend:=EndTime;
    Title:=StringToUTF8String(AChapters[I].Title);
    if (Title <> '') AND (av_dict_set(@Chapter.metadata, 'title', PAnsiChar(Title), 0) < 0) then
      raise EFFmpegMediaError.Create(mecEncode, 'Write chapters', 'Cannot set chapter title');
  end;
end;

function CutChapters(const AChapters: TMediaChapters; const AStart, ADuration: TMediaTime; ASpeed: Double): TMediaChapters;
var
  Chapter: TMediaChapter;
  First, Last, StartTime, EndTime: Int64;
  I, Count: Integer;

  function Played(AValue: Int64): TMediaTime;
  begin
    if ASpeed <> 1 then
      AValue:=Round(AValue / ASpeed);
    Result:=TMediaTime.FromMicroseconds(AValue);
  end;

begin
  First:=0;
  if AStart.Valid then
    First:=AStart.Microseconds;
  Last:=High(Int64);
  if ADuration.Valid then
    Last:=First + ADuration.Microseconds;
  SetLength(Result, Length(AChapters));
  Count:=0;
  for I:=0 to Length(AChapters) - 1 do
  begin
    Chapter:=AChapters[I];
    StartTime:=Chapter.StartTime.Microseconds;
    EndTime:=High(Int64);
    if Chapter.EndTime.Valid then
      EndTime:=Chapter.EndTime.Microseconds
    else
    if I < Length(AChapters) - 1 then
      EndTime:=AChapters[I + 1].StartTime.Microseconds;
    if (StartTime >= Last) OR ((StartTime < First) AND (EndTime <= First)) then
      Continue;
    if StartTime < First then
      StartTime:=First;
    if EndTime > Last then
      EndTime:=Last;
    // Nested or doubled chapters keep only the first one at a time.
    if (Count > 0) AND (Played(StartTime - First).Compare(Result[Count - 1].StartTime) <= 0) then
      Continue;
    Result[Count]:=TMediaChapter.Create(Chapter.Title, Played(StartTime - First));
    if EndTime <> High(Int64) then
      Result[Count].EndTime:=Played(EndTime - First);
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

end.
