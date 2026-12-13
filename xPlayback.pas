unit xPlayback;
{$mode objfpc}{$H+}

interface

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
// Description: Cross-platform PCM playback backend for XelAudioPkg          //
//              Windows: winmm waveOut                                        //
//              Linux:   ALSA (libasound, loaded dynamically)                //
//              macOS:   AudioToolbox AudioQueue                              //
// License:     MIT                                                          //
// Copyright:   (c) 2026 Xelitan.com. All rights reserved.                   //
//                                                                            //
// The API plays 16-bit stereo PCM from memory. Blocking=True returns once   //
// everything has played (semantics of the old sndPlaySound SND_SYNC);       //
// False plays in the background and StopPlayback interrupts. When the       //
// backend is unavailable (e.g. no libasound), PlayPCM16 returns False and   //
// does nothing - no exceptions are raised.                                  //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

uses Classes, SysUtils{$IFDEF WINDOWS}, MMSystem{$ENDIF};

function PlayPCM16(const Data: array of SmallInt; FrameCount, SampleRate: Integer;
  Blocking: Boolean = True): Boolean;
procedure StopPlayback;

////////////////////////////////////////////////////////////////////////////////
// Streaming output: 16 bit stereo PCM written in pieces, so playback can     //
// start before the whole file is decoded. A TAudioOut is used by ONE thread //
// only (the player thread); other threads talk to it through TPlayControl.  //
////////////////////////////////////////////////////////////////////////////////

const
  AO_BUFS   = 6;     //device buffers in flight
  AO_FRAMES = 4096;  //frames per device buffer (~93 ms at 44.1 kHz)

type
  TPlayControl = record
    Abort: Boolean;   //set by another thread: stop as soon as possible
    Paused: Boolean;  //set by another thread: pause / resume the device
  end;
  PPlayControl = ^TPlayControl;

  { TAudioOut }

  TAudioOut = class
  private
    FRate: Integer;
    FIsPaused: Boolean;
    FPlayed: Int64;
    FNext: Integer;
    FPending: array[0..AO_BUFS-1] of Boolean;
    FBufFrames: array[0..AO_BUFS-1] of Integer;
    {$IFDEF WINDOWS}
    FDev: HWAVEOUT;
    FHdr: array[0..AO_BUFS-1] of TWaveHdr;
    FBuf: array[0..AO_BUFS-1] of array of SmallInt;
    function Busy(i: Integer): Boolean;
    {$ENDIF}
    {$IFDEF LINUX}
    FPcm: Pointer;
    FWritten: Int64;
    {$ENDIF}
    {$IFDEF DARWIN}
    FQueue: Pointer;
    FAQBuf: array[0..AO_BUFS-1] of Pointer;
    FFree: array[0..AO_BUFS-1] of Boolean; //set by the AudioQueue callback thread
    FStarted: Boolean;
    {$ENDIF}
  public
    //where Service publishes the play position (optional, read by other threads)
    PositionOut: PInt64;
    PositionBase: Int64;

    destructor Destroy; override;
    function Open(SampleRate: Integer): Boolean;
    //queues Frames frames (L,R interleaved), blocks while the device is full;
    //False when aborted or on a device error
    function Write(Data: PSmallInt; Frames: Integer; Ctl: PPlayControl): Boolean;
    //waits until everything written has been played; False when aborted
    function Drain(Ctl: PPlayControl): Boolean;
    //applies pause/resume, refreshes Played; False when aborted
    function Service(Ctl: PPlayControl): Boolean;
    //stops immediately and releases the device
    procedure Close;
    //frames played since Open
    property Played: Int64 read FPlayed;
  end;

implementation

{$IFDEF WINDOWS}

{ TAudioOut - waveOut }

function TAudioOut.Busy(i: Integer): Boolean;
begin
  Result := FPending[i] and ((FHdr[i].dwFlags and WHDR_DONE) = 0);
end;

function TAudioOut.Open(SampleRate: Integer): Boolean;
var Fmt: TWaveFormatEx;
    i: Integer;
