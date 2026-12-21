function pooled(vectors, indices, dim) {
  const sum = new Float64Array(dim);
  for (const i of indices)
    for (let k = 0; k < dim; k++) sum[k] += vectors[i * dim + k];
  const norm = Math.hypot(...sum) || 1;
  return sum.map(x => x / norm);
}

export function review(a, b, pairs, dim) {
  const next = [0, 0];
  const rows = pairs.map(({source, target}) => {
    if (!source.length && !target.length) throw Error("Empty pair");
    const texts = [source, target].map((indices, side) => {
      const segments = (side ? b : a).book.segments;
      return indices.map(i => {
        if (i !== next[side]++ || !segments[i]) throw Error("Out-of-order or repeated segment " + i);
        return segments[i].text;
      }).join(" ");
    });
    let score = null;
    if (source.length && target.length) {
      const left = pooled(a.vectors, source, dim), right = pooled(b.vectors, target, dim);
      score = left.reduce((sum, v, k) => sum + v * right[k], 0);
    }
    return { source, target, texts, score };
  });
  if (next[0] !== a.book.segments.length || next[1] !== b.book.segments.length)
    throw Error("Incomplete alignment");
  return { rows };
}

// Group adjacent gaps on the same side so an introduction occupies one entry.
export function issues(rows) {
  const gaps = [], matches = [];
  rows.forEach((row, i) => {
    if (row.score === null) {
      const side = row.source.length ? "source" : "target";
      const last = gaps.at(-1);
      if (last?.side === side && last.end === i - 1) last.end = i;
      else gaps.push({ start: i, end: i, side });
    } else {
      const [a,b] = row.texts.map(t => t.length + 20);
      matches.push({ start: i, end: i, score: row.score, ratio: Math.max(a/b,b/a) });
    }
  });
  const distinct = sorted => {
    const chosen = [];
    for (const item of sorted) {
      if (chosen.every(x => Math.abs(x.start - item.start) > 4)) chosen.push(item);
      if (chosen.length === 20) break;
    }
    return chosen;
  };
  return {
    weak: distinct(matches.sort((a,b) => a.score - b.score)),
    long: distinct(matches.sort((a,b) => b.ratio - a.ratio)),
    gaps: gaps.sort((a,b) => (b.end-b.start) - (a.end-a.start)).slice(0,20)
  };
}

// Associate each source segment with its complete target group for comparison.
export function changedRows(current, old) {
  if (current.keys.some((key, i) => old.keys[i] !== key))
    throw Error("Different model or segmentation for " + current.name);
  const previous = new Map();
  for (const row of old.rows) for (const i of row.source) previous.set(i, row);
  return current.rows.flatMap((row, i) => {
    const before = [...new Set(row.source.map(s => previous.get(s)))];
    if (!before.some(r => String(r.target) !== String(row.target))) return [];
    return [{ start:i, end:i, before }];
  });
}

export function labelScore(fixture, a, b, pairs) {
  const first = fixture.labels[0];
  if (!a.segments[first.source[0]]?.text.startsWith(fixture.sourceAnchor) ||
      !b.segments[first.target[0]]?.text.startsWith(fixture.targetAnchor))
    return "Изменились границы текста";
  const expected = new Set(), labeled = new Set();
  for (const {source, target} of fixture.labels) {
    for (const i of source) {
      if (!a.segments[i] || labeled.has(i)) throw Error("Invalid label " + i);
      labeled.add(i);
      for (const j of target) {
        if (!b.segments[j]) throw Error("Invalid translation label " + j);
        expected.add(i + "/" + j);
      }
    }
  }
  let correct = 0, extra = 0;
  for (const {source, target} of pairs) for (const i of source) {
    if (labeled.has(i)) for (const j of target) {
      if (expected.has(i + "/" + j)) correct++;
      else extra++;
    }
  }
  return correct + " из " + expected.size + ", лишних " + extra;
}

// Resolve by text so sentence index changes remain visible.
export function checkStories(checks, a, b, pairs) {
  function locate(book, text) {
    if (!text) return undefined;
    const hits = book.segments.flatMap((s,i) => s.text.includes(text) ? [i] : []);
    if (hits.length !== 1) throw Error("Expected one occurrence of: " + text + ", found " + hits.length);
    return hits[0];
  }
  return checks.map(check => {
    const source = locate(a, check.source), target = locate(b, check.target);
    const end = locate(b, check.targetEnd);
    const ok = pairs.some(p =>
      (!check.targetCount || (p.source.length === 1 && p.target.length === check.targetCount &&
        p.target[0] === target && p.target.at(-1) === end)) &&
      (source === undefined ? !p.source.length : p.source.includes(source)) &&
      (target === undefined ? !p.target.length : p.target.includes(target)));
    return {...check, ok};
  });
}

// Compare text anchors across runs even when sentence boundaries changed.
export function checkRows(checks, rows) {
  return checks.map(check => {
    const matches = ["source","target"].map((key,i) => {
      if (!check[key]) return null;
      let text = "", spans = [];
      rows.forEach((row,j) => {
        if (!row.texts[i]) return;
        const start = text.length;
        text += row.texts[i] + " ";
        spans.push({start,end:text.length-1,row:j});
      });
      const start = text.indexOf(check[key]);
      if (start < 0 || text.indexOf(check[key],start+1) >= 0)
        throw Error("Expected one text occurrence for: " + check[key]);
      const end = start + check[key].length;
      return spans.filter(s => s.start < end && s.end > start).map(s => s.row);
    });
    const [s,t] = matches;
    const ok = s === null ? t.every(j => !rows[j].source.length) :
      t === null ? s.every(j => !rows[j].target.length) :
      s.every(j => t.includes(j)) && t.every(j => s.includes(j));
    if (check.targetCount) {
      const row = rows[s[0]];
      return {...check, ok: ok && s.length === 1 && row.source.length === 1 &&
        row.target.length === check.targetCount && row.texts[1].startsWith(check.target) &&
        row.texts[1].endsWith(check.targetEnd)};
    }
    return {...check,ok};
  });
}
