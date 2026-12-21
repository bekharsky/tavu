// Keep the first pass’s three-sentence cache and four-row score buffer bounded.
// Revisit only small windows, using a separate table and on-demand pooling.
use super::{dot, prose_span, Pair, Ranges, Segment};

const WIDE: [(usize, usize); 7] = [(1, 4), (4, 1), (1, 5), (5, 1), (2, 2), (2, 3), (3, 2)];
const BASIC: [(usize, usize); 5] = [(1, 1), (1, 2), (2, 1), (1, 3), (3, 1)];

pub(super) struct Side<'a> {
    pub text: &'a [Segment],
    pub indices: &'a [usize],
    pub ranges: &'a Ranges,
}

impl Side<'_> {
    fn span(&self, i: usize, len: usize) -> bool {
        self.indices[i + len - 1] == self.indices[i] + len - 1 && prose_span(&self.text[i..i + len])
    }

    fn pooled(&self, i: usize, len: usize) -> std::borrow::Cow<'_, [f32]> {
        if len <= 3 {
            return self.ranges.get(i, len).into();
        }
        let mut v = vec![0.; self.ranges.dim];
        for k in i..i + len {
            for (dst, x) in v.iter_mut().zip(self.ranges.get(k, 1)) {
                *dst += x;
            }
        }
        let norm = dot(&v, &v).sqrt().max(f32::EPSILON);
        for x in &mut v {
            *x /= norm;
        }
        v.into()
    }
}

fn score(sim: f32, src: &[Segment], dst: &[Segment]) -> f32 {
    let (a, b) = (src.len(), dst.len());
    if a == 0 || b == 0 {
        return -0.19;
    }
    let many = a.min(b) > 1;
    let weight = if many { 1.5 } else { 1. };
    weight * sim
        - 0.035 * (a + b - 2) as f32
        - if many { 0.12 } else { 0. }
        - super::paragraph_cost(src)
        - super::paragraph_cost(dst)
}

fn old_score(left: &Side, right: &Side, row: &Pair) -> f32 {
    let (a, b) = (row.source.len(), row.target.len());
    let sim = if a * b == 0 {
        0.
    } else {
        dot(
            left.ranges.get(row.source[0], a),
            right.ranges.get(row.target[0], b),
        )
    };
    let i = row.source.first().copied().unwrap_or_default();
    let j = row.target.first().copied().unwrap_or_default();
    score(sim, &left.text[i..i + a], &right.text[j..j + b])
}

// Recompute a small path. An unmatched heading stays a standalone gap.
// No step can combine prose across it, a chapter break or a removed note.
fn candidate(left: &Side, right: &Side, rows: &[Pair], old: f32) -> Option<(f32, Vec<Pair>)> {
    let mut src = rows.iter().flat_map(|p| p.source.iter().copied());
    let mut dst = rows.iter().flat_map(|p| p.target.iter().copied());
    let (si, tj) = (src.next()?, dst.next()?);
    let (n, m) = (1 + src.count(), 1 + dst.count());
    if n > 9 || m > 9 || n + m < 4 {
        return None;
    }
    let width = m + 1;
    let mut table = vec![(f32::NEG_INFINITY, 0, 0); (n + 1) * width];
    table[0].0 = 0.;
    for i in 0..=n {
        for j in 0..=m {
            let at = i * width + j;
            let current = table[at].0;
            if !current.is_finite() {
                continue;
            }
            let mut step = |a: usize, b: usize, value: f32| {
                let cell = &mut table[(i + a) * width + j + b];
                if current + value > cell.0 {
                    *cell = (current + value, a, b);
                }
            };
            if i < n && left.text[si + i].kind == 1 {
                step(1, 0, score(0., &left.text[si + i..si + i + 1], &[]));
                continue;
            }
            if j < m && right.text[tj + j].kind == 1 {
                step(0, 1, score(0., &[], &right.text[tj + j..tj + j + 1]));
                continue;
            }
            for &(a, b) in BASIC.iter().chain(&WIDE) {
                if i + a > n || j + b > m || !left.span(si + i, a) || !right.span(tj + j, b) {
                    continue;
                }
                let sim = dot(&left.pooled(si + i, a), &right.pooled(tj + j, b));
                let src = &left.text[si + i..si + i + a];
                let dst = &right.text[tj + j..tj + j + b];
                let crosses = super::paragraph_cost(src) + super::paragraph_cost(dst) > 0.;
                let threshold = if crosses { 0.76 } else { 0.64 };
                if sim < 0.45 || (WIDE.contains(&(a, b)) && sim < threshold) {
                    continue;
                }
                step(a, b, score(sim, src, dst));
            }
        }
    }
    let gain = table[n * width + m].0 - old;
    if gain < 0.14 {
        return None;
    }
    let (mut i, mut j) = (n, m);
    let mut result = Vec::new();
    let mut extended = false;
    while i + j > 0 {
        let (_, a, b) = table[i * width + j];
        extended |= WIDE.contains(&(a, b));
        result.push(Pair {
            source: (si + i - a..si + i).collect(),
            target: (tj + j - b..tj + j).collect(),
        });
        i -= a;
        j -= b;
    }
    result.reverse();
    extended.then_some((gain, result))
}

