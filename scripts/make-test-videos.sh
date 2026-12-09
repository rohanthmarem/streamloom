#!/usr/bin/env bash
set -euo pipefail

out_dir="${1:-$(cd "$(dirname "$0")/.." && pwd)/.build/test-videos}"
mkdir -p "$out_dir"

make_video() {
  local name="$1" fps="$2" bitrate="$3"
  local size="960x540"
  local cut=4
  local total=8
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=${size}:rate=${fps}:duration=${cut}" \
    -f lavfi -i "gradients=size=${size}:rate=${fps}:duration=$((total - cut)):speed=0.015:c0=0x0a1a3a:c1=0x6fa8dc:c2=0x1b2b1b:c3=0xf4c7a1:nb_colors=4" \
    -filter_complex "\
[0:v]format=yuv420p,drawbox=x=40:y=360:w=220:h=140:color=0xC68642@1:t=fill,drawbox=x=300:y=380:w=180:h=120:color=0xE0AC69@1:t=fill,drawbox=x=520:y=400:w=400:h=120:color=0x2E7D32@1:t=fill[a];\
[1:v]format=yuv420p,drawbox=x='mod(t*220,760)':y=300:w=200:h=120:color=0xF1C27D@1:t=fill,drawbox=x=0:y=420:w=960:h=120:color=0x3A7D2C@1:t=fill[b];\
[a][b]concat=n=2:v=1:a=0,drawbox=x=24:y=20:w=210:h=48:color=0x101010@1:t=fill,drawbox=x=30:y=26:w=90:h=36:color=0xD32F2F@1:t=fill,drawbox=x=130:y=26:w=98:h=36:color=0xFFFFFF@1:t=fill,format=yuv420p[v]" \
    -map "[v]" -c:v libx264 -preset veryfast -b:v "${bitrate}" -maxrate "${bitrate}" -bufsize "$(( ${bitrate%k} / 2 ))k" \
    -x264-params "keyint=$((fps * 2)):scenecut=0" -colorspace bt709 -color_primaries bt709 -color_trc bt709 \
    -movflags +faststart "$out_dir/${name}.mp4"
  echo "$out_dir/${name}.mp4"
}

make_video stream-30fps 30 450k
make_video sports-60fps 60 700k
make_video movie-24fps 24 350k
