mod blocks;
mod refine;
mod semantic;
use crate::{align_grid, Pair};
use serde::Deserialize;
use std::ffi::c_void;

#[derive(Deserialize)]
struct Segment {
    heading: Option<String>,
    chapter: usize,
    paragraph: usize,
    kind: u8,
    ordinal: Option<i32>,
    #[serde(default)]
    anchor_candidate: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    source: Vec<Segment>,
    target: Vec<Segment>,
    structural: bool,
}

// Internal kinds only. Keep the original text and indices for both renderers.
const NOTE: u8 = 6;
const BACK_MATTER: u8 = 7;

fn numbered_note(text: &str) -> bool {
    text.strip_prefix('[')
        .and_then(|s| s.split_once(']'))
        .is_some_and(|(n, rest)| {
            !n.is_empty()
                && n.len() <= 3
                && n.bytes().all(|b| b.is_ascii_digit())
                && rest.starts_with(char::is_whitespace)
        })
}

fn metadata(book: &crate::Book) -> Vec<Segment> {
    let mut note_paragraph = None;
    book.segments
        .iter()
        .enumerate()
        .map(|(i, s)| {
            let key = (s.chapter, s.paragraph);
            let first =
                i == 0 || (book.segments[i - 1].chapter, book.segments[i - 1].paragraph) != key;
            if first && (s.kind == "note" || (s.kind == "body" && numbered_note(&s.text))) {
                note_paragraph = Some(key);
            }
            let mut kind = match s.kind.as_str() {
                "heading" => 1,
                "toc-entry" => 2,
                "dedication" => 3,
                "centered" => 4,
                "front-matter" => 5,
                _ => 0,
            };
            if s.text.starts_with("*** END OF THE PROJECT GUTENBERG EBOOK") {
                kind = BACK_MATTER;
            } else if first && i > book.segments.len() / 2 && s.text.len() < 160 {
                let title = s.text.trim_end_matches([':', '.']).to_lowercase();
                if (kind == 1
                    && (title.starts_with("приложение ")
                        || title == "приложение"
                        || title == "appendix"))
                    || (matches!(
                        title.as_str(),
                        "viiteselitykset" | "notes" | "endnotes" | "примечания" | "footnotes"
                    ) && (kind == 1
                        || book
                            .segments
                            .get(i + 1)
                            .is_some_and(|next| numbered_note(&next.text))))
                {
                    kind = BACK_MATTER;
                }
            }
            if kind != BACK_MATTER && note_paragraph == Some(key) {
                kind = NOTE;
            }
            let ordinal = if kind == 0 || kind == 1 {
                crate::headings::ordinal(&s.text, kind == 1)
            } else {
                None
            };
            let kind = if kind == 0 && ordinal.is_some() {
                1
            } else {
                kind
            };
            Segment {
                heading: (kind == 1).then(|| s.text.clone()),
                anchor_candidate: s
                    .text
                    .chars()
                    .filter(|c| c.is_alphabetic())
                    .take(18)
                    .count()
                    == 18,
                chapter: s.chapter,
                paragraph: s.paragraph,
                kind,
                ordinal,
            }
        })
        .collect()
}

fn prepare_vectors_with_metadata(
    book: &crate::Book,
    segments: &[Segment],
    semantic: &[f32],
    dim: usize,
) -> Result<Vec<f32>, String> {
    use crate::features::{narrative_vectors, Passage, WIDTH};
    if dim == 0
        || dim > 2048
        || book.segments.is_empty()
        || book.segments.len().checked_mul(dim) != Some(semantic.len())
        || semantic.iter().any(|v| !v.is_finite())
    {
        return Err("Invalid embedding dimensions".into());
    }
    let passages: Vec<_> = segments
        .iter()
        .zip(&book.segments)
        .map(|(seg, raw)| Passage {
            text: raw.text.as_str().into(),
            chapter: seg.chapter,
            heading: seg.kind == 1,
            ordinal: seg.ordinal,
        })
        .collect();
    let mut output = vec![0.; passages.len() * (dim + WIDTH)];
    narrative_vectors(&passages, semantic, dim, &mut output, |i| {
        segments[i].kind != NOTE
    });
    Ok(output)
}

