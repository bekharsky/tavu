"""Generate two original, redistributable sample editions."""
from pathlib import Path
from zipfile import ZipFile, ZIP_STORED, ZIP_DEFLATED
from xml.sax.saxutils import escape

root = Path(__file__).resolve().parents[1] / "web/public/samples"
root.mkdir(parents=True, exist_ok=True)
editions = {
    "source": ("en", "The Lantern Garden", [
        ("The Gate", ["Mira opened the garden gate. A small lantern hung from the branch.",
                      "The path was wet after the rain. She walked toward the old stone wall."]),
        ("The Letter", ["A letter lay beneath the lantern. Its paper smelled of pine.",
                        "Mira read the first line twice. Then she folded the letter."])]),
    "target": ("fi", "Lyhtypuutarha", [
        ("Portti", ["Mira avasi puutarhan portin. Oksalla riippui pieni lyhty.",
                    "Polku oli märkä sateen jälkeen. Hän käveli kohti vanhaa kivimuuria."]),
        ("Kirje", ["Lyhdyn alla oli kirje. Paperi tuoksui männyltä.",
                   "Mira luki ensimmäisen rivin kahdesti. Sitten hän taittoi kirjeen."])])
}
for name, (lang, title, chapters) in editions.items():
    with ZipFile(root / f"{name}.epub", "w") as z:
        z.writestr("mimetype", "application/epub+zip", compress_type=ZIP_STORED)
        def put(path, data):
            z.writestr(path, data, compress_type=ZIP_DEFLATED)
        put("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        manifest, spine, nav = "", "", ""
        for i, (heading, paragraphs) in enumerate(chapters):
            body = f"<h1>{escape(heading)}</h1>" + "".join(f"<p>{escape(p)}</p>" for p in paragraphs)
            put(f"OEBPS/c{i}.xhtml", f'<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>{escape(heading)}</title></head><body>{body}</body></html>')
            manifest += f'<item id="c{i}" href="c{i}.xhtml" media-type="application/xhtml+xml"/>'
            spine += f'<itemref idref="c{i}"/>'
            nav += f'<li><a href="c{i}.xhtml">{escape(heading)}</a></li>'
        put("OEBPS/nav.xhtml", f'<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><ol>{nav}</ol></nav></body></html>')
        put("OEBPS/content.opf", f'<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">urn:tavu:sample:{name}</dc:identifier><dc:title>{escape(title)}</dc:title><dc:language>{lang}</dc:language></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{manifest}</manifest><spine>{spine}</spine></package>')
