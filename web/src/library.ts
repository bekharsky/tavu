type Edition = { language: string; file: string };
type Work = { id: string; title: string; author: string; originalLanguage: string; editions: Edition[] };

const byId = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const languageNames = new Intl.DisplayNames(["en"], { type: "language" });
const languageName = (code: string) => languageNames.of(code) ?? code;

export function initLibrary(onLoading: () => void, onPair: (original: File, translation: File) => void, onError: (message: string) => void) {
  const work = byId<HTMLElement>("library-work");
  const title = byId("library-title");
  const original = byId<HTMLSelectElement>("library-original");
  const translation = byId<HTMLSelectElement>("library-translation");
  const author = byId("library-language");
  const status = byId("library-status");
  let catalog: Work[] = [];
  let selectedId = "";
  let generation = 0;
  let active = false;
  let enabled = true;
  let catalogRequest: Promise<void> | undefined;
  const current = () => catalog.find(item => item.id === selectedId);

  function setEnabled(value: boolean) {
    enabled = value;
    work.setAttribute("aria-disabled", String(!value));
    work.tabIndex = value ? 0 : -1;
    original.disabled = !value || !original.options.length;
    translation.disabled = !value || !translation.options.length;
  }

  function languages() {
    const item = current();
    original.replaceChildren();
    translation.replaceChildren();
    if (!item) return;
    title.textContent = item.title;
    author.textContent = `${item.author}; original language: ${languageName(item.originalLanguage)}`;
    for (const edition of item.editions) {
      original.add(new Option(languageName(edition.language), edition.language));
      translation.add(new Option(languageName(edition.language), edition.language));
    }
    original.value = item.originalLanguage;
    translation.value = (item.editions.find(e => e.language !== item.originalLanguage && e.language === "en")
      ?? item.editions.find(e => e.language !== item.originalLanguage))!.language;
    setEnabled(enabled);
  }

  async function loadPair() {
    const item = current();
    const version = ++generation;
    if (!active || !item) return;
    if (original.value === translation.value) {
      const other = item.editions.find(e => e.language !== original.value);
      if (other) translation.value = other.language;
    }
    const a = item.editions.find(e => e.language === original.value);
    const b = item.editions.find(e => e.language === translation.value);
    if (!a || !b) return;
    onLoading();
    status.hidden = false;
    status.textContent = "Loading editions…";
    try {
      const load = async (edition: Edition) => {
        const response = await fetch(new URL(`./library/${edition.file}`, document.baseURI));
        if (!response.ok) throw new Error("Could not load the selected edition.");
        return new File([await response.blob()], `${item.id}-${edition.language}.epub`, { type: "application/epub+zip" });
      };
      const [first, second] = await Promise.all([load(a), load(b)]);
      if (!active || version !== generation) return;
      onPair(first, second);
      status.hidden = true;
    } catch (error) {
      if (!active || version !== generation) return;
      status.textContent = "Could not load the editions. Change the selection to retry.";
      onError(String(error));
    }
  }

  async function activate(value: boolean) {
    active = value;
    generation++;
    if (!value) return;
    status.hidden = false;
    status.textContent = "Loading examples…";
    catalogRequest ??= fetch(new URL("./library/catalog.json", document.baseURI))
      .then(response => { if (!response.ok) throw new Error("Could not load examples."); return response.json() as Promise<Work[]>; })
      .then(items => {
        catalog = items.filter(item => item.editions.length >= 2);
        selectedId = catalog[0]?.id ?? "";
        work.replaceChildren(...catalog.map((item, index) => {
          const option = document.createElement("div");
          option.id = `example-option-${index}`;
          option.className = "example-option";
          option.setAttribute("role", "option");
          option.dataset.index = String(index);
          const name = document.createElement("strong");
          name.textContent = item.title;
          const byline = document.createElement("span");
          byline.textContent = item.author;
          option.append(name, byline);
          return option;
        }));
        markSelection();
        languages();
      }).catch(error => { catalogRequest = undefined; throw error; });
    try {
      await catalogRequest;
      if (active) await loadPair();
    } catch (error) {
      if (!active) return;
      status.textContent = "Examples are unavailable.";
      onError(String(error));
    }
  }

  function markSelection() {
    const index = catalog.findIndex(item => item.id === selectedId);
    for (const [i, option] of Array.from(work.children).entries()) {
      option.setAttribute("aria-selected", String(i === index));
    }
    if (index >= 0) work.setAttribute("aria-activedescendant", `example-option-${index}`);
  }
  function selectWork(index: number, scroll = false) {
    if (!enabled || !catalog[index] || selectedId === catalog[index].id) return;
    selectedId = catalog[index].id;
    markSelection();
    if (scroll) work.children[index]?.scrollIntoView({ block: "nearest" });
    languages();
    void loadPair();
  }
  work.addEventListener("click", event => {
    const option = (event.target as Element).closest<HTMLElement>("[data-index]");
    if (option) { selectWork(Number(option.dataset.index)); work.focus(); }
  });
  work.addEventListener("keydown", event => {
    const index = catalog.findIndex(item => item.id === selectedId);
    const next = event.key === "ArrowDown" ? Math.min(index + 1, catalog.length - 1)
      : event.key === "ArrowUp" ? Math.max(index - 1, 0)
      : event.key === "Home" ? 0 : event.key === "End" ? catalog.length - 1 : -1;
    if (next >= 0) { event.preventDefault(); selectWork(next, true); }
  });
  original.addEventListener("change", () => { void loadPair(); });
  translation.addEventListener("change", () => { void loadPair(); });
  return { activate, setEnabled };
}