pub(super) fn prepare_vectors(
    book: &crate::Book,
    semantic: &[f32],
    dim: usize,
) -> Result<Vec<f32>, String> {
    prepare_vectors_with_metadata(book, &metadata(book), semantic, dim)
}

pub(super) fn align_editions(
    source: &crate::Book,
    target: &crate::Book,
    sv: &[f32],
    tv: &[f32],
    dim: usize,
) -> Result<Vec<Pair>, String> {
    use crate::features::WIDTH;
    let source_book = source;
    let target_book = target;
    let source = metadata(source);
    let target = metadata(target);
    let left = prepare_vectors_with_metadata(source_book, &source, sv, dim)?;
    let right = prepare_vectors_with_metadata(target_book, &target, tv, dim)?;
    align(
        Request {
            source,
            target,
            structural: false,
        },
        &left,
        &right,
        dim + WIDTH,
        |_| true,
    )
}

// A single numeral can be a year or a volume. Require a sequence shared by
// both editions, and leave repeated numbering (e.g. multiple volumes) alone.
fn chapter_anchors(source: &[Segment], target: &[Segment]) -> Vec<(usize, usize)> {
    let unique = |segments: &[Segment]| {
        // Numbered runes and volume titles (BOOK II) use independent numbering.
        // Prefer a confirmed sequence over incidental numbers in subtitles.
        let rune = |s: &Segment| {
            s.heading.as_deref().is_some_and(|text| {
                text.split_whitespace().any(|w| {
                    w.eq_ignore_ascii_case("rune")
                        || w.eq_ignore_ascii_case("runo")
                        || w.to_lowercase() == "руна"
                })
            })
        };
        let mut expected = 1;
        for s in segments {
            if s.ordinal == Some(expected) && rune(s) {
                expected += 1;
                if expected == 4 {
                    break;
                }
            }
        }
        let mut map = std::collections::BTreeMap::new();
        for (i, s) in segments.iter().enumerate() {
            if expected == 4 && !rune(s) {
                continue;
            }
            if let Some(n) = s.ordinal {
                // A separately headed poetic opening belongs to the first rune.
                let i = if expected == 4 && n == 1 {
                    (0..i)
                        .rev()
                        .find(|&k| segments[k].kind == 1)
                        .filter(|&k| {
                            segments[k].heading.as_deref().is_some_and(|h| {
                                h.trim_end_matches('.').eq_ignore_ascii_case("proem")
                            })
                        })
                        .unwrap_or(i)
                } else {
                    i
                };
                map.entry(n).and_modify(|v| *v = None).or_insert(Some(i));
            }
        }
        map
    };
    let right = unique(target);
    let common: Vec<_> = unique(source)
        .into_iter()
        .filter_map(|(n, i)| Some((n, i?, (*right.get(&n)?)?)))
        .collect();
    let mut anchors = Vec::new();
    for run in
        common.chunk_by(|a, b| a.0.checked_add(1) == Some(b.0) && a.1 + 1 < b.1 && a.2 + 1 < b.2)
    {
        if run.len() >= 3
            && anchors
                .last()
                .is_none_or(|&(i, j)| i < run[0].1 && j < run[0].2)
        {
            anchors.extend(run.iter().map(|&(_, i, j)| (i, j)));
        }
    }
    anchors
}

