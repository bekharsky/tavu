# Alignment benchmarks

The fixtures refer to the checked-in EPUB editions. Their labels cover short
opening passages only. The assistant compared the passages across languages.
A human review is still pending. These labels are preliminary and should not be
used as a release-quality accuracy claim.

Run a structural baseline from the repository root.

```sh
cargo run --release -p tavu-core --bin alignment-benchmark -- score benchmarks/the-gambler-ru-en.json
cargo run --release -p tavu-core --bin alignment-benchmark -- score benchmarks/pride-and-prejudice-en-fi.json
```

Append a JSON file containing `dimension`, `source`, and `target` to score
semantic alignment. The latter two fields are flat, row-major arrays of model
embeddings in the exact segment order printed by the `inspect FILE.epub`
command. Use the same model and preprocessing as the application being tested.
The benchmark does not download a model.

Scores count source–target edges within labeled source segments. A grouped
label expands to all source–target combinations. Split and merged sentences can
therefore influence the score. Unlabeled source segments are excluded. Compare
only results using the same fixtures, editions, and embedding model.

The structural baseline is a diagnostic reference and is not the semantic
production pipeline. Extend labels across chapters and obtain independent
bilingual review before setting quality thresholds.

## Model integration checks

Set `TAVU_WEB_MODEL_DIR` to a local Transformers.js MiniLM directory with
`onnx/model_quantized.onnx`, tokenizer and configuration files to run
`node --test scripts/test-web-model.mjs`. With the development server running,
the same variable enables a CPU browser smoke test through `npm run smoke`.
The smoke test streams local assets to the browser. The macOS MLX integration
procedure is documented in the root README.

## Local alignment review

See [the work plan](../docs/alignment-plan.md) for the full review procedure.
After rebuilding WASM, set `TAVU_WEB_MODEL_DIR` to a local q8 MiniLM directory
and run the following from the repository root.

```sh
TAVU_AUDIT_DIR=target/baseline node scripts/alignment-audit.mjs fathers-and-sons captains-daughter the-gambler pride-and-prejudice
node scripts/alignment-report.mjs target/baseline
```

Open `target/baseline/index.html` locally. To compare a later run, use a
different output directory and pass the baseline directory as the second
argument to the report command. Comparison requires identical segment texts
and model inputs. The audit accepts `--all` for the whole library. Keep its
JSON files and HTML private as they contain excerpts and complete book text.

## Synthetic alignment tests

The Rust tests in `crates/core/src/alignment/synthetic.rs` use fixed vectors
to check chapter gaps, long prefaces, notes, paragraph splits and reordered
passages. They check that both editions are consumed in order.

Run `cargo test --workspace --locked` for the regular suite.
The suite includes unnumbered stories after a long preface, repeated replies,
quoted opening lines, noisy vectors and blocks of 200 notes in both directions.

## Real-book stress tests

Build WASM, set TAVU_WEB_MODEL_DIR as above, and run

```sh
TAVU_STRESS=1 TAVU_AUDIT_DIR=target/stress node scripts/alignment-audit.mjs the-gambler captains-daughter fathers-and-sons pride-and-prejudice
```

Each test reuses the original vectors. It inserts 200 marked notes, deletes 30
segments, merges paragraph identifiers or removes headings from the translation.
The audit counts previously matched source segments retaining the same target IDs.
It excludes a window from 10 segments before the insertion point through 39 after
it for local changes. For heading removal it excludes pairs touching deleted IDs.
This measures stability. Use the independent text checks to assess correctness.