begin
  Result := False;
  Close;
  FRate := SampleRate;
  FPlayed := 0;
  FIsPaused := False;
  FNext := 0;

  FillChar(Fmt, SizeOf(Fmt), 0);
  Fmt.wFormatTag := WAVE_FORMAT_PCM;
  Fmt.nChannels := 2;
  Fmt.nSamplesPerSec := SampleRate;
  Fmt.wBitsPerSample := 16;
  Fmt.nBlockAlign := 4;
  Fmt.nAvgBytesPerSec := SampleRate * 4;

  if waveOutOpen(@FDev, WAVE_MAPPER, @Fmt, 0, 0, CALLBACK_NULL) <> MMSYSERR_NOERROR then begin
    FDev := 0;
    Exit;
  end;

  for i:=0 to AO_BUFS-1 do begin
    SetLength(FBuf[i], AO_FRAMES * 2);
    FillChar(FHdr[i], SizeOf(TWaveHdr), 0);
    FPending[i] := False;
  end;
  Result := True;
end;

function TAudioOut.Service(Ctl: PPlayControl): Boolean;
var T: TMMTime;
begin
  Result := (Ctl = nil) or not Ctl^.Abort;
  if FDev = 0 then Exit;

  if (Ctl <> nil) and (Ctl^.Paused <> FIsPaused) then begin
    FIsPaused := Ctl^.Paused;
    if FIsPaused then waveOutPause(FDev) else waveOutRestart(FDev);
  end;

  FillChar(T, SizeOf(T), 0);
  T.wType := TIME_SAMPLES;
  if waveOutGetPosition(FDev, @T, SizeOf(T)) = MMSYSERR_NOERROR then
    case T.wType of
      TIME_SAMPLES: FPlayed := T.sample;
      TIME_BYTES:   FPlayed := T.cb div 4;
      TIME_MS:      FPlayed := Int64(T.ms) * FRate div 1000;
    end;

  if PositionOut <> nil then PositionOut^ := PositionBase + FPlayed;
end;

function TAudioOut.Write(Data: PSmallInt; Frames: Integer; Ctl: PPlayControl): Boolean;
var i, n: Integer;
begin
  Result := False;
  if FDev = 0 then Exit;

  while Frames > 0 do begin
    i := FNext;
    while Busy(i) do begin
      if not Service(Ctl) then Exit;
      Sleep(5);
    end;
    if not Service(Ctl) then Exit;

    if FPending[i] then waveOutUnprepareHeader(FDev, @FHdr[i], SizeOf(TWaveHdr));
    FPending[i] := False;

    n := Frames;
    if n > AO_FRAMES then n := AO_FRAMES;
    Move(Data^, FBuf[i][0], n * 4);

    FillChar(FHdr[i], SizeOf(TWaveHdr), 0);
    FHdr[i].lpData := PChar(@FBuf[i][0]);
    FHdr[i].dwBufferLength := n * 4;
    if waveOutPrepareHeader(FDev, @FHdr[i], SizeOf(TWaveHdr)) <> MMSYSERR_NOERROR then Exit;
    if waveOutWrite(FDev, @FHdr[i], SizeOf(TWaveHdr)) <> MMSYSERR_NOERROR then begin
      waveOutUnprepareHeader(FDev, @FHdr[i], SizeOf(TWaveHdr));
      Exit;
    end;
    FPending[i] := True;
    FBufFrames[i] := n;
    FNext := (i + 1) mod AO_BUFS;

    Inc(Data, n * 2);
    Dec(Frames, n);
  end;
  Result := True;
end;

function TAudioOut.Drain(Ctl: PPlayControl): Boolean;
var i: Integer;
    AnyBusy: Boolean;
begin
  Result := False;
  if FDev = 0 then Exit;
  repeat
    if not Service(Ctl) then Exit;
    AnyBusy := False;
    for i:=0 to AO_BUFS-1 do
      if Busy(i) then AnyBusy := True;
    if AnyBusy then Sleep(5);
  until not AnyBusy;
  Result := True;
end;