// Some editions merge chapters and continue with shifted numbers. A nearby
// opening that matches substantially better vetoes the hard boundary.
fn check_openings(
    anchors: &[(usize, usize)],
    left: &Ranges,
    right: &Ranges,
) -> Vec<(usize, usize)> {
    let similarity = |i: usize, j: usize| {
        let mut sum = 0.0;
        for a in i + 1..=i + 6 {
            sum += (j + 1..=j + 6)
                .map(|b| dot(left.get(a, 1), right.get(b, 1)))
                .fold(0.0, f32::max);
        }
        sum / 6.0
    };
    let mut keep = vec![true; anchors.len()];
    for (k, &(i, j)) in anchors.iter().enumerate() {
        if i + 6 >= left.count || j + 6 >= right.count {
            continue;
        }
        let score = similarity(i, j);
        for &(x, y) in &anchors[k.saturating_sub(1)..(k + 2).min(anchors.len())] {
            if x == i || x + 6 >= left.count || y + 6 >= right.count {
                continue;
            }
            if similarity(i, y).max(similarity(x, j)) > score + 0.08 {
                keep[k] = false;
            }
        }
    }
    anchors
        .iter()
        .copied()
        .zip(keep)
        .filter_map(|(pair, ok)| ok.then_some(pair))
        .collect()
}

// Notes can also occur between chapters. Only detach a trailing section.
fn story_end(segments: &[Segment]) -> usize {
    let after_last_heading = segments
        .iter()
        .rposition(|s| s.kind == 1 && s.ordinal.is_some())
        .map_or(0, |i| i + 1);
    segments
        .iter()
        .enumerate()
        .skip(after_last_heading)
        .find_map(|(i, s)| (s.kind == BACK_MATTER).then_some(i))
        .unwrap_or(segments.len())
}

fn prose_span(s: &[Segment]) -> bool {
    s.iter().all(|x| x.kind == 0 && x.chapter == s[0].chapter)
}

fn paragraph_cost(s: &[Segment]) -> f32 {
    if s[0].paragraph != s[s.len() - 1].paragraph {
        0.08
    } else {
        0.0
    }
}

fn adjustment(source: &[Segment], target: &[Segment]) -> f32 {
    if source[0].kind == 0
        && target[0].kind == 0
        && source.iter().chain(target).all(|s| s.ordinal.is_none())
    {
        return 0.0;
    }
    let mask = |s: &[Segment]| {
        s.iter()
            .filter(|x| matches!(x.kind, 1..=3 | 5))
            .fold(0u8, |mask, x| mask | (1 << x.kind))
    };
    let (sm, tm) = (mask(source), mask(target));
    if (sm != 0 || tm != 0) && sm != tm {
        return -2.4;
    }
    let ordinals = |s: &[Segment]| {
        let mut values = [None; 3];
        let mut count = 0;
        for ordinal in s.iter().filter_map(|x| x.ordinal) {
            if !values.contains(&Some(ordinal)) {
                values[count] = Some(ordinal);
                count += 1;
            }
        }
        values.sort_unstable();
        values
    };
    let (so, to) = (ordinals(source), ordinals(target));
    let empty = [None; 3];
    if so == empty && to == empty {
        return if sm == 0 { 0.0 } else { 0.45 };
    }
    if so == empty || to == empty {
        return -1.1;
    }
    if so == to {
        1.6
    } else {
        -1.6
    }
}

#[cfg(target_os = "macos")]
#[link(name = "Accelerate", kind = "framework")]
extern "C" {
    fn vDSP_dotpr(
        a: *const f32,
        a_stride: isize,
        b: *const f32,
        b_stride: isize,
        result: *mut f32,
        len: usize,
    );
}

fn dot(a: &[f32], b: &[f32]) -> f32 {
    #[cfg(target_os = "macos")]
    {
        let mut result = 0.0;
        unsafe {
            vDSP_dotpr(a.as_ptr(), 1, b.as_ptr(), 1, &mut result, a.len());
        }
        result
    }
    #[cfg(not(target_os = "macos"))]
    {
        a.iter().zip(b).map(|(x, y)| x * y).sum()
    }
}

