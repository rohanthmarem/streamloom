import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, existsSync, readdirSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const manifest = JSON.parse(readFileSync(join(root, "manifest.json"), "utf8"));

test("manifest is a valid Manifest V3 document", () => {
  assert.equal(manifest.manifest_version, 3);
  assert.match(manifest.name, /\S/);
  assert.match(manifest.version, /^\d+(\.\d+){0,3}$/);
  assert.ok(manifest.description.length <= 132, "Chrome limits descriptions to 132 characters");
  assert.equal(typeof manifest.background.service_worker, "string");
  assert.equal(manifest.background.scripts, undefined, "MV3 uses service_worker, not background scripts");
  assert.equal(manifest.browser_action, undefined, "MV3 replaces browser_action with action");
  assert.ok(Number(manifest.minimum_chrome_version) >= 116, "WebSocket keep-alive for service workers needs Chrome 116+");
});

test("manifest requests no permissions it does not need", () => {
  assert.deepEqual(manifest.permissions ?? [], []);
  assert.deepEqual(manifest.host_permissions ?? [], []);
});

test("content script runs in every frame of every site", () => {
  const [script] = manifest.content_scripts;
  assert.deepEqual(script.matches, ["<all_urls>"]);
  assert.equal(script.all_frames, true);
  assert.equal(script.match_about_blank, true);
  assert.deepEqual(script.js, ["lib/streamloom-core.js", "content.js"]);
});

test("every file referenced by the manifest exists", () => {
  const referenced = [
    manifest.background.service_worker,
    manifest.action.default_popup,
    ...manifest.content_scripts.flatMap((entry) => entry.js)
  ];
  for (const file of referenced) {
    assert.ok(existsSync(join(root, file)), `${file} is missing`);
  }
});

test("all extension scripts pass syntax validation", () => {
  const scripts = ["background.js", "content.js", "popup.js", ...readdirSync(join(root, "lib")).map((file) => join("lib", file))];
  for (const file of scripts) {
    execFileSync(process.execPath, ["--check", join(root, file)], { stdio: "pipe" });
  }
});

test("extension never reads video pixels", () => {
  const forbidden = /(getImageData|drawImage|toDataURL|captureStream|VideoFrame|requestVideoFrameCallback|getContext\s*\()/;
  for (const file of ["content.js", "background.js", "lib/streamloom-core.js"]) {
    assert.doesNotMatch(readFileSync(join(root, file), "utf8"), forbidden, `${file} touches pixels`);
  }
});

test("service worker only loads bundled scripts", () => {
  const source = readFileSync(join(root, "background.js"), "utf8");
  const imports = [...source.matchAll(/importScripts\(([^)]*)\)/g)].map((match) => match[1].replace(/["'\s]/g, ""));
  assert.deepEqual(imports, ["lib/streamloom-core.js"]);
});
