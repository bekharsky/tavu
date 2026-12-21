import { chromium } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { resolve, extname } from "node:path";
import { createServer } from "node:http";
import { createReadStream, statSync } from "node:fs";

const browser = await chromium.launch({ channel: "chrome", headless: true,
  args: process.env.TAVU_WEB_MODEL_DIR ? ["--disable-webgpu"] : [] });
let assetServer;
try {
  const context = await browser.newContext({ acceptDownloads: true });
  const localModel = process.env.TAVU_WEB_MODEL_DIR;
  if (localModel) {
    const runtime = resolve("node_modules/@huggingface/transformers/dist");
    assetServer = createServer((request, response) => {
      const match = new URL(request.url, "http://localhost").pathname.match(/^\/(model|runtime)\/(.+)$/);
      if (!match || match[2].includes("..")) { response.writeHead(404).end(); return; }
      const file = resolve(match[1] === "model" ? localModel : runtime, match[2]);
      try {
        const size = statSync(file).size;
        const mime = { ".wasm": "application/wasm", ".mjs": "text/javascript", ".json": "application/json" }[extname(file)] ?? "application/octet-stream";
        response.writeHead(200, { "access-control-allow-origin": "*", "content-type": mime, "content-length": size });
        if (request.method === "HEAD") response.end();
        else createReadStream(file).pipe(response);
      } catch { response.writeHead(404, { "access-control-allow-origin": "*" }).end(); }
    });
    await new Promise(resolve => assetServer.listen(0, "127.0.0.1", resolve));
    const origin = `http://127.0.0.1:${assetServer.address().port}`;
    const redirect = (route, path) => route.fulfill({ status: 302,
      headers: { location: origin + path, "access-control-allow-origin": "*" } });
    await context.route("https://huggingface.co/**", async route => {
      const match = new URL(route.request().url()).pathname.match(/\/resolve\/[^/]+\/(.+)$/);
      return match ? redirect(route, "/model/" + match[1]) : route.abort();
    });
    await context.route("https://cdn.jsdelivr.net/npm/@huggingface/transformers@*/dist/**", async route => {
      const file = new URL(route.request().url()).pathname.split("/").pop();
      return file && /^ort-wasm[\w.-]+$/.test(file) ? redirect(route, "/runtime/" + file) : route.abort();
    });
  }
  const page = await context.newPage();
  page.on("pageerror", e => console.error("Page error:", e.message));
  page.on("console", m => { if (m.type() === "error") console.error("Console:", m.text()); });
  page.on("requestfailed", r => console.error("Request failed:", new URL(r.url()).origin, r.failure()?.errorText));
  await page.goto(process.env.TAVU_URL ?? "http://127.0.0.1:4173/");
  await page.locator("#source").setInputFiles("web/public/samples/source.epub");
  await page.locator("#target").setInputFiles("web/public/samples/target.epub");
  await page.getByRole("button", { name: /Create book/ }).waitFor();
  await page.waitForFunction(() => !document.querySelector("#create").disabled);
  await page.screenshot({ path: "/tmp/tavu-web-home.png" });
  await page.getByRole("button", { name: /Create book/ }).click();
  let last = "";
  const timer = setInterval(async () => {
    const status = await page.locator("#stage").textContent().catch(() => "");
    if (status !== last) { console.log("Stage:", status); last = status; }
  }, 5000);
  try {
    await page.waitForFunction(() => !document.querySelector("#result").hidden ||
      !document.querySelector("#error").hidden, undefined, { timeout: 600_000 });
    if (await page.locator("#error").isVisible()) throw new Error(await page.locator("#error").textContent());
  } finally { clearInterval(timer); }
  const frame = page.frameLocator("#reader iframe").first();
  await frame.locator(".pair").first().waitFor({ timeout: 30000 });
  await frame.locator(".original").first().click();
  const downloadPromise = page.waitForEvent("download");
  await page.getByRole("button", { name: /Download EPUB/ }).click();
  const download = await downloadPromise;
  const bytes = await readFile(await download.path());
  if (bytes.subarray(0, 2).toString() !== "PK") throw new Error("Not an EPUB ZIP");
  const count = await frame.locator(".pair").count();
  if (!count) throw new Error("No reader pairs");
  console.log("PASS:", download.suggestedFilename(), bytes.length, "bytes,", count, "reader pairs");
} finally { await browser.close(); if (assetServer) await new Promise(resolve => assetServer.close(resolve)); }
