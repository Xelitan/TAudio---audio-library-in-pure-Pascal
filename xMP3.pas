unit xMP3;

interface

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
// Description:	TXelAudio - convert and modify sound files                    //
// Version:	0.2                                                           //
// Date:	16-JUL-2026                                                   //
// License:     MIT                                                           //
// Target:	Win64, Free Pascal, Delphi                                    //
// Copyright:	(c) 2026 Xelitan.com.                                         //
//		All rights reserved.                                          //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

uses Classes, SysUtils, MP3, LameSimple, xAudioBase, xStreams, Dialogs;

type
  TAudioMP3 = class(TAudioBase)
  private
  public
    function LoadFromStream(Str: TStream): Boolean; override;
    function SaveToStream(Str: TStream): Boolean; override;
  end;

implementation

//MP3 supports only fixed MPEG sample rates; for rates within 3% of a valid
//one (old Mac/AU rates like 11127 Hz) the audio is encoded at the nearest
//valid rate, which slightly changes the speed but avoids resampling
function NearestMp3Rate(Rate: Integer): Integer;
const Rates: array[0..8] of Integer = (8000,11025,12000,16000,22050,24000,32000,44100,48000);
var i, Best: Integer;
begin
  Best := Rates[0];

  for i:=0 to High(Rates) do
    if abs(Rates[i]-Rate) < abs(Best-Rate) then Best := Rates[i];

  if abs(Best-Rate)/Rate > 0.03 then
    raise Exception.Create('Sample rate ' + IntToStr(Rate) +
      ' Hz is not supported by MP3, call SetSampleRate first');

  Result := Best;
end;

function TAudioMP3.SaveToStream(Str: TStream): Boolean;
var Info: TPCMInfo;
    Samples: TPCMSamples;
    Mp3Bytes: TBytes;
    NumFrames: Integer;
    Bitrate: Integer;
    i: Integer;
begin
  Result := False;

  NumFrames := Length(FHandle.FFrames);
  if NumFrames < 1 then Exit;

  Bitrate := FHandle.FBitrate;
  if Bitrate < 1 then Bitrate := 128;

  Info.NumChannels   := 2;
  Info.BitsPerSample := 16;
  Info.SampleRate    := NearestMp3Rate(FHandle.FSampleRate);
  Info.NumSamples    := NumFrames;
  Info.DataSize      := NumFrames * 4;

  //LAME encodes signed 16 bit PCM, convert from current sample size
  SetLength(Samples, NumFrames * 2);

  for i:=0 to NumFrames-1 do begin
    Samples[2*i]   := SampleToS16(FHandle.FFrames[i].Left,  FHandle.FSampleSize);
    Samples[2*i+1] := SampleToS16(FHandle.FFrames[i].Right, FHandle.FSampleSize);
  end;

  Mp3Bytes := PCMToMP3(Samples, Info, Bitrate);

  if Length(Mp3Bytes) > 0 then
    Str.WriteBuffer(Mp3Bytes[0], Length(Mp3Bytes));

  Result := True;
end;

//MPEG-1 Layer III frame header (the only kind the decoder handles)
function IsMp3FrameHeader(P: PByte): Boolean;
begin
  Result := (P[0] = $FF) and ((P[1] and $FE) = $FA) and //sync, MPEG-1, Layer III
            ((P[2] shr 4) <> 0) and ((P[2] shr 4) <> 15) and //bitrate index
            (((P[2] shr 2) and 3) <> 3);                     //sample rate index
end;

//The decoder gives up when it finds no frame within ~1 KB, so skip the
//ID3v2 tag(s) (often several KB, with cover art: much more) and any other
//junk before the first frame
procedure SkipToFirstFrame(Str: TStream);
const MAX_SCAN = 4 * 1024 * 1024;
var Hdr: array[0..9] of Byte;
    Start, Base, Size: Int64;
    Buf: array of Byte;
    n, i, Keep: Integer;