procedure TAudioOut.Close;
var i: Integer;
begin
  if FDev = 0 then Exit;
  waveOutReset(FDev);
  for i:=0 to AO_BUFS-1 do
    if FPending[i] then begin
      waveOutUnprepareHeader(FDev, @FHdr[i], SizeOf(TWaveHdr));
      FPending[i] := False;
    end;
  waveOutClose(FDev);
  FDev := 0;
end;

{ legacy one-shot playback }

var
  CurDev: HWAVEOUT = 0;
  CurHdr: TWaveHdr;
  CurBuf: array of SmallInt;

procedure StopPlayback;
begin
  if CurDev = 0 then Exit;
  waveOutReset(CurDev);
  waveOutUnprepareHeader(CurDev, @CurHdr, SizeOf(CurHdr));
  waveOutClose(CurDev);
  CurDev := 0;
  SetLength(CurBuf, 0);
end;

function PlayPCM16(const Data: array of SmallInt; FrameCount, SampleRate: Integer;
  Blocking: Boolean): Boolean;
var Fmt: TWaveFormatEx;
begin
  Result := False;
  if FrameCount < 1 then Exit;
  StopPlayback;

  FillChar(Fmt, SizeOf(Fmt), 0);
  Fmt.wFormatTag := WAVE_FORMAT_PCM;
  Fmt.nChannels := 2;
  Fmt.nSamplesPerSec := SampleRate;
  Fmt.wBitsPerSample := 16;
  Fmt.nBlockAlign := 4;
  Fmt.nAvgBytesPerSec := SampleRate * 4;

  if waveOutOpen(@CurDev, WAVE_MAPPER, @Fmt, 0, 0, CALLBACK_NULL) <> MMSYSERR_NOERROR then begin
    CurDev := 0;
    Exit;
  end;

  //waveOut plays asynchronously from the caller's buffer - copy the data so
  //the caller may free its own right after we return (non-blocking mode)
  SetLength(CurBuf, FrameCount * 2);
  Move(Data[0], CurBuf[0], FrameCount * 4);

  FillChar(CurHdr, SizeOf(CurHdr), 0);
  CurHdr.lpData := PChar(@CurBuf[0]);
  CurHdr.dwBufferLength := FrameCount * 4;

  if waveOutPrepareHeader(CurDev, @CurHdr, SizeOf(CurHdr)) <> MMSYSERR_NOERROR then begin
    waveOutClose(CurDev); CurDev := 0; Exit;
  end;
  if waveOutWrite(CurDev, @CurHdr, SizeOf(CurHdr)) <> MMSYSERR_NOERROR then begin
    waveOutUnprepareHeader(CurDev, @CurHdr, SizeOf(CurHdr));
    waveOutClose(CurDev); CurDev := 0; Exit;
  end;

  if Blocking then begin
    while (CurHdr.dwFlags and WHDR_DONE) = 0 do Sleep(20);
    StopPlayback;
  end;
  Result := True;
end;
{$ENDIF}

{$IFDEF LINUX}
uses dl;
//NOTE for console programs on unix: FPC threads require the cthreads unit
//to be FIRST in the main program's uses clause (LCL apps handle this already).

//ALSA is loaded dynamically - playback works wherever libasound is present,
//and without it the library still links and everything except Play/Stop
//works normally.
const
  SND_PCM_STREAM_PLAYBACK = 0;
  SND_PCM_FORMAT_S16_LE = 2;
  SND_PCM_ACCESS_RW_INTERLEAVED = 3;

type
  Tsnd_pcm_open = function(var pcm: Pointer; name: PChar; stream: Integer;
    mode: Integer): Integer; cdecl;
  Tsnd_pcm_set_params = function(pcm: Pointer; format, access: Integer;
    channels, rate: Cardinal; soft_resample: Integer; latency: Cardinal): Integer; cdecl;
  Tsnd_pcm_writei = function(pcm: Pointer; buf: Pointer; frames: NativeUInt): NativeInt; cdecl;
  Tsnd_pcm_drain = function(pcm: Pointer): Integer; cdecl;
  Tsnd_pcm_drop = function(pcm: Pointer): Integer; cdecl;
  Tsnd_pcm_close = function(pcm: Pointer): Integer; cdecl;
  Tsnd_pcm_prepare = function(pcm: Pointer): Integer; cdecl;
  Tsnd_pcm_delay = function(pcm: Pointer; var delay: PtrInt): Integer; cdecl;
  Tsnd_pcm_pause = function(pcm: Pointer; enable: Integer): Integer; cdecl;
  Tsnd_pcm_recover = function(pcm: Pointer; err: Integer; silent: Integer): Integer; cdecl;

