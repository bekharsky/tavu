import "./style.css";
import "./theme";
import "./about-navigation";
import type { WorkerResponse } from "./types";
import { closeReader, openReader } from "./reader";
import { bookOptions, settingsEnabled } from "./settings";
import { fitFileName } from "./file-name";
import { initLibrary } from "./library";

const el = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const create = el<HTMLButtonElement>("create");
const tabs = [el<HTMLButtonElement>("files-tab"), el<HTMLButtonElement>("examples-tab")];
let mode: "examples" | "files" = "files";
const download = el<HTMLButtonElement>("download");
const status = el("status");
const result = el("result");
const error = el("error");
const progress = el<HTMLProgressElement>("progress");
const slots = ["source", "target"] as const;
type Slot = typeof slots[number];
const files: Record<Slot, File | undefined> = { source: undefined, target: undefined };
let library: ReturnType<typeof initLibrary> | undefined;
let worker: Worker | undefined;
let running = false;
let runId = 0;
let output: Blob | undefined;
let outputName = "parallel.epub";

function updateFileName(slot: Slot) {
  const name = files[slot]?.name;
  const label = el(`${slot}-name`);
  if (name) fitFileName(label, name);
  else {
    label.textContent = "Drop an EPUB or browse";
    label.removeAttribute("title");
  }
  el<HTMLInputElement>(slot).setAttribute("aria-label", `${slot === "source" ? "Edition" : "Translation"}${name ? `: ${name}` : ""}`);
  el(`${slot}-card`).querySelector(".browse")!.textContent = name ? "Replace file" : "Choose file";
}

function refresh() {
  create.disabled = running || !files.source || !files.target;
  create.textContent = output ? "Make again" : "Create book";
  download.hidden = !output;
  download.disabled = running;
  tabs.forEach(tab => { tab.disabled = running; });
  library?.setEnabled(!running);
  settingsEnabled(!running);
  for (const slot of slots) {
    el<HTMLInputElement>(slot).disabled = running;
    updateFileName(slot);
    el(`${slot}-card`).classList.toggle("selected", !!files[slot]);
  }
}
const cardResize = new ResizeObserver(entries => {
  for (const entry of entries) {
    const slot = slots.find(s => el(`${s}-card`) === entry.target);
    if (slot && files[slot]) updateFileName(slot);
  }
});
slots.forEach(slot => cardResize.observe(el(`${slot}-card`)));
function resetResult() {
  output = undefined;
  result.hidden = true;
  closeReader();
}
function select(slot: Slot, file?: File) {
  if (running || !file) return;
  if (!file.name.toLowerCase().endsWith(".epub") || file.size > 128 * 1024 * 1024) {
    error.textContent = "Choose an EPUB file smaller than 128 MB.";
    error.hidden = false;
    return;
  }
  files[slot] = file;
  error.hidden = true;
  resetResult();
  refresh();
}
for (const slot of slots) {
  const input = el<HTMLInputElement>(slot);
  const card = el(`${slot}-card`);
  input.addEventListener("change", () => { select(slot, input.files?.[0]); input.value = ""; });
  card.addEventListener("dragover", e => { e.preventDefault(); if (!running) card.classList.add("dragging"); });
  card.addEventListener("dragleave", () => card.classList.remove("dragging"));
  card.addEventListener("drop", e => {
    e.preventDefault(); card.classList.remove("dragging");
    select(slot, e.dataTransfer?.files[0]);
  });
}
function setMode(next: "examples" | "files") {
  if (running || mode === next) return;
  mode = next;
  files.source = files.target = undefined;
  error.hidden = true;
  resetResult();
  for (const [index, name] of (["files", "examples"] as const).entries()) {
    const selected = name === next;
    tabs[index].setAttribute("aria-selected", String(selected));
    tabs[index].tabIndex = selected ? 0 : -1;
    el(`${name}-panel`).hidden = !selected;
  }
  void library?.activate(next === "examples");
  refresh();
}
tabs.forEach((tab, index) => {
  const selectTab = (next: number) => {
    setMode(next === 0 ? "files" : "examples");
    tabs[next].focus();
  };
  tab.addEventListener("click", () => selectTab(index));
  tab.addEventListener("keydown", event => {
    if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
      event.preventDefault(); selectTab(1 - index);
    } else if (event.key === "Home" || event.key === "End") {
      event.preventDefault(); selectTab(event.key === "Home" ? 0 : 1);
    }
  });
});
function stop() {
  running = false;
  status.hidden = true;
  refresh();
}
function discardWorker() {
  worker?.terminate();
  worker = undefined;
}
function handle(message: WorkerResponse) {
  if (!running || message.runId !== runId) return;
  if (message.type === "progress") {
    el("stage").textContent = message.stage;
    el("detail").textContent = message.detail;
    if (message.value === undefined) progress.removeAttribute("value");
    else progress.value = message.value;
  } else if (message.type === "error") {
    discardWorker();
    error.textContent = message.message;
    error.hidden = false;
    stop();
  } else {
    closeReader();
    output = new Blob([message.bytes], { type: "application/epub+zip" });
    outputName = `${message.title.replace(/[^\p{L}\p{N} _-]/gu, "").trim() || "Book"} - Parallel.epub`;
    const warning = el("quality-warning");
    warning.textContent = message.quality.warnings.join(" ");
    warning.hidden = message.quality.warnings.length === 0;
    result.hidden = false;
    stop();
    void openReader(message.bytes, message.reading);
    result.scrollIntoView({ behavior: "smooth", block: "nearest" });
  }
}
create.addEventListener("click", async () => {
  if (!files.source || !files.target || running) return;
  const currentRun = ++runId;
  running = true; error.hidden = true; status.hidden = false;
  progress.removeAttribute("value");
  el("stage").textContent = "Preparing…"; el("detail").textContent = "";
  refresh();
  try {
    const [source, target] = await Promise.all([files.source.arrayBuffer(), files.target.arrayBuffer()]);
    if (!running || currentRun !== runId) return;
    if (!worker) {
      worker = new Worker(new URL("./worker.ts", import.meta.url), { type: "module" });
      const instance = worker;
      instance.onmessage = (e: MessageEvent<WorkerResponse>) => { if (worker === instance) handle(e.data); };
      const failed = (message: string) => {
        if (worker !== instance || !running) return;
        error.textContent = message;
        error.hidden = false; discardWorker(); stop();
      };
      instance.onerror = e => failed(e.message || "The processing worker stopped.");
      instance.onmessageerror = () => failed("The processing worker returned an unreadable message.");
    }
    worker.postMessage({ type: "run", runId: currentRun, source, target, options: bookOptions() }, [source, target]);
  } catch (e) {
    if (currentRun !== runId) return;
    error.textContent = String(e); error.hidden = false; stop();
  }
});
el("cancel").addEventListener("click", () => { runId++; discardWorker(); stop(); });
download.addEventListener("click", () => {
  if (!output) return;
  const url = URL.createObjectURL(output);
  const link = document.createElement("a"); link.href = url; link.download = outputName; link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
});
library = initLibrary(
  () => { if (mode === "examples") { files.source = undefined; files.target = undefined; resetResult(); refresh(); } },
  (source, target) => { if (mode !== "examples") return; files.source = source; files.target = target; error.hidden = true; resetResult(); refresh(); },
  message => { error.textContent = message; error.hidden = false; }
);
refresh();
