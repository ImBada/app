Small, two-frame black videos for duration preflight tests (no third-party media).
They have long sample durations, so testing the 30-minute boundary needs no large files.

Generated with FFmpeg:

```sh
ffmpeg -f lavfi -i color=c=black:s=16x16:r=1/900 -t 1800 -c:v mpeg4 -an thirty-minutes.mp4
ffmpeg -f lavfi -i color=c=black:s=16x16:r=1/930 -t 1860 -c:v mpeg4 -an thirty-one-minutes.mkv
```

`delayed-video-thirty-minutes.mp4` has a 29-minute video starting at 61 seconds
and 10 seconds of silent audio starting at zero. The overall timeline is 30:01.

```sh
ffmpeg -copyts -f lavfi -i color=c=black:s=16x16:r=1/870 -f lavfi -i anullsrc=r=8000:cl=mono -filter_complex '[0:v]trim=end=1740,settb=1/1000,setpts=PTS+61000[v];[1:a]atrim=end=10[a]' -map '[v]' -map '[a]' -fps_mode passthrough -enc_time_base:v 1:1000 -c:v libx264 -preset ultrafast -c:a aac -avoid_negative_ts disabled delayed-video-thirty-minutes.mp4
```

`core-red-silent.mp4` and `core-blue-silent.mp4` are short, silent MPEG-4
fixtures for the real player load, seek, EOF, loop, and replacement tests.
`core-long-silent.mp4` runs six seconds so the decoder can fill its queue
without reaching EOF.
Their lack of an audio track keeps these tests independent of output hardware.
`core-green-audio.mp4` adds one second of AAC for cancellation and PCM cache
ownership tests. Those tests install an offline PCM engine and never open an
audio output device. `core-green-silent-track.mp4` has an audio track with nothing
in it. Tests run the built app's bundled FFmpeg 9.1 for extraction.

```sh
ffmpeg -nostdin -f lavfi -i color=c=red:s=32x32:r=8:d=0.75 -c:v mpeg4 -q:v 2 -an core-red-silent.mp4
ffmpeg -nostdin -f lavfi -i color=c=blue:s=32x32:r=8:d=0.75 -c:v mpeg4 -q:v 2 -an core-blue-silent.mp4
ffmpeg -nostdin -f lavfi -i color=c=yellow:s=32x32:r=8:d=6 -c:v mpeg4 -q:v 2 -an core-long-silent.mp4
ffmpeg -nostdin -f lavfi -i color=c=green:s=32x32:r=8:d=1 \
  -f lavfi -i sine=frequency=440:sample_rate=44100:duration=1 \
  -c:v mpeg4 -q:v 2 -c:a aac -b:a 64k -shortest core-green-audio.mp4
ffmpeg -nostdin -f lavfi -i color=c=green:s=32x32:r=8:d=1 \
  -f lavfi -i anullsrc=r=44100:cl=stereo \
  -c:v mpeg4 -q:v 2 -c:a aac -b:a 64k -shortest core-green-silent-track.mp4
```

`core-sound-only.m4a` is one second of AAC and no video stream, as a song without a cover.

```sh
ffmpeg -nostdin -f lavfi -i sine=frequency=440:duration=1:sample_rate=44100 -ac 2 -c:a aac -b:a 64k \
  -map_metadata -1 -fflags +bitexact -flags:a +bitexact core-sound-only.m4a
```

`core-sound-png-cover.m4a` is the same with a PNG cover, which the bundled FFmpeg cannot decode.
`core-sound-uneven.aac` is six seconds of raw AAC, one of noise and five of almost nothing. The file
does not say how long it is, and FFmpeg guesses three seconds from its bitrate.

```sh
ffmpeg -nostdin -f lavfi -i sine=frequency=440:duration=1:sample_rate=44100 -f lavfi -i color=c=red:s=16x16:d=1:r=1 \
  -map 0:a -map 1:v -frames:v 1 -ac 2 -c:a aac -b:a 64k -c:v png -disposition:v attached_pic \
  -map_metadata -1 -fflags +bitexact -flags:a +bitexact core-sound-png-cover.m4a
ffmpeg -nostdin -f lavfi -i "aevalsrc='if(lt(t,1),0.5*(random(0)*2-1),0.0005*sin(2764*t))':d=6:s=22050" \
  -c:a aac -q:a 1 -map_metadata -1 -fflags +bitexact -flags:a +bitexact core-sound-uneven.aac
```

`core-long-gop.mp4` has 200 frames after a single keyframe, and B-frames;
`core-long-gop-audio.mp4` has 150, and 2.5 seconds of sound. Frame n is the gray
20 + n. They are for reverse playback, which decodes from the keyframe before
the position.