var
  snd_pcm_delay: Tsnd_pcm_delay = nil;     //optional
  snd_pcm_pause: Tsnd_pcm_pause = nil;     //optional
  snd_pcm_recover: Tsnd_pcm_recover = nil; //optional
  AsoundLib: Pointer = nil;
  AsoundTried: Boolean = False;
  snd_pcm_open: Tsnd_pcm_open = nil;
  snd_pcm_set_params: Tsnd_pcm_set_params = nil;
  snd_pcm_writei: Tsnd_pcm_writei = nil;
  snd_pcm_drain: Tsnd_pcm_drain = nil;
  snd_pcm_drop: Tsnd_pcm_drop = nil;
  snd_pcm_close: Tsnd_pcm_close = nil;
  snd_pcm_prepare: Tsnd_pcm_prepare = nil;
  CurPcm: Pointer = nil;
  PlayThread: TThread = nil;

function LoadAsound: Boolean;
begin
  if not AsoundTried then begin
    AsoundTried := True;
    AsoundLib := dlopen('libasound.so.2', RTLD_NOW);
    if AsoundLib = nil then AsoundLib := dlopen('libasound.so', RTLD_NOW);
    if AsoundLib <> nil then begin
      Pointer(snd_pcm_open)       := dlsym(AsoundLib, 'snd_pcm_open');
      Pointer(snd_pcm_set_params) := dlsym(AsoundLib, 'snd_pcm_set_params');
      Pointer(snd_pcm_writei)     := dlsym(AsoundLib, 'snd_pcm_writei');
      Pointer(snd_pcm_drain)      := dlsym(AsoundLib, 'snd_pcm_drain');
      Pointer(snd_pcm_drop)       := dlsym(AsoundLib, 'snd_pcm_drop');
      Pointer(snd_pcm_close)      := dlsym(AsoundLib, 'snd_pcm_close');
      Pointer(snd_pcm_prepare)    := dlsym(AsoundLib, 'snd_pcm_prepare');
      Pointer(snd_pcm_delay)      := dlsym(AsoundLib, 'snd_pcm_delay');
      Pointer(snd_pcm_pause)      := dlsym(AsoundLib, 'snd_pcm_pause');
      Pointer(snd_pcm_recover)    := dlsym(AsoundLib, 'snd_pcm_recover');
    end;
  end;
  Result := (AsoundLib <> nil) and Assigned(snd_pcm_open) and
    Assigned(snd_pcm_set_params) and Assigned(snd_pcm_writei) and
    Assigned(snd_pcm_close);
end;

type
  //non-blocking playback: the thread feeds ALSA and finishes on its own
  TAlsaPlayThread = class(TThread)
  public
    Buf: array of SmallInt;
    Frames: Integer;
    procedure Execute; override;
  end;

procedure TAlsaPlayThread.Execute;
var Done, N: NativeInt;
begin
  Done := 0;
  while (not Terminated) and (Done < Frames) do begin
    N := snd_pcm_writei(CurPcm, @Buf[Done * 2], Frames - Done);
    if N < 0 then begin
      if Assigned(snd_pcm_prepare) then snd_pcm_prepare(CurPcm) else Break;
    end
    else Inc(Done, N);
  end;
  if not Terminated then
    if Assigned(snd_pcm_drain) then snd_pcm_drain(CurPcm);
end;

procedure StopPlayback;
begin
  if PlayThread <> nil then begin
    PlayThread.Terminate;
    PlayThread.WaitFor;
    FreeAndNil(PlayThread);
  end;
  if CurPcm <> nil then begin
    if Assigned(snd_pcm_drop) then snd_pcm_drop(CurPcm);
    snd_pcm_close(CurPcm);
    CurPcm := nil;
  end;
