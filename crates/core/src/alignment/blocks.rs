// Look beyond the sentence search band when chapter numbers are unavailable.
// Coarse matches only propose an offset. Never cut on a block boundary.
use super::{dot, Ranges, Segment};

fn windows(v: &Ranges, step: usize) -> Vec<Vec<f32>> {
    let width = 2 * step;
    // Compare the change between adjacent spans. Constant boilerplate and
    // the common component of sentence embeddings cancel out.
    (0..=v.count - width)
        .step_by(step)
        .map(|start| {
            let mut sum = vec![0.; v.dim];
            for i in start..start + width {
                for (s, x) in sum.iter_mut().zip(v.get(i, 1)) {
                    *s += if i < start + step { *x } else { -*x };
                }
            }
            let norm = dot(&sum, &sum).sqrt().max(1e-5);
            for x in &mut sum {
                *x /= norm;
            }
            sum
        })
        .collect()
}

#[derive(Default, Clone)]
struct Best {
    index: usize,
    score: f32,
    second: f32,
}
impl Best {
    fn add(&mut self, i: usize, score: f32) {
        if score > self.score {
            self.second = self.score;
            self.score = score;
            self.index = i;
        } else {
            self.second = self.second.max(score);
        }
    }
    fn clear(&self) -> bool {
        self.score >= 0.42 && self.score - self.second >= 0.025
    }
}

pub(super) fn matches(
    a: &Ranges,
    b: &Ranges,
    mut tick: impl FnMut() -> bool,
) -> Result<Vec<(usize, usize)>, String> {
    let step = a.count.max(b.count).div_ceil(640).max(8);
    if a.count.min(b.count) < 8 * step || a.count.max(b.count) < 120 {
        return Ok(vec![]);
    }
    let hits = match_windows(a, b, step, &mut tick)?;
    // Half-stride displacement can leave two equally good neighbours for
    // every block. Resample on a different grid without relaxing uniqueness.
    if hits.is_empty() && a.count.min(b.count) >= 8 * (step + 1) {
        return match_windows(a, b, step + 1, tick);
    }
    Ok(hits)
}

fn match_windows(
    a: &Ranges,
    b: &Ranges,
    step: usize,
    mut tick: impl FnMut() -> bool,
) -> Result<Vec<(usize, usize)>, String> {
    let left = windows(a, step);
    let right = windows(b, step);
    let mut rows = vec![Best::default(); left.len()];
    let mut cols = vec![Best::default(); right.len()];
    for (i, x) in left.iter().enumerate() {
        if i % 16 == 0 && !tick() {
            return Err("Alignment cancelled".into());
        }
        for (j, y) in right.iter().enumerate() {
            let score = dot(x, y);
            rows[i].add(j, score);
            cols[j].add(i, score);
        }
    }
    let hits: Vec<_> = rows
        .iter()
        .enumerate()
        .filter_map(|(i, r)| {
            let c = &cols[r.index];
            (r.clear() && c.clear() && c.index == i).then_some((i * step, r.index * step))
        })
        .collect();
    // Require two more independent windows moving in the same direction.
    Ok(hits
        .iter()
        .copied()
        .filter(|&(i, j)| {
            let mut last: Option<(usize, usize)> = None;
            hits.iter()
                .filter(|&&(x, y)| {
                    let dx = x.abs_diff(i);
                    let dy = y.abs_diff(j);
                    if dx.min(dy) < 2 * step
                        || (x < i) != (y < j)
                        || dx.max(dy) > 12 * step
                        || dx.abs_diff(dy) > step + dx.min(dy) / 2
                        || last.is_some_and(|(u, v)| x < u + 2 * step || y < v + 2 * step)
                    {
                        return false;
                    }
                    last = Some((x, y));
                    true
                })
                .take(2)
                .count()
                == 2
        })
        .collect())
}

// Check the actual first/last sentence against up to three translated
// sentences. A split opening may begin just before the best single match.
pub(super) fn excess(
    a: &Ranges,
    b: &Ranges,
    items: &[Segment],
    hits: &[(usize, usize)],
    end: bool,
) -> usize {
    let distance = |i: usize, n: usize| if end { n - i } else { i };
    let Some((i, j)) = hits
        .iter()
        .map(|&(i, j)| (distance(i, a.count), distance(j, b.count)))
        .min_by_key(|&(i, _)| i)
    else {
        return 0;
    };
    if i > 96 || j < i + 40 {
        return 0;
    }
    let offset = j - i;
    let query = a.get(if end { a.count - 1 } else { 0 }, 1);
    let mut scores = Vec::new();
    for skip in offset.saturating_sub(48).max(30)..=(offset + 48).min(b.count - 3) {
        let mut best = 0f32;
        for len in 1..=3 {
            let k = if end { b.count - skip - len } else { skip };
            if !super::prose_span(&items[k..k + len]) {
                break;
            }
            best = best.max(dot(query, b.get(k, len)));
        }
        scores.push((skip, best));
    }
    let Some(&(k, score)) = scores.iter().max_by(|a, b| a.1.total_cmp(&b.1)) else {
        return 0;
    };
    if score < 0.69
        || scores
            .iter()
            .any(|&(x, s)| x.abs_diff(k) > 3 && s > score - 0.045)
    {
        return 0;
    }
    scores
        .into_iter()
        .find(|&(_, s)| s >= score - 0.04)
        .map_or(0, |(x, _)| x)
}
