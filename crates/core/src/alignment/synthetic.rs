// Fixed vectors isolate alignment from model inference.
use super::{align, Request, Segment};
use crate::Pair;

#[derive(Clone, Copy)]
struct Item {
    meaning: usize,
    kind: u8,
    ordinal: Option<i32>,
    paragraph: usize,
}

fn body(meaning: usize, paragraph: usize) -> Item {
    Item {
        meaning,
        kind: 0,
        ordinal: None,
        paragraph,
    }
}

fn heading(ordinal: i32) -> Item {
    Item {
        meaning: 200 + ordinal as usize,
        kind: 1,
        ordinal: Some(ordinal),
        paragraph: ordinal as usize * 10,
    }
}

fn run(a: &[Item], b: &[Item]) -> Vec<Pair> {
    const DIM: usize = 256;
    let metadata = |items: &[Item]| {
        items
            .iter()
            .map(|x| Segment {
                heading: None,
                anchor_candidate: true,
                chapter: 0,
                paragraph: x.paragraph,
                kind: x.kind,
                ordinal: x.ordinal,
            })
            .collect()
    };
    let vectors = |items: &[Item]| {
        let mut v = vec![0.; items.len() * DIM];
        for (i, x) in items.iter().enumerate() {
            v[i * DIM + x.meaning] = 1.;
        }
        v
    };
    let pairs = align(
        Request {
            source: metadata(a),
            target: metadata(b),
            structural: false,
        },
        &vectors(a),
        &vectors(b),
        DIM,
        |_| true,
    )
    .unwrap();
    assert!(pairs
        .iter()
        .flat_map(|p| p.source.iter().copied())
        .eq(0..a.len()));
    assert!(pairs
        .iter()
        .flat_map(|p| p.target.iter().copied())
        .eq(0..b.len()));
    pairs
}

fn linked(pairs: &[Pair], a: usize, b: usize) -> bool {
    pairs
        .iter()
        .any(|p| p.source.contains(&a) && p.target.contains(&b))
}

#[test]
fn long_untranslated_preface_does_not_shift_chapters() {
    let a: Vec<_> = (1..=4)
        .flat_map(|n| [heading(n), body(n as usize, n as usize * 10 + 1)])
        .collect();
    let mut b: Vec<_> = (20..140).map(|i| body(i, i)).collect();
    b.extend_from_slice(&a);
    let pairs = run(&a, &b);
    for i in 0..a.len() {
        assert!(linked(&pairs, i, i + 120));
    }
    assert!(pairs
        .iter()
        .filter(|p| p.target.first().is_some_and(|&j| j < 120))
        .all(|p| p.source.is_empty()));
}

#[test]
fn missing_chapter_keeps_later_chapters_in_place() {
    let a: Vec<_> = (1..=6)
        .flat_map(|n| [heading(n), body(n as usize, n as usize * 10 + 1)])
        .collect();
    let b: Vec<_> = a
        .iter()
        .copied()
        .filter(|x| x.meaning != 203 && x.meaning != 3)
        .collect();
    let pairs = run(&a, &b);
    for i in 6..a.len() {
        assert!(linked(&pairs, i, i - 2), "source {i}");
    }
    assert!(pairs
        .iter()
        .filter(|p| p.source.iter().any(|&i| i == 4 || i == 5))
        .all(|p| p.target.is_empty()));
}

#[test]
fn notes_do_not_match_narrative() {
    let a = [body(1, 0), body(2, 1), body(3, 2)];
    let note = Item {
        kind: 6,
        ..body(42, 1)
    };
    let b = [body(1, 0), note, body(2, 2), body(3, 3)];
    let pairs = run(&a, &b);
    assert!(linked(&pairs, 0, 0) && linked(&pairs, 1, 2) && linked(&pairs, 2, 3));
    assert!(pairs
        .iter()
        .find(|p| p.target.contains(&1))
        .unwrap()
        .source
        .is_empty());
}

#[test]
fn paragraph_breaks_allow_split_translation() {
    let a = [body(1, 0), body(2, 1)];
    let b = [body(1, 0), body(1, 1), body(2, 2)];
    let pairs = run(&a, &b);
    assert!(linked(&pairs, 0, 0) && linked(&pairs, 0, 1) && linked(&pairs, 1, 2));
}