end;

function PlayPCM16(const Data: array of SmallInt; FrameCount, SampleRate: Integer;
  Blocking: Boolean): Boolean;
var T: TAlsaPlayThread;
begin
  Result := False;
  if (FrameCount < 1) or not LoadAsound then Exit;
  StopPlayback;

  if snd_pcm_open(CurPcm, 'default', SND_PCM_STREAM_PLAYBACK, 0) < 0 then begin
    CurPcm := nil; Exit;
  end;
  if snd_pcm_set_params(CurPcm, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED,
    2, SampleRate, 1, 200000) < 0 then begin
    snd_pcm_close(CurPcm); CurPcm := nil; Exit;
  end;

  T := TAlsaPlayThread.Create(True);
  SetLength(T.Buf, FrameCount * 2);
  Move(Data[0], T.Buf[0], FrameCount * 4);
  T.Frames := FrameCount;
  PlayThread := T;
  T.Start;

  if Blocking then begin
    PlayThread.WaitFor;
    StopPlayback;
  end;
  //in non-blocking mode the thread keeps playing in the background;
  //StopPlayback interrupts it

  Result := True;
end;

{ TAudioOut - ALSA }

function TAudioOut.Open(SampleRate: Integer): Boolean;
begin
  Result := False;
  Close;
  if not LoadAsound then Exit;
  FRate := SampleRate;
  FPlayed := 0;
  FWritten := 0;
  FIsPaused := False;

  if snd_pcm_open(FPcm, 'default', SND_PCM_STREAM_PLAYBACK, 0) < 0 then begin
    FPcm := nil; Exit;
  end;
  if snd_pcm_set_params(FPcm, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED,
    2, SampleRate, 1, 150000) < 0 then begin
    snd_pcm_close(FPcm); FPcm := nil; Exit;
  end;
  Result := True;
end;

function TAudioOut.Service(Ctl: PPlayControl): Boolean;
var D: PtrInt;
begin
  Result := (Ctl = nil) or not Ctl^.Abort;
  if FPcm = nil then Exit;

  if (Ctl <> nil) and (Ctl^.Paused <> FIsPaused) then begin
    FIsPaused := Ctl^.Paused;
    //hardware pause when supported; otherwise Write simply stops feeding
    if Assigned(snd_pcm_pause) then snd_pcm_pause(FPcm, Ord(FIsPaused));
  end;

  D := 0;
  if Assigned(snd_pcm_delay) and (snd_pcm_delay(FPcm, D) = 0) and (D > 0) and (D <= FWritten) then
    FPlayed := FWritten - D
  else
    FPlayed := FWritten;

  if PositionOut <> nil then PositionOut^ := PositionBase + FPlayed;
end;

function TAudioOut.Write(Data: PSmallInt; Frames: Integer; Ctl: PPlayControl): Boolean;
var n: Integer;
    r: NativeInt;
    Errors: Integer;
begin
  Result := False;
  if FPcm = nil then Exit;
  Errors := 0;

  while Frames > 0 do begin
    if not Service(Ctl) then Exit;
    if FIsPaused then begin
      Sleep(10);
      Continue;
    end;

    n := Frames;
    if n > 1024 then n := 1024; //small pieces keep Abort/Pause responsive
    r := snd_pcm_writei(FPcm, Data, n);
    if r < 0 then begin
      Inc(Errors);
      if Errors > 20 then Exit;
      if Assigned(snd_pcm_recover) then begin
        if snd_pcm_recover(FPcm, Integer(r), 1) < 0 then Exit;
      end
      else if Assigned(snd_pcm_prepare) then snd_pcm_prepare(FPcm)
      else Exit;
      Continue;
    end;
    Errors := 0;
    Inc(Data, r * 2);
    Dec(Frames, r);
    Inc(FWritten, r);
  end;
  Result := True;
end;

