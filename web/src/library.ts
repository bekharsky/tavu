import { EditionSelect } from "./edition-select";
type Edition = { language: string; file: string; title: string; source: string };
type Work = { id: string; title: string; author: string; originalLanguage: string; editions: Edition[] };

const byId = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const languageNames = new Intl.DisplayNames(["en"], { type: "language" });
const languageName = (code: string) => languageNames.of(code) ?? code;

function workByline(work: Work): string {
  const languages = new Set(work.editions.map(edition => edition.language));
  const first = languages.has(work.originalLanguage) ? [work.originalLanguage] : [];
  const remaining = [...languages].filter(code => code !== work.originalLanguage).sort();
  const codes = [...first, ...remaining].join(", ");
  return codes ? `${work.author}: ${codes}` : work.author;
}

export function initLibrary(onLoading: () => void, onPair: (original: File, translation: File) => void, onError: (message: string) => void) {
  const work = byId<HTMLElement>("library-work");
  const title = byId("library-title");
  const original = new EditionSelect(byId("library-original"), "edition-label", languageName, () => { void loadPair(); });
  const translation = new EditionSelect(byId("library-translation"), "translation-label", languageName, () => { void loadPair(); });
  const loader = byId("library-loader");
  const setLoading = (loading: boolean) => { loader.hidden = !loading; };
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
    original.setDisabled(!value);
    translation.setDisabled(!value);
  }

  function languages() {
    const item = current();
    if (!item) return;
    title.textContent = item.title;
    const first = item.originalLanguage;
    const second = (item.editions.find(e => e.language !== first && e.language === "en")
      ?? item.editions.find(e => e.language !== first))!.language;
    const options = item.editions.map(e => ({ ...e, original: e.language === item.originalLanguage }));
    original.setOptions(options, first);
    translation.setOptions(options.filter(e => e.language !== first), second);
    setEnabled(enabled);
  }

  async function loadPair() {
    const item = current();
    const version = ++generation;
    if (!active || !item) return;
    const translations = item.editions.filter(e => e.language !== original.value);
    const next = translations.find(e => e.language === translation.value)
      ?? translations.find(e => e.language === "en") ?? translations[0];
    translation.setOptions(translations.map(e => ({ ...e, original: e.language === item.originalLanguage })), next.language);
    translation.setDisabled(!enabled);
    const a = item.editions.find(e => e.language === original.value);
    const b = item.editions.find(e => e.language === translation.value);
    for (const [id, edition] of [["edition-source", a], ["translation-source", b]] as const) {
      const link = byId<HTMLAnchorElement>(id);
      link.hidden = !edition?.source;
      if (edition?.source) link.href = edition.source;
      else link.removeAttribute("href");
    }
    if (!a || !b) return;
    onLoading();
    setLoading(true);
    try {
      const load = async (edition: Edition) => {
        const response = await fetch(new URL(`./library/${edition.file}`, document.baseURI));
        if (!response.ok) throw new Error("Could not load the selected edition.");
        return new File([await response.blob()], `${item.id}-${edition.language}.epub`, { type: "application/epub+zip" });
      };
      const [first, second] = await Promise.all([load(a), load(b)]);
      if (!active || version !== generation) return;
      onPair(first, second);
      setLoading(false);
    } catch (error) {
      if (!active || version !== generation) return;
      setLoading(false);
      onError(String(error));
    }
  }

  async function activate(value: boolean) {
    active = value;
    generation++;
    if (!value) { setLoading(false); return; }
    setLoading(true);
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
          byline.textContent = workByline(item);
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
      setLoading(false);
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
  return { activate, setEnabled };
}
