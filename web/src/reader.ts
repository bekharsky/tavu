import type { Book, Contents, Location, Rendition } from "epubjs";
import type { Pair, Segment } from "./types";

type Reading = { source: Segment[]; target: Segment[]; pairs: Pair[] };
type IndexedDocument = { doc: Document; ranges: Map<number, Range[]>; groups: Map<number, Element[]>; matched: Set<number> };
type HighlightWindow = Window & {
  CSS?: { highlights?: Map<string, unknown> };
  Highlight?: new (...ranges: Range[]) => { priority: number; add: (range: Range) => unknown };
};
const colorCount = 6;
const colorKey = "tavu.reader-sentence-colors.v1";
let sentenceColors = true;
try { sentenceColors = localStorage.getItem(colorKey) !== "off"; } catch { /* Storage may be unavailable. */ }
let book: Book | undefined;
let rendition: Rendition | undefined;
let generation = 0;
let active: number | undefined;
let documents: IndexedDocument[] = [];
const element = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const colorSwitch = element<HTMLInputElement>("reader-colors");
function updateColorControl() {
  colorSwitch.checked = sentenceColors;
}
updateColorControl();
colorSwitch.addEventListener("change", () => {
  sentenceColors = colorSwitch.checked;
  try { localStorage.setItem(colorKey, sentenceColors ? "on" : "off"); } catch { /* Keep in memory. */ }
  active = undefined;
  updateColorControl();
  for (const doc of documents) paintColors(doc);
  paint();
});

export function closeReader() {
  generation++;
  // epub.js may still be mounting its iframe when the result is cleared.
  try {
    if (book) book.destroy();
    else rendition?.destroy();
  } catch { /* The iframe is removed below even if mounting was interrupted. */ }
  rendition = undefined;
  book = undefined;
  documents = [];
  active = undefined;
  element("reader").replaceChildren();
  element("reader-error").hidden = true;
}

