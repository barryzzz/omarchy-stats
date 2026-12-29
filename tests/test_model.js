#!/usr/bin/env node
"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const M = require("../Model.js");

let passed = 0;
function test(name, fn) {
  fn();
  passed++;
  console.log("  PASS:", name);
}

console.log("Running Model.js & i18n tests...");

test("defaultConfig and cloneConfig normalize invalid fields", () => {
  const def = M.defaultConfig();
  assert.deepEqual(def.modules, ["cpu", "ram", "gpu", "disk", "net", "sensors"]);
  assert.equal(def.intervalMs, 1000);
  assert.equal(def.tempUnit, "C");
  assert.equal(def.networkMode, "physical");

  const weird = M.cloneConfig({
    modules: ["cpu", "bogus", "cpu", "net"],
    intervalMs: 50,
    tempUnit: "K",
    networkMode: "invalid",
    styles: { cpu: "unknown", net: "chart" }
  });
  assert.deepEqual(weird.modules, ["cpu", "net"]);
  assert.equal(weird.intervalMs, 500);
  assert.equal(weird.tempUnit, "C");
  assert.equal(weird.networkMode, "physical");
  assert.equal(weird.styles.cpu, def.styles.cpu);
  assert.equal(weird.styles.net, "chart");
});

test("mergeConfig applies shell.json overrides over persisted config", () => {
  const fileCfg = M.cloneConfig({
    modules: ["cpu", "ram"],
    intervalMs: 2000,
    tempUnit: "C",
    networkBits: false,
    styles: { cpu: "bar", net: "compact" }
  });
  const merged = M.mergeConfig(fileCfg, {
    modules: ["net", "gpu"],
    intervalMs: 5000,
    tempUnit: "F",
    networkBits: true,
    styles: { net: "speed" }
  });
  assert.deepEqual(merged.modules, ["net", "gpu"]);
  assert.equal(merged.intervalMs, 5000);
  assert.equal(merged.tempUnit, "F");
  assert.equal(merged.networkBits, true);
  assert.equal(merged.styles.cpu, "bar");
  assert.equal(merged.styles.net, "speed");
});

test("toggleModule keeps at least one enabled module and moveModule reorders", () => {
  assert.deepEqual(M.toggleModule(["cpu"], "cpu"), ["cpu"]);
  assert.deepEqual(M.toggleModule(["cpu", "ram"], "ram"), ["cpu"]);
  assert.deepEqual(M.toggleModule(["cpu"], "net"), ["cpu", "net"]);
  assert.deepEqual(M.moveModule(["cpu", "ram", "net"], "net", -1), ["cpu", "net", "ram"]);
  assert.deepEqual(M.moveModule(["cpu", "ram"], "cpu", -1), ["cpu", "ram"]);
  assert.deepEqual(M.moveModule(["cpu", "ram"], "ram", 1), ["cpu", "ram"]);
});

test("nextStyle cycles through per-module allowed styles", () => {
  assert.equal(M.nextStyle("cpu", "mini"), "line");
  assert.equal(M.nextStyle("cpu", "cores"), "mini");
  assert.equal(M.nextStyle("net", "speed"), "chart");
  assert.equal(M.nextStyle("net", "compact"), "speed");
});

test("parseConfigJson falls back cleanly on malformed input", () => {
  const cfg = M.parseConfigJson("{bad json");
  assert.deepEqual(cfg, M.defaultConfig());
});

test("history ring buffer caps length and sanitizes NaN/negative inputs", () => {
  let arr = [];
  for (let i = 0; i < 10; i++) arr = M.pushHistory(arr, i, 5);
  assert.deepEqual(arr, [5, 6, 7, 8, 9]);
  assert.deepEqual(M.pushHistory([], -5, 5), [0]);
  assert.deepEqual(M.pushHistory([], NaN, 5), [0]);

  const demo = M.createDemoSample();
  const h = M.updateHistoryStore(M.createHistoryStore(), demo, 10);
  assert.equal(h.cpu[0], demo.cpu.usagePct);
  assert.equal(h.netDown[0], demo.net.downloadRate);
});

test("formatting helpers cover bytes, bits, temp, freq, power, uptime", () => {
  assert.equal(M.formatBytes(512), "512 B");
  assert.equal(M.formatBytes(1536), "1.5 KB");
  assert.equal(M.formatBytes(1024 * 1024 * 2.5), "2.5 MB");
  assert.equal(M.formatRate(1024, false), "1.0 KB/s");
  assert.equal(M.formatRate(125000, true), "1.0 Mb/s");
  assert.equal(M.formatRateCompact(1536, false), "1.5K/s");
  assert.equal(M.formatRateCompact(125000, true), "1.0Mb");
  assert.equal(M.formatTemp(35.4, "C"), "35°C");
  assert.equal(M.formatTemp(100, "F"), "212°F");
  assert.equal(M.formatTemp(null, "C"), "--");
  assert.equal(M.formatFreqMhz(4250), "4.25 GHz");
  assert.equal(M.formatFreqMhz(850), "850 MHz");
  assert.equal(M.formatPowerW(48.54), "48.5 W");
  assert.equal(M.formatPowerW(210.4), "210 W");
  assert.equal(M.formatVoltage(1.234), "1.23 V");
  assert.equal(M.formatRpm(1240), "1240 RPM");
  assert.equal(M.formatUptime(90061), "1d 1h 1m");
  assert.equal(M.formatUptime(3660), "1h 1m");
  assert.equal(M.formatUptime(120), "2m");
});

test("alert levels follow thresholds", () => {
  assert.equal(M.alertLevelForPct(40), "normal");
  assert.equal(M.alertLevelForPct(75), "warning");
  assert.equal(M.alertLevelForPct(92), "critical");
  assert.equal(M.alertLevelForTemp(55), "normal");
  assert.equal(M.alertLevelForTemp(72), "warning");
  assert.equal(M.alertLevelForTemp(88), "critical");
  assert.equal(M.alertLevelForTemp(null), "normal");
});

test("sanitizeTooltip neutralizes HTML/RichText markup injection and bounds length", () => {
  const tracker = 'eth0 <img src="https://example.invalid/tracker"> & <b>bold</b>\x00\x07';
  const safe = M.sanitizeTooltip(tracker);
  assert.equal(safe.includes("<"), false);
  assert.equal(safe.includes(">"), false);
  assert.equal(safe.includes("&"), false);
  assert.equal(safe.includes("\x00"), false);
  assert.equal(safe.includes("\x07"), false);
  assert.ok(safe.includes("eth0"));

  const huge = "A".repeat(500);
  const bounded = M.sanitizeTooltip(huge, 64);
  assert.equal(bounded.length, 64);
  assert.ok(bounded.endsWith("…"));
});

test("i18n catalogs are valid JSON with matching key sets", () => {
  const en = JSON.parse(fs.readFileSync(path.join(__dirname, "../i18n/en.json"), "utf8"));
  const zh = JSON.parse(fs.readFileSync(path.join(__dirname, "../i18n/zh-CN.json"), "utf8"));
  const enKeys = Object.keys(en).sort();
  const zhKeys = Object.keys(zh).sort();
  assert.deepEqual(zhKeys, enKeys);
  for (const k of enKeys) {
    assert.equal(typeof en[k], "string");
    assert.ok(en[k].length > 0, `Empty en key: ${k}`);
    assert.equal(typeof zh[k], "string");
    assert.ok(zh[k].length > 0, `Empty zh-CN key: ${k}`);
  }
});

console.log(`All ${passed} Model.js & i18n tests passed.`);
