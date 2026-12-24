"""Rebuild the literary examples from their documented sources.

Requires Python 3 and beautifulsoup4. Downloaded source HTML is cached under
target/literary-sources. Pass --refresh to download again.
"""
import argparse
import re
from pathlib import Path
from urllib.request import Request, urlopen
from xml.sax.saxutils import escape
from zipfile import ZipFile, ZipInfo, ZIP_STORED, ZIP_DEFLATED

from bs4 import BeautifulSoup

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "target/literary-sources"
LIB = ROOT / "web/public/library/books"
URLS = {
    **{f"white-{i}": f"https://ilibrary.ru/text/29/p.{i}/index.html" for i in range(1, 6)},
    "white-fi": "https://www.gutenberg.org/cache/epub/27319/pg27319-images.html",
    "poe-en": "https://www.gutenberg.org/cache/epub/2147/pg2147-images.html",
    "poe-ru": "https://ru.wikisource.org/wiki/Золотой_жук_(По;_Бальмонт)",
    "holmes-en": "https://www.gutenberg.org/cache/epub/2097/pg2097-images.html",
    "holmes-fr": "https://www.gutenberg.org/cache/epub/76433/pg76433-images.html",
    "scandal-en": "https://www.gutenberg.org/cache/epub/1661/pg1661-images.html",
    "scandal-ru": "https://ru.wikisource.org/wiki/Скандальная_история_в_княжестве_О..._(Дойль;_Латернер)",
}


def source(name, refresh):
    from urllib.parse import quote
    CACHE.mkdir(parents=True, exist_ok=True)
    path = CACHE / (name + ".html")
    if refresh or not path.exists():
        url = quote(URLS[name], safe=":/;_()")
        with urlopen(Request(url, headers={"User-Agent": "Mozilla/5.0"}), timeout=60) as response:
            path.write_bytes(response.read())
    return BeautifulSoup(path.read_bytes(), "html.parser")


def plain(node):
    # Gutenberg uses line breaks for verse and displayed text.
    for br in node.select("br, c"):
        br.replace_with("\n")
    for unwanted in node.select("sup, .reference, .mw-editsection, .pagenum, script, style"):
        unwanted.decompose()
    return re.sub(r"[\s\u00a0]+", " ", node.get_text()).strip()


def gutenberg_sections(soup, starts, end):
    headings = soup.select("h2")
    selected = [h for h in headings if any(re.search(p, h.get_text(" ", strip=True), re.I) for p in starts)]
    if not selected:
        raise ValueError(f"No chapters found for {starts}")
    sections = []
    for h in selected:
        title = h.get_text(" ", strip=True)
        paragraphs = []
        for el in h.find_all_next(["h2", "p", "pre"]):
            if el.name == "h2":
                break
            if el.find_parent(class_=lambda c: c and ("footnote" in c or "footnotes" in c)):
                continue
            value = el.get_text().strip() if el.name == "pre" else plain(el)
            if value and value != "FIN":
                paragraphs.append(value)
        if not paragraphs:
            raise ValueError(f"Empty chapter {title}")
        sections.append((title, paragraphs))
    return sections


def white_russian(refresh):
    result = []
    for i in range(1, 6):
        soup = source(f"white-{i}", refresh)
        text = soup.select_one("#text")
        heading = text.select_one("h3").get_text(" ", strip=True)
        paras = [plain(p) for p in text.find_all("z", recursive=False)]
        result.append((heading, [p for p in paras if p]))
    return result


def poe_russian(refresh):
    soup = source("poe-ru", refresh)
    text = soup.select_one("div.text")
    for el in text.select("ol.references, .mw-references-wrap, .noprint"):
        el.decompose()
    paras = []
    started = False
    for el in text.find_all(recursive=False):
        if el.name == "hr":
            break
        if el.name == "div" and "align-right" in el.get("class", []):
            started = True
        if not started:
            continue
        if el.name in ("dl", "ul"):
            value = "\n".join(plain(item) for item in el.select("dt, dd, li"))
        elif el.name in ("p", "div"):
            value = plain(el)
        else:
            continue
        if value:
            paras.append(value)
    if not paras or "Тарантул" not in paras[0]:
        raise ValueError("Missing Russian epigraph")
    return [("Золотой жук", paras)]


def scandal_russian(refresh):
    text = source("scandal-ru", refresh).select_one("div.text")
    for el in text.select("ol.references, .mw-references-wrap, .noprint"):
        el.decompose()
    paragraphs = [plain(p) for p in text.select("p")]
    paragraphs = [p for p in paragraphs if p]
    if not paragraphs or not paragraphs[0].startswith("Я только что женился"):
        raise ValueError("Unexpected Russian Scandal text")
    return [("Скандальная история в княжестве О...", paragraphs)]


