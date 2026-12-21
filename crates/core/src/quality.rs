use crate::Pair;
use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QualityReport {
    pub source_coverage: f64,
    pub target_coverage: f64,
    pub mean_similarity: Option<f64>,
    pub low_similarity_fraction: Option<f64>,
    pub warnings: Vec<String>,
}

fn average(indices: &[usize], vectors: &[f32], dim: usize) -> Vec<f32> {
    let mut result = vec![0.; dim];
    for &index in indices {
        for (sum, value) in result
            .iter_mut()
            .zip(&vectors[index * dim..(index + 1) * dim])
        {
            *sum += *value / indices.len() as f32;
        }
    }
    result
}

pub fn report(
    pairs: &[Pair],
    source: &[f32],
    target: &[f32],
    dim: usize,
    structural: bool,
) -> Result<QualityReport, String> {
    if dim == 0
        || !source.len().is_multiple_of(dim)
        || !target.len().is_multiple_of(dim)
        || source.iter().chain(target).any(|x| !x.is_finite())
    {
        return Err("Invalid quality input".into());
    }
    let (n, m) = (source.len() / dim, target.len() / dim);
    let (mut seen_s, mut seen_t) = (vec![false; n], vec![false; m]);
    let mut similarities = Vec::new();
    for pair in pairs {
        if pair.source.iter().any(|&i| i >= n) || pair.target.iter().any(|&i| i >= m) {
            return Err("Invalid quality pair".into());
        }
        if pair.source.is_empty() || pair.target.is_empty() {
            continue;
        }
        for &i in &pair.source {
            seen_s[i] = true;
        }
        for &i in &pair.target {
            seen_t[i] = true;
        }
        if !structural {
            let a = average(&pair.source, source, dim);
            let b = average(&pair.target, target, dim);
            let dot: f32 = a.iter().zip(&b).map(|(x, y)| x * y).sum();
            let norm = (a.iter().map(|x| x * x).sum::<f32>()
                * b.iter().map(|x| x * x).sum::<f32>())
            .sqrt();
            similarities.push((dot / norm.max(0.000001)) as f64);
        }
    }
    let source_coverage = seen_s.iter().filter(|&&v| v).count() as f64 / n.max(1) as f64;
    let target_coverage = seen_t.iter().filter(|&&v| v).count() as f64 / m.max(1) as f64;
    let mean_similarity = (!similarities.is_empty())
        .then(|| similarities.iter().sum::<f64>() / similarities.len() as f64);
    let low_similarity_fraction = (!similarities.is_empty()).then(|| {
        similarities.iter().filter(|&&v| v < 0.18).count() as f64 / similarities.len() as f64
    });
    let mut warnings = Vec::new();
    if source_coverage < 0.82 || target_coverage < 0.82 {
        warnings.push("A significant part of one edition could not be matched confidently.".into());
    }
    if mean_similarity.is_some_and(|v| v < 0.28) {
        warnings.push("The semantic similarity between the editions is unusually low.".into());
    }
    if low_similarity_fraction.is_some_and(|v| v > 0.3) {
        warnings.push("Many aligned passages have low semantic confidence.".into());
    }
    Ok(QualityReport {
        source_coverage,
        target_coverage,
        mean_similarity,
        low_similarity_fraction,
        warnings,
    })
}

/// # Safety
/// All pointers must refer to valid buffers for their declared lengths. Free the
/// returned allocation using tavu_core_free.
#[no_mangle]
pub unsafe extern "C" fn tavu_quality_report(
    json: *const u8,
    len: usize,
    sv: *const f32,
    sn: usize,
    tv: *const f32,
    tn: usize,
    dim: usize,
    structural: u8,
    out_len: *mut usize,
) -> *mut u8 {
    if json.is_null() || sv.is_null() || tv.is_null() || out_len.is_null() || len > 64 * 1024 * 1024
    {
        return std::ptr::null_mut();
    }
    *out_len = 0;
    let result = std::panic::catch_unwind(|| {
        let pairs: Vec<Pair> =
            serde_json::from_slice(std::slice::from_raw_parts(json, len)).ok()?;
        let report = report(
            &pairs,
            std::slice::from_raw_parts(sv, sn),
            std::slice::from_raw_parts(tv, tn),
            dim,
            structural != 0,
        )
        .ok()?;
        serde_json::to_vec(&report).ok()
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
    #[test]
    fn reports_unmatched_and_low_confidence_passages() {
        let pairs = vec![
            Pair {
                source: vec![0],
                target: vec![0],
            },
            Pair {
                source: vec![1],
                target: vec![],
            },
        ];
        let report = report(&pairs, &[1., 0., 0., 1.], &[0., 1., 1., 0.], 2, false).unwrap();
        assert_eq!(report.source_coverage, 0.5);
        assert_eq!(report.target_coverage, 0.5);
        assert_eq!(report.low_similarity_fraction, Some(1.));
        assert_eq!(report.warnings.len(), 3);
        let structural =
            super::report(&pairs, &[1., 0., 0., 1.], &[0., 1., 1., 0.], 2, true).unwrap();
        assert_eq!(structural.mean_similarity, None);
        assert_eq!(structural.warnings.len(), 1);
    }
    #[test]
    fn rejects_invalid_indices_and_vectors() {
        let pairs = vec![Pair {
            source: vec![2],
            target: vec![0],
        }];
        assert!(report(&pairs, &[1.], &[1.], 1, false).is_err());
        assert!(report(&[], &[f32::NAN], &[1.], 1, false).is_err());
        assert!(report(&[], &[1.], &[1.], 0, false).is_err());
    }
}
