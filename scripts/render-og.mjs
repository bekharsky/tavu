import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { chromium } from "@playwright/test";

const root = new URL("../", import.meta.url);
const dataUrl = async (path) => "data:image/png;base64," + (await readFile(new URL(path, root))).toString("base64");
const browser = await chromium.launch({
  headless: true,
  executablePath: process.env.CHROME_PATH || "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
});
try {
  const page = await browser.newPage();
  const result = await page.evaluate(async ({ artUrl, iconUrl }) => {
    const load = (src) => new Promise((resolve, reject) => {
      const image = new Image();
      image.onload = () => resolve(image);
      image.onerror = reject;
      image.src = src;
    });
    const [art, icon] = await Promise.all([load(artUrl), load(iconUrl)]);
    const canvas = document.createElement("canvas");
    canvas.width = 1200;
    canvas.height = 630;
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "#f3e5cd";
    ctx.fillRect(0, 0, 1200, 630);
    // Use the blank paper at the top of the illustration for a continuous texture.
    const paper = document.createElement("canvas");
    paper.width = art.width;
    paper.height = 96;
    const p = paper.getContext("2d");
    p.drawImage(art, 0, 0, art.width, 48, 0, 0, art.width, 48);
    p.save();
    p.translate(0, 96);
    p.scale(1, -1);
    p.drawImage(art, 0, 0, art.width, 48, 0, 0, art.width, 48);
    p.restore();
    ctx.fillStyle = ctx.createPattern(paper, "repeat");
    ctx.fillRect(0, 0, 1200, 630);
    const wash = ctx.createLinearGradient(0, 0, 670, 0);
    wash.addColorStop(0, "rgba(251,244,229,.76)");
    wash.addColorStop(0.75, "rgba(251,244,229,.55)");
    wash.addColorStop(1, "rgba(251,244,229,0)");
    ctx.fillStyle = wash;
    ctx.fillRect(0, 0, 700, 630);

    const layer = document.createElement("canvas");
    layer.width = 640;
    layer.height = 370;
    const l = layer.getContext("2d");
    l.drawImage(art, 0, 0, 640, 370);
    l.globalCompositeOperation = "destination-in";
    const horizontal = l.createLinearGradient(0, 0, 640, 0);
    horizontal.addColorStop(0, "transparent");
    horizontal.addColorStop(.045, "black");
    horizontal.addColorStop(.95, "black");
    horizontal.addColorStop(1, "transparent");
    l.fillStyle = horizontal;
    l.fillRect(0, 0, 640, 370);
    const vertical = l.createLinearGradient(0, 0, 0, 370);
    vertical.addColorStop(0, "transparent");
    vertical.addColorStop(.07, "black");
    vertical.addColorStop(.92, "black");
    vertical.addColorStop(1, "transparent");
    l.fillStyle = vertical;
    l.fillRect(0, 0, 640, 370);
    ctx.drawImage(layer, 550, 130);

    ctx.drawImage(icon, 67, 69, 64, 64);
    ctx.fillStyle = "#203a30";
    ctx.font = "700 43px 'Helvetica Neue', Arial, sans-serif";
    ctx.fillText("Tavu", 145, 115);
    ctx.font = "bold 62px Georgia, serif";
    ctx.fillText("Parallel Book", 70, 258);
    ctx.fillText("Creator", 70, 332);
    ctx.fillStyle = "#46594e";
    ctx.font = "400 26px 'Helvetica Neue', Arial, sans-serif";
    ctx.fillText("Read originals alongside", 73, 410);
    ctx.fillText("their translations.", 73, 445);
    ctx.strokeStyle = "#8b9b81";
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(73, 494);
    ctx.lineTo(423, 494);
    ctx.stroke();
    ctx.fillStyle = "#53685a";
    ctx.font = "500 18px 'Helvetica Neue', Arial, sans-serif";
    ctx.fillText("EPUB  /  LOCAL PROCESSING", 73, 529);
    return canvas.toDataURL("image/png").split(",")[1];
  }, { artUrl: await dataUrl("design/og-book.png"), iconUrl: await dataUrl("web/public/tavu-icon.png") });
  await writeFile(fileURLToPath(new URL("web/public/og-image-v2.png", root)), Buffer.from(result, "base64"));
} finally {
  await browser.close();
}
