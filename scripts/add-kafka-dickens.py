"""Rebuild the Kafka and Dickens catalog entries from documented sources.

Requires Python 3, beautifulsoup4 and curl. Machine editions use the checked-in
translation data. See translate-kafka.py to regenerate those drafts.
"""
import importlib.util
import json
import re
from pathlib import Path
from urllib.parse import urlencode
from zipfile import ZipFile
import xml.etree.ElementTree as ET

from bs4 import BeautifulSoup

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("expand_library", ROOT / "scripts/expand-library.py")
lib = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lib)
MANIFEST = ROOT / "scripts/kafka-dickens.json"


def pg_chapters(path, pattern, minimum, stop):
    soup = BeautifulSoup(path.read_bytes(), "html.parser")
    has_numbered_notes = any(re.match(r"\s*\[\d+\]", p.get_text()) for p in soup.select("p"))
    headings = [h for h in soup.select("h2, h3, p")
                if re.fullmatch(pattern, lib.normalized(h.get_text(" ", strip=True)), re.I)]
    if len(headings) != minimum:
        raise ValueError(f"{path}: expected {minimum} headings, found {len(headings)}")
    selected = {id(h) for h in headings}
    chapters = []
    for h in headings:
        paragraphs = []
        for el in h.find_all_next(["h1", "h2", "h3", "h4", "p", "pre"]):
            if id(el) in selected or el.find_previous(id="pg-end-separator"):
                break
            if el.name.startswith("h") and re.search(stop, lib.normalized(el.get_text(" ", strip=True)), re.I):
                break
            if el.name not in {"p", "pre"} or el.find_parent(class_=lambda c: c and ("footnote" in c or "note" in c)):
                continue
            if has_numbered_notes and re.match(r"\s*\[\d+\]", el.get_text()):
                continue
            for marker in el.select(".pagenum, .pageNum, .PageNumber, sup, .footnote, .footnotes, a.pgfnanchor, a.fnanchor"):
                marker.decompose()
            for paragraph in lib.html_paragraphs(el):
                if has_numbered_notes:
                    paragraph = lib.normalized(re.sub(r"\[\d+\]", "", paragraph))
                if paragraph:
                    paragraphs.append(paragraph)
        if not paragraphs:
            raise ValueError(f"{path}: empty {h.get_text()}")
        chapters.append((lib.normalized(h.get_text(" ", strip=True)), paragraphs))
    return chapters


def lonnrot(entry, refresh):
    chapters = []
    for number, slug in entry["volumes"]:
        url = f"https://asiasanasto.fi/api/kirjat/{slug}/download"
        path = lib.download(f"lonnrot-{number}.txt", url, refresh)
        raw = path.read_bytes().decode("utf-8-sig").replace("\r\r\n", "\n").replace("\r\n", "\n").replace("\r", "\n")
        matches = list(re.finditer(r"^[A-ZÄÖ]+(?: [A-ZÄÖ]+)* LUKU$", raw, re.M))
        if len(matches) != 29 and len(matches) != 30:
            raise ValueError(f"{number}: unexpected chapter count {len(matches)}")
        for i, match in enumerate(matches):
            end = matches[i + 1].start() if i + 1 < len(matches) else len(raw)
            body = raw[match.end():end].replace("_Edellisen osan loppu_", "").strip()
            paragraphs = [lib.normalized(p).replace("_", "") for p in re.split(r"\n\s*\n", body) if p.strip()]
            chapters.append((match.group(), paragraphs))
    if len(chapters) != 59:
        raise ValueError(f"Great Expectations: expected 59 chapters, got {len(chapters)}")
    return chapters


def standard(entry, refresh):
    path = lib.download("kafka-castle-standard.zip", entry["download"], refresh)
    chapters = []
    with ZipFile(path) as z:
        names = [n for n in z.namelist() if re.search(r"/src/epub/text/chapter-\d+\.xhtml$", n)]
        names.sort(key=lambda n: int(re.search(r"chapter-(\d+)", n).group(1)))
        for n in names:
            soup = BeautifulSoup(z.read(n), "html.parser")
            heading = soup.select_one("h2").get_text(" ", strip=True)
            chapters.append((heading, lib.html_paragraphs(soup)))
    if len(chapters) != 18:
        raise ValueError("Unexpected Castle chapter count")
    return chapters


def wikiwhole(entry, refresh):
    # Some Wikisource exports put the entire book into one spine document.
    url = "https://ws-export.wmcloud.org/?" + urlencode(dict(lang=entry["language"], page=entry["page"], format="epub"))
    path = lib.download(entry["language"] + "-" + entry["work"] + ".epub", url, refresh)
    chapters = []
    for name, soup in lib.spine_documents(path):
        if not re.search(r"/c0_.*\.xhtml$", name):
            continue
        for marker in soup.select(".PageNumber, .pageNum, .mw-editsection, .ws-pagenum, .footnotes, .references, sup"):
            marker.decompose()
        current = None
        for element in soup.select("h3, p, pre"):
            if element.name == "h3":
                title = lib.normalized(element.get_text(" ", strip=True))
                current = (title, []) if re.match(entry["pattern"], title, re.I) else None
                if current:
                    chapters.append(current)
            elif current:
                current[1].extend(lib.html_paragraphs(element))
    if len(chapters) != entry["minimum"] or any(not p for _, p in chapters):
        raise ValueError(f"{path}: unexpected chapters {len(chapters)}")
    return chapters


