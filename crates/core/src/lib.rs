use percent_encoding::percent_decode_str;
use scraper::{Html, Selector};
use serde::{Deserialize, Serialize};
use std::io::{Cursor, Read, Write};
use unicode_segmentation::UnicodeSegmentation;
use wasm_bindgen::prelude::*;
use zip::{write::SimpleFileOptions, CompressionMethod, ZipArchive, ZipWriter};

const MAX_ARCHIVE: usize = 128 * 1024 * 1024;
const MAX_ENTRY: u64 = 32 * 1024 * 1024;
const MAX_TOTAL: u64 = 256 * 1024 * 1024;
const MAX_SEGMENTS: usize = 30_000;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Book {
    pub title: String,
    pub language: String,
    pub chapters: Vec<String>,
    pub segments: Vec<Segment>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Segment {
    pub text: String,
    pub chapter: usize,
    pub paragraph: usize,
    pub kind: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Pair {
    pub source: Vec<usize>,
    pub target: Vec<usize>,
}

fn normalized_path(base: &str, relative: &str) -> Result<String, String> {
    let relative = percent_decode_str(relative.split(['#', '?']).next().unwrap_or(""))
        .decode_utf8()
        .map_err(|_| "Invalid EPUB path")?;
    if relative.starts_with('/') || relative.contains('\\') || relative.contains(':') {
        return Err("Unsafe EPUB path".into());
    }
    let mut parts: Vec<&str> = base.split('/').filter(|s| !s.is_empty()).collect();
    for part in relative.split('/') {
        match part {
            "" | "." => (),
            ".." => {
                if parts.pop().is_none() {
                    return Err("Unsafe EPUB path".into());
                }
            }
            _ => parts.push(part),
        }
    }
    Ok(parts.join("/"))
}

fn read_entry(zip: &mut ZipArchive<Cursor<&[u8]>>, name: &str) -> Result<String, String> {
    let file = zip
        .by_name(name)
        .map_err(|_| format!("Missing EPUB file: {name}"))?;
    if file.size() > MAX_ENTRY {
        return Err("EPUB entry is too large".into());
    }
    let mut data = String::new();
    file.take(MAX_ENTRY + 1)
        .read_to_string(&mut data)
        .map_err(|_| "Invalid EPUB text")?;
    if data.len() as u64 > MAX_ENTRY {
        return Err("EPUB entry is too large".into());
    }
    Ok(data)
}

pub fn parse_book(bytes: &[u8]) -> Result<Book, String> {
    if bytes.len() > MAX_ARCHIVE {
        return Err("EPUB exceeds 128 MB".into());
    }
    let mut zip = ZipArchive::new(Cursor::new(bytes)).map_err(|_| "Invalid EPUB archive")?;
    if zip.len() > 20_000 {
        return Err("Too many EPUB entries".into());
    }
    let mut total = 0u64;
    for i in 0..zip.len() {
        let f = zip.by_index(i).map_err(|_| "Invalid ZIP entry")?;
        if f.enclosed_name().is_none() {
            return Err("Unsafe EPUB path".into());
        }
        total = total.checked_add(f.size()).ok_or("EPUB is too large")?;
        if total > MAX_TOTAL || f.size() > MAX_ENTRY {
            return Err("EPUB is too large".into());
        }
    }
    let container = read_entry(&mut zip, "META-INF/container.xml")?;
    let xml = roxmltree::Document::parse(&container).map_err(|_| "Invalid EPUB container")?;
    let opf_path = xml
        .descendants()
        .find(|n| n.has_tag_name("rootfile"))
        .and_then(|n| n.attribute("full-path"))
        .ok_or("Missing EPUB package")?
        .to_owned();
    let opf_path = normalized_path("", &opf_path)?;
    let opf = read_entry(&mut zip, &opf_path)?;
    let doc = roxmltree::Document::parse(&opf).map_err(|_| "Invalid EPUB package")?;
    let metadata = |name| {
        doc.descendants()
            .find(|n| n.has_tag_name(name))
            .and_then(|n| n.text())
            .unwrap_or("")
            .trim()
            .to_owned()
    };
    let title = metadata("title");
    let language = metadata("language");
    let base = opf_path.rsplit_once('/').map(|v| v.0).unwrap_or("");
    let manifest: std::collections::HashMap<_, _> = doc
        .descendants()
        .filter(|n| n.has_tag_name("item"))
        .filter_map(|n| {
            Some((
                n.attribute("id")?.to_owned(),
                n.attribute("href")?.to_owned(),
            ))
        })
        .collect();
    let spine: Vec<String> = doc
        .descendants()
        .filter(|n| n.has_tag_name("itemref"))
        .filter(|n| n.attribute("linear") != Some("no"))
        .filter_map(|n| manifest.get(n.attribute("idref")?).cloned())
        .collect();
    if spine.is_empty() {
        return Err("EPUB has no reading order".into());
    }
    let blocks = Selector::parse("body h1, body h2, body h3, body h4, body h5, body h6, body p, body li, body blockquote, body pre").unwrap();
    let body_selector = Selector::parse("body").unwrap();
    let skip = Selector::parse("script, style, nav, rt, rp").unwrap();
    let mut chapters = Vec::new();
    let mut segments = Vec::new();
    let mut paragraph = 0;
    for href in spine {
        let path = normalized_path(base, &href)?;
        let html = read_entry(&mut zip, &path)?;
        let parsed = Html::parse_document(&html);
        let mut chapter_segments = Vec::new();
        let mut chapter_title = String::new();
        let chapter = chapters.len();
        let mut add_block = |text: String, kind: &str| {
            let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
            if text.is_empty() {
                return;
            }
            for sentence in text.split_sentence_bounds() {
                // Very long sentences are split at word boundaries for model context.
                let mut chunk = String::new();
                for word in sentence.split_whitespace() {
                    if !chunk.is_empty() && chunk.chars().count() + word.chars().count() > 550 {
                        chapter_segments.push(Segment {
                            text: std::mem::take(&mut chunk),
                            chapter,
                            paragraph,
                            kind: kind.into(),
                        });
                    }
                    if !chunk.is_empty() {
                        chunk.push(' ');
                    }
                    chunk.push_str(word);
                }
                if !chunk.is_empty() {
                    chapter_segments.push(Segment {
                        text: chunk,
                        chapter,
                        paragraph,
                        kind: kind.into(),
                    });
                }
            }
            paragraph += 1;
        };
        let mut found = false;
        for block in parsed.select(&blocks) {
            // Nested paragraphs are processed separately to avoid duplicate text.
            if block.select(&blocks).next().is_some() {
                continue;
            }
            let tag = block.value().name();
            let kind = if tag.starts_with('h') {
                "heading"
            } else {
                "body"
            };
            let text = block.text().collect::<String>();
            let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
            if text.is_empty() {
                continue;
            }
            found = true;
            if kind == "heading" && chapter_title.is_empty() {
                chapter_title = text.chars().take(100).collect();
            }
            add_block(text, kind);
        }
        if !found {
            if let Some(body) = parsed.select(&body_selector).next() {
                // Remove non-reading elements before falling back to body text.
                if body.select(&skip).next().is_none() {
                    add_block(body.text().collect::<String>(), "body");
                }
            }
        }
        if !chapter_segments.is_empty() {
            chapters.push(if chapter_title.is_empty() {
                format!("Chapter {}", chapter + 1)
            } else {
                chapter_title
            });
            segments.extend(chapter_segments);
            if segments.len() > MAX_SEGMENTS {
                return Err("Book exceeds 30,000 segments".into());
            }
        }
    }
    if segments.is_empty() {
        return Err("No readable text. DRM-protected EPUBs are not supported.".into());
    }
    Ok(Book {
        title: if title.is_empty() {
            "Untitled".into()
        } else {
            title
        },
        language,
        chapters,
        segments,
    })
}

fn dot_span(v: &[f32], a: usize, ac: usize, w: &[f32], b: usize, bc: usize, dim: usize) -> f32 {
    let mut sum = 0.0;
    for i in a..a + ac {
        for j in b..b + bc {
            for k in 0..dim {
                sum += v[i * dim + k] * w[j * dim + k];
            }
        }
    }
    sum
}

fn span_norms(v: &[f32], count: usize, dim: usize) -> Vec<[f32; 4]> {
    (0..count)
        .map(|i| {
            let mut norms = [0.0; 4];
            for (len, norm) in norms
                .iter_mut()
                .enumerate()
                .take(3.min(count - i) + 1)
                .skip(1)
            {
                *norm = dot_span(v, i, len, v, i, len, dim).max(0.0).sqrt();
            }
            norms
        })
        .collect()
}

fn same_paragraph(book: &Book, start: usize, len: usize) -> bool {
    len <= 1
        || (start + len <= book.segments.len()
            && book.segments[start..start + len].iter().all(|s| {
                s.chapter == book.segments[start].chapter
                    && s.paragraph == book.segments[start].paragraph
            }))
}

// The dynamic-programming grid includes the terminal column m.
#[allow(clippy::needless_range_loop)]
pub fn align_books(
    source: &Book,
    target: &Book,
    sv: &[f32],
    tv: &[f32],
    dim: usize,
) -> Result<Vec<Pair>, String> {
    let n = source.segments.len();
    let m = target.segments.len();
    if n == 0
        || m == 0
        || n > MAX_SEGMENTS
        || m > MAX_SEGMENTS
        || dim == 0
        || dim > 2048
        || sv.len() != n * dim
        || tv.len() != m * dim
        || sv.iter().chain(tv.iter()).any(|x| !x.is_finite())
    {
        return Err("Invalid embedding dimensions".into());
    }
    if n > m.saturating_mul(5) || m > n.saturating_mul(5) {
        return Err("The editions have very different lengths".into());
    }
    let sn = span_norms(sv, n, dim);
    let tn = span_norms(tv, m, dim);
    // A band around the proportional position keeps memory bounded for novels.
    let radius = 48usize;
    let width = 2 * radius + 1;
    let centers: Vec<usize> = (0..=n).map(|i| i * m / n).collect();
    let offsets: Vec<usize> = centers.iter().map(|c| c.saturating_sub(radius)).collect();
    let mut scores = vec![f32::NEG_INFINITY; (n + 1) * width];
    let mut trace = vec![u8::MAX; (n + 1) * width];
    scores[0] = 0.0;
    let steps = [(1, 1), (1, 2), (2, 1), (1, 3), (3, 1), (1, 0), (0, 1)];
    for i in 0..=n {
        for j in offsets[i]..=m.min(centers[i] + radius) {
            let at = i * width + j - offsets[i];
            let current = scores[at];
            if !current.is_finite() {
                continue;
            }
            for (step, &(a, b)) in steps.iter().enumerate() {
                let ni = i + a;
                let nj = j + b;
                if ni > n || nj > m || nj < offsets[ni] || nj > centers[ni] + radius {
                    continue;
                }
                if a > 1 && !same_paragraph(source, i, a) {
                    continue;
                }
                if b > 1 && !same_paragraph(target, j, b) {
                    continue;
                }
                let score = if a == 0 || b == 0 {
                    -0.20
                } else {
                    let denominator = sn[i][a] * tn[j][b];
                    let similarity = if denominator > 0.0 {
                        dot_span(sv, i, a, tv, j, b, dim) / denominator
                    } else {
                        0.0
                    };
                    let heading_penalty = if source.segments[i].kind != target.segments[j].kind {
                        0.12
                    } else {
                        0.0
                    };
                    similarity - 0.35 - (a + b - 2) as f32 * 0.045 - heading_penalty
                };
                let next = ni * width + nj - offsets[ni];
                if current + score > scores[next] {
                    scores[next] = current + score;
                    trace[next] = step as u8;
                }
            }
        }
    }
    let mut result = Vec::new();
    let (mut i, mut j) = (n, m);
    while i != 0 || j != 0 {
        if j < offsets[i] || j > centers[i] + radius {
            return Err("Alignment left the search band".into());
        }
        let step = trace[i * width + j - offsets[i]] as usize;
        let &(a, b) = steps.get(step).ok_or("Could not align these editions")?;
        result.push(Pair {
            source: (i - a..i).collect(),
            target: (j - b..j).collect(),
        });
        i -= a;
        j -= b;
    }
    result.reverse();
    Ok(result)
}

fn escape_xml(s: &str) -> String {
    s.chars()
        .filter(|c| *c == '\n' || *c == '\r' || *c == '\t' || *c >= ' ')
        .collect::<String>()
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

pub fn render_book(
    source: &Book,
    target: &Book,
    pairs: &[Pair],
    identifier: &str,
    modified: &str,
) -> Result<Vec<u8>, String> {
    if identifier.is_empty()
        || modified.len() != 20
        || !modified
            .bytes()
            .all(|c| c.is_ascii_digit() || b"-:TZ".contains(&c))
    {
        return Err("Invalid EPUB metadata".into());
    }
    let identifier = escape_xml(identifier);
    if source.chapters.is_empty() || source.segments.is_empty() {
        return Err("Empty source book".into());
    }
    let mut chapters = vec![String::new(); source.chapters.len()];
    let mut chapter = 0;
    let mut key: Option<(usize, usize)> = None;
    let mut original = Vec::<String>::new();
    let mut translated = Vec::<String>::new();
    let mut heading = false;
    let mut seen_source = vec![false; source.segments.len()];
    let mut seen_target = vec![false; target.segments.len()];
    fn flush(
        body: &mut String,
        original: &mut Vec<String>,
        translated: &mut Vec<String>,
        heading: bool,
    ) {
        let tag = if heading { "h2" } else { "p" };
        if !original.is_empty() {
            body.push_str(&format!(
                "<{tag} class=\"source\">{}</{tag}>\n",
                original.join(" ")
            ));
            original.clear();
        }
        if !translated.is_empty() {
            body.push_str(&format!(
                "<p class=\"translation\">{}</p>\n",
                translated.join(" ")
            ));
            translated.clear();
        }
    }
    for pair in pairs {
        for &i in &pair.source {
            if i >= seen_source.len() || seen_source[i] {
                return Err("Invalid source alignment".into());
            }
            seen_source[i] = true;
        }
        for &i in &pair.target {
            if i >= seen_target.len() || seen_target[i] {
                return Err("Invalid translation alignment".into());
            }
            seen_target[i] = true;
        }
        if let Some(&i) = pair.source.first() {
            let segment = &source.segments[i];
            if segment.chapter >= chapters.len() {
                return Err("Invalid chapter".into());
            }
            let next_key = Some((segment.chapter, segment.paragraph));
            if key != next_key {
                flush(
                    &mut chapters[chapter],
                    &mut original,
                    &mut translated,
                    heading,
                );
                chapter = segment.chapter;
                key = next_key;
                heading = segment.kind == "heading";
            }
        }
        original.extend(
            pair.source
                .iter()
                .map(|&i| escape_xml(&source.segments[i].text)),
        );
        translated.extend(
            pair.target
                .iter()
                .map(|&i| escape_xml(&target.segments[i].text)),
        );
    }
    flush(
        &mut chapters[chapter],
        &mut original,
        &mut translated,
        heading,
    );
    if seen_source.iter().any(|v| !v) || seen_target.iter().any(|v| !v) {
        return Err("Incomplete alignment".into());
    }
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
    let compressed = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    let mut write = |name: &str, data: &str, options: SimpleFileOptions| -> Result<(), String> {
        zip.start_file(name, options).map_err(|e| e.to_string())?;
        zip.write_all(data.as_bytes()).map_err(|e| e.to_string())
    };
    write("mimetype", "application/epub+zip", stored)?;
    write(
        "META-INF/container.xml",
        r#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#,
        compressed,
    )?;
    let title = escape_xml(&source.title);
    let lang = if source.language.is_empty() {
        "und".to_owned()
    } else {
        escape_xml(&source.language)
    };
    let mut manifest = String::new();
    let mut spine = String::new();
    let mut nav = String::new();
    for (i, body) in chapters.iter().enumerate() {
        let label = escape_xml(&source.chapters[i]);
        let name = format!("chapter-{i}.xhtml");
        let page = format!(
            r#"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" lang="{lang}"><head><title>{label}</title><link rel="stylesheet" type="text/css" href="style.css"/></head><body>{body}</body></html>"#
        );
        write(&format!("OEBPS/{name}"), &page, compressed)?;
        manifest.push_str(&format!(
            r#"<item id="c{i}" href="{name}" media-type="application/xhtml+xml"/>"#
        ));
        spine.push_str(&format!(r#"<itemref idref="c{i}"/>"#));
        nav.push_str(&format!(r#"<li><a href="{name}">{label}</a></li>"#));
    }
    write("OEBPS/style.css", ".source{margin:.5em 0 .15em}.translation{font-style:italic;opacity:.8;margin:.15em 0 .8em}h2{break-after:avoid}", compressed)?;
    write(
        "OEBPS/nav.xhtml",
        &format!(
            r#"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><h1>Contents</h1><ol>{nav}</ol></nav></body></html>"#
        ),
        compressed,
    )?;
    let opf = format!(
        r#"<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">{identifier}</dc:identifier><dc:title>{title} — Parallel</dc:title><dc:language>{lang}</dc:language><meta property="dcterms:modified">{modified}</meta></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="css" href="style.css" media-type="text/css"/>{manifest}</manifest><spine>{spine}</spine></package>"#
    );
    write("OEBPS/content.opf", &opf, compressed)?;
    Ok(zip.finish().map_err(|e| e.to_string())?.into_inner())
}

fn js_error(error: String) -> JsValue {
    JsValue::from_str(&error)
}

#[wasm_bindgen]
pub fn parse_epub(bytes: &[u8]) -> Result<JsValue, JsValue> {
    let book = parse_book(bytes).map_err(js_error)?;
    serde_wasm_bindgen::to_value(&book).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub fn align(
    source: JsValue,
    target: JsValue,
    sv: &[f32],
    tv: &[f32],
    dim: usize,
) -> Result<JsValue, JsValue> {
    let source: Book =
        serde_wasm_bindgen::from_value(source).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let target: Book =
        serde_wasm_bindgen::from_value(target).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let pairs = align_books(&source, &target, sv, tv, dim).map_err(js_error)?;
    serde_wasm_bindgen::to_value(&pairs).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub fn render(
    source: JsValue,
    target: JsValue,
    pairs: JsValue,
    identifier: &str,
    modified: &str,
) -> Result<Vec<u8>, JsValue> {
    let source: Book =
        serde_wasm_bindgen::from_value(source).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let target: Book =
        serde_wasm_bindgen::from_value(target).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let pairs: Vec<Pair> =
        serde_wasm_bindgen::from_value(pairs).map_err(|e| JsValue::from_str(&e.to_string()))?;
    render_book(&source, &target, &pairs, identifier, modified).map_err(js_error)
}

#[cfg(test)]
mod tests {
    use super::*;
    const SOURCE: &[u8] = include_bytes!("../../../web/public/samples/source.epub");
    const TARGET: &[u8] = include_bytes!("../../../web/public/samples/target.epub");

    #[test]
    fn parses_spine_and_preserves_unique_text() {
        let book = parse_book(SOURCE).unwrap();
        assert_eq!(book.title, "The Lantern Garden");
        assert_eq!(book.language, "en");
        assert_eq!(book.chapters.len(), 2);
        assert!(book
            .segments
            .iter()
            .any(|s| s.text == "Mira opened the garden gate."));
        assert_eq!(
            book.segments
                .iter()
                .filter(|s| s.text.contains("Mira opened"))
                .count(),
            1
        );
    }

    #[test]
    fn aligns_and_exports_each_segment_once() {
        let source = parse_book(SOURCE).unwrap();
        let target = parse_book(TARGET).unwrap();
        assert_eq!(source.segments.len(), target.segments.len());
        let dim = source.segments.len();
        let vectors: Vec<f32> = (0..dim)
            .flat_map(|i| (0..dim).map(move |j| if i == j { 1.0 } else { 0.0 }))
            .collect();
        let pairs = align_books(&source, &target, &vectors, &vectors, dim).unwrap();
        assert_eq!(pairs.len(), dim);
        assert!(pairs
            .iter()
            .enumerate()
            .all(|(i, p)| p.source == [i] && p.target == [i]));
        let output = render_book(
            &source,
            &target,
            &pairs,
            "urn:uuid:123",
            "2026-01-01T00:00:00Z",
        )
        .unwrap();
        let parsed = parse_book(&output).unwrap();
        assert_eq!(parsed.chapters.len(), 2);
        let all = parsed
            .segments
            .iter()
            .map(|s| s.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        assert_eq!(all.matches("Mira opened the garden gate.").count(), 1);
        assert_eq!(all.matches("Mira avasi puutarhan portin.").count(), 1);
        assert!(render_book(
            &source,
            &target,
            &pairs[..1],
            "urn:uuid:123",
            "2026-01-01T00:00:00Z"
        )
        .is_err());
    }

    #[test]
    fn rejects_invalid_archives_and_vectors() {
        assert!(parse_book(b"not an epub").is_err());
        assert!(normalized_path("OEBPS", "../../secret").is_err());
        assert_eq!(
            normalized_path("OEBPS/Text", "../chapter%201.xhtml#x").unwrap(),
            "OEBPS/chapter 1.xhtml"
        );
        let s = parse_book(SOURCE).unwrap();
        let t = parse_book(TARGET).unwrap();
        assert!(align_books(&s, &t, &[f32::NAN], &[], 1).is_err());
    }

    #[test]
    fn handles_split_sentences_and_gaps() {
        let make = |texts: &[&str]| Book {
            title: "Test".into(),
            language: "en".into(),
            chapters: vec!["Chapter".into()],
            segments: texts
                .iter()
                .map(|t| Segment {
                    text: (*t).into(),
                    chapter: 0,
                    paragraph: 0,
                    kind: "body".into(),
                })
                .collect(),
        };
        let s = make(&["A", "B"]);
        let t = make(&["A1", "A2", "B"]);
        let pairs = align_books(&s, &t, &[1., 0., 0., 1.], &[1., 0., 1., 0., 0., 1.], 2).unwrap();
        assert!(pairs.iter().any(|p| p.source == [0] && p.target == [0, 1]));
        assert!(render_book(&s, &t, &pairs, "urn:uuid:123", "2026-01-01T00:00:00Z").is_ok());
    }
}
