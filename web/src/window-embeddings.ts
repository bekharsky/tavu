import type { Tensor } from "@huggingface/transformers";
import { normalizeVector, tokenWindows } from "./token-windows";

export interface WindowPipeline {
  tokenizer: { encode(text: string, options?: { add_special_tokens: boolean }): number[] };
  model(inputs: Record<string, Tensor>): Promise<{ last_hidden_state?: Tensor; logits?: Tensor; token_embeddings?: Tensor }>;
}

export async function windowEmbeddings(
  pipe: WindowPipeline, texts: string[], onProgress: (done: number) => void
): Promise<Float32Array> {
  const { Tensor, mean_pooling } = await import("@huggingface/transformers");
  const dimension = 384;
  const output = new Float32Array(texts.length * dimension);
  const prepared = texts.flatMap((text, index) => {
    const tokens = pipe.tokenizer.encode(text, { add_special_tokens: true });
    return tokenWindows(tokens.length ? tokens : [0, 2]).map(tokens => ({ index, tokens }));
  }).sort((a, b) => a.tokens.length - b.tokens.length);
  const counts = new Uint32Array(texts.length);
  const remaining = new Uint32Array(texts.length);
  for (const item of prepared) remaining[item.index]++;
  let completed = 0;
  for (let start = 0; start < prepared.length; start += 32) {
    const items = prepared.slice(start, start + 32);
    const longest = Math.max(...items.map(item => item.tokens.length));
    const length = [16, 32, 64, 128].find(n => n >= longest) ?? 128;
    const ids = new BigInt64Array(items.length * length).fill(1n);
    const mask = new BigInt64Array(items.length * length);
    items.forEach((item, row) => item.tokens.forEach((token, col) => {
      ids[row * length + col] = BigInt(token);
      mask[row * length + col] = 1n;
    }));
    const attention = new Tensor("int64", mask, [items.length, length]);
    const result = await pipe.model({
      input_ids: new Tensor("int64", ids, [items.length, length]), attention_mask: attention
    });
    const hidden = result.last_hidden_state ?? result.logits ?? result.token_embeddings;
    if (!hidden) throw new Error("The model returned no token embeddings.");
    const pooled = mean_pooling(hidden, attention).normalize(2, -1);
    const data = pooled.data;
    if (data.length !== items.length * dimension) throw new Error("Unexpected model output dimensions.");
    items.forEach((item, row) => {
      counts[item.index]++;
      if (--remaining[item.index] === 0) completed++;
      for (let col = 0; col < dimension; col++)
        output[item.index * dimension + col] += Number(data[row * dimension + col]);
    });
    onProgress(completed);
  }
  if (counts.some(count => count === 0)) throw new Error("Missing model embeddings.");
  for (let i = 0; i < texts.length; i++) {
    // Averaging and then normalizing is equivalent to normalizing the sum.
    normalizeVector(output.subarray(i * dimension, (i + 1) * dimension));
  }
  return output;
}
