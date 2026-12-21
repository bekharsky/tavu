import { chromium } from "@playwright/test";
import { createServer } from "vite";
import assert from "node:assert/strict";

const server = await createServer({ server: { host: "127.0.0.1", port: 0 } });
await server.listen();
const address = server.httpServer.address();
const browser = await chromium.launch({ channel: "chrome", headless: true });
try {
  const page = await browser.newPage();
  await page.addInitScript(() => {
    window.testWorkers = [];
    window.Worker = class {
      constructor() { window.testWorkers.push(this); }
      postMessage(message) { this.request = message; }
      terminate() { this.terminated = true; }
      emit(data) { this.onmessage?.({ data }); }
    };
  });
  await page.goto(`http://127.0.0.1:${address.port}/`);
  for (const slot of ["source", "target"])
    await page.locator(`#${slot}`).setInputFiles(`web/public/samples/${slot}.epub`);
  await page.locator("#create").click();
  await page.waitForFunction(() => window.testWorkers[0]?.request);
  await page.evaluate(() => {
    const w = window.testWorkers[0];
    w.emit({ type: "error", runId: w.request.runId, message: "Failed to fetch WASM" });
  });
  assert.match(await page.locator("#error").textContent(), /WASM/);
  assert.equal(await page.evaluate(() => window.testWorkers[0].terminated), true);
  await page.locator("#create").click();
  await page.waitForFunction(() => window.testWorkers[1]?.request);
  await page.evaluate(() => {
    const [old, current] = window.testWorkers;
    old.emit({ type: "error", runId: old.request.runId, message: "stale" });
    current.emit({ type: "progress", runId: current.request.runId, stage: "Reading", detail: "retry" });
  });
  assert.equal(await page.locator("#stage").textContent(), "Reading");
  await page.locator("#cancel").click();
  assert.equal(await page.evaluate(() => window.testWorkers[1].terminated), true);
  assert.equal(await page.locator("#create").isEnabled(), true);
  await page.locator("#create").click();
  await page.waitForFunction(() => window.testWorkers[2]?.request);
  await page.evaluate(async () => {
    const bytes = await (await fetch("/samples/source.epub")).arrayBuffer();
    const w = window.testWorkers[2];
    w.emit({ type: "done", runId: w.request.runId, bytes, title: "Previous", pairs: 0, gaps: 0,
      quality: { warnings: [] }, reading: { source: [], target: [], pairs: [] } });
  });
  assert.equal(await page.locator("#result").isVisible(), true);
  await page.locator("#create").click();
  await page.waitForFunction(() => window.testWorkers[2]?.request?.runId === 5);
  await page.evaluate(() => {
    const w = window.testWorkers[2];
    w.emit({ type: "error", runId: w.request.runId, message: "Retry failed" });
  });
  assert.equal(await page.locator("#result").isVisible(), true);
  assert.equal(await page.locator("#download").isEnabled(), true);
  await page.locator("#create").click();
  await page.waitForFunction(() => window.testWorkers[3]?.request);
  await page.locator("#cancel").click();
  assert.equal(await page.locator("#download").isEnabled(), true);
  console.log("Worker recovery, stale messages and cancellation passed.");
} finally {
  await browser.close();
  await server.close();
}
