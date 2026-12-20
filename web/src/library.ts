type Edition = { language: string; file: string };
type Work = { id: string; title: string; author: string; originalLanguage: string; editions: Edition[] };

const byId = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const languageNames = new Intl.DisplayNames(["en"], { type: "language" });
const languageName = (code: string) => languageNames.of(code) ?? code;

export function initLibrary(onLoading: () => void, onPair: (original: File, translation: File) => void, onError: (message: string) => void) {
  const work = byId<HTMLSelectElement>("library-work");
  const original = byId<HTMLSelectElement>("library-original");
  const translation = byId<HTMLSelectElement>("library-translation");
  const author = byId("library-author");
  const status = byId("library-status");
  let catalog: Work[] = [];
  let generation = 0;
  let active = false;
  let enabled = true;
  let catalogRequest: Promise<void> | undefined;
  const current = () => catalog.find(item => item.id === work.value);

  function setEnabled(value: boolean) {
    enabled = value;
    work.disabled = !value || !work.options.length;
    original.disabled = !value || !original.options.length;
    translation.disabled = !value || !translation.options.length;
  }

  function languages() {
    const item = current();
    original.replaceChildren();
    translation.replaceChildren();
    if (!item) return;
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
        work.replaceChildren(...catalog.map(item => new Option(item.title, item.id)));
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

  work.addEventListener("change", () => { languages(); void loadPair(); });
  original.addEventListener("change", () => { void loadPair(); });
  translation.addEventListener("change", () => { void loadPair(); });
  return { activate, setEnabled };
}
