export type EditionOption = { language: string; title: string; original?: boolean };

export class EditionSelect {
  private button: HTMLButtonElement;
  private list: HTMLDivElement;
  private name: HTMLSpanElement;
  private language: HTMLSpanElement;
  private options: EditionOption[] = [];
  private selected = "";
  private active = -1;
  private disabled = true;
  private open = false;

  constructor(private host: HTMLElement, labelId: string, private languageName: (code: string) => string,
              private onChange: () => void) {
    const id = host.id;
    host.classList.add("edition-select");
    this.button = document.createElement("button");
    this.button.type = "button";
    this.button.className = "edition-trigger";
    this.button.setAttribute("role", "combobox");
    this.button.setAttribute("aria-labelledby", labelId);
    this.button.setAttribute("aria-haspopup", "listbox");
    this.button.setAttribute("aria-controls", `${id}-list`);
    this.button.setAttribute("aria-expanded", "false");
    this.name = document.createElement("span");
    this.name.className = "edition-name";
    this.language = document.createElement("span");
    this.language.className = "edition-language";
    const text = document.createElement("span");
    text.className = "edition-text";
    text.append(this.name, this.language);
    const arrow = document.createElement("span");
    arrow.className = "edition-chevron";
    arrow.setAttribute("aria-hidden", "true");
    this.button.append(text, arrow);
    this.list = document.createElement("div");
    this.list.id = `${id}-list`;
    this.list.className = "edition-menu";
    this.list.setAttribute("role", "listbox");
    this.list.setAttribute("aria-labelledby", labelId);
    this.list.hidden = true;
    host.append(this.button, this.list);
    this.button.addEventListener("click", () => this.open ? this.close() : this.show());
    this.button.addEventListener("keydown", event => this.keydown(event));
    this.list.addEventListener("pointerdown", event => event.preventDefault());
    this.list.addEventListener("click", event => {
      const option = (event.target as Element).closest<HTMLElement>("[data-index]");
      if (option) this.choose(Number(option.dataset.index));
    });
    document.addEventListener("pointerdown", event => {
      if (!host.contains(event.target as Node)) this.close();
    });
    this.button.addEventListener("blur", () => this.close());
    this.setDisabled(true);
  }

  get value() { return this.selected; }

  setOptions(options: EditionOption[], selected: string) {
    this.close();
    this.options = options;
    this.selected = options.some(option => option.language === selected) ? selected : options[0]?.language ?? "";
    this.list.replaceChildren(...options.map((option, index) => {
      const row = document.createElement("div");
      row.id = `${this.list.id}-${index}`;
      row.dataset.index = String(index);
      row.className = "edition-option";
      row.setAttribute("role", "option");
      const name = document.createElement("span");
      name.className = "edition-name";
      name.textContent = option.title;
      const language = document.createElement("span");
      language.className = "edition-language";
      language.textContent = this.languageLabel(option);
      row.append(name, language);
      return row;
    }));
    this.renderValue();
    this.setDisabled(this.disabled);
  }

  setDisabled(value: boolean) {
    this.disabled = value || !this.options.length;
    this.button.disabled = this.disabled;
    if (this.disabled) this.close();
  }

  private languageLabel(option: EditionOption) {
    return this.languageName(option.language) + (option.original ? ", Original" : "");
  }

  private renderValue() {
    const option = this.options.find(item => item.language === this.selected);
    this.name.textContent = option?.title ?? "";
    this.name.title = option?.title ?? "";
    this.language.textContent = option ? this.languageLabel(option) : "";
    for (const [index, row] of Array.from(this.list.children).entries()) {
      row.setAttribute("aria-selected", String(this.options[index].language === this.selected));
    }
  }

  private show() {
    if (this.disabled) return;
    this.open = true;
    this.active = Math.max(0, this.options.findIndex(item => item.language === this.selected));
    this.list.hidden = false;
    this.button.setAttribute("aria-expanded", "true");
    this.host.classList.toggle("opens-up", this.button.getBoundingClientRect().bottom + Math.min(this.list.scrollHeight, 240) > innerHeight);
    this.markActive();
  }

  private close() {
    this.open = false;
    this.list.hidden = true;
    this.button.setAttribute("aria-expanded", "false");
    this.button.removeAttribute("aria-activedescendant");
    this.host.classList.remove("opens-up");
  }

  private markActive() {
    for (const [index, row] of Array.from(this.list.children).entries()) {
      row.classList.toggle("active", index === this.active);
    }
    const row = this.list.children[this.active] as HTMLElement | undefined;
    if (!row) return;
    this.button.setAttribute("aria-activedescendant", row.id);
    if (row.offsetTop < this.list.scrollTop) this.list.scrollTop = row.offsetTop;
    else if (row.offsetTop + row.offsetHeight > this.list.scrollTop + this.list.clientHeight)
      this.list.scrollTop = row.offsetTop + row.offsetHeight - this.list.clientHeight;
  }

  private choose(index: number) {
    const option = this.options[index];
    if (!option) return;
    const changed = this.selected !== option.language;
    this.selected = option.language;
    this.renderValue();
    this.close();
    this.button.focus();
    if (changed) this.onChange();
  }

  private keydown(event: KeyboardEvent) {
    if (event.key === "Escape" || event.key === "Tab") {
      if (this.open && event.key === "Escape") event.preventDefault();
      this.close();
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (!this.open) this.show();
      else {
        this.active = Math.max(0, Math.min(this.options.length - 1, this.active + (event.key === "ArrowDown" ? 1 : -1)));
        this.markActive();
      }
    } else if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      if (this.open) this.choose(this.active); else this.show();
    } else if (event.key === "Home" || event.key === "End") {
      if (!this.open) return;
      event.preventDefault();
      this.active = event.key === "Home" ? 0 : this.options.length - 1;
      this.markActive();
    }
  }
}