pub(super) fn refine(
    rows: Vec<Pair>,
    left: Side,
    right: Side,
    mut tick: impl FnMut() -> bool,
) -> Result<Vec<Pair>, String> {
    let scores: Vec<_> = rows.iter().map(|p| old_score(&left, &right, p)).collect();
    // Keep unpaired front and back matter out of the search, even if a
    // bibliographic entry mentions a name found in the opening sentence.
    let matched = |p: &Pair| !p.source.is_empty() && !p.target.is_empty();
    let first = rows.iter().position(matched).unwrap_or(rows.len());
    let last = rows.iter().rposition(matched).map_or(0, |i| i + 1);
    let mut result = Vec::new();
    let mut iter = rows.into_iter();
    let mut start = 0;
    let mut next_tick = 0;
    while !iter.as_slice().is_empty() {
        if start >= next_tick {
            next_tick = start + 64;
            if !tick() {
                return Err("Alignment cancelled".into());
            }
        }
        let mut best = None;
        let mut gain = 0.;
        let mut old = 0.;
        let mut suspect = false;
        let mut gap = false;
        let mut merged = false;
        for (k, row) in iter.as_slice().iter().take(5).enumerate() {
            let (a, b) = (row.source.len(), row.target.len());
            let value = scores[start + k];
            if a * b == 0 && (start + k < first || start + k >= last) {
                let (side, ids) = if a > 0 {
                    (&left, &row.source)
                } else {
                    (&right, &row.target)
                };
                let i = ids[0];
                // A split at the book edge may leave a single unpaired
                // sentence in the same paragraph as the matched prose.
                let adjacent = if start + k < first {
                    i + 1
                } else {
                    i.wrapping_sub(1)
                };
                if !side.text.get(adjacent).is_some_and(|s| {
                    s.chapter == side.text[i].chapter && s.paragraph == side.text[i].paragraph
                }) {
                    break;
                }
            }
            if a * b > 0
                && (row.source.iter().any(|&i| left.text[i].kind != 0)
                    || row.target.iter().any(|&j| right.text[j].kind != 0)
                    || a == 1 && b == 1 && value >= 0.65)
            {
                break;
            }
            old += value;
            suspect |= a.max(b) == 3 || a * b > 0 && value < 0.40;
            gap |= a * b == 0;
            merged |= a * b >= 2;
            if k == 0 || !(suspect || gap && merged) {
                continue;
            }
            if let Some((delta, replace)) = candidate(&left, &right, &iter.as_slice()[..=k], old) {
                if delta > gain {
                    gain = delta;
                    best = Some((k + 1, replace));
                }
            }
        }
        if let Some((count, replace)) = best {
            result.extend(replace);
            iter.nth(count - 1);
            start += count;
        } else {
            result.push(iter.next().unwrap());
            start += 1;
        }
    }
    Ok(result)
}