function TAudioOut.Drain(Ctl: PPlayControl): Boolean;
var D: PtrInt;
begin
  Result := False;
  if FPcm = nil then Exit;

  if Assigned(snd_pcm_delay) then begin
    repeat
      if not Service(Ctl) then Exit;
      if FIsPaused then begin Sleep(10); Continue; end;
      D := 0;
      if (snd_pcm_delay(FPcm, D) <> 0) or (D <= 0) then Break;
      Sleep(10);
    until False;
  end
  else if Assigned(snd_pcm_drain) then
    snd_pcm_drain(FPcm);

  FPlayed := FWritten;
  if PositionOut <> nil then PositionOut^ := PositionBase + FPlayed;
  Result := True;
end;

procedure TAudioOut.Close;
begin
  if FPcm = nil then Exit;
  if Assigned(snd_pcm_drop) then snd_pcm_drop(FPcm);
  snd_pcm_close(FPcm);
  FPcm := nil;
end;
{$ENDIF}

{$IFDEF DARWIN}
//AudioToolbox AudioQueue - a system framework present on every macOS.
//Assembler symbols on darwin carry a '_' prefix (as in the FPC headers).
{$PACKRECORDS C} //struct layout matching the ABI of Apple frameworks
{$linkframework AudioToolbox}
{$linkframework CoreFoundation}

type
  AudioStreamBasicDescription = record
    mSampleRate: Double;
    mFormatID: UInt32;
    mFormatFlags: UInt32;
    mBytesPerPacket: UInt32;
    mFramesPerPacket: UInt32;
    mBytesPerFrame: UInt32;
    mChannelsPerFrame: UInt32;
    mBitsPerChannel: UInt32;
    mReserved: UInt32;
  end;
  AudioQueueRef = Pointer;
  AudioQueueBufferRef = ^AudioQueueBuffer;
  AudioQueueBuffer = record
    mAudioDataBytesCapacity: UInt32;
    mAudioData: Pointer;
    mAudioDataByteSize: UInt32;
    mUserData: Pointer;
    //further fields not needed for this usage
  end;
  AQOutputCallback = procedure(inUserData: Pointer; inAQ: AudioQueueRef;
    inBuffer: AudioQueueBufferRef); cdecl;

const
  kAudioFormatLinearPCM = $6C70636D; // 'lpcm'
  kLinearPCMFormatFlagIsSignedInteger = 4;
  kLinearPCMFormatFlagIsPacked = 8;

function AudioQueueNewOutput(const inFormat: AudioStreamBasicDescription;
  inCallbackProc: AQOutputCallback; inUserData: Pointer; inCallbackRunLoop: Pointer;
  inCallbackRunLoopMode: Pointer; inFlags: UInt32; var outAQ: AudioQueueRef): Integer;
  cdecl; external name '_AudioQueueNewOutput';
function AudioQueueAllocateBuffer(inAQ: AudioQueueRef; inBufferByteSize: UInt32;
  var outBuffer: AudioQueueBufferRef): Integer; cdecl; external name '_AudioQueueAllocateBuffer';
function AudioQueueEnqueueBuffer(inAQ: AudioQueueRef; inBuffer: AudioQueueBufferRef;
  inNumPacketDescs: UInt32; inPacketDescs: Pointer): Integer; cdecl;
  external name '_AudioQueueEnqueueBuffer';
function AudioQueueStart(inAQ: AudioQueueRef; inStartTime: Pointer): Integer; cdecl;
  external name '_AudioQueueStart';
function AudioQueueStop(inAQ: AudioQueueRef; inImmediate: Boolean): Integer; cdecl;
  external name '_AudioQueueStop';
function AudioQueueDispose(inAQ: AudioQueueRef; inImmediate: Boolean): Integer; cdecl;
  external name '_AudioQueueDispose';

var
  CurQueue: AudioQueueRef = nil;
  QueueDone: Boolean = False;

procedure AQCallback(inUserData: Pointer; inAQ: AudioQueueRef;
  inBuffer: AudioQueueBufferRef); cdecl;
begin
  //single buffer: when it comes back, the data has run out
  QueueDone := True;
end;

