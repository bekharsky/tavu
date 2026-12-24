use crate::{
    normalized_path,
    package::{escape, PackageAsset},
    read_entry,
};
use ego_tree::NodeRef;
use scraper::{node::Node, ElementRef, Html, Selector};
use std::collections::{HashMap, HashSet};
use std::io::{Cursor, Read};
use zip::ZipArchive;

fn attr(element: &scraper::node::Element, name: &str) -> Option<String> {
    element
        .attrs()
        .find(|(key, _)| *key == name)
        .map(|(_, value)| value.to_string())
}

// An explicit EPUB bodymatter/chapter designation takes precedence over
// the heuristic that treats a heading matching the book title as a title page.
pub(crate) fn in_bodymatter(block: ElementRef<'_>) -> bool {
    block
        .ancestors()
        .filter_map(|node| node.value().as_element())
        .any(|element| {
            element.attrs().any(|(key, value)| {
                (key == "epub:type" || key == "type")
                    && value
                        .split_whitespace()
                        .any(|v| matches!(v, "bodymatter" | "chapter"))
            })
        })
}

struct IndentRule {
    selector: Selector,
    specificity: (usize, usize, usize),
    value: String,
}

#[derive(Default)]
struct Typography {
    classes: HashMap<String, Vec<String>>,
    indents: Vec<IndentRule>,
}

// Keep a small, inert subset of EPUB typography, including simple class rules.
// Never copy source stylesheets, URLs, positioning or executable content.
fn typography_rules(css: &str) -> Typography {
    let mut rules: HashMap<String, Vec<String>> = HashMap::new();
    let mut indents = Vec::new();
    let mut rest = css;
    let mut clean = String::new();
    while let Some((head, tail)) = rest.split_once("/*") {
        clean.push_str(head);
        let Some((_, tail)) = tail.split_once("*/") else {
            break;
        };
        rest = tail;
    }
    clean.push_str(rest);
    for rule in clean.split('}') {
        let Some((selectors, declarations)) = rule.split_once('{') else {
            continue;
        };
        let style = safe_typography(declarations);
        if style.is_empty() {
            continue;
        }
        for selector in selectors.split(',').map(str::trim) {
            if let Some(value) = style.split(';').find(|s| s.starts_with("text-indent:")) {
                if let Ok(parsed) = Selector::parse(selector) {
                    // Common EPUB selectors use element, class and ID selectors.
                    let specificity = (
                        selector.matches('#').count(),
                        selector.matches('.').count() + selector.matches('[').count(),
                        selector
                            .split_whitespace()
                            .filter(|part| part.chars().next().is_some_and(|c| c.is_alphabetic()))
                            .count(),
                    );
                    indents.push(IndentRule {
                        selector: parsed,
                        specificity,
                        value: value.to_owned(),
                    });
                }
            }
            let Some(name) = selector.strip_prefix('.') else {
                continue;
            };
            if !name.is_empty()
                && name
                    .chars()
                    .all(|c| c.is_alphanumeric() || c == '_' || c == '-')
            {
                rules
                    .entry(name.to_owned())
                    .or_default()
                    .push(style.clone());
            }
        }
    }
    // Stable sorting retains stylesheet order for selectors of equal specificity.
    indents.sort_by_key(|rule| rule.specificity);
    Typography {
        classes: rules,
        indents,
    }
}

