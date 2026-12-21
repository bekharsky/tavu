import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "vite";
import { env, pipeline, mean_pooling } from "@huggingface/transformers";

test("real MiniLM window inference agrees with short-text pooling", {
  skip: !process.env.TAVU_WEB_MODEL_DIR, timeout: 180_000
}, async () => {
  env.allowLocalModels = true;
  env.allowRemoteModels = false;
  const server = await createServer({ server: { middlewareMode: true }, appType: "custom" });
  try {
    const { windowEmbeddings } = await server.ssrLoadModule("/src/window-embeddings.ts");
    const pipe = await pipeline("feature-extraction", process.env.TAVU_WEB_MODEL_DIR, { device: "cpu", dtype: "q8" });
    const short = "It was a wonderful night.";
    const expected = await pipe([short], { pooling: "mean", normalize: true });
    const actual = await windowEmbeddings(pipe, [short, "A long passage. ".repeat(200)], () => {});
    assert.equal(actual.length, 768);
    let dot = 0;
    for (let i = 0; i < 384; i++) dot += actual[i] * Number(expected.data[i]);
    // Dynamic quantization can vary slightly with batch composition.
    assert.ok(dot > 0.99, `short-text cosine ${dot}`);
    const inputs = pipe.tokenizer([short], { padding: "max_length", max_length: 16, truncation: true });
    const hidden = await pipe.model(inputs);
    const reference = mean_pooling(hidden.last_hidden_state, inputs.attention_mask).normalize(2, -1);
    const single = await windowEmbeddings(pipe, [short], () => {});
    let sameBatch = 0;
    for (let i = 0; i < 384; i++) sameBatch += single[i] * Number(reference.data[i]);
    assert.ok(sameBatch > 0.9999, `same-batch cosine ${sameBatch}`);
    assert.ok(actual.every(Number.isFinite));
    await pipe.dispose();
  } finally { await server.close(); }
});
