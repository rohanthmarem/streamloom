# StreamLoom

StreamLoom is a real-time macOS video stream upscaling, frame interpolation, and colour/EDR enhancement tool for Twitch and any other web or app video. It consists of a native Swift 6 + Metal + VideoToolbox menu bar app and a small Chromium MV3 companion extension.

## Requirements

- macOS 27 on Apple Silicon (built and tested on an M5 MacBook Pro with a 120 Hz Liquid Retina XDR display).
- Xcode with the macOS 27.2 SDK and Swift 6.4.
- Node 22+ for the extension tests.
- `ffmpeg` (Homebrew) to generate the synthetic test videos.
- Chromium-based browser (Chrome, Edge, Brave, Arc, Vivaldi, Opera, or Chromium) minimum Chrome 116 for the companion extension.
- No Metal offline toolchain is needed: shaders are embedded and compiled at launch, and a test fails if the compiler reports any diagnostic.

## Quick start

1. Build the `.app` bundle and open it. Using a bundle gives macOS a stable identity for the Screen Recording permission; running the bare binary from Terminal causes macOS to attribute the permission to Terminal instead.

```sh
scripts/make-app-bundle.sh
open .build/StreamLoom.app
```

   `scripts/make-app-bundle.sh` creates `.build/StreamLoom.app` (ad-hoc signed, `LSUIElement` menu bar app, bundle ID `dev.streamloom.app`). You can also build all targets directly with:

```sh
swift build -c release
```

   or with `xcodebuild`:

```sh
xcodebuild -scheme StreamLoom-Package -destination 'platform=macOS,arch=arm64' build
```

   Compiler warnings are treated as errors in every target (`-warnings-as-errors`).

2. Grant Screen Recording permission. The first time you pick a mode, macOS prompts for permission; alternatively, click **Grant Screen Recording permission…** in the menu bar popover. Enable StreamLoom in **System Settings › Privacy & Security › Screen & System Audio Recording**, then relaunch the app.

3. Load the unpacked extension in Chrome, Edge, Brave, Arc, Vivaldi, Opera, or Chromium (minimum Chrome 116):
   - Open `chrome://extensions`.
   - Turn on **Developer mode**.
   - Click **Load unpacked** and select the `extension` folder.
   - The extension requests no permissions; its content script runs on all sites and all frames (including cross-origin iframes) to locate the active video element. Its popup shows connection status, the current mode, and the tracked video size.

4. Pick a mode from the menu bar popover or with a global hotkey.

## Hotkeys

Hotkeys are registered with Carbon `RegisterEventHotKey`, so they work globally without Accessibility permission.

| Mode | Hotkey |
| --- | --- |
| Regular | `⌥⌘1` |
| Sports | `⌥⌘2` |
| Movie | `⌥⌘3` |
| Off | `⌥⌘0` |

## Modes and defaults

| Mode | Deblock | Deband | Temporal denoise | Scaling & interpolation | Vibrance | Skin protection | EDR peak (threshold) | CAS | Grain |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Regular | 0.5 | 0.5 | 0.10 | ML super-res, 30→60 fps with HUD protection (toggle for 120 fps) | +12% | 0.85 | 1.35× (0.78) | 0.30 | 0.04 |
| Sports | 0.7 | 0.35 | Off | ML super-res + interpolation to 120 fps (60→120, 30→120, 24→120) with strict scene-cut bypass and scorebug lock | +20% (with turf rolloff) | 0.80 | 1.75× (0.72) | 0.45 | 0.02 |
| Movie | 0.5 | 0.9 | 0.22 | ML super-res, 24 fps with exact 5:5 cadence on 120 Hz, no interpolation by default; optional Cinema De-Judder toggle (40% interpolation) | +8% | 0.95 | 1.85× specular-only (0.80) | 0.18 | 0.11 |
| Off | — | — | — | Stops capture and hides the overlay | — | — | — | — | — |

- Movie mode also applies shadow recovery at 0.18.
- You can fine-tune any slider per mode in the popover. Settings persist across launches, and **Reset mode defaults** restores the built-in values.

## Using it without the extension

Open the menu bar popover and select **Target**:

- **Window**: pick any window of any app (for example Safari, Firefox, or IINA).
- **Region…**: drag a rectangle on screen (`Esc` cancels).
- **Auto**: returns to extension lock-on.

## How it works