#[test]
fn appendix_and_endnotes_remain_unpaired() {
    let appendix = Item {
        kind: 7,
        ..body(40, 2)
    };
    let a = [body(1, 0), body(2, 1), appendix, body(41, 3)];
    let b = [body(1, 0), body(2, 1), appendix, body(42, 3)];
    let pairs = run(&a, &b);
    assert!(linked(&pairs, 0, 0) && linked(&pairs, 1, 1));
    assert!(pairs.iter().all(|p| p.source.is_empty()
        || p.target.is_empty()
        || (p.source[0] < 2 && p.target[0] < 2)));
}

#[test]
fn repeated_replies_and_reordered_passages_preserve_order() {
    let a = [
        body(1, 0),
        body(9, 1),
        body(2, 2),
        body(9, 3),
        body(3, 4),
        body(4, 5),
    ];
    let b = [
        body(1, 0),
        body(9, 1),
        body(3, 2),
        body(9, 3),
        body(2, 4),
        body(4, 5),
    ];
    let pairs = run(&a, &b);
    assert!(linked(&pairs, 0, 0) && linked(&pairs, 5, 5));
    for i in [1, 3] {
        assert!(pairs.iter().any(|p| p.source == [i] && p.target == [i]));
    }
    // A monotonic path cannot represent both reversed passages.
    assert!(!(linked(&pairs, 2, 4) && linked(&pairs, 4, 2)));
}

#[test]
fn unnumbered_story_after_long_preface() {
    let a: Vec<_> = (1..=30).map(|i| body(i, i)).collect();
    let mut b: Vec<_> = (40..160).map(|i| body(i, i)).collect();
    b.extend_from_slice(&a);
    let pairs = run(&a, &b);
    for i in 0..a.len() {
        assert!(
            linked(&pairs, i, 120 + i),
            "source {i} should match {}",
            120 + i
        );
    }
}

#[test]
fn notes_do_not_move_search_band_in_either_direction() {
    let a: Vec<_> = (0..200).map(|i| body(i, i)).collect();
    let mut b = a.clone();
    b.splice(
        100..100,
        (0..200).map(|i| Item {
            kind: super::NOTE,
            ..body(i, i + 200)
        }),
    );
    for reverse in [false, true] {
        let pairs = if reverse { run(&b, &a) } else { run(&a, &b) };
        for i in 0..200 {
            let j = if i < 100 { i } else { i + 200 };
            let (s, t) = if reverse { (j, i) } else { (i, j) };
            assert!(
                pairs.iter().any(|p| p.source == [s] && p.target == [t]),
                "{s} -> {t}"
            );
        }
    }
}

#[test]
fn quoted_opening_and_noisy_translation_still_find_the_story() {
    let dim = 16;
    let mut original = vec![0.; dim * dim];
    for i in 0..dim {
        original[i * dim + i] = 1.;
    }
    let mut translation = vec![0.1; 100 * dim];
    // Two literal quotes in a foreword should not outrank the other sentences.
    translation[..2 * dim].copy_from_slice(&original[..2 * dim]);
    translation.extend(original.iter().map(|x| x + 0.06));
    let a = super::Ranges::new(&original, dim, dim);
    let b = super::Ranges::new(&translation, 100 + dim, dim);
    assert_eq!(super::preface(&a, &b), Some(100));
}

#[test]
fn repeated_identical_replies_cannot_locate_an_opening() {
    let a = super::Ranges::new(&[1., 0.].repeat(30), 30, 2);
    let b = super::Ranges::new(&[1., 0.].repeat(150), 150, 2);
    assert_eq!(super::preface(&a, &b), None);
}

#[test]
fn guides_track_an_insertion_inside_a_chapter() {
    // The true path after the insertion lies outside the old 60-cell band.
    let a: Vec<_> = (0..180).map(|i| body(i, i)).collect();
    let mut b = a.clone();
    b.splice(35..35, (0..100).map(|i| body(230, i + 200)));
    for reverse in [false, true] {
        let pairs = if reverse { run(&b, &a) } else { run(&a, &b) };
        for i in [0, 20, 45, 55, 90, 120, 179] {
            let j = if i < 35 { i } else { i + 100 };
            let (s, t) = if reverse { (j, i) } else { (i, j) };
            assert!(linked(&pairs, s, t), "{s} -> {t}");
        }
    }
}

