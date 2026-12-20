type Edition = { language: string; file: string; title: string; source: string; rights: string };
type Work = { id: string; title: string; author: string; originalLanguage: string; editions: Edition[] };

const byId = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const languageNames = new Intl.DisplayNames(["en"], { type: "language" });
const languageName = (code: string) => languageNames.of(code) ?? code;

export function initLibrary(onLoading: () => void, onPair: (original: File, translation: File) => void, onError: (message: string) => void) {
  const search = byId<HTMLInputElement>("library-search");
  const work = byId<HTMLSelectElement>("library-work");
  const original = byId<HTMLSelectElement>("library-original");
  const translation = byId<HTMLSelectElement>("library-translation");
  const status = byId("library-status");
  const sources = byId("library-sources");
  const store = byId<HTMLAnchorElement>("litres-search");
  let catalog: Work[] = [];
  let generation = 0;
  let enabled = true;
  let custom = false;
  const current = () => catalog.find(item => item.id === work.value);

  function setEnabled(value: boolean) {
    enabled = value;
    search.disabled = !value;
    work.disabled = !value || !work.options.length;
    original.disabled = !value || !original.options.length;
    translation.disabled = !value || !translation.options.length;
  }

  function option(value: string, label: string) {
    return new Option(label, value);
  }

  function languages() {
    const item = current();
    original.replaceChildren();
    translation.replaceChildren();
    sources.replaceChildren();
    if (!item) { setEnabled(enabled); return; }
    for (const edition of item.editions) {
      original.add(option(edition.language, languageName(edition.language)));
      translation.add(option(edition.language, languageName(edition.language)));
    }
    original.value = item.originalLanguage;
    translation.value = item.editions.find(e => e.language !== item.originalLanguage)!.language;
    setEnabled(enabled);
  }

  function updateWorks() {
    const previous = work.value;
    const query = search.value.trim().toLocaleLowerCase();
    const matches = catalog.filter(item => [item.title, item.author, ...item.editions.map(e => e.title)]
      .some(value => value.toLocaleLowerCase().includes(query)));
    work.replaceChildren(...matches.map(item => option(item.id, `${item.title} — ${item.author}`)));
    if (matches.some(item => item.id === previous)) work.value = previous;
    languages();
    if (custom) return;
    if (matches.length) void loadPair();
    else {
      generation++;
      status.textContent = "No matching works.";
      store.href = "https://www.litres.ru/";
      onLoading();
    }
  }

  function addSource(edition: Edition) {
    const link = document.createElement("a");
    link.href = edition.source;
    link.target = "_blank";
    link.rel = "noopener noreferrer";
    link.textContent = `${languageName(edition.language)} · ${edition.title} ↗`;
    link.title = edition.rights;
    sources.append(link);
  }

  async function loadPair() {
    custom = false;
    const item = current();
    const version = ++generation;
    sources.replaceChildren();
    if (!item) return;
    if (original.value === translation.value) {
      const other = item.editions.find(e => e.language !== original.value);
      if (other) translation.value = other.language;
    }
    const a = item.editions.find(e => e.language === original.value);
    const b = item.editions.find(e => e.language === translation.value);
    if (!a || !b) return;
    addSource(a);
    addSource(b);
    store.href = `https://www.litres.ru/search/?q=${encodeURIComponent(b.title)}`;
    onLoading();
    status.textContent = "Loading selected editions…";
    try {
      const load = async (edition: Edition) => {
        const response = await fetch(new URL(`./library/${edition.file}`, document.baseURI));
        if (!response.ok) throw new Error(`Could not load ${edition.title}.`);
        return new File([await response.blob()], `${item.id}-${edition.language}.epub`, { type: "application/epub+zip" });
      };
      const [first, second] = await Promise.all([load(a), load(b)]);
      if (version !== generation) return;
      onPair(first, second);
      status.textContent = "Editions ready. Create your book below.";
    } catch (error) {
      if (version !== generation) return;
      status.textContent = "Could not load the selected editions. Change the selection to retry.";
      onError(String(error));
    }
  }

  search.addEventListener("input", () => { custom = false; updateWorks(); });
  work.addEventListener("change", () => { languages(); void loadPair(); });
  original.addEventListener("change", () => { void loadPair(); });
  translation.addEventListener("change", () => { void loadPair(); });
  fetch(new URL("./library/catalog.json", document.baseURI))
    .then(response => { if (!response.ok) throw new Error("Could not load the library."); return response.json() as Promise<Work[]>; })
    .then(items => { catalog = items.filter(item => item.editions.length >= 2); updateWorks(); })
    .catch(error => { status.textContent = "Library unavailable. You can use your own EPUB files."; onError(String(error)); });

  return {
    setEnabled,
    invalidate() {
      generation++;
      custom = true;
      status.textContent = "Custom editions selected.";
    }
  };
}
