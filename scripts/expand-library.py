"""Rebuild curated translations. Requires Python 3 and beautifulsoup4.

Downloads are cached in target/catalog-expansion. Use --refresh to replace them.
The source manifest records the edition and its attribution for each work.
"""
import argparse
import importlib.util
import json
import posixpath
import re
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import urlencode
from zipfile import ZipFile

from bs4 import BeautifulSoup

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "target/catalog-expansion"
CATALOG = ROOT / "web/public/library/catalog.json"
MANIFEST = ROOT / "scripts/library-translations.json"
spec = importlib.util.spec_from_file_location("literary_examples", ROOT / "scripts/import-literary-examples.py")
writer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(writer)


def download(key, url, refresh):
    CACHE.mkdir(parents=True, exist_ok=True)
    path = CACHE / key
    if refresh or not path.exists():
        temp = path.with_suffix(path.suffix + ".tmp")
        subprocess.run(["curl", "-fsSL", "--retry", "2", "--max-time", "120", url, "-o", str(temp)], check=True)
        temp.replace(path)
    return path


def normalized(value):
    return re.sub(r"\s+", " ", value).strip()


def html_paragraphs(soup):
    for el in soup.select("style, script, sup, .reference, .references, .mw-references-wrap, .pagenum, .ws-pagenum, .mw-editsection, .interwiki-extra, .page-contains-image, .ws-noexport, .noprint, .anchor, .footnote, .footnotes, .annotation, .annotations"):
        el.decompose()
    result = []
    if soup.name in {"p", "pre"}:
        soup = BeautifulSoup(str(soup), "html.parser")
    for p in soup.select("p, pre, .stanza"):
        if p.find_parent(class_="stanza"):
            continue
        for marker in p.select("._tb"):
            marker.replace_with("|||PARA|||")
        for br in p.select("br"):
            br.replace_with("\n")
        text = p.get_text()
        for part in re.split(r"\|\|\|PARA\|\|\||\n\s*\n", text):
            value = normalized(part)
            if value and not re.fullmatch(r"[\d\s\[\]•*]+", value):
                result.append(value)
    return result


def spine_documents(path):
    with ZipFile(path) as z:
        container = ET.fromstring(z.read("META-INF/container.xml"))
        opf = next(e.attrib["full-path"] for e in container.iter() if e.tag.endswith("rootfile"))
        package = ET.fromstring(z.read(opf))
        items = {e.attrib["id"]: e.attrib["href"] for e in package.iter() if e.tag.endswith("}item")}
        seen = set()
        for ref in (e for e in package.iter() if e.tag.endswith("}itemref")):
            name = posixpath.normpath(posixpath.join(posixpath.dirname(opf), items[ref.attrib["idref"]]))
            if name not in seen and name.endswith((".xhtml", ".html")):
                seen.add(name)
                yield name, BeautifulSoup(z.read(name), "html.parser")


def wiki_sections(path, pattern, minimum, start_text=None):
    sections = []
    for name, soup in spine_documents(path):
        if not re.search(pattern, posixpath.basename(name), re.I):
            continue
        title = normalized(soup.title.get_text()) if soup.title else "Chapter"
        paras = html_paragraphs(soup)
        if start_text:
            index = next((i for i, p in enumerate(paras) if re.search(start_text, p, re.I)), None)
            if index is None:
                raise ValueError(f"{path.name}: start text not found")
            paras = paras[index:]
        if sum(map(len, paras)) >= 150:
            sections.append((title, paras))
    if len(sections) < minimum:
        raise ValueError(f"{path.name}: only {len(sections)} sections, expected {minimum}")
    return sections


def wolne_sections(path):
    chapters = []
    for name, soup in spine_documents(path):
        if not re.search(r"/part\d+\.xhtml$", name):
            continue
        body = soup.select_one("#book-text")
        if not body:
            continue
        h = body.select_one("h2, h3")
        if not h:
            continue
        title = normalized(h.get_text(" ", strip=True))
        if re.search(r"^(Od tłumacza|Przedmowa|Do wahającego się czytelnika)$", title, re.I):
            continue
        paras = html_paragraphs(body)
        if sum(map(len, paras)) >= 150:
            chapters.append((title, paras))
    if not chapters:
        raise ValueError(f"{path.name}: no literary text")
    return chapters


def gutenberg_sections(path, pattern, minimum):
    soup = BeautifulSoup(path.read_bytes(), "html.parser")
    headings = [h for h in soup.select("h2") if re.search(pattern, normalized(h.get_text(" ")), re.I)]
    chapters = []
    for heading in headings:
        paras = []
        for el in heading.find_all_next(["h1", "h2", "p", "pre"]):
            if el.name in ("h1", "h2"):
                break
            if el.find_parent(class_=lambda c: c and "footnote" in c):
                continue
            paras.extend(html_paragraphs(el))
        if paras:
            chapters.append((normalized(heading.get_text(" ")), paras))
    if len(chapters) < minimum:
        raise ValueError(f"{path.name}: only {len(chapters)} chapters")
    return chapters


