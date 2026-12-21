//! Slice sanitized XHTML using grapheme offsets in its normalized reading text.
use crate::package::escape;
use std::collections::HashSet;
use unicode_segmentation::UnicodeSegmentation;

enum Content {
    Text(String, usize),
    Element(Element),
    Annotation(String, usize),
}
struct Element {
    name: String,
    attributes: Vec<(String, String)>,
    content: Vec<Content>,
    start: usize,
    end: usize,
}

pub(crate) struct Markup {
    root: Element,
    pub text: String,
    boundaries: Vec<usize>,
    ids: HashSet<String>,
}

/// Apply sanitized original typography to text from the translated edition.
/// The returned buffer is released with tavu_core_free.
/// # Safety
/// Both inputs must be readable for their lengths and out_len must be writable.
#[no_mangle]
pub unsafe extern "C" fn tavu_markup_with_text(
    html: *const u8,
    html_len: usize,
    text: *const u8,
    text_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if html.is_null() || text.is_null() || out_len.is_null() {
        return std::ptr::null_mut();
    }
    *out_len = 0;
    let result = std::panic::catch_unwind(|| {
        let html = std::str::from_utf8(std::slice::from_raw_parts(html, html_len)).ok()?;
        let text = std::str::from_utf8(std::slice::from_raw_parts(text, text_len)).ok()?;
        Markup::project_typography(html, text)
    })
    .ok()
    .flatten();
    let Some(result) = result else {
        return std::ptr::null_mut();
    };
    let bytes = result.into_bytes().into_boxed_slice();
    *out_len = bytes.len();
    Box::into_raw(bytes) as *mut u8
}

fn normalized_text(text: &str, output: &mut String, pending: &mut bool) -> (String, usize) {
    let start = output.len();
    let mut part = String::new();
    for ch in text.chars() {
        if ch.is_whitespace() {
            *pending = !output.is_empty();
        } else {
            if *pending {
                output.push(' ');
                part.push(' ');
                *pending = false;
            }
            output.push(ch);
            part.push(ch);
        }
    }
    (part, start)
}

