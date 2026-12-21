import type { BookOptions } from "./types";

const defaults: BookOptions = { blocks: "paragraphs", font: 100, layout: "columns", translation: "equal" };
const key = "tavu.book-options.v1";
function validate(value: unknown): BookOptions {
  const v = (value && typeof value === "object" ? value : {}) as Partial<BookOptions>;
  const layout = v.layout === "sequential" ? "sequential" : "columns";
  return {
    blocks: v.blocks === "short" ? "short" : "paragraphs",
    font: v.font && [90, 100, 115, 130].includes(v.font) ? v.font : 100,
    layout,
    translation: v.translation === "subtle" || v.translation === "equal"
      ? v.translation : layout === "columns" ? "equal" : "subtle"
  };
}
let options: BookOptions = { ...defaults };
let loadError = "";
try {
  const saved = localStorage.getItem(key);
  if (saved !== null) options = validate(JSON.parse(saved));
} catch {
  loadError = "Saved settings could not be read. Defaults are being used.";
}
let draft: BookOptions = { ...options };
const dialog = document.querySelector<HTMLDialogElement>("#settings-dialog")!;
const open = document.querySelector<HTMLButtonElement>("#settings-open")!;
const form = document.querySelector<HTMLFormElement>("#settings-form")!;
const reset = document.querySelector<HTMLButtonElement>("#settings-reset")!;
const error = document.querySelector<HTMLElement>("#settings-error")!;

function message(value: string) {
  error.textContent = value;
  error.hidden = !value;
}
function updateForm() {
  const values = { blocks: draft.blocks, font: String(draft.font), layout: draft.layout, translation: draft.translation };
  for (const [name, value] of Object.entries(values)) {
    const input = form.querySelector<HTMLInputElement>(`input[name="${name}"][value="${value}"]`);
    if (input) input.checked = true;
  }
  reset.disabled = JSON.stringify(draft) === JSON.stringify(defaults);
}
function show() {
  draft = { ...options };
  message(loadError);
  updateForm();
  if (!dialog.open) dialog.showModal();
}
open.addEventListener("click", show);
document.querySelector("#settings-close")!.addEventListener("click", () => dialog.close());
dialog.addEventListener("click", event => { if (event.target === dialog) dialog.close(); });
document.addEventListener("keydown", event => {
  if ((event.metaKey || event.ctrlKey) && event.key === "," && !open.disabled) {
    event.preventDefault();
    if (dialog.open) dialog.close(); else show();
  }
});
form.addEventListener("change", event => {
  const values = new FormData(form);
  draft = validate({ blocks: values.get("blocks"), font: Number(values.get("font")),
    layout: values.get("layout"), translation: values.get("translation") });
  if ((event.target as HTMLInputElement).name === "layout") {
    draft.translation = draft.layout === "columns" ? "equal" : "subtle";
  }
  updateForm();
});
form.addEventListener("submit", event => {
  event.preventDefault();
  try {
    localStorage.setItem(key, JSON.stringify(draft));
    options = { ...draft };
    loadError = "";
    message("");
    dialog.close();
  } catch {
    message("Settings could not be saved to browser storage. Check your storage permissions and try again.");
  }
});
reset.addEventListener("click", () => { draft = { ...defaults }; updateForm(); });

export function bookOptions(): BookOptions { return { ...options }; }
export function settingsEnabled(enabled: boolean) {
  open.disabled = !enabled;
  if (!enabled && dialog.open) dialog.close();
}
