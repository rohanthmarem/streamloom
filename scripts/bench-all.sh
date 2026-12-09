#!/usr/bin/env bash
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
videos="${VIDEOS:-$root/.build/test-videos}"
out="${OUT:-$root/.build/bench}"
cli="${CLI:-$root/.build/release/streamloom-cli}"
mkdir -p "$out"
[ -f "$videos/stream-30fps.mp4" ] || "$root/scripts/make-test-videos.sh" "$videos" >/dev/null
status=0
run() {
  local video="$1" mode="$2" fps="$3"; shift 3
  "$cli" bench --input "$videos/$video.mp4" --mode "$mode" --out "$out" --frames 400 --expect-fps "$fps" "$@" > "$out/$mode.log" 2> "$out/$mode.stderr.log" || status=1
  grep -v -E '^(report|RESULT)' "$out/$mode.log"
  grep -E '^RESULT' "$out/$mode.log" | sed "s/^/$mode: /"
}
run stream-30fps regular 30 "$@"
run sports-60fps sports 60 "$@"
run movie-24fps movie 24 "$@"
exit $status