def write_epub(work, lang, title, author, chapters, source_url="", rights="", verse=False):
    path = LIB / work / (lang + ".epub")
    path.parent.mkdir(parents=True, exist_ok=True)

    def put(z, name, data, method=ZIP_DEFLATED):
        info = ZipInfo(name, (2026, 1, 1, 0, 0, 0))
        info.compress_type = method
        z.writestr(info, data.encode("utf-8"))

    with ZipFile(path, "w") as z:
        put(z, "mimetype", "application/epub+zip", ZIP_STORED)
        put(z, "META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        manifest, spine, nav = "", "", ""
        for i, (heading, paragraphs) in enumerate(chapters):
            def paragraph_html(p):
                def line_html(line):
                    return re.sub(r" {2,}", lambda m: "&#160;" * len(m.group()), escape(line))
                opening = '<p class="verse">' if verse else "<p>"
                return opening + "<br/>".join(line_html(line) for line in p.splitlines()) + "</p>"
            body = f"<h1>{escape(heading)}</h1>" + "".join(paragraph_html(p) for p in paragraphs)
            put(z, f"OEBPS/c{i}.xhtml", f'<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="{lang}"><head><title>{escape(heading)}</title></head><body epub:type="bodymatter">{body}</body></html>')
            manifest += f'<item id="c{i}" href="c{i}.xhtml" media-type="application/xhtml+xml"/>'
            spine += f'<itemref idref="c{i}"/>'
            nav += f'<li><a href="c{i}.xhtml">{escape(heading)}</a></li>'
        put(z, "OEBPS/nav.xhtml", f'<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><ol>{nav}</ol></nav></body></html>')
        extra_metadata = (f"<dc:source>{escape(source_url)}</dc:source>" if source_url else "") + (f"<dc:rights>{escape(rights)}</dc:rights>" if rights else "")
        put(z, "OEBPS/content.opf", f'<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">urn:tavu:{work}:{lang}</dc:identifier><dc:title>{escape(title)}</dc:title><dc:creator>{escape(author)}</dc:creator><dc:language>{lang}</dc:language>{extra_metadata}<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{manifest}</manifest><spine>{spine}</spine></package>')
    print(f"{work}/{lang}: {len(chapters)} chapters, {sum(len(p) for _, p in chapters)} paragraphs")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true")
    refresh = parser.parse_args().refresh
    fi = gutenberg_sections(source("white-fi", refresh), [r"^ENSIMÄINEN YÖ", r"^TOINEN YÖ", r"^NASTJENKAN HISTORIA", r"^KOLMAS YÖ", r"^NELJÄS YÖ", r"^AAMU"], r"")
    # Nastjenka's story is part of the second night in the Russian edition.
    assert len(fi) == 6
    fi[1][1].extend(fi[2][1])
    del fi[2]
    write_epub("white-nights", "ru", "Белые ночи", "Фёдор Достоевский", white_russian(refresh))
    write_epub("white-nights", "fi", "Valkoisia öitä", "F. M. Dostojevski", fi)
    en_poe = gutenberg_sections(source("poe-en", refresh), [r"^THE GOLD-BUG$"], r"")
    assert len(en_poe) == 1
    write_epub("the-gold-bug", "en", "The Gold-Bug", "Edgar Allan Poe", en_poe)
    write_epub("the-gold-bug", "ru", "Золотой жук", "Эдгар Аллан По", poe_russian(refresh))
    en = gutenberg_sections(source("holmes-en", refresh), [r"^Chapter [IVX]+ "], r"")
    fr = gutenberg_sections(source("holmes-fr", refresh), [r"^[IVX]+ (?!NOTES)"], r"")
    assert len(en) == len(fr) == 12, (len(en), len(fr))
    write_epub("the-sign-of-the-four", "en", "The Sign of the Four", "Arthur Conan Doyle", en)
    write_epub("the-sign-of-the-four", "fr", "La marque des quatre", "Arthur Conan Doyle", fr)
    scandal = gutenberg_sections(source("scandal-en", refresh), [r"^I\. A SCANDAL IN BOHEMIA$"], r"")
    assert len(scandal) == 1
    write_epub("a-scandal-in-bohemia", "en", "A Scandal in Bohemia", "Arthur Conan Doyle", scandal)
    write_epub("a-scandal-in-bohemia", "ru", "Скандальная история в княжестве О...", "Артур Конан Дойль", scandal_russian(refresh))


if __name__ == "__main__":
    main()