fn safe_typography(style: &str) -> String {
    style
        .split(';')
        .filter_map(|declaration| {
            let (key, value) = declaration.split_once(':')?;
            let key = key.trim().to_ascii_lowercase();
            let value = value.trim().to_ascii_lowercase();
            let value = value.strip_suffix("!important").unwrap_or(&value).trim();
            let valid = match key.as_str() {
                "font-weight" => matches!(
                    value,
                    "normal"
                        | "bold"
                        | "bolder"
                        | "lighter"
                        | "100"
                        | "200"
                        | "300"
                        | "400"
                        | "500"
                        | "600"
                        | "700"
                        | "800"
                        | "900"
                ),
                "font-style" => matches!(value, "normal" | "italic" | "oblique"),
                "font-variant" => matches!(value, "normal" | "small-caps"),
                "text-decoration" => {
                    matches!(value, "none" | "underline" | "line-through" | "overline")
                }
                "text-align" => matches!(
                    value,
                    "start" | "end" | "left" | "right" | "center" | "justify"
                ),
                "text-indent" => {
                    value == "0"
                        || ["rem", "em", "%", "pt", "px", "ch"].iter().any(|unit| {
                            value.strip_suffix(unit).is_some_and(|n| {
                                n.len() <= 7
                                    && n.parse::<f32>()
                                        .is_ok_and(|v| v.is_finite() && v.abs() <= 999.0)
                            })
                        })
                }
                "font-size" => {
                    matches!(
                        value,
                        "small" | "large" | "x-large" | "xx-large" | "smaller" | "larger"
                    ) || ["rem", "em", "%", "pt", "px"].iter().any(|unit| {
                        value.strip_suffix(unit).is_some_and(|n| {
                            n.len() <= 6
                                && n.parse::<f32>()
                                    .is_ok_and(|v| v.is_finite() && v > 0.0 && v <= 999.0)
                        })
                    })
                }
                _ => false,
            };
            valid.then(|| format!("{key}:{value}"))
        })
        .collect::<Vec<_>>()
        .join(";")
}

fn inherited_indent(node: NodeRef<'_, Node>, typography: &Typography) -> Option<String> {
    for ancestor in std::iter::once(node).chain(node.ancestors()) {
        let Some(element) = ElementRef::wrap(ancestor) else {
            continue;
        };
        let inline = attr(element.value(), "style").and_then(|style| {
            safe_typography(&style)
                .rsplit(';')
                .find(|s| s.starts_with("text-indent:"))
                .map(str::to_owned)
        });
        if inline.is_some() {
            return inline;
        }
        if let Some(rule) = typography
            .indents
            .iter()
            .rev()
            .find(|rule| rule.selector.matches(&element))
        {
            return Some(rule.value.clone());
        }
        if element.value().name() == "body" {
            break;
        }
    }
    None
}

fn image_href(element: &scraper::node::Element) -> Option<String> {
    attr(element, "src").or_else(|| attr(element, "href"))
}

/// Resolve EPUB 3 navigation labels and EPUB 2 NCX labels to spine paths.
pub(crate) fn navigation_titles(
    zip: &mut ZipArchive<Cursor<&[u8]>>,
    package: &roxmltree::Document<'_>,
    base: &str,
) -> HashMap<String, String> {
    let items = || package.descendants().filter(|n| n.has_tag_name("item"));
    let nav = items().find(|n| {
        n.attribute("properties")
            .is_some_and(|p| p.split_whitespace().any(|v| v == "nav"))
    });
    let ncx = items().find(|n| n.attribute("media-type") == Some("application/x-dtbncx+xml"));
    let Some((item, is_ncx)) = nav.map(|n| (n, false)).or_else(|| ncx.map(|n| (n, true))) else {
        return HashMap::new();
    };
    let Some(path) = item
        .attribute("href")
        .and_then(|h| normalized_path(base, h).ok())
    else {
        return HashMap::new();
    };
    let Ok(data) = read_entry(zip, &path) else {
        return HashMap::new();
    };
    let Ok(doc) = roxmltree::Document::parse(&data) else {
        return HashMap::new();
    };
    let dir = path.rsplit_once('/').map(|x| x.0).unwrap_or("");
    let mut titles = HashMap::new();
    let text = |node: roxmltree::Node<'_, '_>| {
        node.descendants()
            .filter(|n| n.is_text())
            .filter_map(|n| n.text())
            .collect::<String>()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    };
    for node in doc
        .descendants()
        .filter(|n| n.has_tag_name(if is_ncx { "navPoint" } else { "a" }))
    {
        let (href, label) = if is_ncx {
            let href = node
                .descendants()
                .find(|n| n.has_tag_name("content"))
                .and_then(|n| n.attribute("src"));
            let label = node
                .children()
                .find(|n| n.has_tag_name("navLabel"))
                .map(text)
                .unwrap_or_default();
            (href, label)
        } else {
            (node.attribute("href"), text(node))
        };
        if let Some(path) = href.and_then(|h| normalized_path(dir, h).ok()) {
            if !label.is_empty() {
                titles.entry(path).or_insert(label);
            }
        }
    }
    titles
}

