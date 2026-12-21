// Confirm a local direction with multiple independent matches. They guide
// the search band only. A 1:2 translation can still straddle a guide.
use super::{dot, Ranges, Segment};

struct Side<'a> {
    text: &'a [Segment],
    vectors: &'a Ranges,
    start: usize,
}

impl Side<'_> {
    fn best(&self, query: &[f32], center: usize, radius: usize) -> Option<usize> {
        let mut best = (0, 0.0);
        let mut second = 0.0_f32;
        for i in center.saturating_sub(radius)..(center + radius + 1).min(self.text.len()) {
            let item = &self.text[i];
            if item.kind != 0 || !item.anchor_candidate {
                continue;
            }
            let score = dot(query, self.vectors.get(self.start + i, 1));
            if score > best.1 {
                second = best.1;
                best = (i, score);
            } else {
                second = second.max(score);
            }
        }
        (best.1 >= 0.73 && best.1 - second >= 0.08).then_some(best.0)
    }
}

pub(super) fn guides(
    source: &[Segment],
    target: &[Segment],
    left: &Ranges,
    right: &Ranges,
    si: usize,
    tj: usize,
    mut tick: impl FnMut(usize) -> bool,
) -> Result<Vec<(usize, usize)>, String> {
    let (n, m) = (source.len(), target.len());
    if n.min(m) < 32 || n.max(m) < 120 {
        return Ok(vec![]);
    }
    let a = Side {
        text: source,
        vectors: left,
        start: si,
    };
    let b = Side {
        text: target,
        vectors: right,
        start: tj,
    };
    let radius = (n.max(m) / 10).clamp(256, 768);
    let mut hits = Vec::new();
    for (i, item) in source.iter().enumerate() {
        if i % 256 == 0 && !tick(i) {
            return Err("Alignment cancelled".into());
        }
        // Sample more densely near the opening to catch one-sided prefaces.
        if (i >= 16 && i % 5 != 0) || item.kind != 0 || !item.anchor_candidate {
            continue;
        }
        let Some(j) = b.best(left.get(si + i, 1), i * m / n, radius) else {
            continue;
        };
        if a.best(right.get(tj + j, 1), j * n / m, radius) == Some(i) {
            hits.push((i, j));
        }
    }
    let mut guides = Vec::new();
    for (k, &(i, j)) in hits.iter().enumerate() {
        if guides.last().is_some_and(|&(x, y)| i <= x || j <= y) {
            continue;
        }
        let support = hits[k.saturating_sub(6)..(k + 7).min(hits.len())]
            .iter()
            .filter(|&&(x, y)| {
                let (dx, dy) = (i.abs_diff(x), j.abs_diff(y));
                (x < i && y < j || x > i && y > j)
                    && dx.max(dy) <= 60
                    && dx.abs_diff(dy) <= 5 + dx.min(dy) / 2
            })
            .count();
        if support >= 2 {
            guides.push((i, j));
        }
    }
    Ok(guides)
}

// If chapter I survives on just one side, a cluster near its opening
// can disambiguate a long preface. A translation may split the very first
// sentence. Prefer the earliest near-tied start to retain its opening words.
fn opening(a: &Side, b: &Side, i: usize, j: usize) -> Option<(usize, usize)> {
    if i > 24 || j < i + 40 {
        return None;
    }
    let first = a.text[..=i].iter().position(|s| s.ordinal == Some(1))? + 1;
    if first > i
        || !a.text[first].anchor_candidate
        || a.text[first].kind != 0
        || b.text[..=j].iter().any(|s| s.ordinal == Some(1))
    {
        return None;
    }
    let query = a.vectors.get(first, 1);
    let mut scores = Vec::new();
    for start in j.saturating_sub(3 * (i - first) + 2)..=j {
        let mut score = 0.0_f32;
        for len in 1..=3.min(b.text.len() - start) {
            if !super::prose_span(&b.text[start..start + len]) {
                break;
            }
            score = score.max(dot(query, b.vectors.get(start, len)));
        }
        scores.push((start, score));
    }
    let best = scores.iter().map(|p| p.1).fold(0., f32::max);
    scores
        .into_iter()
        .find(|&(_, score)| score >= 0.69 && score >= best - 0.045)
        .map(|(start, _)| (first, start))
}

pub(super) fn start(
    source: &[Segment],
    target: &[Segment],
    left: &Ranges,
    right: &Ranges,
    guides: &[(usize, usize)],
) -> (usize, usize) {
    let a = Side {
        text: source,
        vectors: left,
        start: 0,
    };
    let b = Side {
        text: target,
        vectors: right,
        start: 0,
    };
    let Some(&(i, j)) = guides.first() else {
        return (0, 0);
    };
    opening(&a, &b, i, j)
        .or_else(|| opening(&b, &a, j, i).map(|(y, x)| (x, y)))
        .unwrap_or_default()
}

pub(super) fn centers(n: usize, m: usize, guides: &[(usize, usize)], radius: usize) -> Vec<usize> {
    // If all confirmed matches were already reachable, keep the old path.
    // Moving the band unnecessarily can exclude better split/merge choices.
    if guides
        .iter()
        .all(|&(i, j)| (i * m / n).abs_diff(j) <= radius)
    {
        return (0..=n).map(|i| i * m / n).collect();
    }
    let mut out = vec![0];
    let (mut x, mut y) = (0, 0);
    for &(i, j) in guides.iter().chain([&(n, m)]) {
        if i <= x || j <= y {
            continue;
        }
        // Ignore abrupt jumps that could disconnect consecutive search rows.
        if j - y > (i - x) * radius || m - j > (n - i) * radius {
            continue;
        }
        out.extend((1..=i - x).map(|d| y + d * (j - y) / (i - x)));
        (x, y) = (i, j);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reachable_guides_preserve_the_original_band() {
        let baseline = centers(200, 200, &[], 60);
        assert_eq!(centers(200, 200, &[(80, 135), (100, 145)], 60), baseline);
    }

    #[test]
    fn extreme_guide_cannot_disconnect_the_search() {
        let path = centers(400, 400, &[(1, 200), (200, 330), (399, 335)], 60);
        assert_eq!(path.len(), 401);
        assert_eq!((path[0], path[200], path[400]), (0, 330, 400));
        assert!(path.windows(2).all(|p| p[0] <= p[1] && p[1] - p[0] <= 60));
    }
}
