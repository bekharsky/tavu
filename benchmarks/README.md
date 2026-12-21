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