pub(crate) fn is_note(block: ElementRef<'_>) -> bool {
    std::iter::once(*block)
        .chain(block.ancestors())
        .any(|node| {
            node.value().as_element().is_some_and(|e| {
                e.attrs().any(|(key, value)| {
                    matches!(key, "epub:type" | "role" | "class")
                        && value.split_ascii_whitespace().any(|token| {
                            matches!(
                                token,
                                "footnote" | "endnote" | "doc-footnote" | "doc-endnote"
                            )
                        })
                })
            })
        })
}

pub(crate) fn reading_blocks(parsed: &Html) -> Vec<ElementRef<'_>> {
    let gutenberg = parsed
        .select(&Selector::parse("#pg-header").unwrap())
        .next()
        .is_some();
    let is_boilerplate = |block: ElementRef<'_>| {
        std::iter::once(*block)
            .chain(block.ancestors())
            .any(|node| {
                node.value().as_element().is_some_and(|e| {
                    matches!(attr(e, "id").as_deref(), Some("pg-header" | "pg-footer"))
                })
            })
            || (gutenberg && plain_text(block).starts_with("Produced by "))
    };
    let selector = Selector::parse("body h1, body h2, body h3, body h4, body h5, body h6, body p, body li, body blockquote, body pre, body table, body figcaption, body dt, body dd, body .stanza").unwrap();
    let mut blocks: Vec<_> = parsed
        .select(&selector)
        .filter(|block| {
            let stanza = |e: &scraper::node::Element| {
                attr(e, "class").is_some_and(|c| c.split_whitespace().any(|v| v == "stanza"))
            };
            if block.ancestors().any(|a| {
                a.value()
                    .as_element()
                    .is_some_and(|e| e.name() == "table" || stanza(e))
            }) {
                return false;
            }
            block.value().name() == "table"
                || stanza(block.value())
                || block.select(&selector).next().is_none()
        })
        .filter(|block| !is_boilerplate(*block) && !plain_text(*block).trim().is_empty())
        .collect();
    // Some EPUBs contain only divs or bare body text.
    if blocks.is_empty() {
        let divs = Selector::parse("body div").unwrap();
        let div = Selector::parse("div").unwrap();
        blocks = parsed
            .select(&divs)
            .filter(|block| block.select(&div).next().is_none())
            .filter(|block| !is_boilerplate(*block) && !plain_text(*block).is_empty())
            .collect();
        if blocks.is_empty() {
            let body = Selector::parse("body").unwrap();
            blocks = parsed
                .select(&body)
                .filter(|block| !gutenberg && !plain_text(*block).is_empty())
                .collect();
        }
    }
    blocks
}

