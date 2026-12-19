use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::io::{Cursor, Write};
use zip::{write::SimpleFileOptions, CompressionMethod, ZipWriter};

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PackageAsset {
    pub id: String,
    pub href: String,
    pub media_type: String,
    #[serde(with = "base64_data")]
    pub data: Vec<u8>,
}
mod base64_data {
    use super::*;
    use serde::{Deserializer, Serializer};
    pub fn serialize<S: Serializer>(bytes: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&STANDARD.encode(bytes))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        let value = String::deserialize(d)?;
        STANDARD.decode(value).map_err(serde::de::Error::custom)
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PackageChapter {
    pub title: String,
    pub html: String,
    pub include_in_navigation: bool,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Package {
    pub title: String,
    pub language: String,
    pub author: Option<String>,
    pub publisher: Option<String>,
    pub translation_language: Option<String>,
    pub identifier: String,
    pub modified: String,
    pub stylesheet: String,
    pub chapters: Vec<PackageChapter>,
    pub assets: Vec<PackageAsset>,
    pub cover: Option<PackageAsset>,
}

pub(crate) fn escape(s: &str) -> String {
    s.chars()
        .filter(|c| *c == '\n' || *c == '\r' || *c == '\t' || *c >= ' ')
        .collect::<String>()
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}
fn valid_asset(a: &PackageAsset) -> bool {
    !a.id.is_empty()
        && a.id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_".contains(&c))
        && a.href.starts_with("images/")
        && a.href.split('/').all(|p| {
            !p.is_empty()
                && p != "."
                && p != ".."
                && p.bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
        })
        && a.media_type.strip_prefix("image/").is_some_and(|subtype| {
            !subtype.is_empty()
                && subtype
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".+-".contains(&c))
        })
}
pub fn pack_epub(book: &Package) -> Result<Vec<u8>, String> {
    use std::collections::HashSet;
    if book.chapters.is_empty()
        || book.chapters.len() > 20_000
        || book.identifier.is_empty()
        || book.modified.len() != 20
        || !book
            .modified
            .bytes()
            .all(|c| c.is_ascii_digit() || b"-:TZ".contains(&c))
    {
        return Err("Invalid EPUB metadata".into());
    }
    let mut ids = HashSet::new();
    let mut paths = HashSet::new();
    for a in book.assets.iter().chain(book.cover.iter()) {
        if !valid_asset(a) || !ids.insert(&a.id) || !paths.insert(&a.href) {
            return Err("Invalid or duplicate EPUB image".into());
        }
    }
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    let stored = SimpleFileOptions::default()
        .unix_permissions(0o644)
        .compression_method(CompressionMethod::Stored);
    let compressed = SimpleFileOptions::default()
        .unix_permissions(0o644)
        .compression_method(CompressionMethod::Deflated);
    let mut write = |path: &str, data: &[u8], options: SimpleFileOptions| -> Result<(), String> {
        zip.start_file(path, options).map_err(|e| e.to_string())?;
        zip.write_all(data).map_err(|e| e.to_string())
    };
    write("mimetype", b"application/epub+zip", stored)?;
    write("META-INF/container.xml", br#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#, compressed)?;
    write("OEBPS/book.css", book.stylesheet.as_bytes(), compressed)?;
    let mut manifest = String::from(
        r#"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="css" href="book.css" media-type="text/css"/>"#,
    );
    let mut spine = String::new();
    let mut nav = String::new();
    for asset in book.assets.iter().chain(book.cover.iter()) {
        write(&format!("OEBPS/{}", asset.href), &asset.data, compressed)?;
        let properties = if book.cover.as_ref().is_some_and(|c| c.id == asset.id) {
            r#" properties="cover-image""#
        } else {
            ""
        };
        // Prefix asset IDs to keep them distinct from chapter and navigation IDs.
        manifest.push_str(&format!(
            r#"<item id="asset-{}" href="{}" media-type="{}"{properties}/>"#,
            escape(&asset.id),
            escape(&asset.href),
            escape(&asset.media_type)
        ));
    }
    if let Some(cover) = &book.cover {
        let page = format!(
            r#"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>Cover</title><style>body{{margin:0;text-align:center}}img{{max-width:100%;max-height:100vh;object-fit:contain}}</style></head><body><img src="{}" alt="Cover"/></body></html>"#,
            escape(&cover.href)
        );
        write("OEBPS/cover.xhtml", page.as_bytes(), compressed)?;
        manifest.push_str(
            r#"<item id="cover-page" href="cover.xhtml" media-type="application/xhtml+xml"/>"#,
        );
        spine.push_str(r#"<itemref idref="cover-page"/>"#);
    }
    let lang = escape(&book.language);
    for (i, chapter) in book.chapters.iter().enumerate() {
        let number = i + 1;
        let title = escape(&chapter.title);
        let page = format!(
            r#"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" lang="{lang}"><head><title>{title}</title><link rel="stylesheet" href="../book.css"/></head><body>{}</body></html>"#,
            chapter.html
        );
        write(
            &format!("OEBPS/text/chapter-{number}.xhtml"),
            page.as_bytes(),
            compressed,
        )?;
        manifest.push_str(&format!(r#"<item id="chapter-{number}" href="text/chapter-{number}.xhtml" media-type="application/xhtml+xml"/>"#));
        spine.push_str(&format!(r#"<itemref idref="chapter-{number}"/>"#));
        if chapter.include_in_navigation && !title.is_empty() {
            nav.push_str(&format!(
                r#"<li><a href="text/chapter-{number}.xhtml">{title}</a></li>"#
            ));
        }
    }
    let nav_page = format!(
        r#"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><h1>Contents</h1><ol>{nav}</ol></nav></body></html>"#
    );
    write("OEBPS/nav.xhtml", nav_page.as_bytes(), compressed)?;
    let mut metadata = format!(
        "<dc:identifier id=\"id\">{}</dc:identifier><dc:title>{}</dc:title>",
        escape(&book.identifier),
        escape(&book.title)
    );
    if let Some(author) = &book.author {
        metadata.push_str(&format!("<dc:creator>{}</dc:creator>", escape(author)));
    }
    if let Some(publisher) = &book.publisher {
        metadata.push_str(&format!(
            "<dc:publisher>{}</dc:publisher>",
            escape(publisher)
        ));
    }
    metadata.push_str(&format!("<dc:language>{lang}</dc:language>"));
    if let Some(language) = &book.translation_language {
        if !language.is_empty() && language != &book.language {
            metadata.push_str(&format!("<dc:language>{}</dc:language>", escape(language)));
        }
    }
    let opf = format!(
        r#"<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{metadata}<meta property="dcterms:modified">{}</meta></metadata><manifest>{manifest}</manifest><spine>{spine}</spine></package>"#,
        book.modified
    );
    write("OEBPS/package.opf", opf.as_bytes(), compressed)?;
    Ok(zip.finish().map_err(|e| e.to_string())?.into_inner())
}

// The caller owns the returned allocation and releases it with tavu_core_free.
// A zero length and null pointer indicate an invalid request or packaging error.
/// # Safety
/// Input must be readable for len bytes and out_len must be writable.
#[no_mangle]
pub unsafe extern "C" fn tavu_core_pack_json(
    input: *const u8,
    len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if input.is_null() || out_len.is_null() || len > 2 * 1024 * 1024 * 1024 {
        return std::ptr::null_mut();
    }
    *out_len = 0;
    let input = std::slice::from_raw_parts(input, len);
    let result = std::panic::catch_unwind(|| {
        let book: Package = serde_json::from_slice(input).ok()?;
        pack_epub(&book).ok()
    })
    .ok()
    .flatten();
    match result {
        Some(bytes) => {
            let bytes = bytes.into_boxed_slice();
            *out_len = bytes.len();
            Box::into_raw(bytes) as *mut u8
        }
        None => std::ptr::null_mut(),
    }
}
/// # Safety
/// The pointer and length must come from a successful tavu_core_pack_json call, exactly once.
#[no_mangle]
pub unsafe extern "C" fn tavu_core_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
    }
}