struct Ranges {
    data: Vec<f32>,
    count: usize,
    dim: usize,
}
impl Ranges {
    #[cfg(test)]
    fn new(v: &[f32], count: usize, dim: usize) -> Self {
        Self::indexed(v, &(0..count).collect::<Vec<_>>(), dim)
    }
    fn indexed(v: &[f32], indices: &[usize], dim: usize) -> Self {
        let count = indices.len();
        let mut data = vec![0.0; 3 * count * dim];
        for i in 0..count {
            let mut sum = vec![0.0; dim];
            for len in 1..=3.min(count - i) {
                let start = indices[i + len - 1] * dim;
                for (s, x) in sum.iter_mut().zip(&v[start..start + dim]) {
                    *s += *x;
                }
                let magnitude = dot(&sum, &sum).sqrt();
                let offset = ((len - 1) * count + i) * dim;
                if magnitude > 0.0 {
                    for (dst, x) in data[offset..offset + dim].iter_mut().zip(&sum) {
                        *dst = *x / magnitude;
                    }
                }
            }
        }
        Self { data, count, dim }
    }
    fn get(&self, start: usize, len: usize) -> &[f32] {
        let offset = ((len - 1) * self.count + start) * self.dim;
        &self.data[offset..offset + self.dim]
    }
}

