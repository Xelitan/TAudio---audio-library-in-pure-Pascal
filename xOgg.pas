unit xOgg;

interface

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
// Description:	XelTAudio - convert and modify sound files                    //
// Version:	0.2                                                           //
// Date:	16-JUL-2026                                                   //
// License:     MIT                                                           //
// Target:	Win64, Free Pascal, Delphi                                    //
// Copyright:	(c) 2026 Xelitan.com.                                         //
//		All rights reserved.                                          //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

uses Classes, SysUtils, xAudioBase, xStreams, xStreaming, vorbis;

type

  { TAudioOGG }

  TAudioOGG = class(TAudioBase)
  private
  public
    function LoadFromStream(Str: TStream): Boolean; override;
  end;

implementation

//granule position (= total samples) of the last 'OggS' page, 0 if not found
function LastGranule(const Buf: array of Byte; Len: Integer): Int64;
var i, Stop: Integer;
begin
  Result := 0;
  Stop := Len - 2 * 65536;
  if Stop < 0 then Stop := 0;
  i := Len - 27; //minimal page header
  while i >= Stop do begin
    if (Buf[i] = Ord('O')) and (Buf[i+1] = Ord('g')) and (Buf[i+2] = Ord('g')) and
       (Buf[i+3] = Ord('S')) and (Buf[i+4] = 0) then begin
      Move(Buf[i+6], Result, 8);
      {$IFDEF ENDIAN_BIG}Result := SwapEndian(Result);{$ENDIF}
      if Result < 0 then Result := 0;
      Exit;
    end;
    Dec(i);
  end;
end;

function TAudioOGG.LoadFromStream(Str: TStream): Boolean;
var Buf: array of Byte;
    Len: Integer;
    NumChannels: Integer;
    Pcm: array of SmallInt;
    n, Count, i: Integer;
    Total: Int64;
    v: Pvorb;
    Err: STBVorbisError;
begin
  Result := False;
  Len := Str.Size - Str.Position;
  if Len <= 0 then Exit;
  SetLength(Buf, Len);
  Str.ReadBuffer(Buf[0], Len);

  Err := VORBIS__no_error;
  v := nil;
  try
    v := stb_vorbis_open_memory(@Buf[0], Len, Err, nil);
  except
    v := nil;
  end;
  if v = nil then Exit;

  Count := 0;
  try
    NumChannels := v^.channels;
    if NumChannels < 1 then Exit;

    FHandle.FSampleSize := 16;
    FHandle.FSampleRate := v^.sample_rate;
    SetLength(FHandle.FFrames, 0);

    //length from the granule position of the last Ogg page (read directly:
    //stb_vorbis_stream_length_in_samples seeks and breaks this port)
    Total := LastGranule(Buf, Len);
    //(sanity check: even very low bitrates give < 40 frames per byte)
    if (Total > 0) and (Total < $FFFFFFF0) and (Total <= Int64(Len) * 40) then begin
      SetLength(FHandle.FFrames, Total);
      ReportTotalFrames(FHandle, Total);
    end;

    //decode frame by frame, so an async load can start playing early
    SetLength(Pcm, NumChannels * 8192);
    try
      repeat
        n := stb_vorbis_get_frame_short_interleaved(v, NumChannels, @Pcm[0], Length(Pcm));
        if n <= 0 then Break;

        if Count + n > Length(FHandle.FFrames) then
          SetLength(FHandle.FFrames, Count + n + Length(FHandle.FFrames) div 2 + 65536);

        //more than 2 channels: the first two are used
        for i:=0 to n-1 do begin
          FHandle.FFrames[Count+i].Left := Word(Pcm[i*NumChannels]);
          if NumChannels > 1 then
            FHandle.FFrames[Count+i].Right := Word(Pcm[i*NumChannels + 1])
          else
            FHandle.FFrames[Count+i].Right := FHandle.FFrames[Count+i].Left; //mono
        end;
        Inc(Count, n);
        ReportProgress(FHandle, Count);
      until False;
    except
      on EXelAudioAbort do raise;
      else ; //damaged stream: keep what was decoded
    end;

    SetLength(FHandle.FFrames, Count);
    Result := Count > 0;
  finally
    stb_vorbis_close(v);
  end;
end;

initialization
  RegisterAudioFormat('ogg', TAudioOgg);

end.
