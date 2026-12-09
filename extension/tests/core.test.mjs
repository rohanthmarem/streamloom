import { test } from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const core = require("../lib/streamloom-core.js");
const viewport = { width: 1280, height: 720 };

const candidate = (overrides) => ({
  rect: { x: 0, y: 0, width: 640, height: 360 },
  paused: false,
  ended: false,
  muted: false,
  readyState: 4,
  videoWidth: 1920,
  videoHeight: 1080,
  ...overrides
});

test("prefers the large playing video over previews and ads", () => {
  const candidates = [
    candidate({ rect: { x: 0, y: 0, width: 320, height: 180 }, muted: true }),
    candidate({ rect: { x: 0, y: 0, width: 1280, height: 720 } }),
    candidate({ rect: { x: 0, y: 0, width: 1280, height: 720 }, paused: true })
  ];
  assert.equal(core.pickActiveVideo(candidates, viewport), 1);
});

test("ignores offscreen, tiny and not-yet-loaded videos", () => {
  assert.equal(core.pickActiveVideo([candidate({ rect: { x: 2000, y: 0, width: 640, height: 360 } })], viewport), -1);
  assert.equal(core.pickActiveVideo([candidate({ rect: { x: 0, y: 0, width: 40, height: 30 } })], viewport), -1);
  assert.equal(core.pickActiveVideo([candidate({ readyState: 1 })], viewport), -1);
  assert.equal(core.pickActiveVideo([candidate({ videoWidth: 0 })], viewport), -1);
});

test("letterboxed content rect matches the video aspect ratio", () => {
  const rect = core.contentRectForVideo({ x: 0, y: 0, width: 1000, height: 1000 }, 1920, 1080, "contain");
  assert.ok(Math.abs(rect.width - 1000) < 1e-9);
  assert.ok(Math.abs(rect.height - 562.5) < 1e-9);
  assert.ok(Math.abs(rect.y - 218.75) < 1e-9);
  assert.deepEqual(core.contentRectForVideo({ x: 1, y: 2, width: 3, height: 4 }, 1920, 1080, "fill"), { x: 1, y: 2, width: 3, height: 4 });
});

test("iframe offsets include border and padding", () => {
  const offset = core.iframeContentOffset({ x: 100, y: 50 }, { borderLeftWidth: "2px", borderTopWidth: "3px", paddingLeft: "4px", paddingTop: "5px" });
  assert.deepEqual(offset, { x: 106, y: 58 });
  assert.deepEqual(core.offsetRect({ x: 10, y: 10, width: 5, height: 5 }, offset), { x: 116, y: 68, width: 5, height: 5 });
});

test("clips rects to the viewport", () => {
  assert.deepEqual(core.clipToViewport({ x: -10, y: 700, width: 100, height: 100 }, viewport), { x: 0, y: 700, width: 90, height: 20 });
});

test("built messages satisfy the app's schema", () => {
  const message = core.buildVideoMessage({
    videoId: "abc-1",
    pageUrl: "https://example.tv/live",
    title: "Live",
    playing: true,
    fullscreen: false,
    rect: { x: 10.123, y: 20.456, width: 640.5, height: 360.25 },
    viewport: { screenX: 0, screenY: 25, outerWidth: 1280, outerHeight: 800, innerWidth: 1280, innerHeight: 720 },
    dpr: 2,
    videoWidth: 1920,
    videoHeight: 1080,
    inIframe: false,
    now: 1
  });
  assert.deepEqual(core.validateVideoMessage(message), []);
  assert.deepEqual(message.rect, { x: 10.12, y: 20.46, width: 640.5, height: 360.25 });
  assert.equal(message.v, core.PROTOCOL_VERSION);
});

test("schema validation reports bad payloads", () => {
  const errors = core.validateVideoMessage({ v: 2, type: "video", rect: { x: 0, y: 0, width: 0, height: NaN }, viewport: {}, dpr: 0 });
  assert.ok(errors.length >= 5);
});

test("reconnect backoff grows and caps", () => {
  assert.equal(core.BridgeClient.backoffDelay(0), 500);
  assert.equal(core.BridgeClient.backoffDelay(3), 4000);
  assert.equal(core.BridgeClient.backoffDelay(20), 15000);
});

test("client queues the latest message per video while disconnected", () => {
  const client = new core.BridgeClient({ WebSocketImpl: class {}, setTimeout: () => 0, clearTimeout: () => {} });
  client.send({ type: "video", videoId: "a", n: 1 });
  client.send({ type: "video", videoId: "a", n: 2 });
  client.send({ type: "ping" });
  assert.equal(client.queue.length, 1);
  assert.equal(client.queue[0].n, 2);
});
