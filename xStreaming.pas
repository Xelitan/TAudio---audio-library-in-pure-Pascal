unit xStreaming;
{$mode objfpc}{$H+}

interface

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
// Description: Streaming playback for XelAudioPkg                            //
//              TPcmBuffer    - growing 16 bit stereo PCM buffer, filled by   //
//                              the decoder thread, read by the player        //
//              TStreamPlayer - thread that plays a TPcmBuffer through        //
//                              TAudioOut while it is still being filled      //
// License:     MIT                                                           //
// Copyright:   (c) 2026 Xelitan.com. All rights reserved.                    //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

uses Classes, SysUtils, xPlayback;

type
  //raised inside a decoder when loading was cancelled
  EXelAudioAbort = class(Exception);

  { TPcmBuffer }

  TPcmBuffer = class
  private
    FLock: TRTLCriticalSection;
    FData: array of SmallInt;  //L,R,L,R...
    FFrames: Integer;
    FSampleRate: Integer;
    FDone: Boolean;
    FAborted: Boolean;
    FSent: Int64;
    FTotalHint: Int64;
    FSourcePos, FSourceSize: Int64;
    function GetFrames: Integer;
    function GetDone: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    //appends Frames frames (L,R interleaved)
    procedure Append(Src: PSmallInt; Frames: Integer);
    //copies up to MaxFrames frames starting at FromFrame; Finished is True
    //when FromFrame is at the end and nothing more will be appended
    function Read(Dst: PSmallInt; FromFrame, MaxFrames: Integer; out Finished: Boolean): Integer;
    //nothing more will be appended
    procedure MarkDone;
    procedure SetSourceProgress(Pos, Size: Int64);
    //best guess of the final length in frames
    function EstimatedFrames: Int64;

    property Frames: Integer read GetFrames;
    property Done: Boolean read GetDone;
    property SampleRate: Integer read FSampleRate write FSampleRate;
    property Aborted: Boolean read FAborted write FAborted;
    //decoder side: frames of the loading object already appended
    property Sent: Int64 read FSent write FSent;
    //decoder side: exact length when the format knows it (0 = unknown)
    property TotalHint: Int64 read FTotalHint write FTotalHint;
  end;

  { TStreamPlayer }

  TStreamPlayer = class(TThread)
  private
    FBuf: TPcmBuffer;
    FStartFrame: Integer;
    FPrebuffer: Extended;
    FCtl: TPlayControl;
    FPosition: Int64;
    FFailed: Boolean;
    FEnded: Boolean;
    function GetPaused: Boolean;
    procedure SetPaused(Value: Boolean);
  protected
    procedure Execute; override;
  public
    //starts playing ABuf from AStartFrame once APrebufferSec seconds past it
    //are decoded (or decoding has finished)
    constructor Create(ABuf: TPcmBuffer; AStartFrame: Integer; APrebufferSec: Extended);
    //asks the thread to stop and waits for it
    procedure Abort;
    property Paused: Boolean read GetPaused write SetPaused;
    //frame of the buffer that is being heard now
    property Position: Int64 read FPosition;
    //the audio device could not be opened
    property Failed: Boolean read FFailed;
    //the thread is done (end of data, abort or failure)
    property Ended: Boolean read FEnded;
  end;

implementation

{ TPcmBuffer }

constructor TPcmBuffer.Create;
begin
  inherited Create;
  InitCriticalSection(FLock);
end;

destructor TPcmBuffer.Destroy;
begin
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

function TPcmBuffer.GetFrames: Integer;
begin
  EnterCriticalSection(FLock);
  Result := FFrames;
  LeaveCriticalSection(FLock);
end;

function TPcmBuffer.GetDone: Boolean;
begin
  EnterCriticalSection(FLock);
  Result := FDone;
  LeaveCriticalSection(FLock);
end;

