use crate::{align_grid, Pair};
use serde::Deserialize;
use std::ffi::c_void;

#[derive(Deserialize)]
struct Segment {
    chapter: usize,
    paragraph: usize,
    kind: u8,
    ordinal: Option<i32>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    source: Vec<Segment>,
    target: Vec<Segment>,
    match_bias: f32,
    gap_penalty: f32,
}

fn same_paragraph(segments: &[Segment], start: usize, length: usize) -> bool {
    segments[start..start + length]
        .iter()
        .all(|s| s.chapter == segments[start].chapter && s.paragraph == segments[start].paragraph)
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
            .filter(|x| (1..=3).contains(&x.kind))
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
    fn new(v: &[f32], count: usize, dim: usize) -> Self {
        let mut data = vec![0.0; 3 * count * dim];
        for i in 0..count {
            let mut sum = vec![0.0; dim];
            for len in 1..=3.min(count - i) {
                for (s, x) in sum.iter_mut().zip(&v[(i + len - 1) * dim..(i + len) * dim]) {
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
    request: Request,
    sv: &[f32],
    tv: &[f32],
    dim: usize,
    mut tick: impl FnMut(f64) -> bool,
) -> Result<Vec<Pair>, String> {
    let (n, m) = (request.source.len(), request.target.len());
    if n == 0
        || m == 0
        || dim == 0
        || dim > 2048
        || n.checked_mul(dim) != Some(sv.len())
        || m.checked_mul(dim) != Some(tv.len())
        || sv.iter().chain(tv).any(|x| !x.is_finite())
        || !request.match_bias.is_finite()
        || !request.gap_penalty.is_finite()
    {
        return Err("Invalid alignment input".into());
    }
    let sr = Ranges::new(sv, n, dim);
    let tr = Ranges::new(tv, m, dim);
    let radius = 360.min(60.max((n.max(m) as f64 * 0.04) as usize));
    align_grid(
        n,
        m,
        radius,
        |i, a| same_paragraph(&request.source, i, a),
        |j, b| same_paragraph(&request.target, j, b),
        |i, j, a, b| {
            if a == 0 || b == 0 {
                return request.gap_penalty;
            }
            dot(sr.get(i, a), tr.get(j, b)) - request.match_bias - a.abs_diff(b) as f32 * 0.035
                + adjustment(&request.source[i..i + a], &request.target[j..j + b])
        },
        |i| tick(i as f64 / n as f64),
    )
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

#[cfg(test)]
mod tests {
    use super::*;

    fn request() -> Request {
        let segment = || Segment {
            chapter: 0,
            paragraph: 0,
            kind: 0,
            ordinal: None,
        };
        Request {
            source: vec![segment(), segment()],
            target: vec![segment(), segment()],
            match_bias: 0.0,
            gap_penalty: -0.34,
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
            chapter: 0,
            paragraph: 0,
            kind: 1,
            ordinal: Some(ordinal),
        };
        assert_eq!(adjustment(&[heading(2)], &[heading(2)]), 1.6);
        assert_eq!(adjustment(&[heading(2)], &[heading(3)]), -1.6);
        let body = Segment {
            chapter: 0,
            paragraph: 0,
            kind: 0,
            ordinal: None,
        };
        assert_eq!(adjustment(&[heading(2)], &[body]), -2.4);
    }
}