fn align(
    mut request: Request,
    sv: &[f32],
    tv: &[f32],
    dim: usize,
    mut tick: impl FnMut(f64) -> bool,
) -> Result<Vec<Pair>, String> {
    let (n, m) = (request.source.len(), request.target.len());
    if n == 0
        || m == 0
        || dim == 0
        || dim > 2048 + crate::features::WIDTH
        || n.checked_mul(dim) != Some(sv.len())
        || m.checked_mul(dim) != Some(tv.len())
        || sv.iter().chain(tv).any(|x| !x.is_finite())
    {
        return Err("Invalid alignment input".into());
    }
    let (bias, gap) = if request.structural {
        (0.72, -0.2)
    } else {
        (0.0, -0.34)
    };
    // Keep an index into the edition, but calculate positions on narrative only.
    let smap = narrative(&mut request.source);
    let tmap = narrative(&mut request.target);
    let sr = Ranges::indexed(sv, &smap, dim);
    let tr = Ranges::indexed(tv, &tmap, dim);
    let (sn, tn) = (smap.len(), tmap.len());
    let anchors = chapter_anchors(&request.source[..sn], &request.target[..tn]);
    // Decide the extent of asymmetric front matter before the semantic veto.
    // Even if the first chapter opens differently, later anchors must not
    // pull an explicitly labelled essay into the narrative.
    let mut prefix = (0, 0);
    if let Some(&(i, j)) = anchors.first() {
        let has_preface = |items: &[Segment]| {
            items.iter().any(|s| {
                s.heading.as_deref().is_some_and(|h| {
                    matches!(
                        h.trim_end_matches(['.', ':']).to_lowercase().as_str(),
                        "preface"
                            | "foreword"
                            | "предисловие"
                            | "esipuhe"
                            | "vorwort"
                            | "préface"
                            | "prefazione"
                            | "przedmowa"
                    )
                })
            })
        };
        if (request.source[i].ordinal == Some(1) || request.target[j].ordinal == Some(1))
            && ((i > 4 * j + 24 && has_preface(&request.source[..i]))
                || (j > 4 * i + 24 && has_preface(&request.target[..j])))
        {
            prefix = (i, j);
        }
    }
    let anchors = if request.structural {
        anchors
    } else {
        check_openings(&anchors, &sr, &tr)
    };
    let mut pairs = Vec::new();
    let (mut si, mut tj) = prefix;
    let (mut stop_s, mut stop_t) = (sn, tn);
    if prefix == (0, 0) && anchors.is_empty() && !request.structural {
        let hits = blocks::matches(&sr, &tr, || tick(0.))?;
        let reverse: Vec<_> = hits.iter().map(|&(i, j)| (j, i)).collect();
        let start_s = blocks::excess(&tr, &sr, &request.source, &reverse, false);
        let start_t = blocks::excess(&sr, &tr, &request.target, &hits, false);
        let end_s = blocks::excess(&tr, &sr, &request.source, &reverse, true);
        let end_t = blocks::excess(&sr, &tr, &request.target, &hits, true);
        if start_s + end_s + 32 <= sn
            && start_t + end_t + 32 <= tn
            && start_s.min(start_t) == 0
            && end_s.min(end_t) == 0
        {
            (si, tj) = (start_s, start_t);
            (stop_s, stop_t) = (sn - end_s, tn - end_t);
        }
    }
    if (si, tj) == (0, 0)
        && (stop_s, stop_t) == (sn, tn)
        && anchors.is_empty()
        && !request.structural
        && sn.abs_diff(tn) >= 60
    {
        let (short, long) = if sn < tn { (&sr, &tr) } else { (&tr, &sr) };
        if let Some(offset) = preface(short, long) {
            if sn < tn {
                tj = offset;
            } else {
                si = offset;
            }
        }
    }
    gaps(&mut pairs, 0..si, 0..tj);
    for (ei, ej) in anchors.into_iter().chain([(stop_s, stop_t)]) {
        let source = &request.source[si..ei];
        let target = &request.target[tj..ej];
        let (a_len, b_len) = (source.len(), target.len());
        // A very uneven prefix can be a whole essay. Do not force it through
        // a narrow diagonal or match it to the other edition's dedication.
        if a_len == 0
            || b_len == 0
            || (si == 0
                && ei < stop_s
                && (request.source[ei].ordinal == Some(1) || request.target[ej].ordinal == Some(1))
                && a_len.max(b_len) > 4 * a_len.min(b_len) + 24)
        {
            gaps(&mut pairs, si..ei, tj..ej);
        } else {
            let mut guides = if request.structural {
                vec![]
            } else {
                semantic::guides(source, target, &sr, &tr, si, tj, |_| {
                    tick(si as f64 / n as f64)
                })?
            };
            if si == 0 && tj == 0 {
                (si, tj) = semantic::start(source, target, &sr, &tr, &guides);
                gaps(&mut pairs, 0..si, 0..tj);
                for (i, j) in &mut guides {
                    *i -= si;
                    *j -= tj;
                }
            }
            let source = &request.source[si..ei];
            let target = &request.target[tj..ej];
            let (a_len, b_len) = (source.len(), target.len());
            let radius = (a_len.max(b_len) / 25)
                .clamp(60, 360)
                .max(b_len.div_ceil(a_len));
            let centers = semantic::centers(a_len, b_len, &guides, radius);
            let local = align_grid(
                &centers,
                b_len,
                radius,
                |i, a| {
                    prose_span(&source[i..i + a]) && smap[si + i + a - 1] == smap[si + i] + a - 1
                },
                |j, b| {
                    prose_span(&target[j..j + b]) && tmap[tj + j + b - 1] == tmap[tj + j] + b - 1
                },
                |i, j, a, b| {
                    if a == 0 || b == 0 {
                        return gap;
                    }
                    let (left, right) = (&source[i..i + a], &target[j..j + b]);
                    dot(sr.get(si + i, a), tr.get(tj + j, b)) - bias - a.abs_diff(b) as f32 * 0.035
                        + adjustment(left, right)
                        - paragraph_cost(left)
                        - paragraph_cost(right)
                },
                |i| tick((si + i) as f64 / n as f64),
            )?;
            for mut pair in local {
                for i in &mut pair.source {
                    *i += si;
                }
                for j in &mut pair.target {
                    *j += tj;
                }
                pairs.push(pair);
            }
        }
        if ei < stop_s {
            pairs.push(Pair {
                source: vec![ei],
                target: vec![ej],
            });
            (si, tj) = (ei + 1, ej + 1);
        }
    }
    if !request.structural {
        pairs = refine::refine(
            pairs,
            refine::Side {
                text: &request.source,
                indices: &smap,
                ranges: &sr,
            },
            refine::Side {
                text: &request.target,
                indices: &tmap,
                ranges: &tr,
            },
            || tick(1.0),
        )?;
    }
    let mut output = Vec::with_capacity(pairs.len());
    let (mut i, mut j) = (0, 0);
    for mut pair in pairs {
        for a in &mut pair.source {
            *a = smap[*a];
        }
        for b in &mut pair.target {
            *b = tmap[*b];
        }
        gaps(
            &mut output,
            i..pair.source.first().copied().unwrap_or(i),
            j..pair.target.first().copied().unwrap_or(j),
        );
        if let Some(last) = pair.source.last() {
            i = last + 1;
        }
        if let Some(last) = pair.target.last() {
            j = last + 1;
        }
        output.push(pair);
    }
    gaps(&mut output, i..n, j..m);
    Ok(output)
}

