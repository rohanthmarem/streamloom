#!/usr/bin/env bash
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
failures=()
step() {
  local name="$1"; shift
  echo "==> $name"
  if "$@"; then echo "    ok: $name"; else echo "    FAILED: $name"; failures+=("$name"); fi
}
step "swift build (debug, warnings are errors)" swift build
step "swift build (release, warnings are errors)" swift build -c release
step "swift test" swift test
step "extension tests (manifest, syntax, DOM simulation, WebSocket integration)" bash -c "cd extension && npm test"
step "test videos" bash -c "[ -f .build/test-videos/stream-30fps.mp4 ] || scripts/make-test-videos.sh"
step "benchmark/verifier (Regular, Sports, Movie)" scripts/bench-all.sh
step "menu bar app smoke test" bash -c ".build/release/StreamLoom --smoke-test 3 2>/dev/null | tee /dev/stderr | grep -q 'SMOKE PASS'"
if [ "${XCODEBUILD:-0}" = "1" ]; then
  step "xcodebuild" bash -c "xcodebuild -scheme StreamLoom-Package -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build -quiet"
fi
if [ ${#failures[@]} -eq 0 ]; then
  echo "VERIFY PASS"
else
  printf 'VERIFY FAIL: %s\n' "${failures[@]}"
  exit 1
fi
