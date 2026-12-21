//! Structural features shared by MLX and browser embeddings.
use serde::Deserialize;
use std::collections::HashMap;
use unicode_segmentation::UnicodeSegmentation;

pub(super) const WIDTH: usize = 96;

#[derive(Deserialize)]
pub(super) struct Passage<'a> {
    pub text: std::borrow::Cow<'a, str>,
    pub chapter: usize,
    pub heading: bool,
    pub ordinal: Option<i32>,
}

fn position(bins: &mut [f32], fraction: f32, weight: f32) {
    let center = fraction.min(1.) * (bins.len() - 1) as f32;
    for (i, x) in bins.iter_mut().enumerate() {
        let d = i as f32 - center;
        *x = weight * (-d * d / 2.2).exp();
    }
}

fn normalize(row: &mut [f32]) {
    let norm = row.iter().map(|x| x * x).sum::<f32>().sqrt();
    if norm > 0. {
        for x in row {
            *x /= norm;
        }
    }
}

pub(super) fn vectors(passages: &[Passage], semantic: &[f32], dim: usize, out: &mut [f32]) {
    narrative_vectors(passages, semantic, dim, out, |_| true)
}

// Keep output indices stable while excluding notes from position and length statistics.
pub(super) fn narrative_vectors(
    passages: &[Passage],
    semantic: &[f32],
    dim: usize,
    out: &mut [f32],
    include: impl Fn(usize) -> bool,
) {
    let mut chapters = HashMap::new();
    let mut lengths = Vec::with_capacity(passages.len());
    for (i, p) in passages.iter().enumerate() {
        if !include(i) {
            continue;
        }
        let entry = chapters.entry(p.chapter).or_insert((0usize, 0usize));
        entry.0 += 1;
        lengths.push(p.text.graphemes(true).count().max(1));
    }
    if lengths.is_empty() {
        return;
    }
    let mut sorted = lengths.clone();
    sorted.sort_unstable();
    let median = sorted[sorted.len() / 2] as f32;
    let mut position_index = 0;
    for (i, (p, row)) in passages
        .iter()
        .zip(out.chunks_exact_mut(dim + WIDTH))
        .enumerate()
    {
        if !include(i) {
            continue;
        }
        let (meaning, v) = row.split_at_mut(dim);
        meaning.copy_from_slice(&semantic[i * dim..(i + 1) * dim]);
        let (count, local) = chapters.get_mut(&p.chapter).unwrap();
        position(
            &mut v[..24],
            position_index as f32 / (lengths.len() - 1).max(1) as f32,
            0.35,
        );
        position(
            &mut v[24..40],
            *local as f32 / (*count - 1).max(1) as f32,
            0.55,
        );
        *local += 1;
        position(
            &mut v[40..56],
            (lengths[position_index] as f32 / median).ln_1p() / 1.8,
            4.,
        );
        position_index += 1;
        let n = p.text.chars().count().max(1) as f32;
        v[56] = p.text.matches(['.', '!', '?']).count() as f32 / n * 25.;
        v[57] = p.text.matches([',', ';', ':']).count() as f32 / n * 20.;
        if p.text.contains('?') {
            v[58] = 2.2;
        }
        if p.text.contains('!') {
            v[59] = 2.2;
        }
        if p.text.starts_with(['\'', '‘', '“', '"', '—', '–', '-']) {
            v[60] = 1.8;
        }
        for num in p
            .text
            .split(|c: char| !c.is_numeric())
            .filter(|s| !s.is_empty())
        {
            let hash = num.chars().fold(0u32, |h, c| {
                h.wrapping_mul(31).wrapping_add(c as u32) & 0x7fff_ffff
            });
            v[61 + hash as usize % 19] += 1.5;
        }
        if p.heading {
            v[80] = 3.5;
        }
        if let Some(k @ 1..=14) = p.ordinal {
            v[80 + k as usize] = 7.;
        }
        normalize(v);
        if dim > 0 {
            for x in v {
                *x *= 0.32;
            }
            normalize(row);
        }
    }
}

/// # Safety
/// Inputs must be readable for their lengths. Output must be a separate writable buffer.
/// A zero dimension requests structure-only matching.
#[no_mangle]
pub unsafe extern "C" fn tavu_features(
    json: *const u8,
    len: usize,
    sv: *const f32,
    sv_len: usize,
    dim: usize,
    out: *mut f32,
    out_len: usize,
) -> bool {
    if json.is_null() || out.is_null() || dim > 2048 || (sv_len > 0 && sv.is_null()) {
        return false;
    }
    let Ok(items) = serde_json::from_slice::<Vec<Passage>>(std::slice::from_raw_parts(json, len))
    else {
        return false;
    };
    if items.is_empty()
        || items.len().checked_mul(dim) != Some(sv_len)
        || items.len().checked_mul(dim + WIDTH) != Some(out_len)
    {
        return false;
    }
    let semantic = if sv_len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(sv, sv_len)
    };
    let result = std::slice::from_raw_parts_mut(out, out_len);
    result.fill(0.);
    vectors(&items, semantic, dim, result);
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn native_and_web_features_match() {
        let json = br#"[{"text":"Chapter 2","chapter":0,"heading":true,"ordinal":2},{"text":"Why 12?","chapter":0,"heading":false}]"#;
        let items: Vec<Passage> = serde_json::from_slice(json).unwrap();
        for dim in [0, 2] {
            let sv = &[1., 0., 0., 1.][..dim * 2];
            let mut web = vec![0.; 2 * (WIDTH + dim)];
            vectors(&items, sv, dim, &mut web);
            let mut native = vec![0.; web.len()];
            let ok = unsafe {
                tavu_features(
                    json.as_ptr(),
                    json.len(),
                    sv.as_ptr(),
                    sv.len(),
                    dim,
                    native.as_mut_ptr(),
                    native.len(),
                )
            };
            assert!(ok);
            assert_eq!(native, web);
            assert!(web[dim + 82] > 0.);
            assert!(web[WIDTH + 2 * dim + 58] > 0.);
            for row in web.chunks_exact(dim + WIDTH) {
                assert!((row.iter().map(|x| x * x).sum::<f32>() - 1.).abs() < 1e-5);
            }
        }
    }
}