fn narrative(segments: &mut Vec<Segment>) -> Vec<usize> {
    segments.truncate(story_end(segments));
    let mut map = Vec::new();
    let mut index = 0;
    segments.retain(|s| {
        let keep = !matches!(s.kind, NOTE | BACK_MATTER);
        if keep {
            map.push(index);
        }
        index += 1;
        keep
    });
    map
}

// For an unnumbered opening require independent, distinctive matches on the
// same diagonal. A quoted sentence or repeated reply alone cannot move a book.
fn preface(short: &Ranges, long: &Ranges) -> Option<usize> {
    let mut votes = std::collections::BTreeMap::new();
    for i in 0..short.count.min(12) {
        let mut best = (0, 0.0);
        let mut runner_up = 0.0_f32;
        for j in 0..long.count {
            let score = dot(short.get(i, 1), long.get(j, 1));
            if score > best.1 {
                runner_up = best.1;
                best = (j, score);
            } else {
                runner_up = runner_up.max(score);
            }
        }
        if best.1 >= 0.68 && best.1 - runner_up >= 0.08 && best.0 >= i {
            *votes.entry(best.0 - i).or_insert(0) += 1;
        }
    }
    let mut candidates = votes.into_iter().filter(|&(_, count)| count >= 4);
    let (offset, _) = candidates.next()?;
    (candidates.next().is_none()
        && offset >= 30
        && offset.abs_diff(long.count - short.count) <= short.count / 4)
        .then_some(offset)
}

fn gaps(pairs: &mut Vec<Pair>, source: std::ops::Range<usize>, target: std::ops::Range<usize>) {
    pairs.extend(source.map(|i| Pair {
        source: vec![i],
        target: vec![],
    }));
    pairs.extend(target.map(|j| Pair {
        source: vec![],
        target: vec![j],
    }));
}

type Progress = extern "C" fn(*mut c_void, f64) -> u8;