begin
  //ID3v2 tags, possibly more than one
  repeat
    Start := Str.Position;
    if (Str.Read(Hdr, 10) = 10) and (Hdr[0] = Ord('I')) and (Hdr[1] = Ord('D')) and
       (Hdr[2] = Ord('3')) and (Hdr[3] < $FF) and (Hdr[4] < $FF) and
       (((Hdr[6] or Hdr[7] or Hdr[8] or Hdr[9]) and $80) = 0) then begin
      Size := (Int64(Hdr[6]) shl 21) or (Hdr[7] shl 14) or (Hdr[8] shl 7) or Hdr[9];
      if (Hdr[5] and $10) <> 0 then Inc(Size, 10); //footer present
      Str.Position := Start + 10 + Size;
    end
    else begin
      Str.Position := Start;
      Break;
    end;
  until False;

  //first frame sync
  Base := Str.Position;
  SetLength(Buf, 65536);
  Keep := 0;
  while Str.Position - Base < MAX_SCAN do begin
    n := Str.Read(Buf[Keep], Length(Buf) - Keep) + Keep;
    if n < 4 then Break;
    for i:=0 to n-4 do
      if IsMp3FrameHeader(@Buf[i]) then begin
        Str.Position := Str.Position - n + i;
        Exit;
      end;
    //keep the last 3 bytes: a header may straddle two reads
    Move(Buf[n-3], Buf[0], 3);
    Keep := 3;
    if n < Length(Buf) then Break; //end of stream
  end;
  Str.Position := Base; //nothing found: let the decoder try anyway
end;

function TAudioMP3.LoadFromStream(Str: TStream): Boolean;
var id: TPdmp3Handle;
    res, InSize, OutSize: Integer;
    InBuf, OutBuf: TByteArray;
    SampleRate, NumChannels, Encoding: Integer;
    Count: Integer;          //frames stored in FHandle.FFrames
    LeftVal: Word;           //left sample waiting for its right partner
    HaveLeft: Boolean;
    PendByte: Byte;          //half of a sample split between two outputs
    HaveByte: Boolean;

  procedure PutSample(W: Word);
  begin
    if NumChannels = 1 then begin
      FHandle.FFrames[Count].Left := W;
      FHandle.FFrames[Count].Right := W; //mono: same on both sides
      Inc(Count);
    end
    else if not HaveLeft then begin
      LeftVal := W;
      HaveLeft := True;
    end
    else begin
      FHandle.FFrames[Count].Left := LeftVal;
      FHandle.FFrames[Count].Right := W;
      Inc(Count);
      HaveLeft := False;
    end;
  end;

  //output is signed 16 bit little endian, interleaved
  procedure PutBytes(P: PByte; Len: Integer);
  var Need: Integer;
  begin
    Need := Count + Len div 2 + 2;
    if Need > Length(FHandle.FFrames) then
      SetLength(FHandle.FFrames, Need + Length(FHandle.FFrames) + 65536);

    while Len > 0 do begin
      if HaveByte then begin
        PutSample(PendByte or (Word(P^) shl 8));
        HaveByte := False;
        Inc(P); Dec(Len);
      end
      else if Len >= 2 then begin
        PutSample(P[0] or (Word(P[1]) shl 8));
        Inc(P, 2); Dec(Len, 2);
      end
      else begin
        PendByte := P^;
        HaveByte := True;
        Dec(Len);
      end;
    end;
  end;

begin
  Result := False;
  FillChar(id, SizeOf(id), 0);
  NumChannels := 0;
  SampleRate := 0;
  Count := 0;
  HaveLeft := False;
  HaveByte := False;
  SetLength(FHandle.FFrames, 0);

  SkipToFirstFrame(Str);

  //frames go straight into FHandle.FFrames, so an async load can start
  //playing them while the rest is being decoded
  pdmp3_open_feed(id);
  res := PDMP3_NEED_MORE;
  while (res = PDMP3_OK) or (res = PDMP3_NEED_MORE) do
  begin
    InSize := Str.Read(InBuf, 2048);
    res := pdmp3_decode(id, InBuf, InSize, OutBuf, SizeOf(OutBuf), OutSize);
    if ((res = PDMP3_OK) or (res = PDMP3_NEED_MORE)) and (OutSize > 0) then
    begin
      if NumChannels = 0 then begin
        pdmp3_getformat(id, SampleRate, NumChannels, Encoding);
        if (NumChannels < 1) or (SampleRate < 1) then Break; //not a valid mp3
        FHandle.FSampleSize := 16;
        FHandle.FSampleRate := SampleRate;
      end;
      PutBytes(@OutBuf[0], OutSize);
      ReportProgress(FHandle, Count);
    end;
  end;

  SetLength(FHandle.FFrames, Count);
  Result := (Count > 0) and (NumChannels > 0);
end;

initialization
  RegisterAudioFormat('mp3', TAudioMp3, True);

end.
