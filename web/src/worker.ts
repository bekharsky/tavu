import init, { parse_epub, align, quality_report, render_with_options } from "../pkg/tavu_core.js";
import type { Book, Pair, QualityReport, WorkerRequest, WorkerResponse } from "./types";

const MODEL = "Xenova/paraphrase-multilingual-MiniLM-L12-v2";
const REVISION = "2c4055b12046f11709e9df2c122e59ffbdc2f900";
type ResponseBody = WorkerResponse extends infer R ? R extends { runId: number } ? Omit<R, "runId"> : never : never;
let activeRunId: number | undefined;
const send = (message: ResponseBody, transfer: Transferable[] = []) => {
  if (activeRunId !== undefined) self.postMessage({ ...message, runId: activeRunId }, { transfer });
};
const progress = (stage: string, detail: string, value?: number) =>
  send({ type: "progress", stage, detail, ...(value === undefined ? {} : { value }) });

type Extractor = (texts: string[], options: { pooling: "mean"; normalize: boolean; truncation: boolean; max_length: number }) => Promise<{ data: ArrayLike<number>; dims: number[] }>;
let extractor: Extractor | undefined;
let backend = "wasm";
let initialized: Promise<unknown> | undefined;

async function loadModel(forceCPU = false): Promise<Extractor> {
  if (extractor && !forceCPU) return extractor;
  const { pipeline, env } = await import("@huggingface/transformers");
  env.allowLocalModels = false;
  const callback = (event: { status: string; file?: string; progress?: number }) => {
    if (event.status === "progress" && typeof event.progress === "number") {
      progress("Downloading model", `${event.file?.split("/").pop() ?? "Model"} — ${Math.round(event.progress)}%`);
    }
  };
  if (!forceCPU) {
    try {
      const gpu = (navigator as unknown as { gpu?: { requestAdapter(): Promise<{ features: { has(name: string): boolean } } | null> } }).gpu;
      const adapter = await gpu?.requestAdapter();
      if (adapter?.features.has("shader-f16")) {
        progress("Loading model", "Preparing WebGPU");
        const pipe = await pipeline("feature-extraction", MODEL, { revision: REVISION, device: "webgpu", dtype: "fp16", progress_callback: callback });
        extractor = pipe as unknown as Extractor;
        backend = "webgpu";
        return extractor;
      }
    } catch (error) {
      console.warn("WebGPU unavailable, using WASM", error);
    }
  }
  progress("Loading model", "Preparing CPU processing");
  const pipe = await pipeline("feature-extraction", MODEL, { revision: REVISION, device: "wasm", dtype: "q8", progress_callback: callback });
  extractor = pipe as unknown as Extractor;
  backend = "wasm";
  return extractor;
}

async function embed(book: Book, label: string, start: number, span: number): Promise<Float32Array> {
  const output = new Float32Array(book.segments.length * 384);
  const batchSize = 32;
  const pipe = extractor ?? await loadModel();
  for (let i = 0; i < book.segments.length; i += batchSize) {
    const texts = book.segments.slice(i, i + batchSize).map(s => s.text);
    const result = await pipe(texts, { pooling: "mean", normalize: true, truncation: true, max_length: 128 });
    if (result.data.length !== texts.length * 384) throw new Error("Unexpected model output dimensions.");
    output.set(result.data, i * 384);
    const fraction = Math.min(1, (i + texts.length) / book.segments.length);
    progress(`Reading ${label}`, `${Math.min(i + texts.length, book.segments.length)} / ${book.segments.length} passages, ${backend === "webgpu" ? "GPU" : "CPU"}`, start + fraction * span);
  }
  return output;
}

async function run(request: WorkerRequest) {
  initialized ??= init();
  await initialized;
  progress("Reading EPUB files", "Extracting chapters and passages", 0.02);
  const source = parse_epub(new Uint8Array(request.source)) as Book;
  const target = parse_epub(new Uint8Array(request.target)) as Book;
  progress("Loading model", "The first download may take a few minutes", 0.05);
  await loadModel();
  let sv: Float32Array;
  let tv: Float32Array;
  try {
    sv = await embed(source, "original", 0.1, 0.36);
    tv = await embed(target, "translation", 0.46, 0.36);
  } catch (error) {
    if (backend !== "webgpu") throw error;
    console.warn("WebGPU inference failed, retrying on CPU", error);
    extractor = undefined;
    await loadModel(true);
    sv = await embed(source, "original", 0.1, 0.36);
    tv = await embed(target, "translation", 0.46, 0.36);
  }
  progress("Matching passages", "Aligning the two editions", 0.84);
  const pairs = align(source, target, sv, tv, 384) as Pair[];
  const quality = quality_report(source, target, pairs, sv, tv, 384) as QualityReport;
  progress("Building EPUB", "Preparing your download", 0.95);
  const modified = new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
  const bytes = render_with_options(source, target, pairs, new Uint8Array(request.source), new Uint8Array(request.target), `urn:uuid:${crypto.randomUUID()}`, modified, {
    shortBlocks: request.options.blocks === "short", fontPercent: request.options.font,
    columns: request.options.layout === "columns", equalTranslation: request.options.translation === "equal"
  });
  const buffer = new Uint8Array(bytes).buffer;

  send({ type: "done", bytes: buffer, title: source.title, pairs: pairs.length, quality,
    gaps: pairs.filter(p => !p.source.length || !p.target.length).length,
    reading: { source: source.segments, target: target.segments, pairs } }, [buffer]);
}

self.onmessage = (event: MessageEvent<WorkerRequest>) => {
  if (event.data.type !== "run" || activeRunId !== undefined) return;
  activeRunId = event.data.runId;
  run(event.data).catch(error => {
    initialized = undefined;
    extractor = undefined;
    backend = "wasm";
    send({ type: "error", message: error instanceof Error ? error.message : String(error) });
  }).finally(() => { activeRunId = undefined; });
};
