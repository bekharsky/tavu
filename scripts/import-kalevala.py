"""Rebuild the three Kalevala reading editions from public source texts.

Requires beautifulsoup4. Sources are cached under target/kalevala-sources.
Run with --refresh to fetch the source pages again.
"""
import argparse
import importlib.util
import json
import re
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import quote
from urllib.request import Request, urlopen

from bs4 import BeautifulSoup

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "target/kalevala-sources"
RU = "https://ru.wikisource.org/wiki/Калевала_(Лённрот;_Бельский)"
FI = "https://www.gutenberg.org/cache/epub/7000/pg7000-images.html"
EN = "https://www.gutenberg.org/cache/epub/5186/pg5186-images.html"
spec = importlib.util.spec_from_file_location("literary", ROOT / "scripts/import-literary-examples.py")
literary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(literary)


def page(name, url, refresh):
    CACHE.mkdir(parents=True, exist_ok=True)
    path = CACHE / (name + ".html")
    if refresh or not path.exists():
        request = Request(quote(url, safe=":/;_()%"), headers={"User-Agent": "TavuLibrary/1.0 (literary research)"})
        for attempt in range(5):
            try:
                with urlopen(request, timeout=60) as response:
                    data = response.read()
                path.write_bytes(data)
                break
            except OSError:
                if attempt == 4:
                    raise
                time.sleep(2 ** attempt)
    return BeautifulSoup(path.read_bytes(), "html.parser")


def lines(paragraph):
    # Work on a copy: only explicit HTML breaks are verse boundaries.
    node = BeautifulSoup(str(paragraph), "html.parser")
    for element in node.select("sup, .reference, .mw-editsection, .pagenum, script, style"):
        element.decompose()
    for br in node.select("br"):
        br.replace_with("\u0000")
    return [" ".join(part.split()) for part in node.get_text().split("\u0000") if part.strip()]


def grouped(heading, verse_lines):
    if len(verse_lines) < 20:
        raise ValueError(f"Too few verse lines in {heading}: {len(verse_lines)}")
    return heading, ["\n".join(verse_lines[i:i+4]) for i in range(0, len(verse_lines), 4)]


def finnish(soup):
    headings = [p for p in soup.select("p") if len(p.get_text(" ", strip=True)) < 65
                and re.fullmatch(r"\w+ runo", p.get_text(" ", strip=True), re.I)]
    if len(headings) != 50:
        raise ValueError(f"Finnish runes: {len(headings)}")
    chapters = []
    for i, heading in enumerate(headings):
        verse = []
        for p in heading.find_all_next("p"):
            if i < 49 and p is headings[i+1]:
                break
            if "*** END OF THE PROJECT GUTENBERG" in p.get_text():
                break
            if p.find("br"):
                verse.extend(lines(p))
        chapters.append(grouped(f"Runo {i+1}", verse))
    return chapters


def english(soup):
    headings = [h for h in soup.select("h2") if re.match(r"^RUNE [IVXLCDM]+\.", h.get_text(" ", strip=True))]
    proem = next(h for h in soup.select("h2") if h.get_text(strip=True) == "PROEM")
    if len(headings) != 50:
        raise ValueError(f"English runes: {len(headings)}")
    def collect(start, stop):
        verse = []
        for el in start.find_all_next(["p", "h2"]):
            if el is stop or el.name == "h2":
                break
            if el.find("br"):
                verse.extend(lines(el))
        return verse
    chapters = []
    for i, heading in enumerate(headings):
        verse = collect(proem, heading) if i == 0 else []
        verse.extend(collect(heading, headings[i+1] if i < 49 else None))
        chapters.append(grouped(f"Rune {i+1}", verse))
    return chapters


def russian(refresh):
    index = page("ru-index", RU, refresh)
    links = dict.fromkeys(a["href"] for a in index.select(".mw-parser-output a[href]")
                          if re.fullmatch(r"Руна [а-яё ]+", a.get_text(" ", strip=True), re.I)
                          and "/wiki/" in a["href"])
    if len(links) != 50:
        raise ValueError(f"Russian runes: {len(links)}")
    def load(item):
        i, href = item
        soup = page(f"ru-{i+1:02}", "https://ru.wikisource.org" + href, refresh)
        poems = soup.select(".poem")
        verse = [line for poem in poems for p in poem.select("p") for line in lines(p)]
        return grouped(f"Руна {i+1}", verse)
    with ThreadPoolExecutor(max_workers=3) as pool:
        return list(pool.map(load, enumerate(links)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true")
    refresh = parser.parse_args().refresh
    editions = [("fi", "Kalevala", "Elias Lönnrot", FI, finnish(page("fi", FI, refresh)),
                 "Elias Lönnrot (1802–1884), 1849 edition. Public domain."),
                ("en", "Kalevala", "Elias Lönnrot; John Martin Crawford, translator", EN,
                 english(page("en", EN, refresh)), "John Martin Crawford (1845–1916), 1888 translation via German. Public domain."),
                ("ru", "Калевала", "Элиас Лённрот; Леонид Бельский, переводчик", RU,
                 russian(refresh), "Леонид Бельский (1855–1916), перевод 1888 года. Общественное достояние. Транскрипция: участники Викитеки, https://creativecommons.org/licenses/by-sa/4.0/ . Строки сгруппированы по четыре.")]
    for lang, title, author, url, chapters, rights in editions:
        literary.write_epub("kalevala", lang, title, author, chapters, url, rights, verse=True)
        print(lang, "lines:", sum(len(p.splitlines()) for _, paras in chapters for p in paras))
    catalog_path = ROOT / "web/public/library/catalog.json"
    catalog = json.loads(catalog_path.read_text())
    work = next(w for w in catalog if w["id"] == "kalevala")
    work["editions"] = [dict(language=lang, title=title, file=f"books/kalevala/{lang}.epub",
                             source=url, rights=rights) for lang, title, _, url, _, rights in editions]
    catalog_path.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