The companion extension locates the active `<video>` element (largest visible, playing, and audible wins; open shadow roots and iframes are searched, and child frames relay their rect to the parent, which adds the iframe offset). It tracks bounds with `ResizeObserver`, `scroll`, `resize`, `fullscreenchange`, and media events, and sends the letterbox-free picture rect, viewport metrics, `devicePixelRatio`, fullscreen state, and `videoWidth`/`videoHeight` to `ws://127.0.0.1:47821`. It never reads pixels.

The app's bridge server listens on `127.0.0.1` only and rejects WebSocket handshakes whose `Origin` is a web page (`http`/`https`); only extension origins or no origin are accepted. The app matches the browser window, captures only that window with ScreenCaptureKit (`SCContentFilter` `desktopIndependentWindow`, cropped with `sourceRect` to the video, at the video's native resolution when displayed larger), and renders the result into a borderless click-through `NSPanel` placed over the video. The panel sets `sharingType` to `.none` so it is never captured back. Its `CAMetalLayer` uses `rgba16Float`, extended linear Display P3, and EDR enabled, driven by `CAMetalDisplayLink` (48–120 Hz, preferred 120).

The 16-bit float linear processing pipeline runs in six stages:

1. **Cadence analyzer**: A Metal kernel downsamples luma to 64×36, and CPU logic compares it with the previous thumbnail (mean/maximum cell difference, 8×6 block change fraction, and 16-bin histogram distance). Pixel-identical repeats from the browser compositor are dropped, true source fps is recovered and snapped to 24/25/30/48/50/60/90/100/120, hard cuts are detected (histogram jump or motion-energy spike relative to recent motion; fast pans are not cuts), and a static-region mask (low temporal variance) protects HUDs and scorebugs.
2. **Artifact repair**: Adaptive deblocking across 8×8 boundaries with stronger handling on 16×16 macroblock edges (applied only where the step is small relative to local activity so real edges are preserved), followed by randomized-radius debanding with triangular dither before upscaling. Optional VideoToolbox temporal noise filtering (`VTTemporalNoiseFilterConfiguration`, previous frames only, zero future frames, discontinuity on cuts) is gated by mode strength; Metal writes its lossless-compressed YUV input directly.
3. **ML scaling and interpolation**: `VTLowLatencySuperResolutionScalerConfiguration` picks the smallest supported factor (queried via `supportedScaleFactors(frameWidth:frameHeight:)` and `maximumPixelCount`) that reaches the overlay size. On the M5, it supports sources up to 1280 pixels wide (1.5×/2× for 960×540, 1.5× for 1280×720); larger sources (1080p and up) automatically fall back to MetalFX spatial upscaling, with the reason shown in telemetry. `VTLowLatencyFrameInterpolationConfiguration` generates in-between frames; for large outputs it interpolates at source resolution and MetalFX-scales those frames. Scene cuts skip interpolation, and static-mask regions are blended from the real frame to prevent HUD warping. All VideoToolbox sessions start off the main thread and are encoded into the same Metal command buffer as the shaders. Because VideoToolbox stages run off the GPU, the pipeline keeps two frames in flight on two Metal command queues with separate intermediate textures and a shared event so one frame's shader work overlaps the previous frame's VideoToolbox work. A chroma guard falls back to the source colour wherever ML super-resolution drifts by more than a few code values on extreme gamut-edge primaries.
4. **Colour science**: Converts Rec.709/sRGB to linear Display P3 and OKLab/OKLCh. Applies non-linear vibrance (muted colours gain more than saturated ones), a smooth skin-tone protection mask (OKLCh hue core around 32°–72° with soft edges, plus chroma and lightness gates), turf/green rolloff that limits only the boost without desaturating below the source, shadow recovery that keeps black at black, bounded micro-contrast, and gamut fitting. Conservative inverse tone mapping uses live `NSScreen.maximumExtendedDynamicRangeColorComponentValue`: luminance below the mode threshold is untouched, diffuse white (0.90) and skin stay at or below 1.0, and highlights above the threshold rise smoothly toward the mode's peak (capped by display headroom).
5. **Finishing**: FidelityFX-style contrast-adaptive sharpening clamped to the local min/max (preventing halos), followed by luminance-weighted film grain from smooth value noise whose seed changes only on new source frames (temporally coherent, strongest in shadows and midtones).
6. **Presentation**: A vsync-counting presenter assigns each output frame an exact number of refreshes (5 per frame for 24 fps on 120 Hz, 2 for 60 fps, 1 for 120 fps) and repeats the last frame when starved.