type Point = { node: Text; offset: number };
function textIndex(root: Element) {
  let text = "";
  let space: Point | undefined;
  const points: Point[] = [];
  function visit(node: Node) {
    if (node.nodeType === 3) {
      const t = node as Text;
      for (let i = 0; i < t.length; i++) {
        const c = t.data[i];
        if (/\s/u.test(c)) {
          if (text) space = { node: t, offset: i };
        } else {
          if (space) { text += " "; points.push(space); space = undefined; }
          text += c;
          points.push({ node: t, offset: i });
        }
      }
    } else if (node.nodeType === 1) {
      const e = node as Element;
      if (e.matches("rt, rp, script, style")) return;
      if (e.tagName.toLowerCase() === "br") {
        if (text && points.length) space = points[points.length - 1];
      } else {
        for (const child of e.childNodes) visit(child);
      }
    }
  }
  visit(root);
  return { text, points };
}
function indices(value: string | null): number[] {
  return value ? value.split(",").map(Number).filter(Number.isInteger) : [];
}
function addSegments(root: Element | null, ids: number[], segments: Segment[], pairIds: Map<number, number>,
                     result: IndexedDocument, group: Element) {
  if (!root) return;
  const { text, points } = textIndex(root);
  let cursor = 0;
  for (const id of ids) {
    const pair = pairIds.get(id);
    const needle = segments[id]?.text.replace(/\s+/gu, " ").trim();
    if (pair === undefined || !needle) continue;
    const groups = result.groups.get(pair) ?? [];
    if (!groups.includes(group)) groups.push(group);
    result.groups.set(pair, groups);
    const start = text.indexOf(needle, cursor);
    if (start < 0) continue;
    const first = points[start], last = points[start + needle.length - 1];
    if (!first || !last) continue;
    const range = result.doc.createRange();
    range.setStart(first.node, first.offset);
    range.setEnd(last.node, last.offset + 1);
    const ranges = result.ranges.get(pair) ?? [];
    ranges.push(range);
    result.ranges.set(pair, ranges);
    cursor = start + needle.length;
  }
}
function paintColors(d: IndexedDocument) {
  const win = d.doc.defaultView as HighlightWindow | null;
  d.doc.querySelectorAll("[class*='tavu-color-']").forEach(e => {
    for (let i = 0; i < colorCount; i++) e.classList.remove(`tavu-color-${i}`);
  });
  if (win?.CSS?.highlights && win.Highlight) {
    const buckets: Range[][] = Array.from({ length: colorCount }, () => []);
    if (sentenceColors) {
      for (const [id, ranges] of d.ranges) {
        if (d.matched.has(id)) buckets[id % colorCount].push(...ranges);
      }
    }
    for (let i = 0; i < colorCount; i++) {
      const name = `tavu-pair-${i}`;
      if (buckets[i].length) {
        const highlight = new win.Highlight();
        for (const range of buckets[i]) highlight.add(range);
        win.CSS.highlights.set(name, highlight);
      } else win.CSS.highlights.delete(name);
    }
  } else if (sentenceColors) {
    for (const [id, groups] of d.groups) {
      if (d.matched.has(id)) groups.forEach(e => e.classList.add(`tavu-color-${id % colorCount}`));
    }
  }
}
function paint() {
  for (const d of documents) {
    const win = d.doc.defaultView as HighlightWindow | null;
    d.doc.querySelectorAll(".tavu-selected").forEach(e => e.classList.remove("tavu-selected"));
    const ranges = active === undefined ? [] : d.ranges.get(active) ?? [];
    if (win?.CSS?.highlights && win.Highlight) {
      if (ranges.length) {
        const highlight = new win.Highlight(...ranges);
        highlight.priority = 1;
        win.CSS.highlights.set("tavu-active", highlight);
      }
      else win.CSS.highlights.delete("tavu-active");
    }
    if ((!win?.CSS?.highlights || !win.Highlight || !ranges.length) && active !== undefined) {
      d.groups.get(active)?.forEach(e => e.classList.add("tavu-selected"));
    }
  }
}
function attach(contents: Contents, reading: Reading, sourcePairs: Map<number, number>, targetPairs: Map<number, number>, matched: Set<number>) {
  const doc = contents.document;
  doc.documentElement.dataset.tavuTheme = document.documentElement.dataset.theme ?? "light";
  const style = doc.createElement("style");
  style.textContent = `
    html, body { background:#fff !important; color:#242d34 !important; }
    html[data-tavu-theme="dark"], html[data-tavu-theme="dark"] body { background:#202428 !important; color:#e7e9e9 !important; }
    html[data-tavu-theme="dark"] .translation { color:inherit !important; }
    .pair { break-inside:avoid !important; page-break-inside:avoid; -webkit-column-break-inside:avoid; }
    .pair .original > :first-child { margin-top:0; }
    .pair:not(.parallel-table) .translation { margin:.25em 0 0; }
    .pair .translation > :first-child { margin-top:0; }
    .pair .translation > :last-child { margin-bottom:0; }
    .parallel-table td > :first-child, .parallel-table .translation { margin-top:0; }
    .parallel-table td > :last-child, .parallel-table .translation,
    .parallel-table .original > :last-child { margin-bottom:0; }
    ::highlight(tavu-active) { background:#f6e7c4; color:#242d34; }
    .tavu-selected { background:#f6e7c4 !important; color:#242d34 !important; }
    html[data-tavu-theme="dark"] ::highlight(tavu-active) { background:#4a412e; color:#e7e9e9; }
    html[data-tavu-theme="dark"] .tavu-selected { background:#4a412e !important; color:#e7e9e9 !important; }
    ${["#fcf3dc", "#e7f3eb", "#eeeffb", "#fbede6", "#e8f3f8", "#f5eaf6"].map((color, i) =>
      `::highlight(tavu-pair-${i}) { background:${color}; } .tavu-color-${i} { background:${color}; }`).join("\n")}
    ${["#353124", "#25392f", "#303249", "#3b2e29", "#273741", "#382b3b"].map((color, i) =>
      `html[data-tavu-theme="dark"] ::highlight(tavu-pair-${i}) { background:${color}; }
       html[data-tavu-theme="dark"] .tavu-color-${i} { background:${color}; }`).join("\n")}
  `;
  doc.head.append(style);
  const indexed: IndexedDocument = { doc, ranges: new Map(), groups: new Map(), matched };
  for (const group of doc.querySelectorAll(".pair")) {
    addSegments(group.querySelector(".original"), indices(group.getAttribute("data-source")), reading.source, sourcePairs, indexed, group);
    addSegments(group.querySelector(".translation"), indices(group.getAttribute("data-target")), reading.target, targetPairs, indexed, group);
  }
  documents = documents.filter(d => !!d.doc.defaultView?.frameElement?.isConnected);
  documents.push(indexed);
  paintColors(indexed);
  doc.addEventListener("click", event => {
    const target = event.target as Element | null;
    const group = target?.closest?.(".pair");
    if (!group) return;
    const caret = doc.caretRangeFromPoint?.(event.clientX, event.clientY);
    let selected: number | undefined;
    if (caret) {
      for (const [id, ranges] of indexed.ranges) {
        if (ranges.some(r => {
          try { return r.isPointInRange(caret.startContainer, caret.startOffset); }
          catch { return false; }
        })) { selected = id; break; }
      }
    }
    if (selected === undefined) {
      for (const [id, groups] of indexed.groups) if (groups.includes(group)) { selected = id; break; }
    }
    if (selected !== undefined) { active = selected; paint(); }
  });
  doc.addEventListener("keydown", event => {
    if (event.key === "ArrowRight" || event.key === "ArrowLeft") {
      event.preventDefault();
      void (event.key === "ArrowRight" ? rendition?.next() : rendition?.prev());
    }
  });
  paint();
}

export async function openReader(bytes: ArrayBuffer, reading: Reading) {
  closeReader();
  const current = generation;
  const position = element("reader-position");
  const prev = element<HTMLButtonElement>("reader-prev");
  const next = element<HTMLButtonElement>("reader-next");
  const error = element("reader-error");
  position.textContent = "Opening book…";
  prev.disabled = next.disabled = true;
  try {
    const { default: ePub } = await import("epubjs");
    if (current !== generation) return;
    const sourcePairs = new Map<number, number>(), targetPairs = new Map<number, number>();
    const matched = new Set<number>();
    reading.pairs.forEach((pair, i) => {
      if (pair.source.length && pair.target.length) matched.add(i);
      pair.source.forEach(id => sourcePairs.set(id, i));
      pair.target.forEach(id => targetPairs.set(id, i));
    });
    book = ePub(bytes);
    rendition = book.renderTo(element("reader"), { width: "100%", height: "100%", spread: "none", flow: "paginated", allowScriptedContent: false });
    rendition.hooks.content.register((contents: Contents) => attach(contents, reading, sourcePairs, targetPairs, matched));
    rendition.on("relocated", (location: Location) => {
      position.textContent = `Section ${location.start.index + 1}, page ${location.start.displayed.page}`;
      prev.disabled = location.atStart;
      next.disabled = location.atEnd;
    });
    prev.onclick = () => { void rendition?.prev(); };
    next.onclick = () => { void rendition?.next(); };
    await rendition.display();
  } catch (e) {
    if (current !== generation) return;
    position.textContent = "Reader unavailable";
    error.textContent = `Could not open the reader. You can still download the EPUB. ${e instanceof Error ? e.message : ""}`;
    error.hidden = false;
  }
}