fn plain_node(node: NodeRef<'_, Node>, depth: usize, out: &mut String) {
    if depth > 128 {
        return;
    }
    match node.value() {
        Node::Text(text) => out.push_str(text),
        Node::Element(e) => {
            if matches!(e.name(), "script" | "style" | "nav" | "rt" | "rp") {
                return;
            }
            if e.name() == "br" {
                out.push(' ');
            }
            for child in node.children() {
                plain_node(child, depth + 1, out);
            }
            if matches!(
                e.name(),
                "td" | "th" | "tr" | "p" | "div" | "li" | "blockquote"
            ) || attr(e, "class").is_some_and(|c| c.split_whitespace().any(|v| v == "verse"))
            {
                out.push(' ');
            }
        }
        _ => (),
    }
}
pub(crate) fn plain_text(block: ElementRef<'_>) -> String {
    let mut text = String::new();
    plain_node(*block, 0, &mut text);
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

// A verse block has explicit line breaks. Keep them for reading and export.
pub(crate) fn verse_text(block: ElementRef<'_>) -> Option<String> {
    if !attr(block.value(), "class")?
        .split_whitespace()
        .any(|c| c.eq_ignore_ascii_case("verse"))
    {
        return None;
    }
    fn collect(node: NodeRef<'_, Node>, depth: usize, out: &mut String) {
        if depth > 128 {
            return;
        }
        match node.value() {
            Node::Text(text) => {
                out.extend(
                    text.chars()
                        .map(|c| if c.is_whitespace() { ' ' } else { c }),
                )
            }
            Node::Element(e) if e.name() == "br" => out.push('\n'),
            Node::Element(e) if !matches!(e.name(), "script" | "style" | "rt" | "rp") => {
                for child in node.children() {
                    collect(child, depth + 1, out);
                }
            }
            _ => (),
        }
    }
    let mut text = String::new();
    collect(*block, 0, &mut text);
    let text = text
        .lines()
        .map(|line| line.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    (!text.is_empty()).then_some(text)
}

pub(crate) struct ChapterRendition {
    pub blocks: HashMap<usize, String>,
    pub images: Vec<(usize, String)>,
}
pub(crate) struct Rendition {
    pub chapters: Vec<ChapterRendition>,
    pub assets: Vec<PackageAsset>,
    pub cover: Option<PackageAsset>,
}
fn safe_svg(bytes: &[u8]) -> bool {
    let Ok(text) = std::str::from_utf8(bytes) else {
        return false;
    };
    if text.to_ascii_lowercase().contains("<!doctype") {
        return false;
    }
    let Ok(doc) = roxmltree::Document::parse(text) else {
        return false;
    };
    doc.descendants().filter(|n| n.is_element()).all(|n| {
        !matches!(
            n.tag_name().name().to_ascii_lowercase().as_str(),
            "script"
                | "foreignobject"
                | "iframe"
                | "animate"
                | "animatetransform"
                | "animatemotion"
                | "set"
                | "style"
        ) && n.attributes().all(|a| {
            let name = a.name().to_ascii_lowercase();
            let value = a.value().trim().to_ascii_lowercase();
            !name.starts_with("on")
                && name != "style"
                && name != "src"
                && (name != "href" || value.starts_with('#'))
                && !value.contains("url(")
                && !value.contains("javascript:")
                && !value.contains("@import")
        })
    })
}
fn image_extension(media: &str) -> Option<&'static str> {
    match media {
        "image/jpeg" => Some("jpg"),
        "image/png" => Some("png"),
        "image/gif" => Some("gif"),
        "image/webp" => Some("webp"),
        "image/svg+xml" => Some("svg"),
        _ => None,
    }
}
fn read_binary(zip: &mut ZipArchive<Cursor<&[u8]>>, path: &str) -> Result<Vec<u8>, String> {
    let file = zip.by_name(path).map_err(|_| "Missing image")?;
    if file.size() > 32 * 1024 * 1024 {
        return Err("Image too large".into());
    }
    let mut bytes = Vec::new();
    file.take(32 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Invalid image")?;
    if bytes.len() > 32 * 1024 * 1024 {
        return Err("Image too large".into());
    }
    Ok(bytes)
}
fn image_html(
    element: &scraper::node::Element,
    base: &str,
    assets: &HashMap<String, String>,
) -> String {
    let Some(href) = image_href(element) else {
        return String::new();
    };
    let Ok(path) = normalized_path(base, &href) else {
        return String::new();
    };
    let Some(output) = assets.get(&path) else {
        return String::new();
    };
    let alt = attr(element, "alt").unwrap_or_else(|| "Illustration".into());
    format!(
        r#"<img src="../{}" alt="{}"/>"#,
        escape(output),
        escape(&alt)
    )
}
// Keep the semantic containers of blocks such as paragraphs inside quotations
// and list items, without copying unrelated sibling content.
fn sanitize_block(
    block: ElementRef<'_>,
    base: &str,
    assets: &HashMap<String, String>,
    anchors: &mut HashSet<String>,
    typography: &Typography,
) -> String {
    let mut html = sanitize(*block, base, assets, typography, 0);
    // Keep fragment targets on containers even when their children become separate blocks.
    let mut targets = String::new();
    for ancestor in block.ancestors() {
        let Some(element) = ancestor.value().as_element() else {
            continue;
        };
        if element.name() == "body" {
            break;
        }
        if let Some(id) = attr(element, "id") {
            if anchors.insert(id.clone()) {
                targets.push_str(&format!(r#"<span id="{}"></span>"#, escape(&id)));
            }
        }
    }
    if !targets.is_empty() {
        if block.value().name() == "table" {
            html = format!("<div>{targets}{html}</div>");
        } else if let Some(end) = html.find('>') {
            html.insert_str(end + 1, &targets);
        }
    }
    for ancestor in block.ancestors() {
        let Some(element) = ancestor.value().as_element() else {
            continue;
        };
        let tag = element.name();
        if tag == "body" {
            break;
        }
        let semantic_container = matches!(tag, "div" | "section" | "header" | "article")
            && attr(element, "class").is_some_and(|classes| {
                classes.split_whitespace().any(|c| {
                    matches!(
                        c.to_ascii_lowercase().as_str(),
                        "poem"
                            | "stanza"
                            | "verse"
                            | "text-author"
                            | "epigraph"
                            | "title-page"
                            | "copyright-page"
                            | "source-contents"
                            | "front-matter"
                            | "source-front-matter"
                            | "dedication"
                            | "centered"
                    )
                })
            });
        if !matches!(tag, "blockquote" | "ul" | "ol" | "li" | "aside") && !semantic_container {
            continue;
        }
        let mut attrs = String::new();
        if let Some(class) = attr(element, "class") {
            attrs.push_str(&format!(r#" class="{}""#, escape(&class)));
        }
        if tag == "ol" {
            let start = attr(element, "start")
                .and_then(|s| s.parse::<i32>().ok())
                .unwrap_or(1);
            // Each block gets its own list container. Preserve the item's number.
            let index = ancestor
                .children()
                .filter(|n| n.value().as_element().is_some_and(|e| e.name() == "li"))
                .position(|n| block.id() == n.id() || block.ancestors().any(|a| a.id() == n.id()))
                .unwrap_or(0);
            attrs.push_str(&format!(
                r#" start="{}""#,
                start.saturating_add(index as i32)
            ));
        }
        html = format!("<{tag}{attrs}>{html}</{tag}>");
    }
    html
}

fn sanitize(
    node: NodeRef<'_, Node>,
    base: &str,
    assets: &HashMap<String, String>,
    typography: &Typography,
    depth: usize,
) -> String {
    if depth > 128 {
        return String::new();
    }
    match node.value() {
        Node::Text(text) => escape(text),
        Node::Element(e) => {
            let tag = e.name();
            if matches!(
                tag,
                "script" | "style" | "nav" | "iframe" | "object" | "form"
            ) {
                return String::new();
            }
            if matches!(tag, "img" | "image") {
                return image_html(e, base, assets);
            }
            if tag == "br" {
                return "<br/>".into();
            }
            let children: String = node
                .children()
                .map(|n| sanitize(n, base, assets, typography, depth + 1))
                .collect();
            let allowed = matches!(
                tag,
                "p" | "h1"
                    | "h2"
                    | "h3"
                    | "h4"
                    | "h5"
                    | "h6"
                    | "blockquote"
                    | "aside"
                    | "pre"
                    | "li"
                    | "ul"
                    | "ol"
                    | "figcaption"
                    | "figure"
                    | "div"
                    | "span"
                    | "a"
                    | "abbr"
                    | "b"
                    | "bdi"
                    | "bdo"
                    | "cite"
                    | "code"
                    | "em"
                    | "i"
                    | "kbd"
                    | "mark"
                    | "q"
                    | "ruby"
                    | "rt"
                    | "rp"
                    | "s"
                    | "samp"
                    | "small"
                    | "strong"
                    | "sub"
                    | "sup"
                    | "u"
                    | "var"
                    | "table"
                    | "caption"
                    | "thead"
                    | "tbody"
                    | "tfoot"
                    | "tr"
                    | "td"
                    | "th"
                    | "colgroup"
            );
            if !allowed {
                return children;
            }
            let mut attrs = String::new();
            for name in [
                "id", "class", "lang", "title", "colspan", "rowspan", "scope", "start", "value",
            ] {
                if let Some(value) = attr(e, name) {
                    attrs.push_str(&format!(r#" {name}="{}""#, escape(&value)));
                }
            }
            let classes = attr(e, "class").unwrap_or_default();
            let mut styles = Vec::new();
            for class in classes.split_whitespace() {
                match class.to_ascii_lowercase().as_str() {
                    "bold" | "boldface" | "strong" | "b" => {
                        styles.push("font-weight:bold".to_owned())
                    }
                    "italic" | "italics" | "emphasis" | "em" | "i" => {
                        styles.push("font-style:italic".to_owned())
                    }
                    _ => (),
                }
                if let Some(rules) = typography.classes.get(class) {
                    styles.extend(rules.iter().cloned());
                }
            }
            if matches!(
                tag,
                "p" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "li" | "blockquote" | "div"
            ) {
                if let Some(value) = inherited_indent(node, typography) {
                    styles.push(value);
                }
            }
            if let Some(style) = attr(e, "style") {
                styles.push(safe_typography(&style));
            }
            styles.retain(|s| !s.is_empty());
            if !styles.is_empty() {
                attrs.push_str(&format!(r#" style="{}""#, escape(&styles.join(";"))));
            }
            if tag == "a" {
                if let Some(href) = attr(e, "href").filter(|h| h.starts_with('#')) {
                    attrs.push_str(&format!(r#" href="{}""#, escape(&href)));
                }
            }
            format!("<{tag}{attrs}>{children}</{tag}>")
        }
        _ => String::new(),
    }
}

pub(crate) fn read_rendition(bytes: &[u8]) -> Result<Rendition, String> {
    // The text parser validates archive size, entry limits and paths first.
    crate::parse_book(bytes)?;
    let mut zip = ZipArchive::new(Cursor::new(bytes)).map_err(|_| "Invalid EPUB")?;
    let container = read_entry(&mut zip, "META-INF/container.xml")?;
    let xml = roxmltree::Document::parse(&container).map_err(|_| "Invalid container")?;
    let opf_path = xml
        .descendants()
        .find(|n| n.has_tag_name("rootfile"))
        .and_then(|n| n.attribute("full-path"))
        .ok_or("Missing package")?;
    let opf_path = normalized_path("", opf_path)?;
    let base = opf_path.rsplit_once('/').map(|x| x.0).unwrap_or("");
    let opf = read_entry(&mut zip, &opf_path)?;
    let doc = roxmltree::Document::parse(&opf).map_err(|_| "Invalid package")?;
    let items: Vec<_> = doc
        .descendants()
        .filter(|n| n.has_tag_name("item"))
        .filter_map(|n| {
            Some((
                n.attribute("id")?.to_owned(),
                n.attribute("href")?.to_owned(),
                n.attribute("media-type").unwrap_or("").to_owned(),
                n.attribute("properties").unwrap_or("").to_owned(),
            ))
        })
        .collect();
    let mut css = String::new();
    for (_, href, media, _) in &items {
        if media == "text/css" {
            if let Ok(path) = normalized_path(base, href) {
                if let Ok(sheet) = read_entry(&mut zip, &path) {
                    css.push_str(&sheet);
                    css.push('\n');
                }
            }
        }
    }
    let typography = typography_rules(&css);
    let cover_id = items
        .iter()
        .find(|x| x.3.split_whitespace().any(|s| s == "cover-image"))
        .map(|x| x.0.clone())
        .or_else(|| {
            doc.descendants()
                .find(|n| n.has_tag_name("meta") && n.attribute("name") == Some("cover"))
                .and_then(|n| n.attribute("content"))
                .map(str::to_owned)
        });
    let mut assets = Vec::new();
    let mut cover = None;
    let mut paths = HashMap::new();
    for (id, href, media, _) in &items {
        let Some(ext) = image_extension(media) else {
            continue;
        };
        let Ok(path) = normalized_path(base, href) else {
            continue;
        };
        let Ok(data) = read_binary(&mut zip, &path) else {
            continue;
        };
        if media == "image/svg+xml" && !safe_svg(&data) {
            continue;
        }
        let name = format!(
            "images/image-{}.{}",
            assets.len() + usize::from(cover.is_some()) + 1,
            ext
        );
        let asset = PackageAsset {
            id: format!("image-{}", paths.len() + 1),
            href: name.clone(),
            media_type: media.clone(),
            data,
        };
        paths.insert(path, name);
        if cover_id.as_ref() == Some(id) {
            cover = Some(asset);
        } else {
            assets.push(asset);
        }
    }
    let spine: Vec<_> = doc
        .descendants()
        .filter(|n| n.has_tag_name("itemref") && n.attribute("linear") != Some("no"))
        .filter_map(|n| {
            items
                .iter()
                .find(|x| Some(x.0.as_str()) == n.attribute("idref"))
                .map(|x| x.1.clone())
        })
        .collect();
    let images_selector = Selector::parse("img, image").unwrap();
    let mut chapters = Vec::new();
    let mut paragraph = 0;
    for href in spine {
        let path = normalized_path(base, &href)?;
        let dir = path.rsplit_once('/').map(|x| x.0).unwrap_or("");
        let html = read_entry(&mut zip, &path)?;
        let parsed = Html::parse_document(&html);
        let selected = reading_blocks(&parsed);
        // Keep image-only spine items, including cover pages, in the same chapter numbering as parse_book.
        let has_images = parsed.select(&images_selector).next().is_some();
        if selected.is_empty() && !has_images {
            continue;
        }
        let selected_cover_only = selected.is_empty();
        let mut blocks = HashMap::new();
        let mut anchors = HashSet::new();
        let mut block_ids = HashMap::new();
        for block in selected {
            blocks.insert(
                paragraph,
                sanitize_block(block, dir, &paths, &mut anchors, &typography),
            );
            block_ids.insert(block.id(), paragraph);
            paragraph += 1;
        }
        let mut images = Vec::new();
        let mut next = blocks.keys().copied().min().unwrap_or(paragraph);
        for node in parsed.root_element().descendants() {
            if let Some(&number) = block_ids.get(&node.id()) {
                next = number + 1;
            }
            if let Some(e) = node.value().as_element() {
                if matches!(e.name(), "img" | "image")
                    && !node.ancestors().any(|a| block_ids.contains_key(&a.id()))
                {
                    let html = image_html(e, dir, &paths);
                    if selected_cover_only
                        && cover
                            .as_ref()
                            .is_some_and(|c| html.contains(&format!("../{}", c.href)))
                    {
                        continue;
                    }
                    if !html.is_empty() {
                        images.push((next, format!("<figure>{html}</figure>")));
                    }
                }
            }
        }
        chapters.push(ChapterRendition { blocks, images });
    }
    Ok(Rendition {
        chapters,
        assets,
        cover,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_paragraph_indents_from_css_and_inline_styles() {
        let html = Html::parse_document(
            r#"<body><section class="chapter"><p>First.</p><p class="flush">Second.</p>
               <p class="flush" style="text-indent:-.5em;position:absolute">Third.</p></section>
               <div style="text-indent:2em"><p>Fourth.</p></div></body>"#,
        );
        let typography =
            typography_rules("p { text-indent: 1.5em } .chapter p.flush { text-indent: 0 }");
        let blocks = reading_blocks(&html);
        let render =
            |block| sanitize_block(block, "", &HashMap::new(), &mut HashSet::new(), &typography);
        assert!(render(blocks[0]).contains("text-indent:1.5em"));
        assert!(render(blocks[1]).contains("text-indent:0"));
        let third = render(blocks[2]);
        assert!(third.contains("text-indent:-.5em"));
        assert!(!third.contains("position:absolute"));
        // A directly specified paragraph rule takes precedence over inheritance.
        assert!(render(blocks[3]).contains("text-indent:1.5em"));
        let inherited = typography_rules("div { text-indent:2em }");
        assert!(sanitize_block(
            blocks[3],
            "",
            &HashMap::new(),
            &mut HashSet::new(),
            &inherited
        )
        .contains("text-indent:2em"));
    }

    #[test]
    fn keeps_stanzas_together_and_container_anchors() {
        let html = Html::parse_document(
            r##"<body><section id="notes"><p>First note.</p><p><a href="#notes">Second note.</a></p></section><div class="poem"><div class="stanza"><p class="verse">First line.</p><p class="verse">Second line.</p></div></div></body>"##,
        );
        let blocks = reading_blocks(&html);
        assert_eq!(blocks.len(), 3);
        assert_eq!(plain_text(blocks[2]), "First line. Second line.");
        let mut anchors = HashSet::new();
        let first = sanitize_block(
            blocks[0],
            "",
            &HashMap::new(),
            &mut anchors,
            &Typography::default(),
        );
        let second = sanitize_block(
            blocks[1],
            "",
            &HashMap::new(),
            &mut anchors,
            &Typography::default(),
        );
        let stanza = sanitize_block(
            blocks[2],
            "",
            &HashMap::new(),
            &mut anchors,
            &Typography::default(),
        );
        assert!(first.contains("id=\"notes\""));
        assert!(!second.contains("id=\"notes\""));
        assert!(second.contains("href=\"#notes\""));
        assert!(stanza.contains("class=\"poem\""));
        assert!(stanza.contains("class=\"stanza\""));
    }
}