## Diagnostics

- **Telemetry**: Toggle telemetry in the menu bar popover, or enable the movable compact floating HUD (mode buttons + telemetry, never captured). Telemetry reports source → output resolution, detected source fps → output fps, GPU ms per output frame and latency, active scaler (`VTFrameProcessor` SR / MetalFX / bilinear), interpolation backend, live EDR headroom, and any fallback reason. If GPU time stays over 7.5 ms per frame, the performance governor steps down 120→60 fps, then to source rate, then to MetalFX scaling, and recovers when load drops.
- **Before/after wipe**: Toggle the split-screen wipe and adjust its position slider in the popover. It is rendered in the Metal finish shader with a divider line, with the untouched source on the left.
- **Smoke test**: Run a quick self-check without screen capture:

```sh
.build/release/StreamLoom --smoke-test 3
```

  This shows the overlay, feeds synthetic frames through the real pipeline, prints a `SMOKE` line (bridge port, hotkeys registered, overlay click-through/excluded from capture/EDR layer, presented frame count, backends), and exits `0` on `SMOKE PASS`.

## Verification

Run the full verification suite (debug and release builds with warnings as errors, Swift tests, extension tests, synthetic video generation if missing, benchmarks for all three modes, and the app smoke test):

```sh
scripts/verify.sh
```

Set `XCODEBUILD=1` to also run `xcodebuild`.

### Swift tests

```sh
swift test
```

Runs 58 Swift Testing tests covering OKLab round trip (CPU and GPU), published OKLab reference values, skin mask selection and per-mode vibrance attenuation, turf rolloff, shadow recovery, inverse tone mapping (diffuse white/skin ≤ 1.0, headroom cap, monotonic), gamut, GPU-vs-Swift grading agreement, shader compilation with no diagnostics, duplicate/scene-cut/fps detection on synthetic 24/25/30/60 fps sequences captured at 60/100/120 Hz with exact expected counts, jitter tolerance, fast pans, HUD mask, interpolation plans and 5:5 cadence, 23.976 phase locking, performance governor, backend selection and MetalFX fallback with mock and live VideoToolbox capabilities, live VT session start, full pipeline producing EDR output, colour fidelity through VT super-resolution, the before/after wipe, frame presenter vsync counts, overlapped-vs-serial bit-exact equivalence (with HUD protection off; with it on, the HUD mask is one frame older in overlapped mode), bridge protocol decoding, geometry (zoom, iframes, fullscreen, capture size), and WebSocket round trip and origin rejection.

### Extension tests

Build the CLI first, then run the 26 Node tests in `extension/`:

```sh
swift build
cd extension && npm test
```

These cover manifest MV3 validation (no permissions, all files exist, description length), `node --check` on every script, a check that no pixel-reading APIs (`canvas`/`VideoFrame`) are used, shared logic unit tests, a simulated DOM run of `content.js` (geometry, letterboxing, scroll clipping, cross-origin iframe relay, hidden-tab video-lost, throttling), and integration tests that start `streamloom-cli serve` and communicate over a real WebSocket.

### Benchmark

Generate the three 960×540 low-bitrate H.264 test clips (30 fps `stream`, 60 fps `sports`, 24 fps `movie`, each with a hard scene cut at 4 s, a static scorebug, and skin-tone and turf patches):

```sh
scripts/make-test-videos.sh
```

Run `streamloom-cli bench` across all three modes:

```sh
scripts/bench-all.sh
```

This writes before/after/wipe/interpolated PNGs and a JSON report to `.build/bench` and prints `RESULT PASS` or `RESULT FAIL`. It checks detected source fps, exact Movie cadence with zero interpolated frames, that interpolation produced frames, no negative output, and throughput under 8 ms per output frame. Throughput is measured with two frames in flight, best of 3 timed passes (median is also reported), with PNG export done in a separate untimed pass.

Each mode's report also records pre-run GPU utilization from other processes (`IOAccelerator` `"Device Utilization %"`) and system load average, because the development machine was shared with other heavy GPU work:

- Final `scripts/verify.sh` run on M5 (`VERIFY PASS`) with the GPU already 55–61% busy from other processes:
  - Regular: 4.03 ms per output frame (median 4.04 ms)
  - Sports: 4.19 ms per output frame (median 4.35 ms)
  - Movie: 4.73 ms per output frame (median 5.64 ms)
