import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { once } from "node:events";

const require = createRequire(import.meta.url);
const core = require("../lib/streamloom-core.js");
const repo = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const candidates = [process.env.STREAMLOOM_CLI, join(repo, ".build/debug/streamloom-cli"), join(repo, ".build/release/streamloom-cli")].filter(Boolean);
const cli = candidates.find((path) => existsSync(path));

let server;
let port;
const lines = [];

function waitForLine(prefix, timeoutMs = 5000) {
  const existing = lines.find((line) => line.startsWith(prefix));
  if (existing) return Promise.resolve(existing);
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`timed out waiting for ${prefix}; saw:\n${lines.join("\n")}`)), timeoutMs);
    const onData = () => {
      const line = lines.find((entry) => entry.startsWith(prefix));
      if (line) {
        clearTimeout(timer);
        server.stdout.off("data", onData);
        resolve(line);
      }
    };
    server.stdout.on("data", onData);
  });
}

before(async () => {
  assert.ok(cli, "build the app first: swift build (looked for streamloom-cli in .build/debug and .build/release)");
  server = spawn(cli, ["serve", "--port", "0"], { stdio: ["ignore", "pipe", "pipe"] });
  let buffer = "";
  server.stdout.on("data", (chunk) => {
    buffer += chunk.toString();
    const parts = buffer.split("\n");
    buffer = parts.pop();
    lines.push(...parts);
  });
  const listening = await waitForLine("LISTENING ");
  port = Number(listening.split(" ")[1]);
  assert.ok(port > 0);
});

after(async () => {
  if (server && server.exitCode === null) {
    server.kill("SIGTERM");
    await once(server, "exit");
  }
});

function connect(onMessage) {
  return new Promise((resolve, reject) => {
    const client = new core.BridgeClient({
      url: `ws://127.0.0.1:${port}`,
      WebSocketImpl: WebSocket,
      hello: core.buildHelloMessage("1.0.0", "node-test"),
      onMessage,
      heartbeatMs: 60000,
      onState: (state) => {
        if (state === "connected") resolve(client);
        if (state === "disconnected") reject(new Error("disconnected"));
      }
    });
    client.start();
  });
}

test("extension client handshakes and streams video geometry to the app", async () => {
  const replies = [];
  const client = await connect((reply) => replies.push(reply));
  const message = core.buildVideoMessage({
    videoId: "tab7-1",
    pageUrl: "https://www.twitch.tv/somechannel",
    title: "Live",
    playing: true,
    fullscreen: false,
    rect: { x: 12.5, y: 140, width: 1280, height: 720 },
    viewport: { screenX: 0, screenY: 38, outerWidth: 1512, outerHeight: 944, innerWidth: 1512, innerHeight: 856 },
    dpr: 2,
    videoWidth: 1920,
    videoHeight: 1080,
    inIframe: true,
    now: Date.now()
  });
  assert.deepEqual(core.validateVideoMessage(message), []);
  client.send({ ...message, tabId: 7 });
  const videoLine = await waitForLine("VIDEO ");
  const decoded = JSON.parse(videoLine.slice("VIDEO ".length));
  assert.deepEqual(decoded.rect, { x: 12.5, y: 140, width: 1280, height: 720 });
  assert.equal(decoded.videoWidth, 1920);
  assert.equal(decoded.tabId, 7);
  assert.equal(decoded.inIframe, true);
  assert.equal(decoded.viewport.innerHeight, 856);
  const hello = JSON.parse((await waitForLine("HELLO ")).slice("HELLO ".length));
  assert.equal(hello.client, "streamloom-extension");
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.ok(replies.some((reply) => reply.type === "welcome" && reply.app === "StreamLoom"));
  assert.ok(replies.some((reply) => reply.type === "ack" && reply.videoId === "tab7-1"));

  client.send(core.buildLostMessage("tab7-1"));
  const lost = JSON.parse((await waitForLine("LOST ")).slice("LOST ".length));
  assert.equal(lost.videoId, "tab7-1");
  client.stop();
});

test("app rejects malformed payloads with an error reply", async () => {
  const replies = [];
  const client = await connect((reply) => replies.push(reply));
  client.send({ v: 1, type: "video", videoId: "broken", rect: { x: 0, y: 0, width: -5, height: 10 } });
  await waitForLine("INVALID ");
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.ok(replies.some((reply) => reply.type === "error" && reply.accepted === false));
  client.stop();
});

test("heartbeat pings receive pongs", async () => {
  const replies = [];
  const client = await connect((reply) => replies.push(reply));
  client.send({ v: 1, type: "ping" });
  await waitForLine("PING");
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.ok(replies.some((reply) => reply.type === "pong"));
  client.stop();
});

test("client reconnects after the app restarts", async () => {
  const states = [];
  const scheduled = [];
  const client = new core.BridgeClient({
    url: "ws://127.0.0.1:1",
    WebSocketImpl: WebSocket,
    onState: (state) => states.push(state),
    setTimeout: (callback, delay) => { scheduled.push(delay); return 0; },
    clearTimeout: () => {}
  });
  client.start();
  await new Promise((resolve) => setTimeout(resolve, 500));
  assert.ok(states.includes("disconnected"));
  assert.deepEqual(scheduled.slice(0, 1), [500]);
  client.stop();
});