fn literal(node: roxmltree::Node<'_, '_>) -> String {
    if let Some(text) = node.text().filter(|_| node.is_text()) {
        return escape(text);
    }
    if !node.is_element() {
        return String::new();
    }
    let name = node.tag_name().name();
    let attrs: String = node
        .attributes()
        .map(|a| format!(r#" {}="{}""#, a.name(), escape(a.value())))
        .collect();
    let body: String = node.children().map(literal).collect();
    if body.is_empty() {
        format!("<{name}{attrs}/>")
    } else {
        format!("<{name}{attrs}>{body}</{name}>")
    }
}

fn index(
    node: roxmltree::Node<'_, '_>,
    text: &mut String,
    pending: &mut bool,
    web: bool,
) -> Element {
    let start = text.len();
    let name = node.tag_name().name().to_owned();
    let mut attributes: Vec<_> = node
        .attributes()
        .map(|a| {
            let name = if a.namespace() == Some("http://www.w3.org/XML/1998/namespace") {
                format!("xml:{}", a.name())
            } else {
                a.name().to_owned()
            };
            (name, a.value().to_owned())
        })
        .collect();
    attributes.sort_unstable();
    let mut content = Vec::new();
    for child in node.children() {
        if child.is_text() {
            let (part, offset) = normalized_text(child.text().unwrap_or(""), text, pending);
            if !part.is_empty() {
                content.push(Content::Text(part, offset));
            }
        } else if child.is_element() {
            let tag = child.tag_name().name();
            if web && matches!(tag, "rt" | "rp") {
                content.push(Content::Annotation(
                    literal(child),
                    text.len().saturating_sub(1),
                ));
                continue;
            }
            if web && tag == "br" {
                *pending = !text.is_empty();
            }
            content.push(Content::Element(index(child, text, pending, web)));
            if web && matches!(tag, "td" | "th" | "tr") {
                *pending = !text.is_empty();
            }
        }
    }
    Element {
        name,
        attributes,
        content,
        start,
        end: text.len(),
    }
}

impl Markup {
    /// Apply the original block's typography to translated text. Inline ranges
    /// are projected to word boundaries because translations have different lengths.
    pub(crate) fn project_typography(html: &str, translation: &str) -> Option<String> {
        let markup = Self::new(html, None, true)?;
        let translated = translation.split_whitespace().collect::<Vec<_>>().join(" ");
        if translated.is_empty() || markup.text.is_empty() {
            return None;
        }
        let source_words: Vec<_> = markup.text.unicode_word_indices().map(|(i, _)| i).collect();
        let target_words: Vec<_> = translated.unicode_word_indices().map(|(i, _)| i).collect();
        if source_words.is_empty() || target_words.is_empty() {
            return None;
        }
        let boundary = |pos: usize| {
            if pos == 0 {
                return 0;
            }
            if pos >= markup.text.len() {
                return translated.len();
            }
            let count = source_words.partition_point(|&start| start < pos);
            let index = (count * target_words.len() + source_words.len() / 2) / source_words.len();
            target_words.get(index).copied().unwrap_or(translated.len())
        };
        fn project(node: &Element, text: &str, boundary: &impl Fn(usize) -> usize) -> String {
            let start = boundary(node.start);
            let end = boundary(node.end);
            if start >= end {
                return String::new();
            }
            let mut body = String::new();
            let mut cursor = start;
            for item in &node.content {
                if let Content::Element(child) = item {
                    let child_start = boundary(child.start);
                    let child_end = boundary(child.end);
                    if child_start >= child_end {
                        continue;
                    }
                    body.push_str(&escape(&text[cursor..child_start]));
                    body.push_str(&project(child, text, boundary));
                    cursor = child_end;
                }
            }
            body.push_str(&escape(&text[cursor..end]));
            // Links and annotations refer to the original edition only.
            if matches!(node.name.as_str(), "a" | "ruby" | "rt" | "rp") {
                return body;
            }
            let attrs: String = node
                .attributes
                .iter()
                .filter(|(key, _)| matches!(key.as_str(), "class" | "style"))
                .map(|(key, value)| format!(r#" {key}="{}""#, escape(value)))
                .collect();
            format!("<{}{attrs}>{body}</{}>", node.name, node.name)
        }
        Some(project(&markup.root, &translated, &boundary))
    }

    pub(crate) fn new(html: &str, expected: Option<&str>, web: bool) -> Option<Self> {
        let doc = roxmltree::Document::parse(html).ok()?;
        let mut text = String::new();
        let root = index(doc.root_element(), &mut text, &mut false, web);
        if expected.is_some_and(|s| s != text) {
            return None;
        }
        let mut boundaries: Vec<_> = text.grapheme_indices(true).map(|(i, _)| i).collect();
        boundaries.push(text.len());
        Some(Self {
            root,
            text,
            boundaries,
            ids: HashSet::new(),
        })
    }

    pub(crate) fn allows_prose_split(html: &str) -> bool {
        let Ok(doc) = roxmltree::Document::parse(html) else {
            return false;
        };
        let root = doc.root_element();
        if root.tag_name().name() != "p" {
            return false;
        }
        let classes = root.attribute("class").unwrap_or("").split_whitespace();
        !classes.into_iter().any(|c| {
            matches!(
                c.to_ascii_lowercase().as_str(),
                "verse" | "poem" | "stanza" | "source-list-item" | "empty-line"
            )
        }) && !root
            .descendants()
            .any(|n| n.is_element() && matches!(n.tag_name().name(), "ruby" | "table"))
    }

    pub(crate) fn grapheme_range(&self, start: usize, end: usize) -> Option<(usize, usize)> {
        Some((
            self.boundaries.binary_search(&start).ok()?,
            self.boundaries.binary_search(&end).ok()?,
        ))
    }

    pub(crate) fn render(&mut self, start: usize, end: usize) -> Option<String> {
        let (&start, &end) = (self.boundaries.get(start)?, self.boundaries.get(end)?);
        if start > end {
            return None;
        }
        fn element(
            node: &Element,
            start: usize,
            end: usize,
            total: usize,
            ids: &mut HashSet<String>,
        ) -> String {
            let includes = |p| (start <= p && p < end) || (p == total && end == total);
            if matches!(node.name.as_str(), "br" | "img" | "hr") {
                // A zero-width element belongs to the preceding slice at a boundary.
                let at = node.start;
                let visible = if at == 0 {
                    start == 0
                } else {
                    start < at && at <= end
                };
                if !visible {
                    return String::new();
                }
                let attrs: String = node
                    .attributes
                    .iter()
                    .map(|(k, v)| format!(r#" {k}="{}""#, escape(v)))
                    .collect();
                return format!("<{}{attrs}/>", node.name);
            }
            if !(node.end > start && node.start < end)
                && !(node.start == node.end && includes(node.start))
            {
                return String::new();
            }
            let mut body = String::new();
            for item in &node.content {
                match item {
                    Content::Text(text, offset) => {
                        let lo = start.saturating_sub(*offset).min(text.len());
                        let hi = end.saturating_sub(*offset).min(text.len());
                        if lo < hi {
                            body.push_str(&escape(&text[lo..hi]));
                        }
                    }
                    Content::Element(child) => {
                        body.push_str(&element(child, start, end, total, ids))
                    }
                    Content::Annotation(html, pos) if includes(*pos) => body.push_str(html),
                    Content::Annotation(..) => (),
                }
            }
            let has_id = node.attributes.iter().any(|(k, _)| k == "id") && includes(node.start);
            if body.is_empty() && !has_id {
                return String::new();
            }
            let mut attrs = String::new();
            for (key, value) in &node.attributes {
                if key == "id" && (!includes(node.start) || !ids.insert(value.clone())) {
                    continue;
                }
                if key == "style" && node.name == "p" && start > node.start {
                    // A continuation of the same paragraph has no first-line indent.
                    let style = value
                        .split(';')
                        .filter(|s| !s.starts_with("text-indent:"))
                        .collect::<Vec<_>>()
                        .join(";");
                    let style = if value.contains("text-indent:") {
                        format!("{style};text-indent:0")
                    } else {
                        style
                    };
                    attrs.push_str(&format!(r#" {key}="{}""#, escape(&style)));
                    continue;
                }
                attrs.push_str(&format!(r#" {key}="{}""#, escape(value)));
            }
            format!("<{}{attrs}>{body}</{}>", node.name, node.name)
        }
        Some(element(
            &self.root,
            start,
            end,
            self.text.len(),
            &mut self.ids,
        ))
    }
}

/// # Safety
/// Both input buffers must be readable for their lengths during this call.
#[no_mangle]
pub unsafe extern "C" fn tavu_markup_new(
    html: *const u8,
    html_len: usize,
    expected: *const u8,
    expected_len: usize,
) -> *mut Markup {
    if html.is_null() || expected.is_null() {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let html = std::str::from_utf8(std::slice::from_raw_parts(html, html_len)).ok()?;
        let expected =
            std::str::from_utf8(std::slice::from_raw_parts(expected, expected_len)).ok()?;
        Markup::new(html, Some(expected), false).map(|m| Box::into_raw(Box::new(m)))
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// The handle must be live and exclusively borrowed. out_len must be writable.
#[no_mangle]
pub unsafe extern "C" fn tavu_markup_render(
    handle: *mut Markup,
    start: usize,
    end: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if handle.is_null() || out_len.is_null() {
        return std::ptr::null_mut();
    }
    *out_len = 0;
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        (*handle).render(start, end)
    }))
    .ok()
    .flatten();
    match result {
        Some(html) => {
            let bytes = html.into_bytes().into_boxed_slice();
            *out_len = bytes.len();
            Box::into_raw(bytes) as *mut u8
        }
        None => std::ptr::null_mut(),
    }
}

/// # Safety
/// The handle must come from tavu_markup_new and be released exactly once.
#[no_mangle]
pub unsafe extern "C" fn tavu_markup_free(handle: *mut Markup) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn continuation_does_not_repeat_first_line_indent() {
        let mut markup = Markup::new(
            r#"<p style="text-indent:1.5em;font-style:italic">First. Second.</p>"#,
            Some("First. Second."),
            true,
        )
        .unwrap();
        let (_, split) = markup.grapheme_range(0, 7).unwrap();
        assert!(markup
            .render(0, split)
            .unwrap()
            .contains("text-indent:1.5em"));
        let continuation = markup
            .render(split, markup.text.graphemes(true).count())
            .unwrap();
        assert!(continuation.contains("text-indent:0"));
        assert!(continuation.contains("font-style:italic"));
    }

    #[test]
    fn slices_graphemes_and_keeps_inline_markup_and_ids_once() {
        let html = "<p id=\"p\">A <em id=\"e\">e\u{301} 👩‍👩‍👧‍👦. Next</em> <a href=\"#p\">link</a>.</p>";
        let text = "A e\u{301} 👩‍👩‍👧‍👦. Next link.";
        let mut markup = Markup::new(html, Some(text), false).unwrap();
        let boundary = text.find("Next").unwrap();
        let (_, split) = markup.grapheme_range(0, boundary).unwrap();
        let end = text.graphemes(true).count();
        let first = markup.render(0, split).unwrap();
        let second = markup.render(split, end).unwrap();
        assert!(first.contains("👩‍👩‍👧‍👦"));
        assert!(first.contains("id=\"e\""));
        assert!(second.contains("<em>Next</em>"));
        assert!(second.contains("href=\"#p\""));
        assert!(!second.contains("id="));
        assert!(Markup::new(html, Some("different"), false).is_none());
    }

    #[test]
    fn keeps_void_elements_and_ruby_annotations() {
        let mut markup = Markup::new(
            "<p>First.<br/><img src=\"../images/a.png\"/> Second.</p>",
            Some("First. Second."),
            true,
        )
        .unwrap();
        let (_, split) = markup.grapheme_range(0, 7).unwrap();
        let first = markup.render(0, split).unwrap();
        let second = markup
            .render(split, markup.text.graphemes(true).count())
            .unwrap();
        assert_eq!((first.clone() + &second).matches("<img").count(), 1);
        assert!(first.contains("<br/>"));
        let mut ruby =
            Markup::new("<p><ruby>漢<rt>かん</rt></ruby>字</p>", Some("漢字"), true).unwrap();
        assert!(ruby.render(0, 1).unwrap().contains("<rt>かん</rt>"));
        assert!(!Markup::allows_prose_split("<p class=\"verse\">A. B.</p>"));
        assert!(!Markup::allows_prose_split(
            "<p><ruby>漢<rt>かん</rt></ruby></p>"
        ));
    }
}