- Under heavier outside load (GPU 75–90% busy): Regular 5.46 ms, Sports 5.93 ms, Movie 4.70 ms. Before the two-queue overlap was added, that load pushed some modes past 8 ms.

### Stage costs

Measured with `streamloom-cli kernels` at 960×540 → 1920×1080 (GPU time for shaders, wall-clock time for VideoToolbox):

- Deblock (960×540): 0.04–0.08 ms
- Deband (960×540): 0.05–0.09 ms
- Grade (1920×1080): 0.5–0.9 ms
- Finish (1920×1080): 0.23–0.47 ms
- VideoToolbox super-resolution: ~1.5 ms
- VideoToolbox frame interpolation: ~2.3–2.6 ms
- VideoToolbox temporal denoise: ~2.4–2.6 ms

## CLI reference

The CLI binary is built at `.build/release/streamloom-cli` (or `.build/debug/streamloom-cli`). Subcommands:

- `bench`: offline benchmark and verifier. Example:

```sh
.build/release/streamloom-cli bench --input clip.mp4 --mode all --scale 2 --browser-hz 60 --expect-fps 24 --override "vibrance=0.3,grain=0" --fi-domain source --repeat 5 --budget-ms 8 --headroom 4
```

  `--browser-hz` simulates a browser compositor re-presenting frames at that rate so duplicate stripping can be exercised.
- `caps`: prints VideoToolbox/MetalFX capabilities and backend choices.
- `kernels`: times each shader stage on the GPU and each VideoToolbox stage by wall clock at 960×540 → 1920×1080.
- `serve`: runs the WebSocket bridge server alone (used by the extension integration tests).

## Troubleshooting

- **Overlay is black or shows "Capture failed"**: Screen Recording permission is missing or was granted to a different binary. Use `.build/StreamLoom.app` and relaunch after granting permission.
- **Black screen on Netflix, Disney+, Prime Video, or similar**: DRM-protected players in Chrome and Safari are blacked out by macOS in any screen capture. Twitch, YouTube, and most smaller sites are not affected.
- **Extension shows "disconnected"**: The app is not running or port 47821 is already in use. The extension retries with backoff from 0.5 s up to 15 s.
- **Overlay is misaligned**: Browser page zoom and window chrome are accounted for, but a vertical tab strip or side panel can shift the content area; use Window or Region targeting if needed. The video rect updates on scroll and resize; moving the window re-resolves within about a second.
- **1080p or larger sources use MetalFX instead of ML super-resolution**: This is a VideoToolbox limit on this hardware (up to 1280 pixels wide on M5). Telemetry shows the fallback reason.
- **Highlights are not brighter**: EDR headroom is live and equals `1.0` when the display has no headroom (such as on an external SDR monitor, in Low Power Mode, or when the screen is locked), in which case StreamLoom keeps output within SDR.
- **Audio is slightly ahead of picture**: The overlay is a few frames behind the browser's own picture because it displays processed frames; the pipeline keeps at most two frames in flight.
- **"Resolved compile flags" lines on stderr**: Printed by Apple's frameworks and harmless.

## Known limits

- The live overlay path (capture → overlay at 120 Hz with real EDR headroom) could not be watched end to end during development because the machine's screen was locked. The smoke test confirmed that the overlay, EDR layer, bridge, and pipeline run, and the presenter's cadence logic is covered by tests.

## Project layout

- `Sources/StreamLoomCore`: Engine library (modes, colour science, cadence analyzer, interpolation planner, backend selection, VideoToolbox engines, Metal pipeline, embedded shaders, WebSocket bridge server, frame presenter).
- `Sources/StreamLoom`: Menu bar app (status item popover, compact floating HUD, click-through EDR overlay, ScreenCaptureKit capture, global hotkeys, window/region picker).
- `Sources/streamloom-cli`: CLI tool (`bench`, `caps`, `kernels`, `serve`).
- `Tests/StreamLoomCoreTests`: Swift Testing suites.
- `extension/`: Companion MV3 extension (`manifest.json`, `background.js`, `content.js`, `lib/streamloom-core.js`, popup) and Node tests in `extension/tests`.
- `scripts/`: `make-test-videos.sh`, `bench-all.sh`, `make-app-bundle.sh`, `verify.sh`.