procedure StopPlayback;
begin
  if CurQueue = nil then Exit;
  AudioQueueStop(CurQueue, True);
  AudioQueueDispose(CurQueue, True);
  CurQueue := nil;
end;

function PlayPCM16(const Data: array of SmallInt; FrameCount, SampleRate: Integer;
  Blocking: Boolean): Boolean;
var Fmt: AudioStreamBasicDescription;
    Buf: AudioQueueBufferRef;
    Bytes: UInt32;
begin
  Result := False;
  if FrameCount < 1 then Exit;
  StopPlayback;
  QueueDone := False;

  FillChar(Fmt, SizeOf(Fmt), 0);
  Fmt.mSampleRate := SampleRate;
  Fmt.mFormatID := kAudioFormatLinearPCM;
  Fmt.mFormatFlags := kLinearPCMFormatFlagIsSignedInteger or kLinearPCMFormatFlagIsPacked;
  Fmt.mBytesPerPacket := 4;
  Fmt.mFramesPerPacket := 1;
  Fmt.mBytesPerFrame := 4;
  Fmt.mChannelsPerFrame := 2;
  Fmt.mBitsPerChannel := 16;

  if AudioQueueNewOutput(Fmt, @AQCallback, nil, nil, nil, 0, CurQueue) <> 0 then begin
    CurQueue := nil; Exit;
  end;

  Bytes := FrameCount * 4;
  if AudioQueueAllocateBuffer(CurQueue, Bytes, Buf) <> 0 then begin
    StopPlayback; Exit;
  end;
  Move(Data[0], PByte(Buf^.mAudioData)^, Bytes);
  Buf^.mAudioDataByteSize := Bytes;
  AudioQueueEnqueueBuffer(CurQueue, Buf, 0, nil);
  if AudioQueueStart(CurQueue, nil) <> 0 then begin
    StopPlayback; Exit;
  end;

  if Blocking then begin
    while not QueueDone do Sleep(20);
    StopPlayback;
  end;
  Result := True;
end;

{ TAudioOut - AudioQueue }

function AudioQueuePause(inAQ: AudioQueueRef): Integer; cdecl;
  external name '_AudioQueuePause';

//runs on the AudioQueue's own thread: only marks the buffer as played
procedure AOCallback(inUserData: Pointer; inAQ: AudioQueueRef;
  inBuffer: AudioQueueBufferRef); cdecl;
var O: TAudioOut;
    i: Integer;
begin
  O := TAudioOut(inUserData);
  for i:=0 to AO_BUFS-1 do
    if O.FAQBuf[i] = Pointer(inBuffer) then O.FFree[i] := True;
end;

function TAudioOut.Open(SampleRate: Integer): Boolean;
var Fmt: AudioStreamBasicDescription;
    B: AudioQueueBufferRef;
    i: Integer;
begin
  Result := False;
  Close;
  FRate := SampleRate;
  FPlayed := 0;
  FIsPaused := False;
  FStarted := False;
  FNext := 0;

  FillChar(Fmt, SizeOf(Fmt), 0);
  Fmt.mSampleRate := SampleRate;
  Fmt.mFormatID := kAudioFormatLinearPCM;
  Fmt.mFormatFlags := kLinearPCMFormatFlagIsSignedInteger or kLinearPCMFormatFlagIsPacked;
  Fmt.mBytesPerPacket := 4;
  Fmt.mFramesPerPacket := 1;
  Fmt.mBytesPerFrame := 4;
  Fmt.mChannelsPerFrame := 2;
  Fmt.mBitsPerChannel := 16;

  for i:=0 to AO_BUFS-1 do begin
    FAQBuf[i] := nil;
    FFree[i] := True;
    FPending[i] := False;
  end;

  if AudioQueueNewOutput(Fmt, @AOCallback, Pointer(Self), nil, nil, 0, FQueue) <> 0 then begin
    FQueue := nil; Exit;
  end;

  for i:=0 to AO_BUFS-1 do begin
    if AudioQueueAllocateBuffer(FQueue, AO_FRAMES * 4, B) <> 0 then begin
      Close; Exit;
    end;
    FAQBuf[i] := B;
  end;
  Result := True;
