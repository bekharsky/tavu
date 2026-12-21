import assert from "node:assert/strict";
import { review } from "./alignment-review.mjs";

// Keep the real MiniLM vectors and original sentence IDs while changing one
// edition. Measure stability outside the edit, not translation accuracy.
export function stress(align, a, b, pairs, dim) {
  const count = b.book.segments.length;
  assert.ok(count >= 500, "Use a book with at least 500 translation segments");
  const middle = Math.floor(count / 2);
  const ids = Array.from({length:count}, (_,i) => i);
  const additions = ids.slice(30,230).map(i => -i);
  const checks = [];
  for (const [name, order] of [
    ["notes", [...ids.slice(0,middle), ...additions, ...ids.slice(middle)]],
    ["deletion", ids.filter(i => i < middle || i >= middle+30)],
    ["paragraphs", ids],
    ["headings", ids.filter(i => b.book.segments[i].kind !== "heading")],
  ]) {
    const vectors = new Float32Array(order.length*dim);
    const segments = order.map((id,i) => {
      const j = Math.abs(id);
      vectors.set(b.vectors.subarray(j*dim,(j+1)*dim),i*dim);
      const s = b.book.segments[j];
      if (id < 0) return {...s, kind:"note", paragraph:count+i};
      if (name === "paragraphs" && j >= middle && j < middle+30 && s.kind === "body")
        return {...s, paragraph:count};
      return s;
    });
    const book = {...b.book, segments};
    const result = align(a.book,book,a.vectors,vectors,dim);
    review(a,{book,vectors},result,dim);
    const actual = new Map();
    for (const row of result) {
      const targets = row.target.map(j=>order[j]);
      if (row.source.length) assert.ok(targets.every(j=>j>=0), "Note aligned with prose");
      for (const i of row.source) actual.set(i,targets);
    }
    const kept = new Set(order);
    let unchanged = 0, total = 0;
    for (const row of pairs) {
      if (!row.target.length || row.target.some(j=>!kept.has(j) ||
          (name !== "headings" && j >= middle-10 && j < middle+40))) continue;
      for (const i of row.source) {
        total++;
        if (String(actual.get(i)) === String(row.target)) unchanged++;
      }
    }
    checks.push({name, unchanged, total});
  }
  return checks;
}
