import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "vite";
import { Tensor } from "@huggingface/transformers";

test("window inference pools all tokens and restores original order", async () => {
  const server = await createServer({ server: { middlewareMode: true }, appType: "custom" });
  try {
    const { windowEmbeddings } = await server.ssrLoadModule("/src/window-embeddings.ts");
    let batches = 0;
    const pipe = {
      tokenizer: { encode: text => [0, ...Array.from({ length: Number(text) }, (_, i) => i + 10), 2] },
      model: async ({ input_ids, attention_mask }) => {
        batches++;
        const [rows, length] = input_ids.dims;
        const data = new Float32Array(rows * length * 384);
        for (let r = 0; r < rows; r++) for (let c = 0; c < length; c++) {
          const at = r * length + c;
          if (Number(attention_mask.data[at])) {
            data[at * 384] = 1;
            data[at * 384 + 1] = Number(input_ids.data[at]) / 100;
          }
        }
        return { last_hidden_state: new Tensor("float32", data, [rows, length, 384]) };
      }
    };
    const progress = [];
    const result = await windowEmbeddings(pipe, ["300", "3"], n => progress.push(n));
    assert.equal(result.length, 768);
    assert.ok(batches > 0);
    assert.equal(progress.at(-1), 2);
    assert.ok(result[1] > result[385]);
    for (const row of [result.slice(0,384), result.slice(384)])
      assert.ok(Math.abs(row.reduce((n, x) => n + x*x, 0) - 1) < 1e-5);
  } finally { await server.close(); }
});