/// # Safety
/// All input pointers must be valid for their declared lengths; output length must be writable.
/// The callback and context must remain valid for the duration of this synchronous call.
#[no_mangle]
pub unsafe extern "C" fn tavu_core_align_json(
    json: *const u8,
    json_len: usize,
    sv: *const f32,
    sv_len: usize,
    tv: *const f32,
    tv_len: usize,
    dim: usize,
    progress: Option<Progress>,
    context: *mut c_void,
    out_len: *mut usize,
) -> *mut u8 {
    if json.is_null()
        || sv.is_null()
        || tv.is_null()
        || out_len.is_null()
        || json_len > 64 * 1024 * 1024
    {
        return std::ptr::null_mut();
    }
    *out_len = 0;
    let result = std::panic::catch_unwind(|| {
        let req = serde_json::from_slice(std::slice::from_raw_parts(json, json_len)).ok()?;
        let sv = std::slice::from_raw_parts(sv, sv_len);
        let tv = std::slice::from_raw_parts(tv, tv_len);
        let pairs = align(req, sv, tv, dim, |fraction| {
            progress.is_none_or(|p| p(context, fraction) != 0)
        })
        .ok()?;
        serde_json::to_vec(&pairs).ok()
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

/// Structure-only alignment for diagnostics and benchmark baselines.
pub(super) fn structural(source: &crate::Book, target: &crate::Book) -> Result<Vec<Pair>, String> {
    use crate::features::{narrative_vectors, Passage, WIDTH};
    let prepare = |book: &crate::Book| {
        let segments = metadata(book);
        let passages: Vec<_> = segments
            .iter()
            .zip(&book.segments)
            .map(|(seg, raw)| Passage {
                text: raw.text.as_str().into(),
                chapter: seg.chapter,
                heading: seg.kind == 1,
                ordinal: seg.ordinal,
            })
            .collect();
        let mut output = vec![0.; passages.len() * WIDTH];
        if !passages.is_empty() {
            narrative_vectors(&passages, &[], 0, &mut output, |i| segments[i].kind != NOTE);
        }
        (segments, output)
    };
    let (source, left) = prepare(source);
    let (target, right) = prepare(target);
    align(
        Request {
            source,
            target,
            structural: true,
        },
        &left,
        &right,
        WIDTH,
        |_| true,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request() -> Request {
        let segment = || Segment {
            heading: None,
            anchor_candidate: true,
            chapter: 0,
            paragraph: 0,
            kind: 0,
            ordinal: None,
        };
        Request {
            source: vec![segment(), segment()],
            target: vec![segment(), segment()],
            structural: false,
        }
    }

    #[test]
    fn aligns_vectors_and_can_cancel() {
        let vectors = [1.0, 0.0, 0.0, 1.0];
        let pairs = align(request(), &vectors, &vectors, 2, |_| true).unwrap();
        assert_eq!(pairs.len(), 2);
        assert_eq!(pairs[0].source, [0]);
        assert_eq!(pairs[1].target, [1]);
        assert!(align(request(), &vectors, &vectors, 2, |_| false).is_err());
        assert!(align(request(), &[f32::NAN; 4], &vectors, 2, |_| true).is_err());
    }

    #[test]
    fn heading_anchors_match_ordinals() {
        let heading = |ordinal| Segment {
            heading: None,
            anchor_candidate: false,
            chapter: 0,
            paragraph: 0,
            kind: 1,
            ordinal: Some(ordinal),
        };
        assert_eq!(adjustment(&[heading(2)], &[heading(2)]), 1.6);
        assert_eq!(adjustment(&[heading(2)], &[heading(3)]), -1.6);
        let body = Segment {
            heading: None,
            anchor_candidate: true,
            chapter: 0,
            paragraph: 0,
            kind: 0,
            ordinal: None,
        };
        assert_eq!(adjustment(&[heading(2)], &[body]), -2.4);
    }

    #[test]
    fn preface_stays_separate_when_openings_veto_the_first_rune() {
        let make = |heading: &str| Segment {
            heading: (!heading.is_empty()).then(|| heading.to_owned()),
            ordinal: crate::headings::ordinal(heading, true),
            kind: u8::from(!heading.is_empty()),
            chapter: 0,
            paragraph: 0,
            anchor_candidate: false,
        };
        let mut left = vec![make("")];
        let mut right = vec![make("PREFACE")];
        right.extend((0..80).map(|_| make("")));
        for (fi, en) in [
            ("Ensimmäinen runo", "PROEM"),
            ("Toinen runo", "RUNE II."),
            ("Kolmas runo", "RUNE III."),
        ] {
            left.push(make(fi));
            right.push(make(en));
            left.extend((0..7).map(|_| make("")));
            right.extend((0..7).map(|_| make("")));
            if en == "PROEM" {
                right.push(make("RUNE I."));
            }
        }
        right.push(make("BOOK II"));
        right.push(make("BIRTH OF THE SECOND HARP."));
        let anchors = chapter_anchors(&left, &right);
        assert_eq!(anchors, [(1, 81), (9, 90), (17, 98)]);
        // The second English opening and the essay both resemble Finnish rune I.
        let a = vec![1.; left.len()];
        let mut b = vec![1.; right.len()];
        b[82..89].fill(0.);
        let ranges = |v: &[f32]| Ranges::indexed(v, &(0..v.len()).collect::<Vec<_>>(), 1);
        assert!(!check_openings(&anchors, &ranges(&a), &ranges(&b)).contains(&(1, 81)));
        let pairs = align(
            Request {
                source: left,
                target: right,
                structural: false,
            },
            &a,
            &b,
            1,
            |_| true,
        )
        .unwrap();
        assert!(pairs
            .iter()
            .filter(|p| p.target.iter().any(|&i| i < 81))
            .all(|p| p.source.is_empty()));
        assert!(pairs
            .iter()
            .flat_map(|p| p.target.iter().copied())
            .eq(0..b.len()));
        assert!(pairs
            .iter()
            .flat_map(|p| p.source.iter().copied())
            .eq(0..a.len()));
    }

    #[test]
    fn library_chapters_bound_the_story_without_losing_text() {
        let load = |name: &str, lang: &str| {
            let path = format!(
                "{}/../../web/public/library/books/{name}/{lang}.epub",
                env!("CARGO_MANIFEST_DIR")
            );
            crate::parse_book(&std::fs::read(path).unwrap()).unwrap()
        };
        for (name, lang, count) in [
            ("fathers-and-sons", "en", 28),
            ("captains-daughter", "fi", 13),
            ("kalevala", "fi", 50),
            ("kalevala", "en", 50),
        ] {
            let a = load(name, "ru");
            let b = load(name, lang);
            let source = metadata(&a);
            let target = metadata(&b);
            let anchors = chapter_anchors(&source, &target);
            assert_eq!(anchors.len(), count);
            let pairs = align(
                Request {
                    source,
                    target,
                    structural: true,
                },
                &vec![1.; a.segments.len()],
                &vec![1.; b.segments.len()],
                1,
                |_| true,
            )
            .unwrap();
            assert!(pairs
                .iter()
                .flat_map(|p| p.source.iter().copied())
                .eq(0..a.segments.len()));
            assert!(pairs
                .iter()
                .flat_map(|p| p.target.iter().copied())
                .eq(0..b.segments.len()));
            for &(i, j) in &anchors {
                assert!(pairs.iter().any(|p| p.source == [i] && p.target == [j]));
            }
            if name == "fathers-and-sons" {
                let (i, j) = anchors[0];
                assert!(a.segments[i + 1].text.contains("Что, Петр"));
                assert!(b.segments[j + 1].text.contains("Well, Peter"));
                assert!(pairs
                    .iter()
                    .filter(|p| p
                        .target
                        .first()
                        .is_some_and(|&t| t < j || numbered_note(&b.segments[t].text)))
                    .all(|p| p.source.is_empty()));
            } else if name == "captains-daughter" {
                let appendix = a
                    .segments
                    .iter()
                    .position(|s| s.text.starts_with("Приложение"))
                    .unwrap();
                let notes = b
                    .segments
                    .iter()
                    .position(|s| s.text.starts_with("VIITESELITYKSET"))
                    .unwrap();
                assert!(pairs.iter().all(|p| p.target.is_empty()
                    || p.source.is_empty()
                    || (p.source[0] < appendix && p.target[0] < notes)));
            }
        }
    }

    #[test]
    fn notes_before_a_numbered_chapter_do_not_end_the_book() {
        let mut r = request();
        r.source[0].kind = BACK_MATTER;
        r.source[1].kind = 1;
        r.source[1].ordinal = Some(3);
        assert_eq!(story_end(&r.source), 2);
    }

    #[test]
    fn neighboring_opening_can_disprove_numbering() {
        let left = Ranges::new(&[[1., 0.].repeat(7), [0., 1.].repeat(7)].concat(), 14, 2);
        let right = Ranges::new(&[0., 1.].repeat(14), 14, 2);
        assert_eq!(check_openings(&[(0, 0), (7, 7)], &left, &right), [(7, 7)]);
    }

    #[test]
    fn translation_can_split_a_sentence_across_paragraphs() {
        let mut r = request();
        r.source.pop();
        r.target[1].paragraph = 1;
        let pairs = align(r, &[1., 1.], &[1., 0., 0., 1.], 2, |_| true).unwrap();
        assert_eq!(pairs[0].target, [0, 1]);
    }
}

#[cfg(test)]
mod synthetic;
