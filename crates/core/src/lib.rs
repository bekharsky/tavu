mod alignment;
mod features;
mod headings;
mod markup;
mod package;
mod quality;
mod rendition;
mod sentences;
pub use package::{pack_epub, Package, PackageAsset, PackageChapter};
use percent_encoding::percent_decode_str;
use scraper::{Html, Selector};
use serde::{Deserialize, Serialize};
use std::io::{Cursor, Read};
use wasm_bindgen::prelude::*;
use zip::ZipArchive;

const MAX_ARCHIVE: usize = 128 * 1024 * 1024;
const MAX_ENTRY: u64 = 32 * 1024 * 1024;
const MAX_TOTAL: u64 = 256 * 1024 * 1024;
const MAX_SEGMENTS: usize = 30_000;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Book {
    pub title: String,
    #[serde(default)]
    pub author: Option<String>,
    #[serde(default)]
    pub publisher: Option<String>,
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
    let author = Some(metadata("creator")).filter(|s| !s.is_empty());
    let publisher = Some(metadata("publisher")).filter(|s| !s.is_empty());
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
    let navigation_titles = rendition::navigation_titles(&mut zip, &doc, base);
    let images_selector = Selector::parse("img, image").unwrap();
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
            if kind == "verse" {
                let mut chunk = String::new();
                for line in text.lines() {
                    if !chunk.is_empty() && chunk.chars().count() + line.chars().count() > 550 {
                        chapter_segments.push(Segment {
                            text: std::mem::take(&mut chunk),
                            chapter,
                            paragraph,
                            kind: "body".into(),
                        });
                    }
                    if !chunk.is_empty() {
                        chunk.push('\n');
                    }
                    chunk.push_str(line);
                }
                if !chunk.is_empty() {
                    chapter_segments.push(Segment {
                        text: chunk,
                        chapter,
                        paragraph,
                        kind: "body".into(),
                    });
                    paragraph += 1;
                }
                return;
            }
            let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
            if text.is_empty() {
                return;
            }
            for sentence in sentences::split(&text, &language) {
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
        let mut in_contents = false;
        let mut title_area = false;
        for block in rendition::reading_blocks(&parsed) {
            let tag = block.value().name();
            if !in_contents
                && !rendition::is_note(block)
                && (!title_area || rendition::in_bodymatter(block))
            {
                if let Some(text) = rendition::verse_text(block) {
                    add_block(text, "verse");
                    continue;
                }
            }
            let text = rendition::plain_text(block);
            let heading = tag.starts_with('h');
            if headings::contents_heading(&text) {
                in_contents = true;
                title_area = false;
            } else if heading {
                in_contents = false;
                title_area = text.trim().to_lowercase() == title.trim().to_lowercase();
            }
            let kind = if rendition::is_note(block) {
                "note"
            } else if in_contents {
                "toc-entry"
            } else if title_area && !heading && !rendition::in_bodymatter(block) {
                "front-matter"
            } else if heading {
                "heading"
            } else {
                "body"
            };
            if heading && chapter_title.is_empty() {
                chapter_title = text.chars().take(100).collect();
            }
            add_block(text, kind);
        }
        let has_images = parsed.select(&images_selector).next().is_some();
        if !chapter_segments.is_empty() || has_images {
            chapters.push(navigation_titles.get(&path).cloned().unwrap_or_else(|| {
                if chapter_title.is_empty() {
                    format!("Chapter {}", chapter + 1)
                } else {
                    chapter_title
                }
            }));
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
        author,
        publisher,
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

// Four score rows suffice for steps of at most three source segments.
#[allow(clippy::too_many_arguments)]
fn align_grid(
    centers: &[usize],
    m: usize,
    radius: usize,
    source_span: impl Fn(usize, usize) -> bool,
    target_span: impl Fn(usize, usize) -> bool,
    score: impl Fn(usize, usize, usize, usize) -> f32,
    mut tick: impl FnMut(usize) -> bool,
) -> Result<Vec<Pair>, String> {
    let width = (m + 1).min(2 * radius + 1);
    let n = centers.len() - 1;
    let offsets: Vec<usize> = centers.iter().map(|c| c.saturating_sub(radius)).collect();
    let mut scores = vec![f32::NEG_INFINITY; 4 * width];
    let mut trace = vec![u8::MAX; (n + 1) * width];
    scores[0] = 0.0;
    let steps = [(1, 1), (1, 2), (2, 1), (1, 3), (3, 1), (1, 0), (0, 1)];
    for i in 0..=n {
        if i % 16 == 0 && !tick(i) {
            return Err("Alignment cancelled".into());
        }
        for j in offsets[i]..=m.min(centers[i] + radius) {
            let at = (i % 4) * width + j - offsets[i];
            let current = scores[at];
            scores[at] = f32::NEG_INFINITY;
            if !current.is_finite() {
                continue;
            }
            for (step, &(a, b)) in steps.iter().enumerate() {
                let ni = i + a;
                let nj = j + b;
                if ni > n || nj > m || nj < offsets[ni] || nj > centers[ni] + radius {
                    continue;
                }
                if a > 1 && !source_span(i, a) || b > 1 && !target_span(j, b) {
                    continue;
                }
                let value = current + score(i, j, a, b);
                let next = (ni % 4) * width + nj - offsets[ni];
                if value > scores[next] {
                    scores[next] = value;
                    trace[ni * width + nj - offsets[ni]] = step as u8;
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

/// Align using structural features only, for diagnostics and benchmark baselines.
pub fn align_structural(source: &Book, target: &Book) -> Result<Vec<Pair>, String> {
    if source.segments.len() > MAX_SEGMENTS || target.segments.len() > MAX_SEGMENTS {
        return Err("Too many segments".into());
    }
    alignment::structural(source, target)
}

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
    alignment::align_editions(source, target, sv, tv, dim)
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
    let identifier = identifier.to_owned();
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
                escape_xml(&translated.join(" "))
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
        translated.extend(pair.target.iter().map(|&i| target.segments[i].text.clone()));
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
    let package = Package {
        title: format!("{} — Parallel", source.title), language: source.language.clone(),
        author: source.author.clone(), publisher: source.publisher.clone(), translation_language: Some(target.language.clone()),
        identifier, modified: modified.into(),
        stylesheet: ".source{margin:.5em 0 .15em}.translation{font-style:italic;opacity:.8;margin:.15em 0 .8em}h2{break-after:avoid}img{max-width:100%;height:auto}figure{break-inside:avoid}table{border-collapse:collapse;max-width:100%}td,th{border:1px solid #999;padding:.3em}".into(),
        chapters: chapters.into_iter().zip(&source.chapters).map(|(html, title)| PackageChapter {
            title: title.clone(), html, include_in_navigation: true
        }).collect(), assets: vec![], cover: None,
    };
    pack_epub(&package)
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
pub fn quality_report(
    source: JsValue,
    target: JsValue,
    pairs: JsValue,
    sv: &[f32],
    tv: &[f32],
    dim: usize,
) -> Result<JsValue, JsValue> {
    let source: Book =
        serde_wasm_bindgen::from_value(source).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let target: Book =
        serde_wasm_bindgen::from_value(target).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let pairs: Vec<Pair> =
        serde_wasm_bindgen::from_value(pairs).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let left = alignment::prepare_vectors(&source, sv, dim).map_err(js_error)?;
    let right = alignment::prepare_vectors(&target, tv, dim).map_err(js_error)?;
    let report =
        quality::report(&pairs, &left, &right, dim + features::WIDTH, false).map_err(js_error)?;
    serde_wasm_bindgen::to_value(&report).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub fn render(
    source: JsValue,
    target: JsValue,
    pairs: JsValue,
    source_bytes: &[u8],
    identifier: &str,
    modified: &str,
) -> Result<Vec<u8>, JsValue> {
    let source: Book =
        serde_wasm_bindgen::from_value(source).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let target: Book =
        serde_wasm_bindgen::from_value(target).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let pairs: Vec<Pair> =
        serde_wasm_bindgen::from_value(pairs).map_err(|e| JsValue::from_str(&e.to_string()))?;
    render_rich(&source, &target, &pairs, source_bytes, identifier, modified).map_err(js_error)
}

#[derive(Clone, Copy, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RenderOptions {
    #[serde(default)]
    pub short_blocks: bool,
    #[serde(default)]
    pub font_percent: Option<u16>,
    #[serde(default)]
    pub columns: bool,
    #[serde(default)]
    pub equal_translation: bool,
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn render_with_options(
    source: JsValue,
    target: JsValue,
    pairs: JsValue,
    source_bytes: &[u8],
    target_bytes: &[u8],
    identifier: &str,
    modified: &str,
    options: JsValue,
) -> Result<Vec<u8>, JsValue> {
    let source: Book =
        serde_wasm_bindgen::from_value(source).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let target: Book =
        serde_wasm_bindgen::from_value(target).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let pairs: Vec<Pair> =
        serde_wasm_bindgen::from_value(pairs).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let options: RenderOptions =
        serde_wasm_bindgen::from_value(options).map_err(|e| JsValue::from_str(&e.to_string()))?;
    render_rich_with_editions(
        &source,
        &target,
        &pairs,
        source_bytes,
        Some(target_bytes),
        identifier,
        modified,
        options,
    )
    .map_err(js_error)
}

// In a parallel layout, illustrations occupy the full page width between rows.
// Move images embedded in prose out of the source cell while keeping their order.
fn separate_illustrations(html: &str) -> (String, String, String) {
    if !html.contains("<img ") {
        return (String::new(), html.to_owned(), String::new());
    }
    let Ok(doc) = roxmltree::Document::parse(html) else {
        return (String::new(), html.to_owned(), String::new());
    };
    let mut before = String::new();
    let mut after = String::new();
    let mut ranges = Vec::new();
    for image in doc.descendants().filter(|n| n.has_tag_name("img")) {
        // Images in data tables belong to the table's content.
        if image.ancestors().any(|n| n.has_tag_name("table")) {
            continue;
        }
        let range = image.range();
        let has_text_before = doc.descendants().any(|n| {
            n.is_text()
                && n.range().start < range.start
                && n.text().is_some_and(|s| !s.trim().is_empty())
        });
        let destination = if has_text_before {
            &mut after
        } else {
            &mut before
        };
        destination.push_str("<figure class=\"parallel-illustration\">");
        destination.push_str(&html[range.clone()]);
        destination.push_str("</figure>");
        ranges.push(range);
    }
    let mut text = html.to_owned();
    for range in ranges.into_iter().rev() {
        text.replace_range(range, "");
    }
    (before, text, after)
}

#[allow(clippy::too_many_arguments)]
fn append_pair(
    body: &mut String,
    original: &str,
    translated: &[String],
    language: &str,
    source: &[usize],
    target: &[usize],
    columns: bool,
    equal_emphasis: bool,
) {
    let indices = |values: &[usize]| {
        values
            .iter()
            .map(usize::to_string)
            .collect::<Vec<_>>()
            .join(",")
    };
    let (before, original, after) = if columns {
        separate_illustrations(original)
    } else {
        (String::new(), original.to_owned(), String::new())
    };
    body.push_str(&before);
    if columns {
        body.push_str(&format!(r#"<table class="pair parallel-table" data-source="{}" data-target="{}"><tbody><tr><td>"#, indices(source), indices(target)));
    } else {
        body.push_str(&format!(
            r#"<div class="pair" data-source="{}" data-target="{}">"#,
            indices(source),
            indices(target)
        ));
    }
    body.push_str("<div class=\"original\">");
    body.push_str(&original);
    body.push_str("</div>");
    if columns {
        body.push_str("</td><td>");
    }
    let verse = translated.iter().any(|text| text.contains('\n'));
    let formatted = if equal_emphasis && !translated.is_empty() && !verse {
        markup::Markup::project_typography(&original, &translated.join(" "))
    } else {
        None
    };
    if verse {
        let lines = translated
            .iter()
            .flat_map(|text| text.lines())
            .map(escape_xml)
            .collect::<Vec<_>>()
            .join("<br/>");
        body.push_str(&format!(
            r#"<p class="translation verse" lang="{language}">{lines}</p>"#
        ));
    } else if let Some(markup) = formatted {
        body.push_str(&format!(
            r#"<div class="translation" lang="{language}">{markup}</div>"#
        ));
    } else if !translated.is_empty() {
        // Keep the original paragraph's first-line indent in sequential
        // low-emphasis output, while retaining the translation's subtle style.
        let indent = roxmltree::Document::parse(&original)
            .ok()
            .and_then(|doc| {
                doc.descendants()
                    .find(|n| n.has_tag_name("p"))
                    .and_then(|n| n.attribute("style"))
                    .and_then(|style| {
                        style
                            .split(';')
                            .rev()
                            .find(|s| s.starts_with("text-indent:"))
                    })
                    .map(|s| format!(r#" style="{}""#, escape_xml(s)))
            })
            .unwrap_or_default();
        body.push_str(&format!(
            r#"<p class="translation" lang="{language}"{indent}>{}</p>"#,
            escape_xml(&translated.join(" "))
        ));
    }
    if columns {
        body.push_str("</td></tr></tbody></table>");
    } else {
        body.push_str("</div>");
    }
    body.push_str(&after);
}

pub fn render_rich(
    source: &Book,
    target: &Book,
    pairs: &[Pair],
    source_bytes: &[u8],
    identifier: &str,
    modified: &str,
) -> Result<Vec<u8>, String> {
    render_rich_with_options(
        source,
        target,
        pairs,
        source_bytes,
        identifier,
        modified,
        RenderOptions::default(),
    )
}

pub fn render_rich_with_options(
    source: &Book,
    target: &Book,
    pairs: &[Pair],
    source_bytes: &[u8],
    identifier: &str,
    modified: &str,
    options: RenderOptions,
) -> Result<Vec<u8>, String> {
    render_rich_with_editions(
        source,
        target,
        pairs,
        source_bytes,
        None,
        identifier,
        modified,
        options,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn render_rich_with_editions(
    source: &Book,
    target: &Book,
    pairs: &[Pair],
    source_bytes: &[u8],
    _target_bytes: Option<&[u8]>,
    identifier: &str,
    modified: &str,
    options: RenderOptions,
) -> Result<Vec<u8>, String> {
    let rendition = rendition::read_rendition(source_bytes)?;
    if rendition.chapters.len() != source.chapters.len() {
        return Err("Source rendition does not match".into());
    }
    let mut bodies = vec![String::new(); source.chapters.len()];
    struct ReadingGroup {
        chapter: usize,
        paragraph: usize,
        source: Vec<usize>,
        translated: Vec<String>,
        target: Vec<usize>,
    }
    // A single translation may cover several original paragraphs. Slice each
    // paragraph separately, then emit the connected pieces in one EPUB row.
    let mut continues = vec![false; source.segments.len()];
    let mut groups: Vec<ReadingGroup> = Vec::new();
    let mut split_cache = None;
    let mut si = 0;
    let mut ti = 0;
    for pair in pairs {
        for &i in &pair.source {
            if i != si || i >= source.segments.len() {
                return Err("Invalid source alignment".into());
            }
            si += 1;
        }
        for &i in &pair.target {
            if i != ti || i >= target.segments.len() {
                return Err("Invalid translation alignment".into());
            }
            ti += 1;
        }
        for w in pair.source.windows(2) {
            let (a, b) = (&source.segments[w[0]], &source.segments[w[1]]);
            continues[w[0]] =
                !pair.target.is_empty() && a.chapter == b.chapter && a.paragraph != b.paragraph;
        }
        // Keep all sentences of a source paragraph together with their translations.
        for indices in pair.source.chunk_by(|a, b| {
            let (a, b) = (&source.segments[*a], &source.segments[*b]);
            a.chapter == b.chapter && a.paragraph == b.paragraph
        }) {
            let segment = &source.segments[indices[0]];
            if segment.chapter >= bodies.len() {
                return Err("Invalid chapter".into());
            }
            let key = (segment.chapter, segment.paragraph);
            let splittable = if options.short_blocks {
                match split_cache {
                    Some((cached, value)) if cached == key => value,
                    _ => {
                        let value = rendition.chapters[segment.chapter]
                            .blocks
                            .get(&segment.paragraph)
                            .is_some_and(|html| markup::Markup::allows_prose_split(html));
                        split_cache = Some((key, value));
                        value
                    }
                }
            } else {
                false
            };
            let merge = groups.last().is_some_and(|g| {
                !g.source.is_empty()
                    && g.chapter == segment.chapter
                    && g.paragraph == segment.paragraph
                    && (!splittable || g.source.len() + indices.len() <= 3)
            });
            if !merge {
                groups.push(ReadingGroup {
                    chapter: segment.chapter,
                    paragraph: segment.paragraph,
                    source: Vec::new(),
                    translated: Vec::new(),
                    target: Vec::new(),
                });
            }
            groups.last_mut().unwrap().source.extend_from_slice(indices);
        }
        if !pair.target.is_empty() {
            let continues_translation = pair.source.is_empty()
                && groups.last().is_some_and(|g| {
                    match (g.source.last(), g.target.last(), pair.target.first()) {
                        (Some(&s), Some(&a), Some(&b)) => {
                            source.segments[s].kind == "body"
                                && target.segments[a].kind == "body"
                                && target.segments[b].kind == "body"
                                && target.segments[a].chapter == target.segments[b].chapter
                                && target.segments[a].paragraph == target.segments[b].paragraph
                        }
                        _ => false,
                    }
                });
            if pair.source.is_empty() && !continues_translation {
                let (chapter, paragraph) = groups
                    .last()
                    .map(|g| (g.chapter, g.paragraph))
                    .unwrap_or((source.segments[0].chapter, source.segments[0].paragraph));
                groups.push(ReadingGroup {
                    chapter,
                    paragraph,
                    source: Vec::new(),
                    translated: Vec::new(),
                    target: Vec::new(),
                });
            }
            if groups.is_empty() {
                let first = source.segments.first().ok_or("Empty source")?;
                groups.push(ReadingGroup {
                    chapter: first.chapter,
                    paragraph: first.paragraph,
                    source: Vec::new(),
                    translated: Vec::new(),
                    target: Vec::new(),
                });
            }
            groups
                .last_mut()
                .unwrap()
                .target
                .extend_from_slice(&pair.target);
            groups
                .last_mut()
                .unwrap()
                .translated
                .extend(pair.target.iter().map(|&i| target.segments[i].text.clone()));
        }
    }
    if si != source.segments.len() || ti != target.segments.len() {
        return Err("Incomplete alignment".into());
    }
    let language = escape_xml(if target.language.is_empty() {
        "und"
    } else {
        &target.language
    });
    let mut chapter_groups = groups.iter().peekable();
    for (chapter, rich) in rendition.chapters.iter().enumerate() {
        let mut image_index = 0;
        let mut markup = String::new();
        let mut original_ids = Vec::new();
        let mut translated_text = Vec::new();
        let mut translated_ids = Vec::new();
        while chapter_groups.peek().is_some_and(|g| g.chapter == chapter) {
            let paragraph = chapter_groups.peek().unwrap().paragraph;
            let mut pieces = Vec::new();
            while chapter_groups
                .peek()
                .is_some_and(|g| g.chapter == chapter && g.paragraph == paragraph)
            {
                pieces.push(chapter_groups.next().unwrap());
            }
            while image_index < rich.images.len() && rich.images[image_index].0 <= paragraph {
                if original_ids.is_empty() {
                    bodies[chapter].push_str(&rich.images[image_index].1);
                } else {
                    markup.push_str(&rich.images[image_index].1);
                }
                image_index += 1;
            }
            let html = rich
                .blocks
                .get(&paragraph)
                .ok_or("Missing source paragraph markup")?;
            // Translation-only gaps must never inherit the preceding source
            // paragraph's text or typography (contents and front matter often
            // occur in only one edition).
            let source_pieces: Vec<_> = pieces.iter().filter(|p| !p.source.is_empty()).collect();
            let slices = (|| {
                if source_pieces.len() == 1 {
                    return Some(vec![html.clone()]);
                }
                if source_pieces.is_empty() {
                    return Some(Vec::new());
                }
                let mut index = markup::Markup::new(html, None, true)?;
                let mut cursor = 0;
                let mut ranges = Vec::new();
                for piece in &source_pieces {
                    let mut first = None;
                    for &i in &piece.source {
                        let text = source.segments[i]
                            .text
                            .split_whitespace()
                            .collect::<Vec<_>>()
                            .join(" ");
                        let offset = index.text.get(cursor..)?.find(&text)? + cursor;
                        if !index.text[cursor..offset].trim().is_empty() {
                            return None;
                        }
                        first.get_or_insert(offset);
                        cursor = offset + text.len();
                    }
                    ranges.push(index.grapheme_range(first?, cursor)?);
                }
                if !index.text[cursor..].trim().is_empty() {
                    return None;
                }
                ranges
                    .into_iter()
                    .map(|(start, end)| index.render(start, end))
                    .collect::<Option<Vec<_>>>()
            })();
            let mut emit = |html: &str, src: &[usize], text: &[String], dst: &[usize]| {
                markup.push_str(html);
                original_ids.extend_from_slice(src);
                translated_text.extend_from_slice(text);
                translated_ids.extend_from_slice(dst);
                if src.last().is_some_and(|&i| continues[i]) {
                    return;
                }
                let wrapped;
                let original =
                    if original_ids
                        .first()
                        .zip(original_ids.last())
                        .is_some_and(|(&i, &j)| {
                            source.segments[i].paragraph != source.segments[j].paragraph
                        })
                    {
                        wrapped = format!("<div>{markup}</div>");
                        &wrapped
                    } else {
                        &markup
                    };
                append_pair(
                    &mut bodies[chapter],
                    original,
                    &translated_text,
                    &language,
                    &original_ids,
                    &translated_ids,
                    options.columns,
                    options.equal_translation,
                );
                markup.clear();
                original_ids.clear();
                translated_text.clear();
                translated_ids.clear();
            };
            if let Some(slices) = slices {
                let mut slices = slices.iter();
                for piece in &pieces {
                    let original = if piece.source.is_empty() {
                        ""
                    } else {
                        slices.next().unwrap()
                    };
                    emit(original, &piece.source, &piece.translated, &piece.target);
                }
            } else {
                // Unsafe markup cannot be sliced. Keep the whole paragraph.
                let mut merged = ReadingGroup {
                    chapter,
                    paragraph,
                    source: vec![],
                    translated: vec![],
                    target: vec![],
                };
                for piece in source_pieces {
                    merged.source.extend_from_slice(&piece.source);
                    merged.translated.extend_from_slice(&piece.translated);
                    merged.target.extend_from_slice(&piece.target);
                }
                emit(html, &merged.source, &merged.translated, &merged.target);
                for gap in pieces.iter().filter(|g| g.source.is_empty()) {
                    emit("", &[], &gap.translated, &gap.target);
                }
            }
        }
        for (_, image) in rich.images.iter().skip(image_index) {
            bodies[chapter].push_str(image);
        }
    }
    let mut stylesheet = String::from("body{font-family:serif;line-height:1.55}.translation{font-style:italic;font-size:.95em;color:#59636a;margin:.25em 0 0}.pair{margin:0 0 .9em;break-inside:avoid;page-break-inside:avoid;-webkit-column-break-inside:avoid}.original > :first-child{margin-top:0}h1,h2,h3{break-after:avoid}img{max-width:100%;height:auto}figure{break-inside:avoid;margin:1.5em 0}table{border-collapse:collapse;max-width:100%}td,th{border:1px solid #999;padding:.3em}blockquote{margin:1em 6%}.poem{font-style:normal}.stanza{margin:1em 0}.verse{margin:0;text-indent:0}.text-author{text-align:right}.epigraph{font-size:.95em}.dedication,.centered{text-align:center;text-indent:0}.title-page{text-align:center;break-after:page}.source-contents li{list-style:none}aside{background:#eee;padding:1em;margin:1em 0}");
    if let Some(size) = options
        .font_percent
        .filter(|n| matches!(n, 90 | 100 | 115 | 130))
    {
        stylesheet.push_str(&format!("body{{font-size:{size}%}}"));
    }
    if options.equal_translation {
        stylesheet.push_str(".translation{font-size:1em;font-style:normal;color:inherit}");
    }
    if options.columns {
        stylesheet.push_str("table.parallel-table{border:0;table-layout:fixed;width:100%}table.parallel-table td{border:0;width:50%;vertical-align:top;padding:0 .8em 0 0;overflow-wrap:break-word}table.parallel-table td+td{border-left:1px solid #c9d5cc;padding:0 0 0 .8em}table.parallel-table td>:first-child,table.parallel-table .translation>:first-child{margin-top:0}table.parallel-table td>:last-child,table.parallel-table .translation>:last-child,table.parallel-table .original>:last-child{margin-bottom:0}table.parallel-table .translation{margin:0}figure{text-align:center;width:100%;margin:1.5em auto;break-inside:avoid;page-break-inside:avoid}figure img{display:block;max-width:100%;height:auto;margin:0 auto}figure figcaption{text-align:center}");
    }
    let package = Package {
        title: format!("{} — Parallel", source.title),
        language: if source.language.is_empty() {
            "und".into()
        } else {
            source.language.clone()
        },
        author: source.author.clone(),
        publisher: source.publisher.clone(),
        translation_language: Some(target.language.clone()),
        identifier: identifier.into(),
        modified: modified.into(),
        stylesheet,
        chapters: bodies
            .into_iter()
            .zip(&source.chapters)
            .filter(|(html, _)| !html.is_empty())
            .map(|(html, title)| PackageChapter {
                title: title.clone(),
                html,
                include_in_navigation: true,
            })
            .collect(),
        assets: rendition.assets,
        cover: rendition.cover,
    };
    pack_epub(&package)
}

#[cfg(test)]
mod tests {
    use super::*;
    const SOURCE: &[u8] = include_bytes!("../tests/fixtures/source.epub");
    const TARGET: &[u8] = include_bytes!("../tests/fixtures/target.epub");

    #[test]
    fn explicitly_marked_bodymatter_can_share_the_book_title() {
        for bytes in [
            include_bytes!("../../../web/public/library/books/the-gold-bug/en.epub").as_slice(),
            include_bytes!("../../../web/public/library/books/the-gold-bug/ru.epub").as_slice(),
        ] {
            let book = parse_book(bytes).unwrap();
            assert!(book.segments.iter().filter(|s| s.kind == "body").count() > 500);
            assert!(!book.segments.iter().any(|s| s.kind == "front-matter"));
        }
    }

    #[test]
    fn captains_daughter_separates_gutenberg_and_contents_from_chapter() {
        let source = parse_book(include_bytes!(
            "../../../web/public/library/books/captains-daughter/ru.epub"
        ))
        .unwrap();
        let target = parse_book(include_bytes!(
            "../../../web/public/library/books/captains-daughter/fi.epub"
        ))
        .unwrap();
        assert!(!target
            .segments
            .iter()
            .any(|s| s.text.contains("Produced by Tapio")
                || s.text.contains("The Project Gutenberg eBook")));
        assert!(target
            .segments
            .iter()
            .any(|s| s.kind == "toc-entry" && s.text.contains("SISÄLLYS")));
        assert!(target
            .segments
            .iter()
            .any(|s| s.kind == "front-matter" && s.text.contains("Helsinki, 1876")));
        let a = source
            .segments
            .iter()
            .position(|s| s.text.starts_with("Отец мой Андрей Петрович"))
            .unwrap();
        let b = target
            .segments
            .iter()
            .position(|s| s.text.starts_with("Isäni, Andrei Petrovitsh Grinev"))
            .unwrap();
        let pairs = align_structural(&source, &target).unwrap();
        assert!(pairs
            .iter()
            .any(|p| p.source.contains(&a) && p.target.contains(&b)));
    }

    #[test]
    fn rich_export_keeps_unmatched_translation_in_its_own_pair() {
        let book = parse_book(SOURCE).unwrap();
        let mut pairs = vec![
            Pair {
                source: vec![0],
                target: vec![0],
            },
            Pair {
                source: vec![],
                target: vec![1],
            },
            Pair {
                source: vec![1],
                target: vec![],
            },
        ];
        pairs.extend((2..book.segments.len()).map(|i| Pair {
            source: vec![i],
            target: vec![i],
        }));
        let output = render_rich(
            &book,
            &book,
            &pairs,
            SOURCE,
            "urn:uuid:gap",
            "2026-01-01T00:00:00Z",
        )
        .unwrap();
        let mut zip = ZipArchive::new(Cursor::new(output.as_slice())).unwrap();
        let chapter = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
        assert!(chapter.contains(r#"data-source="" data-target="1""#));
    }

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
    fn equal_emphasis_uses_original_typography_and_ignores_translation_styles() {
        let edition = |html: &str, css: &str| {
            pack_epub(&Package {
                title: "Test".into(),
                language: "en".into(),
                author: None,
                publisher: None,
                translation_language: None,
                identifier: "urn:uuid:123".into(),
                modified: "2026-01-01T00:00:00Z".into(),
                stylesheet: css.into(),
                chapters: vec![PackageChapter {
                    title: "Story".into(),
                    html: html.into(),
                    include_in_navigation: true,
                }],
                assets: vec![],
                cover: None,
            })
            .unwrap()
        };
        let source_bytes = edition(
            r#"<h2 class="center">First sentence.</h2><p>Second <em>sentence.</em></p>"#,
            ".center{text-align:center;font-weight:bold}",
        );
        let target_bytes = edition(
            r#"<p id="foreign" class="accent">First <em>sentence.</em> Second <strong style="text-decoration:underline;position:absolute">sentence.</strong></p>"#,
            ".accent{font-weight:bold;font-style:italic;position:absolute}",
        );
        let source = parse_book(&source_bytes).unwrap();
        let target = parse_book(&target_bytes).unwrap();
        assert_eq!(source.segments.len(), target.segments.len());
        let pairs: Vec<_> = (0..source.segments.len())
            .map(|i| Pair {
                source: vec![i],
                target: vec![i],
            })
            .collect();
        let output = render_rich_with_editions(
            &source,
            &target,
            &pairs,
            &source_bytes,
            Some(&target_bytes),
            "urn:uuid:456",
            "2026-01-01T00:00:00Z",
            RenderOptions {
                columns: true,
                equal_translation: true,
                ..RenderOptions::default()
            },
        )
        .unwrap();
        let mut zip = ZipArchive::new(Cursor::new(output.as_slice())).unwrap();
        let chapter = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
        let doc = roxmltree::Document::parse(&chapter).unwrap();
        let translations: Vec<_> = doc
            .descendants()
            .filter(|n| n.attribute("class") == Some("translation"))
            .collect();
        assert_eq!(translations.len(), 2);
        assert!(translations[0].descendants().any(|e| e.has_tag_name("h2")
            && e.attribute("style").is_some_and(
                |s| s.contains("text-align:center") && s.contains("font-weight:bold")
            )));
        assert!(translations[1]
            .descendants()
            .any(|e| e.has_tag_name("em") && e.text().is_some_and(|s| s.trim() == "sentence.")));
        assert!(!chapter.contains("text-decoration:underline"));
        assert!(!chapter.contains("position:absolute"));
        assert!(!chapter.contains("id=\"foreign\""));
    }

    #[test]
    fn subtle_translation_keeps_original_paragraph_indent() {
        let mut row = String::new();
        append_pair(
            &mut row,
            r#"<p style="text-indent:1.5em">Original.</p>"#,
            &["Translation.".into()],
            "fi",
            &[0],
            &[0],
            false,
            false,
        );
        assert!(row.contains(r#"class="translation" lang="fi" style="text-indent:1.5em""#));
    }

    #[test]
    fn column_illustrations_are_outside_parallel_rows() {
        let (before, text, after) = separate_illustrations(
            r#"<p><img src="../images/a.png" alt="A"/>A story <em>continues</em><img src="../images/b.png" alt="B"/> here.</p>"#,
        );
        assert!(before.contains("a.png"));
        assert!(after.contains("b.png"));
        assert_eq!(text, "<p>A story <em>continues</em> here.</p>");
        let mut row = String::new();
        append_pair(
            &mut row,
            r#"<p>Story<img src="../images/a.png" alt="A"/></p>"#,
            &["Translation".into()],
            "fi",
            &[0],
            &[0],
            true,
            false,
        );
        assert!(row.find("</table>").unwrap() < row.find("<figure").unwrap());
        assert_eq!(row.matches("<img ").count(), 1);
    }

    #[test]
    fn rich_export_preserves_cover_images_and_markup_without_scripts() {
        let png = base64::Engine::decode(&base64::engine::general_purpose::STANDARD,
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/aX8AAAAASUVORK5CYII=").unwrap();
        let image = |id: &str| PackageAsset {
            id: id.into(),
            href: format!("images/{id}.png"),
            media_type: "image/png".into(),
            data: png.clone(),
        };
        let package = Package {
            title: "Illustrated".into(), language: "en".into(), author: Some("Author".into()),
            publisher: None, translation_language: None, identifier: "urn:uuid:123".into(),
            modified: "2026-01-01T00:00:00Z".into(), stylesheet: String::new(),
            chapters: vec![PackageChapter { title: "Chapter".into(), include_in_navigation: true,
                html: r#"<h1>Chapter</h1><p>A <em>bright</em> garden.</p><figure><img src="../images/art.png" alt="Art"/></figure><p>Another passage.<script>alert(1)</script></p><table><tr><td>Cell</td></tr></table>"#.into() }],
            assets: vec![image("art")], cover: Some(image("cover")),
        };
        let input = pack_epub(&package).unwrap();
        let source = parse_book(&input).unwrap();
        let target = source.clone();
        let pairs: Vec<_> = (0..source.segments.len())
            .map(|i| Pair {
                source: vec![i],
                target: vec![i],
            })
            .collect();
        let output = render_rich(
            &source,
            &target,
            &pairs,
            &input,
            "urn:uuid:456",
            "2026-01-01T00:00:00Z",
        )
        .unwrap();
        let mut zip = ZipArchive::new(Cursor::new(output.as_slice())).unwrap();
        let opf = read_entry(&mut zip, "OEBPS/package.opf").unwrap();
        let chapter = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
        assert!(opf.contains("cover-image"));
        assert!(chapter.contains("<em>bright</em>"));
        assert!(chapter.contains("<table>"));
        assert!(chapter.contains(r#"<img src="../images/"#));
        assert!(!chapter.contains("<script"));
        assert_eq!(chapter.matches("Another passage.").count(), 2); // original and translation
        let image_path = zip
            .file_names()
            .find(|p| p.starts_with("OEBPS/images/"))
            .unwrap()
            .to_owned();
        assert_eq!(
            rendition::read_rendition(&output)
                .unwrap()
                .cover
                .unwrap()
                .data,
            png
        );
        assert!(image_path.ends_with(".png"));

        let columns = render_rich_with_options(
            &source,
            &target,
            &pairs,
            &input,
            "urn:uuid:789",
            "2026-01-01T00:00:00Z",
            RenderOptions {
                columns: true,
                ..RenderOptions::default()
            },
        )
        .unwrap();
        let mut zip = ZipArchive::new(Cursor::new(columns.as_slice())).unwrap();
        let chapter = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
        let css = read_entry(&mut zip, "OEBPS/book.css").unwrap();
        let doc = roxmltree::Document::parse(&chapter).unwrap();
        let figure = doc
            .descendants()
            .find(|n| n.has_tag_name("figure"))
            .unwrap();
        assert!(!figure.ancestors().any(|n| n.has_tag_name("table")));
        assert!(css.contains("figure img{display:block;max-width:100%;height:auto;margin:0 auto}"));
    }

    #[test]
    fn one_translation_spans_both_original_paragraphs() {
        let input = pack_epub(&Package {
            title: "Test".into(),
            language: "en".into(),
            author: None,
            publisher: None,
            translation_language: None,
            identifier: "urn:uuid:123".into(),
            modified: "2026-01-01T00:00:00Z".into(),
            stylesheet: String::new(),
            chapters: vec![PackageChapter {
                title: "Story".into(),
                include_in_navigation: true,
                html: "<p>First <em>part.</em></p><p>Second part.</p>".into(),
            }],
            assets: vec![],
            cover: None,
        })
        .unwrap();
        let a = parse_book(&input).unwrap();
        let mut b = a.clone();
        b.segments.truncate(1);
        b.segments[0].text = "Combined translation.".into();
        for columns in [true, false] {
            let out = render_rich_with_options(
                &a,
                &b,
                &[Pair {
                    source: vec![0, 1],
                    target: vec![0],
                }],
                &input,
                "urn:uuid:123",
                "2026-01-01T00:00:00Z",
                RenderOptions {
                    columns,
                    short_blocks: true,
                    ..Default::default()
                },
            )
            .unwrap();
            let mut zip = ZipArchive::new(Cursor::new(out.as_slice())).unwrap();
            let html = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
            assert!(html.contains(r#"data-source="0,1" data-target="0""#));
            assert_eq!(html.matches("Combined translation.").count(), 1);
            assert!(html.contains("<em>part.</em>"));
            assert_eq!(html.matches("Second part.").count(), 1);
        }
    }

    #[test]
    fn paragraph_pairs_keep_inline_markup_without_duplicate_anchors() {
        let package = Package {
            title: "Test".into(),
            language: "en".into(),
            author: None,
            publisher: None,
            translation_language: None,
            identifier: "urn:uuid:123".into(),
            modified: "2026-01-01T00:00:00Z".into(),
            stylesheet: String::new(),
            chapters: vec![PackageChapter { title: "Story".into(), include_in_navigation: true,
                html: r##"<p id="start">One <em id="emphasis">quiet sentence. Another quiet sentence. Third quiet sentence. Fourth quiet sentence. Fifth quiet sentence.</em> <a href="#start">Return here.</a></p>"##.into() }],
            assets: vec![],
            cover: None,
        };
        let input = pack_epub(&package).unwrap();
        let source = parse_book(&input).unwrap();
        assert!(source.segments.len() >= 4);
        assert_eq!(source.chapters[0], "Story");
        let pairs: Vec<_> = (0..source.segments.len())
            .map(|i| Pair {
                source: vec![i],
                target: vec![i],
            })
            .collect();
        let output = render_rich(
            &source,
            &source,
            &pairs,
            &input,
            "urn:uuid:456",
            "2026-01-01T00:00:00Z",
        )
        .unwrap();
        let mut zip = ZipArchive::new(Cursor::new(output.as_slice())).unwrap();
        let chapter = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
        assert_eq!(chapter.matches(r#"class="pair""#).count(), 1);
        assert_eq!(chapter.matches(r#"id="start""#).count(), 1);
        assert_eq!(chapter.matches(r#"id="emphasis""#).count(), 1);
        assert!(chapter.contains(r##"href="#start""##));
        assert_eq!(chapter.matches("<em").count(), 1);
        assert_eq!(chapter.matches("Fourth quiet sentence.").count(), 2);

        let configured = render_rich_with_options(
            &source,
            &source,
            &pairs,
            &input,
            "urn:uuid:789",
            "2026-01-01T00:00:00Z",
            RenderOptions {
                short_blocks: true,
                font_percent: Some(115),
                columns: true,
                equal_translation: true,
            },
        )
        .unwrap();
        let mut zip = ZipArchive::new(Cursor::new(configured.as_slice())).unwrap();
        let chapter = read_entry(&mut zip, "OEBPS/text/chapter-1.xhtml").unwrap();
        let css = read_entry(&mut zip, "OEBPS/book.css").unwrap();
        assert!(chapter.matches(r#"class="pair parallel-table""#).count() >= 2);
        assert!(css.contains("font-size:115%"));
        assert!(css.contains("font-style:normal"));
        assert!(css.contains("table.parallel-table"));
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
            author: None,
            publisher: None,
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
