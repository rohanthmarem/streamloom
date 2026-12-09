import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const coreSource = readFileSync(join(root, "lib/streamloom-core.js"), "utf8");
const contentSource = readFileSync(join(root, "content.js"), "utf8");

function fakeVideo(rect, overrides = {}) {
  const listeners = {};
  return {
    tagName: "VIDEO",
    isConnected: true,
    paused: false,
    ended: false,
    muted: false,
    volume: 1,
    readyState: 4,
    videoWidth: 1920,
    videoHeight: 1080,
    style: { objectFit: "contain" },
    getBoundingClientRect: () => ({ ...rect }),
    addEventListener: (name, handler) => { (listeners[name] ??= []).push(handler); },
    ...overrides
  };
}

function makeFrame({ videos = [], iframes = [], parent = null, inner = [1280, 720], screen = [100, 60], dpr = 2, clock = { t: 1000 } }) {
  const sent = [];
  const posted = [];
  const windowListeners = {};
  const rafQueue = [];
  const document = {
    visibilityState: "visible",
    fullscreenElement: null,
    title: "Synthetic stream",
    documentElement: {},
    querySelectorAll: (selector) => {
      if (selector === "video") return videos;
      if (selector === "iframe, frame") return iframes;
      return [];
    },
    addEventListener: () => {}
  };
  const window = {
    innerWidth: inner[0],
    innerHeight: inner[1],
    outerWidth: inner[0],
    outerHeight: inner[1] + 88,
    screenX: screen[0],
    screenY: screen[1],
    devicePixelRatio: dpr,
    addEventListener: (name, handler) => { (windowListeners[name] ??= []).push(handler); },
    postMessage: (data) => posted.push(data)
  };
  window.top = parent ? parent.window.top : window;
  window.parent = parent ? parent.window : window;
  const context = {
    window,
    document,
    location: { href: "https://obscure-streams.example/watch" },
    performance: { now: () => clock.t },
    requestAnimationFrame: (callback) => rafQueue.push(callback),
    setInterval: () => 0,
    getComputedStyle: (element) => element.computedStyle ?? element.style ?? {},
    ResizeObserver: class { observe() {} },
    MutationObserver: class { observe() {} },
    chrome: { runtime: { sendMessage: (message) => { sent.push(JSON.parse(JSON.stringify(message))); return Promise.resolve(); } } },
    Math,
    Date,
    JSON,
    Array,
    Object,
    Map,
    WeakMap,
    WeakSet,
    Number,
    String,
    Boolean,
    parseFloat
  };
  context.globalThis = context;
  Object.assign(window, { __proto__: null });
  vm.createContext(context);
  vm.runInContext(coreSource, context);
  vm.runInContext(contentSource, context);
  const flush = () => {
    while (rafQueue.length) rafQueue.shift()();
  };
  const dispatchMessage = (data, source) => {
    for (const handler of windowListeners.message ?? []) handler({ data, source });
  };
  const trigger = (name) => {
    for (const handler of windowListeners[name] ?? []) handler({});
  };
  return { window, document, sent, posted, flush, dispatchMessage, trigger, clock };
}

test("top frame reports the playing video's screen geometry", () => {
  const frame = makeFrame({ videos: [fakeVideo({ x: 40, y: 80, width: 960, height: 540 })] });
  frame.flush();
  const message = frame.sent.find((entry) => entry.type === "video");
  assert.ok(message, "a video message was sent");
  assert.deepEqual(message.rect, { x: 40, y: 80, width: 960, height: 540 });
  assert.equal(message.videoWidth, 1920);
  assert.equal(message.dpr, 2);
  assert.equal(message.viewport.innerHeight, 720);
  assert.equal(message.viewport.screenX, 100);
  assert.equal(message.inIframe, false);
  assert.equal(message.pageUrl, "https://obscure-streams.example/watch");
});

test("letterboxed players report only the picture area", () => {
  const frame = makeFrame({ videos: [fakeVideo({ x: 0, y: 0, width: 1280, height: 1000 })], inner: [1280, 1100] });
  frame.flush();
  const message = frame.sent.find((entry) => entry.type === "video");
  assert.equal(message.rect.width, 1280);
  assert.equal(message.rect.height, 720);
  assert.equal(message.rect.y, 140);
});

test("videos partly scrolled out of view are clipped to the visible area", () => {
  const frame = makeFrame({ videos: [fakeVideo({ x: 0, y: -200, width: 1280, height: 720 })] });
  frame.flush();
  const message = frame.sent.find((entry) => entry.type === "video");
  assert.deepEqual(message.rect, { x: 0, y: 0, width: 1280, height: 520 });
});

test("videos inside cross-origin iframes are relayed to the top frame with offsets", () => {
  const top = makeFrame({ videos: [] });
  const iframeElement = { computedStyle: { borderLeftWidth: "1px", borderTopWidth: "1px", paddingLeft: "0px", paddingTop: "0px" }, getBoundingClientRect: () => ({ x: 200, y: 150, width: 800, height: 450 }) };
  const child = makeFrame({ videos: [fakeVideo({ x: 0, y: 0, width: 800, height: 450 })], parent: top, inner: [800, 450] });
  iframeElement.contentWindow = child.window;
  top.document.querySelectorAll = (selector) => (selector === "iframe, frame" ? [iframeElement] : []);
  child.flush();
  assert.equal(child.sent.length, 0, "iframes never talk to the extension directly");
  const relay = top.posted.length ? top.posted : child.posted;
  const payload = relay.find((entry) => entry.__streamloom_frame_rect__);
  assert.ok(payload, "child posted its candidate to the parent");
  top.dispatchMessage(payload, child.window);
  top.flush();
  const message = top.sent.find((entry) => entry.type === "video");
  assert.ok(message, "top frame forwarded the iframe video");
  assert.deepEqual(message.rect, { x: 201, y: 151, width: 800, height: 450 });
  assert.equal(message.inIframe, true);
});

test("hidden tabs stop reporting and send video-lost after a grace period", () => {
  const frame = makeFrame({ videos: [fakeVideo({ x: 0, y: 0, width: 640, height: 360 })] });
  frame.flush();
  const video = frame.sent.find((entry) => entry.type === "video");
  assert.ok(video);
  frame.document.visibilityState = "hidden";
  frame.clock.t += 100;
  frame.trigger("visibilitychange");
  frame.flush();
  assert.equal(frame.sent.filter((entry) => entry.type === "video-lost").length, 0);
  frame.clock.t += 2000;
  frame.trigger("scroll");
  frame.flush();
  const lost = frame.sent.filter((entry) => entry.type === "video-lost");
  assert.equal(lost.length, 1);
  assert.equal(lost[0].videoId, video.videoId);
});

test("unchanged geometry is throttled to a one-second keepalive", () => {
  const frame = makeFrame({ videos: [fakeVideo({ x: 0, y: 0, width: 640, height: 360 })] });
  frame.flush();
  frame.clock.t += 200;
  frame.trigger("scroll");
  frame.flush();
  assert.equal(frame.sent.length, 1);
  frame.clock.t += 1000;
  frame.trigger("scroll");
  frame.flush();
  assert.equal(frame.sent.length, 2);
});