def tei_sections(path, start, stop=None, drop_initial=0):
    root = ET.parse(path).getroot()
    tag = lambda e: e.tag.split("}")[-1]
    text = next(e for e in root.iter() if tag(e) == "text")
    chapters, heading, paras = [], "", []
    started = False
    stopped = False

    def plain(e):
        parts = [e.text or ""]
        for child in e:
            if tag(child) not in {"note", "pb", "lb", "figure", "ref", "fw"}:
                parts.append(plain(child))
            elif tag(child) == "lb":
                parts.append(" ")
            parts.append(child.tail or "")
        return "".join(parts)

    def visit(e):
        nonlocal heading, paras, started, stopped
        if stopped:
            return
        t = tag(e)
        if t in {"front", "back", "note", "figure", "fw", "titlePage"} or e.get("type") in {"footnotes", "notes"}:
            return
        if t in {"head", "h2", "h3", "h4"}:
            value = normalized(plain(e))
            if started and stop and re.search(stop, value, re.I):
                stopped = True
                return
            if re.fullmatch(r"(?:Fußnoten|Anmerkungen|Notes)", value, re.I):
                return
            if not started:
                if not re.search(start, value, re.I):
                    return
                started = True
            if paras:
                chapters.append((heading, paras))
                paras = []
            heading = (heading + " · " + value) if heading and not paras and not chapters else value
            return
        if t in {"p", "ab", "lg"}:
            if started:
                value = normalized(plain(e))
                if value:
                    paras.append(value)
            return
        for child in e:
            visit(child)

    visit(text)
    if paras:
        chapters.append((heading, paras))
    if drop_initial and chapters:
        chapters[0] = (chapters[0][0], chapters[0][1][drop_initial:])
    if not chapters or sum(len(p) for _, paras in chapters for p in paras) < 5000:
        raise ValueError(f"{path.name}: incomplete TEI text")
    return chapters


def build(entry, refresh):
    kind = entry["kind"]
    if kind == "wiki":
        url = "https://ws-export.wmcloud.org/?" + urlencode(dict(lang=entry["language"], page=entry["page"], format="epub"))
        path = download(entry["language"] + "-" + entry["work"] + ".epub", url, refresh)
        chapters = wiki_sections(path, entry["pattern"], entry["minimum"], entry.get("start_text"))
        for supplement in entry.get("supplements", []):
            page = supplement["page"]
            url = "https://ws-export.wmcloud.org/?" + urlencode(dict(lang=entry["language"], page=page, format="epub"))
            extra = download(supplement["cache"], url, refresh)
            parts = wiki_sections(extra, r"^c0_.*\.xhtml$", 1)
            chapters[supplement["position"]:supplement["position"]] = [(supplement["title"], parts[0][1])]
        return chapters
    if kind == "wolne":
        slug = entry["slug"]
        path = download("wl-" + slug + ".epub", f"https://wolnelektury.pl/media/book/epub/{slug}.epub", refresh)
        return wolne_sections(path)
    if kind == "gutenberg":
        number = entry["number"]
        path = download(f"pg{number}.html", f"https://www.gutenberg.org/cache/epub/{number}/pg{number}-images.html", refresh)
        return gutenberg_sections(path, entry["pattern"], entry["minimum"])
    if kind == "textgrid":
        identifier = entry["id"]
        path = download(identifier + "-data.xml", f"https://textgridlab.org/1.0/tgcrud-public/rest/textgrid:{identifier}/data", refresh)
        return tei_sections(path, entry["start"], entry.get("stop"), entry.get("drop_initial_paragraphs", 0))
    raise ValueError(kind)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true")
    args = parser.parse_args()
    catalog = json.loads(CATALOG.read_text())
    works = {w["id"]: w for w in catalog}
    for entry in json.loads(MANIFEST.read_text()):
        work, language = entry["work"], entry["language"]
        chapters = build(entry, args.refresh)
        if sum(len(p) for _, paras in chapters for p in paras) < 1000:
            raise ValueError(f"{work}/{language}: text too short")
        writer.write_epub(work, language, entry["title"], works[work]["author"], chapters,
                          source_url=entry["source"], rights=entry["rights"])
        edition = dict(language=language, file=f"books/{work}/{language}.epub",
                       title=entry["title"], source=entry["source"], rights=entry["rights"])
        editions = works[work]["editions"]
        editions[:] = [e for e in editions if e["language"] != language] + [edition]
    CATALOG.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