procedure TPcmBuffer.Append(Src: PSmallInt; Frames: Integer);
var Need, Cap: Int64;
begin
  if Frames <= 0 then Exit;
  EnterCriticalSection(FLock);
  try
    Need := Int64(FFrames + Frames) * 2;
    if Need > Length(FData) then begin
      Cap := Int64(Length(FData)) * 2;
      if (Length(FData) = 0) and (FTotalHint > 0) then Cap := FTotalHint * 2 + 8192;
      if Cap < Need then Cap := Need;
      if Cap < 131072 then Cap := 131072;
      SetLength(FData, Cap);
    end;
    Move(Src^, FData[FFrames * 2], Frames * 4);
    Inc(FFrames, Frames);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TPcmBuffer.Read(Dst: PSmallInt; FromFrame, MaxFrames: Integer; out Finished: Boolean): Integer;
begin
  EnterCriticalSection(FLock);
  try
    Result := FFrames - FromFrame;
    if Result > MaxFrames then Result := MaxFrames;
    if Result < 0 then Result := 0;
    if Result > 0 then Move(FData[FromFrame * 2], Dst^, Result * 4);
    Finished := FDone and (FromFrame + Result >= FFrames);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TPcmBuffer.MarkDone;
begin
  EnterCriticalSection(FLock);
  FDone := True;
  //release the spare capacity
  if Length(FData) > FFrames * 2 then SetLength(FData, FFrames * 2);
  LeaveCriticalSection(FLock);
end;

procedure TPcmBuffer.SetSourceProgress(Pos, Size: Int64);
begin
  EnterCriticalSection(FLock);
  FSourcePos := Pos;
  FSourceSize := Size;
  LeaveCriticalSection(FLock);
end;

function TPcmBuffer.EstimatedFrames: Int64;
begin
  EnterCriticalSection(FLock);
  try
    Result := FFrames;
    if FDone then Exit;
    if FTotalHint > 0 then begin
      if FTotalHint > Result then Result := FTotalHint;
    end
    else if (FSourcePos > 0) and (FSourceSize > FSourcePos) then
      Result := Round(FFrames * (FSourceSize / FSourcePos));
  finally
    LeaveCriticalSection(FLock);
  end;
end;

{ TStreamPlayer }

constructor TStreamPlayer.Create(ABuf: TPcmBuffer; AStartFrame: Integer; APrebufferSec: Extended);
begin
  FBuf := ABuf;
  if AStartFrame < 0 then AStartFrame := 0;
  FStartFrame := AStartFrame;
  FPosition := AStartFrame;
  FPrebuffer := APrebufferSec;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TStreamPlayer.Abort;
begin
  FCtl.Abort := True;
  Terminate;
  WaitFor;
end;

function TStreamPlayer.GetPaused: Boolean;
begin
  Result := FCtl.Paused;
end;

procedure TStreamPlayer.SetPaused(Value: Boolean);
begin
  FCtl.Paused := Value;
end;

procedure TStreamPlayer.Execute;
const CHUNK = 4096;
var Out: TAudioOut;
    Tmp: array of SmallInt;
    Pos, n, Rate: Integer;
    Fin: Boolean;
begin
  try
    //wait for the format and for enough audio past the start point
    while not FCtl.Abort do begin
      Rate := FBuf.SampleRate;
      if FBuf.Done then Break;
      if (Rate > 0) and (FBuf.Frames >= FStartFrame + Round(FPrebuffer * Rate)) then Break;
      Sleep(5);
    end;

    Rate := FBuf.SampleRate;
    if FCtl.Abort or (Rate < 1) or (FBuf.Frames <= FStartFrame) then Exit;

    Out := TAudioOut.Create;
    try
      Out.PositionOut := @FPosition;
      Out.PositionBase := FStartFrame;
      if not Out.Open(Rate) then begin
        FFailed := True;
        Exit;
      end;

      SetLength(Tmp, CHUNK * 2);
      Pos := FStartFrame;
      while not FCtl.Abort do begin
        n := FBuf.Read(@Tmp[0], Pos, CHUNK, Fin);
        if n > 0 then begin
          if not Out.Write(@Tmp[0], n, @FCtl) then Break;
          Inc(Pos, n);
        end
        else if Fin then begin
          if Out.Drain(@FCtl) then FPosition := Pos;
          Break;
        end
        else begin
          //the decoder is behind: keep the device serviced and wait
          if not Out.Service(@FCtl) then Break;
          Sleep(5);
        end;
      end;
    finally
      Out.Free;
    end;
  finally
    FEnded := True;
  end;
end;

end.
