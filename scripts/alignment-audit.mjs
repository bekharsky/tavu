// Run from the repository root after npm run wasm. No remote model downloads.
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { createServer } from "vite";
import { env, pipeline } from "@huggingface/transformers";
import init, { parse_epub, align, quality_report } from "../web/pkg/tavu_core.js";
import { stress } from "./alignment-stress.mjs";
import { checkStories, labelScore, review } from "./alignment-review.mjs";

const model = process.env.TAVU_WEB_MODEL_DIR;
if (!model) throw Error("Set TAVU_WEB_MODEL_DIR to the local MiniLM q8 directory");
const root = "web/public/library";
const catalog = JSON.parse(fs.readFileSync(root + "/catalog.json"));
const requested = process.argv.slice(2);
const ids = requested.length ? requested : ["fathers-and-sons", "captains-daughter"];
const works = ids.length === 1 && ids[0] === "--all" ? catalog : ids.map(id => {
  const work = catalog.find(w => w.id === id);
  if (!work) throw Error("Unknown library work " + id);
  return work;
});
const out = process.env.TAVU_AUDIT_DIR || "target/alignment-audit";
const cache = "target/audit-vectors";
for (const dir of [out, cache]) fs.mkdirSync(dir, { recursive: true });
const modelKey = createHash("sha256");
for (const file of ["onnx/model_quantized.onnx", "config.json", "tokenizer.json", "tokenizer_config.json"])
  modelKey.update(fs.readFileSync(path.join(model, file)));
for (const file of ["web/src/window-embeddings.ts", "web/src/token-windows.ts"])
  modelKey.update(fs.readFileSync(file));
const fingerprint = modelKey.digest("hex");
await init({ module_or_path: fs.readFileSync("web/pkg/tavu_core_bg.wasm") });
env.allowRemoteModels = false;
const server = await createServer({ server: { middlewareMode: true }, appType: "custom" });
let pipe;
try {
  const { windowEmbeddings } = await server.ssrLoadModule("/src/window-embeddings.ts");
  async function load(edition) {
    const book = parse_epub(fs.readFileSync(path.join(root, edition.file)));
    const texts = book.segments.map(s => s.text);
    const key = createHash("sha256").update(fingerprint).update(JSON.stringify(texts)).digest("hex");
    const file = path.join(cache, key + ".bin");
    let vectors;
    if (fs.existsSync(file) && fs.statSync(file).size === texts.length * 384 * 4) {
      const buf = fs.readFileSync(file);
      vectors = new Float32Array(buf.buffer, buf.byteOffset, buf.length / 4);
    } else {
      console.log("Embedding", edition.file, texts.length);
      pipe ??= await pipeline("feature-extraction", model, { device: "cpu", dtype: "q8" });
      vectors = await windowEmbeddings(pipe, texts, () => {});
      fs.writeFileSync(file, vectors);
    }
    return { book, vectors, key };
  }
  for (const work of works) {
    const original = work.editions.find(e => e.language === work.originalLanguage);
    const a = await load(original);
    for (const edition of work.editions.filter(e => e !== original)) {
      const b = await load(edition);
      const name = [work.id, original.language, edition.language].join("-");
      const args = [a.book, b.book, a.vectors, b.vectors, 384];
      const start = performance.now();
      const pairs = align(...args);
      const ms = Math.round(performance.now() - start);
      const quality = quality_report(a.book, b.book, pairs, a.vectors, b.vectors, 384);
      const result = review(a, b, pairs, 384);
      if (process.env.TAVU_STRESS === "1") {
        result.stress = stress(align, a, b, pairs, 384);
        console.table(result.stress);
      }
      const stories = JSON.parse(fs.readFileSync("benchmarks/story-checks.json"));
      if (stories[name]) result.checks = checkStories(stories[name], a.book, b.book, pairs);
      const fixture = "benchmarks/" + name + ".json";
      if (fs.existsSync(fixture))
        result.labels = labelScore(JSON.parse(fs.readFileSync(fixture)), a.book, b.book, pairs);
      fs.writeFileSync(path.join(out, name + ".json"), JSON.stringify({
        name, keys: [a.key,b.key], ms, quality, ...result
      }));
      console.log(name, ms, "ms", quality.lowSimilarityFraction);
    }
  }
} finally {
  await pipe?.dispose();
  await server.close();
}
