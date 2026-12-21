use serde::Deserialize;
use std::{
    collections::HashSet,
    env, fs,
    path::{Path, PathBuf},
    process,
    time::Instant,
};
use tavu_core::{align_books, align_structural, parse_book};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Fixture {
    name: String,
    source: String,
    target: String,
    review: String,
    source_anchor: String,
    target_anchor: String,
    labels: Vec<Label>,
}
#[derive(Deserialize)]
struct Label {
    source: Vec<usize>,
    target: Vec<usize>,
}
#[derive(Deserialize)]
struct Vectors {
    dimension: usize,
    source: Vec<f32>,
    target: Vec<f32>,
}

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        process::exit(1);
    }
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T, String> {
    serde_json::from_slice(&fs::read(path).map_err(|e| e.to_string())?).map_err(|e| e.to_string())
}

fn run() -> Result<(), String> {
    let args: Vec<_> = env::args().collect();
    if args.len() == 3 && args[1] == "inspect" {
        let book = parse_book(&fs::read(&args[2]).map_err(|e| e.to_string())?)?;
        for (i, segment) in book.segments.iter().enumerate() {
            println!(
                "{i}\t{}:{}\t{}\t{}",
                segment.chapter, segment.paragraph, segment.kind, segment.text
            );
        }
        return Ok(());
    }
    if !(args.len() == 3 || args.len() == 4) || args[1] != "score" {
        return Err(
            "Usage: alignment-benchmark inspect FILE.epub | score FIXTURE.json [VECTORS.json]"
                .into(),
        );
    }
    let path = PathBuf::from(&args[2]);
    let fixture: Fixture = read_json(&path)?;
    let base = path.parent().unwrap_or(Path::new("."));
    let source = parse_book(&fs::read(base.join(&fixture.source)).map_err(|e| e.to_string())?)?;
    let target = parse_book(&fs::read(base.join(&fixture.target)).map_err(|e| e.to_string())?)?;
    let first = fixture.labels.first().ok_or("No labels")?;
    let anchored = |book: &tavu_core::Book, indices: &[usize], anchor: &str| {
        indices
            .first()
            .and_then(|&i| book.segments.get(i))
            .is_some_and(|s| !anchor.is_empty() && s.text.starts_with(anchor))
    };
    if !anchored(&source, &first.source, &fixture.source_anchor)
        || !anchored(&target, &first.target, &fixture.target_anchor)
    {
        return Err("Fixture anchors no longer match the labeled segment indices".into());
    }
    let mut expected = HashSet::new();
    let mut labeled = HashSet::new();
    for label in &fixture.labels {
        if label.source.is_empty() || label.target.is_empty() {
            return Err("Empty label".into());
        }
        for &i in &label.source {
            if i >= source.segments.len() || !labeled.insert(i) {
                return Err("Invalid or repeated source index".into());
            }
            for &j in &label.target {
                if j >= target.segments.len() {
                    return Err("Invalid target index".into());
                }
                expected.insert((i, j));
            }
        }
    }
    if expected.is_empty() {
        return Err("No labels".into());
    }
    let started = Instant::now();
    let (pairs, mode) = if let Some(vector_path) = args.get(3) {
        let v: Vectors = read_json(Path::new(vector_path))?;
        (
            align_books(&source, &target, &v.source, &v.target, v.dimension)?,
            "semantic",
        )
    } else {
        (align_structural(&source, &target)?, "structural")
    };
    let mut predicted = HashSet::new();
    for pair in pairs {
        for i in pair.source {
            if labeled.contains(&i) {
                for &j in &pair.target {
                    predicted.insert((i, j));
                }
            }
        }
    }
    let correct = predicted.intersection(&expected).count();
    let precision = correct as f64 / predicted.len().max(1) as f64;
    let recall = correct as f64 / expected.len() as f64;
    let f1 = if precision + recall > 0. {
        2. * precision * recall / (precision + recall)
    } else {
        0.
    };
    println!(
        "{}",
        serde_json::json!({
            "name": fixture.name, "review": fixture.review, "mode": mode,
            "labeledSourceSegments": labeled.len(), "expectedEdges": expected.len(),
            "predictedEdges": predicted.len(), "correctEdges": correct,
            "precision": precision, "recall": recall, "f1": f1,
            "seconds": started.elapsed().as_secs_f64()
        })
    );
    Ok(())
}
