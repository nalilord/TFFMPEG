unit TFFmpeg.Media.Playlist;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Convert;

type
  TMediaPlaylistState = (mpiWaiting, mpiPlaying, mpiFinished, mpiSkipped, mpiFailed);

  // A video, sound or picture file, or a live address.
  TMediaPlaylistItem = record
  private
    FAddress: String;
    FLive: Boolean;
    FTitle: String;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FInput: TMediaInputSettings;
  public
    class function FromFile(const AFilename: String): TMediaPlaylistItem; overload; static;
    class function FromFile(const AFilename: String; const AStart, ADuration: TMediaTime): TMediaPlaylistItem; overload; static;
    // Plays until the sender ends or the item is skipped.
    class function FromAddress(const AURL: String): TMediaPlaylistItem; overload; static;
    // Takes exactly this long. The filler is shown while the sender is away, and
    // the connection is restored.
    class function FromAddress(const AURL: String; const ADuration: TMediaTime): TMediaPlaylistItem; overload; static;
    procedure Validate;
    property Address: String read FAddress write FAddress;
    property Live: Boolean read FLive;
    // For messages; empty means the file name, or the item's number for an address.
    property Title: String read FTitle write FTitle;
    // Only for files.
    property Start: TMediaTime read FStart write FStart;
    // Needed for pictures, which otherwise show for a single frame.
    property Duration: TMediaTime read FDuration write FDuration;
    property Input: TMediaInputSettings read FInput write FInput;
  end;

  TMediaPlaylistEntry = record
  private
    FID: Integer;
    FItem: TMediaPlaylistItem;
    FState: TMediaPlaylistState;
    FErrorText: String;
  public
    // Zero stands for the filler.
    property ID: Integer read FID write FID;
    property Item: TMediaPlaylistItem read FItem write FItem;
    property State: TMediaPlaylistState read FState write FState;
    property ErrorText: String read FErrorText write FErrorText;
  end;
  TMediaPlaylistEntries = Array of TMediaPlaylistEntry;

  // Can be changed at any time and from any thread, also while it is sent. Played
  // items leave the list. When it is empty, the filler is shown until something is
  // added or Finish is called.
  IMediaPlaylist = interface
    ['{4E0B77C2-19E5-4C2C-9B55-0C8D6A3F7E10}']
    // Returns the number by which the other methods know the item.
    function Add(const AItem: TMediaPlaylistItem): Integer;
    // The functions below return False if the item is not waiting any more. An
    // insertion then adds the item at the end.
    function InsertBefore(AID: Integer; const AItem: TMediaPlaylistItem): Integer;
    // Zero moves to the end.
    function MoveBefore(AID, ABeforeID: Integer): Boolean;
    function Remove(AID: Integer): Boolean;
    // Ends the current item for this one.
    function PlayNow(AID: Integer): Boolean;
    // Removes everything that is waiting.
    procedure Clear;
    // Goes on with the next item, which may take a moment to open.
    procedure Skip;
    // Ends after the last item; adding more is possible until then.
    procedure Finish;
    // Ends now and completes recordings. Items that wait stay in the list.
    procedure Stop;
    function GetEntries: TMediaPlaylistEntries;
    function GetCurrent: TMediaPlaylistEntry;
    function GetPosition: TMediaTime;
    function GetRemaining: TMediaTime;
    function GetRepeats: Boolean;
    procedure SetRepeats(AValue: Boolean);
    // What is waiting, in order.
    property Entries: TMediaPlaylistEntries read GetEntries;
    // ID is zero while the filler is shown or nothing is sent.
    property Current: TMediaPlaylistEntry read GetCurrent;
    // Of the current item; Remaining may be unknown.
    property Position: TMediaTime read GetPosition;
    property Remaining: TMediaTime read GetRemaining;
    // Puts played items at the end of the list again, except failed ones.
    property Repeats: Boolean read GetRepeats write SetRepeats;
  end;

  TMediaPlaylists = class sealed
  public
    class function Create: IMediaPlaylist; static;
  end;

  // An item began, ended or failed. Called on the thread that sends, so it must
  // return quickly.
  TMediaPlaylistCallback = procedure(const AEntry: TMediaPlaylistEntry) of object;

  TMediaPlaylistSettings = record
  private
    FConvert: TMediaAVConvertSettings;
    FFiller: String;
    FOnChange: TMediaPlaylistCallback;
  public
    // H.264 and AAC. Everything is fitted into this size and rate.
    class function Create(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaPlaylistSettings; static;
    procedure Validate;
    // Encoding, filters, connection and more. Tracks, ranges and subtitles of single
    // items are not supported, but filters and a burnt-in file apply to the whole.
    property Convert: TMediaAVConvertSettings read FConvert write FConvert;
    // A video to repeat or a picture. Empty means black without sound.
    property Filler: String read FFiller write FFiller;
    property OnChange: TMediaPlaylistCallback read FOnChange write FOnChange;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Playlist;

const
  TIMEOUT_MILLISECONDS = 10000;

procedure Invalid(const AText: String);
begin
  raise EFFmpegMediaError.Create(mecInvalidSettings, 'Playlist', AText);
end;

class function TMediaPlaylistItem.FromFile(const AFilename: String): TMediaPlaylistItem;
begin
  Result:=FromFile(AFilename, TMediaTime.Unknown, TMediaTime.Unknown);
end;

class function TMediaPlaylistItem.FromFile(const AFilename: String; const AStart, ADuration: TMediaTime): TMediaPlaylistItem;
begin
  Result:=Default(TMediaPlaylistItem);
  Result.FAddress:=AFilename;
  Result.FStart:=AStart;
  Result.FDuration:=ADuration;
  Result.FInput:=TMediaInputSettings.Default;
  Result.FInput.TimeoutMilliseconds:=TIMEOUT_MILLISECONDS;
  Result.FInput.FillAudioGaps:=True;
end;

class function TMediaPlaylistItem.FromAddress(const AURL: String): TMediaPlaylistItem;
begin
  Result:=FromAddress(AURL, TMediaTime.Unknown);
end;

class function TMediaPlaylistItem.FromAddress(const AURL: String; const ADuration: TMediaTime): TMediaPlaylistItem;
begin
  Result:=FromFile(AURL, TMediaTime.Unknown, ADuration);
  Result.FLive:=True;
  Result.FInput:=TMediaInputSettings.Live;
end;

procedure TMediaPlaylistItem.Validate;
begin
  FInput.Validate;
  if (FAddress = '') OR (Pos(#0, FAddress) > 0) then
    Invalid('A file name or an address is required');
  if FLive AND FStart.Valid then
    Invalid('A live address has no start');
  if (FStart.Valid AND (FStart.Microseconds < 0)) OR (FDuration.Valid AND (FDuration.Microseconds <= 0)) then
    Invalid('A nonnegative start and a positive duration are required');
end;

class function TMediaPlaylists.Create: IMediaPlaylist;
begin
  Result:=CreatePlaylist;
end;

class function TMediaPlaylistSettings.Create(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaPlaylistSettings;
var
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  Result:=Default(TMediaPlaylistSettings);
  Result.FConvert:=TMediaAVConvertSettings.H264AACMP4(AWidth, AHeight, AFrameRate);
  Output:=Result.FConvert.Output;
  Video:=Output.Video;
  Video.Quality:=mvqBitRate;
  Video.BitRate:=0;
  Video.KeyframeInterval:=50;
  Video.Threads:=MEDIA_AUTO_THREADS;
  Video.Options:=[TMediaOption.Create(mosEncoder, 'preset', 'veryfast')];
  Output.Video:=Video;
  Output.Network:=TMediaNetworkSettings.Live;
  Output.TimeoutMilliseconds:=TIMEOUT_MILLISECONDS;
  Result.FConvert.Output:=Output;
end;

procedure TMediaPlaylistSettings.Validate;
begin
  FConvert.Validate;
  if NOT FConvert.Output.Video.Enabled OR NOT FConvert.Output.Audio.Enabled then
    Invalid('A playlist needs video and sound');
  if (FConvert.Output.Video.Width <= 0) OR (FConvert.Output.Video.Height <= 0) OR NOT FConvert.Output.Video.FrameRate.Known then
    Invalid('A playlist needs a fixed size and frame rate');
  if (FConvert.Output.Audio.SampleRate <= 0) OR (FConvert.Output.Audio.Channels <= 0) then
    Invalid('A playlist needs a fixed sample rate and channel count');
  if FConvert.Start.Valid OR ((FConvert.Speed <> 0) AND (FConvert.Speed <> 1)) then
    Invalid('A playlist has no start or speed; set the start of its items');
  if (FConvert.AudioTracks.Choice <> mtcNone) OR (FConvert.SubtitleTracks.Choice <> mtcNone) OR (Length(FConvert.SubtitleFiles) > 0) then
    Invalid('A playlist has one sound track and no subtitle tracks');
end;

end.