end;

function TAudioOut.Service(Ctl: PPlayControl): Boolean;
var i: Integer;
    AnyPending: Boolean;
begin
  Result := (Ctl = nil) or not Ctl^.Abort;
  if FQueue = nil then Exit;

  AnyPending := False;
  for i:=0 to AO_BUFS-1 do begin
    if FPending[i] and FFree[i] then begin
      FPending[i] := False;
      Inc(FPlayed, FBufFrames[i]);
    end;
    if FPending[i] then AnyPending := True;
  end;

  if (Ctl <> nil) and (Ctl^.Paused <> FIsPaused) then begin
    FIsPaused := Ctl^.Paused;
    if FStarted then
      if FIsPaused then AudioQueuePause(FQueue) else AudioQueueStart(FQueue, nil);
  end;

  if (not FStarted) and (not FIsPaused) and AnyPending then begin
    AudioQueueStart(FQueue, nil);
    FStarted := True;
  end;

  if PositionOut <> nil then PositionOut^ := PositionBase + FPlayed;
end;

function TAudioOut.Write(Data: PSmallInt; Frames: Integer; Ctl: PPlayControl): Boolean;
var i, n: Integer;
    B: AudioQueueBufferRef;
begin
  Result := False;
  if FQueue = nil then Exit;

  while Frames > 0 do begin
    i := FNext;
    while FPending[i] do begin
      if not Service(Ctl) then Exit;
      if FPending[i] then Sleep(5);
    end;
    if not Service(Ctl) then Exit;

    n := Frames;
    if n > AO_FRAMES then n := AO_FRAMES;
    B := AudioQueueBufferRef(FAQBuf[i]);
    Move(Data^, PByte(B^.mAudioData)^, n * 4);
    B^.mAudioDataByteSize := n * 4;
    FBufFrames[i] := n;
    FFree[i] := False;
    FPending[i] := True;
    if AudioQueueEnqueueBuffer(FQueue, B, 0, nil) <> 0 then begin
      FPending[i] := False;
      FFree[i] := True;
      Exit;
    end;
    FNext := (i + 1) mod AO_BUFS;

    Inc(Data, n * 2);
    Dec(Frames, n);
  end;
  Result := Service(Ctl);
end;

function TAudioOut.Drain(Ctl: PPlayControl): Boolean;
var i: Integer;
    AnyPending: Boolean;
begin
  Result := False;
  if FQueue = nil then Exit;
  repeat
    if not Service(Ctl) then Exit;
    AnyPending := False;
    for i:=0 to AO_BUFS-1 do
      if FPending[i] then AnyPending := True;
    if AnyPending then Sleep(5);
  until not AnyPending;
  Result := True;
end;

procedure TAudioOut.Close;
begin
  if FQueue = nil then Exit;
  AudioQueueStop(FQueue, True);
  AudioQueueDispose(FQueue, True); //also frees the buffers
  FQueue := nil;
  FStarted := False;
end;
{$ENDIF}

{$IF not defined(WINDOWS) and not defined(LINUX) and not defined(DARWIN)}
//platform without a backend: the library still works, only playback is unavailable
procedure StopPlayback;
begin
end;

function PlayPCM16(const Data: array of SmallInt; FrameCount, SampleRate: Integer;
  Blocking: Boolean): Boolean;
begin
  Result := False;
end;

function TAudioOut.Open(SampleRate: Integer): Boolean;
begin
  Result := False;
end;

function TAudioOut.Service(Ctl: PPlayControl): Boolean;
begin
  Result := (Ctl = nil) or not Ctl^.Abort;
end;

function TAudioOut.Write(Data: PSmallInt; Frames: Integer; Ctl: PPlayControl): Boolean;
begin
  Result := False;
end;

function TAudioOut.Drain(Ctl: PPlayControl): Boolean;
begin
  Result := False;
end;

procedure TAudioOut.Close;
begin
end;
{$ENDIF}

destructor TAudioOut.Destroy;
begin
  Close;
  inherited Destroy;
end;

initialization
finalization
  StopPlayback;
end.
