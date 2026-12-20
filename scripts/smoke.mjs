import { chromium } from "@playwright/test";
import { readFile } from "node:fs/promises";

const browser = await chromium.launch({ channel: "chrome", headless: true });
try {
  const page = await browser.newPage({ acceptDownloads: true });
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
    await Promise.race([
      page.locator("#result").waitFor({ state: "visible", timeout: 600_000 }),
      page.locator("#error").waitFor({ state: "visible", timeout: 600_000 }).then(async () => {
        throw new Error(await page.locator("#error").textContent());
      })
    ]);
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
} finally { await browser.close(); }