```sh
ffmpeg -nostdin -f lavfi -i "nullsrc=s=64x48:r=240,format=yuv420p,geq=lum='20+N':cb=128:cr=128" -frames:v 200 \
  -c:v libx264 -g 600 -keyint_min 600 -sc_threshold 0 -crf 12 -an core-long-gop.mp4
ffmpeg -nostdin -f lavfi -i "nullsrc=s=64x48:r=60,format=yuv420p,geq=lum='20+N':cb=128:cr=128" \
  -f lavfi -i sine=frequency=440:sample_rate=44100:duration=2.5 -frames:v 150 \
  -c:v libx264 -g 600 -keyint_min 600 -sc_threshold 0 -crf 12 -c:a aac -b:a 64k core-long-gop-audio.mp4
```

`core-b-frames.mp4` and `core-open-gop.mp4` have 180 frames with the same grays, B-frames and a
keyframe every 60. In the second one the frames before a keyframe need others from after it. They
are for the pictures of clips, as are the copies of the first one in
other kinds of file. `core-b-frames-360p.mp4` has larger pictures, of which the smallest frame cache
holds only 12.

```sh
ffmpeg -nostdin -f lavfi -i "nullsrc=s=64x48:r=30,format=yuv420p,geq=lum='20+N':cb=128:cr=128" -frames:v 180 \
  -c:v libx264 -g 60 -keyint_min 60 -sc_threshold 0 -crf 12 -an core-b-frames.mp4
ffmpeg -nostdin -f lavfi -i "nullsrc=s=128x96:r=30,format=yuv420p,geq=lum='20+N':cb=128:cr=128" -frames:v 180 \
  -c:v libx264 -g 60 -keyint_min 60 -sc_threshold 0 -bf 3 -b_strategy 0 -crf 12 -x264-params open-gop=1 -an core-open-gop.mp4
ffmpeg -nostdin -i core-b-frames.mp4 -c copy core-b-frames.mkv
ffmpeg -nostdin -i core-b-frames.mp4 -c copy core-b-frames.ts
ffmpeg -nostdin -f lavfi -i "nullsrc=s=640x360:r=30,format=yuv420p,geq=lum='20+N':cb=128:cr=128" -frames:v 180 \
  -c:v libx264 -g 60 -keyint_min 60 -sc_threshold 0 -crf 18 -an core-b-frames-360p.mp4
```

`core-mpeg2.ts` has the same grays in MPEG-2. The FFmpeg in the app does not
mark the keyframes of such a file.

```sh
ffmpeg -nostdin -f lavfi -i "nullsrc=s=64x48:r=30,format=yuv420p,geq=lum='20+N':cb=128:cr=128" -frames:v 180 \
  -c:v mpeg2video -g 60 -sc_threshold 0 -bf 2 -q:v 2 -an core-mpeg2.ts
```

`core-10-bit.mp4` has 60 frames of 10-bit AV1, which FFmpeg decodes in software
on every Mac. Frame n has the luma 40 + 2n, in 8-bit terms, and a constant tint.

```sh
ffmpeg -nostdin -f lavfi -i "nullsrc=s=64x64:r=30,format=yuv420p,geq=lum='40+2*N':cb=100:cr=160" -frames:v 60 \
  -pix_fmt yuv420p10le -c:v libsvtav1 -preset 8 -crf 10 -an core-10-bit.mp4
```

`core-alpha.mov` has 6 half transparent white frames in HEVC with an alpha
layer.

```sh
ffmpeg -nostdin -f lavfi -i color=c=white@0.5:size=128x128:rate=30,format=bgra -frames:v 6 \
  -c:v hevc_videotoolbox -alpha_quality 0.8 -tag:v hvc1 -b:v 200k \
  -colorspace bt709 -color_primaries bt709 -color_trc bt709 core-alpha.mov
```

`core-hap.mov` has 30 frames of Hap Alpha, 62 x 34, so the last blocks are cut. Frame n is one half
transparent color, red 8n and green 255 - 8n. FFmpeg writes HAP only when it is built with Snappy, so a
script makes the file. `core-hap-edited.mov` is the same with an edit list that keeps frames 3 to 12 and
18 to 27, and starts both parts in the middle of the frame before:

```sh
python3 Tests/Scripts/make-hap-fixture.py Tests/Fixtures/core-hap.mov
python3 Tests/Scripts/make-hap-fixture.py Tests/Fixtures/core-hap-edited.mov edited
```
