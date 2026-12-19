import type { BookOptions } from "./types";

const defaults: BookOptions = { blocks: "paragraphs", font: 100, layout: "columns", translation: "equal" };
const key = "tavu.book-options.v1";
function validate(value: unknown): BookOptions {
  const v = (value && typeof value === "object" ? value : {}) as Partial<BookOptions>;
  return {
    blocks: v.blocks === "short" ? "short" : "paragraphs",
    font: v.font && [90, 100, 115, 130].includes(v.font) ? v.font : 100,
    layout: v.layout === "sequential" ? "sequential" : "columns",
    translation: v.translation === "subtle" ? "subtle" : v.translation === "equal" || v.layout !== "sequential" ? "equal" : "subtle"
  };
}
let options: BookOptions = { ...defaults };
try { options = validate(JSON.parse(localStorage.getItem(key) ?? "{}")); } catch { /* Storage may be unavailable. */ }
const dialog = document.querySelector<HTMLDialogElement>("#settings-dialog")!;
const open = document.querySelector<HTMLButtonElement>("#settings-open")!;
const form = document.querySelector<HTMLFormElement>("#settings-form")!;
const reset = document.querySelector<HTMLButtonElement>("#settings-reset")!;
function updateForm() {
  const values = { blocks: options.blocks, font: String(options.font), layout: options.layout, translation: options.translation };
  for (const [name, value] of Object.entries(values)) {
    const input = form.querySelector<HTMLInputElement>(`input[name="${name}"][value="${value}"]`);
    if (input) input.checked = true;
  }
  reset.disabled = JSON.stringify(options) === JSON.stringify(defaults);
}
function save() {
  try { localStorage.setItem(key, JSON.stringify(options)); } catch { /* Keep in memory. */ }
  updateForm();
}
open.addEventListener("click", () => { if (!dialog.open) dialog.showModal(); });
document.querySelector("#settings-close")!.addEventListener("click", () => dialog.close());
dialog.addEventListener("click", event => { if (event.target === dialog) dialog.close(); });
document.addEventListener("keydown", event => {
  if ((event.metaKey || event.ctrlKey) && event.key === "," && !open.disabled) {
    event.preventDefault();
    if (dialog.open) dialog.close(); else dialog.showModal();
  }
});
form.addEventListener("submit", event => event.preventDefault());
form.addEventListener("change", event => {
  const values = new FormData(form);
  options = validate({ blocks: values.get("blocks"), font: Number(values.get("font")),
    layout: values.get("layout"), translation: values.get("translation") });
  if ((event.target as HTMLInputElement).name === "layout" && options.layout === "columns") {
    options.translation = "equal";
  }
  save();
});
reset.addEventListener("click", () => { options = { ...defaults }; save(); });
updateForm();

export function bookOptions(): BookOptions { return { ...options }; }
export function settingsEnabled(enabled: boolean) {
  open.disabled = !enabled;
  if (!enabled && dialog.open) dialog.close();
}