#[test]
fn opening_with_one_heading_and_a_split_first_sentence() {
    let mut a = vec![heading(1)];
    a.extend((0..100).map(|i| body(i, i)));
    let mut b: Vec<_> = (0..100).map(|i| body(200, i)).collect();
    b.extend((0..12).flat_map(|i| [body(i, 100 + i), body(i, 100 + i)]));
    b.extend((12..100).map(|i| body(i, 100 + i)));
    let pairs = run(&a, &b);
    assert!(pairs
        .iter()
        .all(|p| p.source.is_empty() || p.target.iter().all(|&j| j >= 100)));
    assert!(linked(&pairs, 1, 100) && linked(&pairs, 1, 101));
    assert!(linked(&pairs, 100, 211));
}

#[test]
fn long_translation_respects_neighbors_and_unmatched_heading() {
    for count in [4, 5] {
        let a = [body(1, 0), body(2, 1), heading(3), body(3, 3)];
        let mut b = vec![body(1, 0)];
        b.extend((1..=count).map(|p| body(2, p)));
        b.push(body(3, count + 1));
        for reverse in [false, true] {
            let rows = if reverse { run(&b, &a) } else { run(&a, &b) };
            let groups: Vec<_> = rows
                .iter()
                .map(|p| {
                    if reverse {
                        (&p.target, &p.source)
                    } else {
                        (&p.source, &p.target)
                    }
                })
                .collect();
            assert_eq!(groups.len(), 4, "{groups:?}");
            assert_eq!(groups[0], (&vec![0], &vec![0]));
            assert_eq!(groups[1], (&vec![1], &(1..=count).collect()));
            assert_eq!(groups[2], (&vec![2], &vec![]));
            assert_eq!(groups[3], (&vec![3], &vec![count + 1]));
        }
    }
}

#[test]
fn redistributed_content_can_match_two_to_two_or_three() {
    // The same concepts recur in a different order within a paragraph.
    let a = [body(1, 0), body(2, 0)];
    for b in [
        vec![body(2, 0), body(1, 0)],
        vec![body(2, 0), body(2, 0), body(1, 0)],
    ] {
        for reverse in [false, true] {
            let rows = if reverse { run(&b, &a) } else { run(&a, &b) };
            assert_eq!(rows.len(), 1, "{rows:?}");
        }
    }
}

#[test]
fn wide_group_cannot_bridge_a_removed_note() {
    let a = [body(1, 0), body(2, 1), body(3, 2)];
    let note = Item {
        kind: super::NOTE,
        ..body(2, 1)
    };
    let b = [a[0], a[1], a[1], note, a[1], a[1], a[1], a[2]];
    for reverse in [false, true] {
        let pairs = if reverse { run(&b, &a) } else { run(&a, &b) };
        for row in pairs {
            let (src, dst) = if reverse {
                (row.target, row.source)
            } else {
                (row.source, row.target)
            };
            if dst.contains(&3) {
                assert!(src.is_empty());
            }
            assert!(!(dst.contains(&2) && dst.contains(&4)));
        }
    }
}

#[test]
fn opposite_unlabelled_essays_hide_the_shift_in_equal_length_books() {
    let story: Vec<_> = (0..160).map(|i| body(i, i)).collect();
    let mut a = story.clone();
    a.extend((0..404).map(|i| body(230, i + 160)));
    let mut b: Vec<_> = (0..404).map(|i| body(231, i)).collect();
    b[..3].copy_from_slice(&story[..3]);
    b.extend_from_slice(&story);
    for reverse in [false, true] {
        let pairs = if reverse { run(&b, &a) } else { run(&a, &b) };
        for i in 0..160 {
            let (x, y) = if reverse { (404 + i, i) } else { (i, 404 + i) };
            assert!(
                pairs.iter().any(|p| p.source == [x] && p.target == [y]),
                "{x} -> {y}"
            );
        }
    }
}

#[test]
fn repeated_passages_are_not_unique_block_matches() {
    let repeated: Vec<f32> = (0..240)
        .flat_map(|i| (0..12).map(move |j| f32::from(i % 12 == j)))
        .collect();
    let v = super::Ranges::new(&repeated, 240, 12);
    assert!(super::blocks::matches(&v, &v, || true).unwrap().is_empty());
    assert!(super::blocks::matches(&v, &v, || false).is_err());
}