def htmlsections(entry, refresh):
    path = lib.download(entry["cache"], entry["source"], refresh)
    soup = BeautifulSoup(path.read_bytes(), "html.parser")
    article = soup.select_one("article.book-article")
    if not article:
        raise ValueError(f"{path}: missing article")
    chapters = []
    current = None
    for element in article.select("h2, p"):
        if element.name == "h2":
            title = lib.normalized(element.get_text(" ", strip=True)).rstrip(" #")
            current = (title, []) if re.fullmatch(entry["pattern"], title) else None
            if current:
                chapters.append(current)
        elif current:
            current[1].extend(lib.html_paragraphs(element))
    if len(chapters) != entry["minimum"] or any(not p for _, p in chapters):
        raise ValueError(f"{path}: unexpected chapters {len(chapters)}")
    return chapters


def wolnexml(entry, refresh):
    slug = entry["slug"]
    path = lib.download(f"{slug}.xml", f"https://wolnelektury.pl/media/book/xml/{slug}.xml", refresh)
    body = ET.parse(path).getroot().find("opowiadanie")
    if body is None:
        raise ValueError(f"{path}: missing body")

    def plain(element):
        parts = [element.text or ""]
        for child in element:
            if child.tag != "pt":  # Editorial footnotes
                parts.append(plain(child))
            parts.append(child.tail or "")
        return "".join(parts)

    chapters = []
    current = None
    for element in body:
        if element.tag == "naglowek_rozdzial":
            title = lib.normalized(plain(element))
            if not title.startswith("Rozdział "):
                break  # Translator's afterword
            current = (title, [])
            chapters.append(current)
        elif current and element.tag in {"akap", "akap_dialog"}:
            paragraph = lib.normalized(plain(element))
            if paragraph:
                current[1].append(paragraph)
    if len(chapters) != entry["minimum"] or any(not p for _, p in chapters):
        raise ValueError(f"{path}: unexpected chapters {len(chapters)}")
    return chapters


def build(entry, refresh):
    if entry["kind"] == "pgchap":
        n = entry["number"]
        path = lib.download(f"pg{n}.html", f"https://www.gutenberg.org/cache/epub/{n}/pg{n}-images.html", refresh)
        return pg_chapters(path, entry["pattern"], entry["minimum"], entry.get("stop", r"^THE FULL PROJECT GUTENBERG"))
    if entry["kind"] == "lonnrot":
        return lonnrot(entry, refresh)
    if entry["kind"] == "standard":
        return standard(entry, refresh)
    if entry["kind"] == "wikiwhole":
        return wikiwhole(entry, refresh)
    if entry["kind"] == "htmlsections":
        return htmlsections(entry, refresh)
    if entry["kind"] == "wolnexml":
        return wolnexml(entry, refresh)
    if entry["kind"] == "machine":
        data = json.loads((ROOT / entry["data"]).read_text())
        return [(c["title"], c["paragraphs"]) for c in data]
    if entry["kind"] == "wiki":
        # The German export uses a different class for printed page numbers.
        chapters = lib.build(entry, refresh)
        chapters = [(title, [lib.normalized(re.sub(r"\[\d+\]", "", p)) for p in paras])
                    for title, paras in chapters]
        if entry.get("merge_first"):
            chapters[0] = (chapters[0][0] + " / " + chapters[1][0], chapters[0][1] + chapters[1][1])
            del chapters[1]
        return chapters
    return lib.build(entry, refresh)


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true")
    args = parser.parse_args()
    catalog = json.loads(lib.CATALOG.read_text())
    works = {w["id"]: w for w in catalog}
    for item in json.loads(MANIFEST.read_text()):
        if not item.get("catalog", True):
            continue
        work = item["id"]
        if work in works:
            works[work].update({k: item[k] for k in ("title", "author", "originalLanguage")})
        else:
            works[work] = {k: item[k] for k in ("id", "title", "author", "originalLanguage")}
            works[work]["editions"] = []
            catalog.append(works[work])
        for entry in item["editions"]:
            chapters = build(dict(entry, work=work), args.refresh)
            if sum(len(p) for _, paras in chapters for p in paras) < 5000:
                raise ValueError(f"{work}/{entry['language']}: incomplete text")
            if not re.search(r"[.!?…][\"'»”’)]*$", chapters[-1][1][-1]):
                raise ValueError(f"{work}/{entry['language']}: possibly truncated ending")
            lang = entry["language"]
            lib.writer.write_epub(work, lang, entry["title"], item["author"], chapters,
                                  source_url=entry["source"], rights=entry["rights"])
            edition = {k: entry[k] for k in ("language", "title", "source", "rights")}
            edition["file"] = f"books/{work}/{lang}.epub"
            editions = works[work]["editions"]
            editions[:] = [e for e in editions if e["language"] != lang] + [edition]
    lib.CATALOG.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
