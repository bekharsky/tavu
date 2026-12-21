// MiniLM uses one leading and one trailing special token.
export const TOKEN_LIMIT = 128;
export const TOKEN_OVERLAP = 16;

export function tokenWindows(tokens: number[], limit = TOKEN_LIMIT, overlap = TOKEN_OVERLAP): number[][] {
  if (limit < 3 || overlap < 0 || overlap >= limit - 2) throw new Error("Invalid token window settings.");
  if (tokens.length <= limit || tokens.length < 2) return [tokens];
  const content = tokens.slice(1, -1);
  const capacity = limit - 2;
  const windows: number[][] = [];
  for (let start = 0; start < content.length; start += capacity - overlap) {
    const end = Math.min(content.length, start + capacity);
    windows.push([tokens[0], ...content.slice(start, end), tokens[tokens.length - 1]]);
    if (end === content.length) break;
  }
  return windows;
}

export function normalizeVector(vector: Float32Array): void {
  let squared = 0;
  for (const value of vector) squared += value * value;
  const magnitude = Math.sqrt(squared);
  if (magnitude > 0) for (let i = 0; i < vector.length; i++) vector[i] /= magnitude;
}
