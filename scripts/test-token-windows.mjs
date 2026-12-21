import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import ts from "typescript";
const source = await readFile(new URL("../web/src/token-windows.ts", import.meta.url), "utf8");
const js = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.ES2022, target: ts.ScriptTarget.ES2022 } }).outputText;
const { tokenWindows, normalizeVector } = await import(`data:text/javascript;base64,${Buffer.from(js).toString("base64")}`);
test("windows preserve special tokens and overlap", () => {
  assert.deepEqual(tokenWindows([0,10,11,12,13,14,15,2], 6, 2), [[0,10,11,12,13,2],[0,12,13,14,15,2]]);
  assert.deepEqual(tokenWindows([0,10,2]), [[0,10,2]]);
  const windows = tokenWindows([0, ...Array.from({ length: 300 }, (_, i) => i + 10), 2]);
  assert.equal(windows.length, 3);
  assert.ok(windows.every(w => w.length <= 128 && w[0] === 0 && w.at(-1) === 2));
  assert.throws(() => tokenWindows([], 2, 0));
});
test("normalization handles zero and nonzero vectors", () => {
  const vector = new Float32Array([3,4]);
  normalizeVector(vector);
  assert.ok(Math.abs(vector[0] - 0.6) < 1e-6);
  assert.ok(Math.abs(vector[1] - 0.8) < 1e-6);
  normalizeVector(new Float32Array(2));
});
