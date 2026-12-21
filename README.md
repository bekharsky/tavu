# Tavu

A local-first parallel EPUB creator. Choose an original and its translation, match passages in the browser, read the result with linked sentence highlighting, and download an EPUB. The books are never uploaded.

## Run locally

Requirements are Node.js 20+, Rust with the `wasm32-unknown-unknown` target, and `wasm-pack`.

```sh
rustup target add wasm32-unknown-unknown
cargo install wasm-pack --locked
npm ci
npm run dev
```

Open the address printed by Vite. Try the included English–Finnish sample books first. The model downloads on first use and is cached by the browser where storage is available.

```sh
npm run build       # Rust WASM and static site in dist/web/
npm test            # Rust unit tests
npm run typecheck   # TypeScript checks, after building WASM
npm exec vite -- preview
```

The settings button controls paragraph length, font size, sequential or two-column layout, and translation emphasis. Two columns and Equal emphasis are the defaults. Switching to two columns selects Equal emphasis, which can then be changed. Choices are saved in the browser and apply to the next generated EPUB.

## GitHub Pages

The Check and deploy Pages workflow builds and publishes the site from `main` using GitHub Actions. Set the repository's Pages source to **GitHub Actions**. The build uses relative URLs and supports repository subdirectories.

## Architecture

- `crates/core` parses DRM-free EPUBs, segments text, performs banded monotonic alignment, and creates the output EPUB. The macOS app also links this crate for alignment and EPUB packaging. Its native importers and text segmentation remain in Swift.
- `web/src/worker.ts` runs the Rust WASM module and loads multilingual MiniLM through Transformers.js. It tries WebGPU when the adapter supports float16 and falls back to quantized CPU inference through ONNX Runtime WASM.
- `web/src/main.ts` handles local files, progress, cancellation, and download.
- `web/src/reader.ts` opens the generated EPUB with epub.js and highlights aligned passages when a sentence is selected.
- Model files come from Hugging Face at a pinned revision. The model is Apache-2.0 licensed. The browser may evict its cached files.

The app can be served as static files. WebGPU availability depends on the browser and device. For best compatibility use a current Chrome, Edge, or Safari. Browser storage and network policies can affect model downloads.

## Scope

Tavu accepts DRM-free EPUB files up to 128 MB each and 30,000 segments per edition. It exports aligned chapters in two columns or sequentially, preserving the original cover, supported images, tables, lists, stanzas, and common inline markup. Equal emphasis applies the original edition’s supported typography to both columns. Inline styling is projected onto translated words approximately. Pagination attempts to keep each pair together. EPUB 3 navigation and EPUB 2 NCX labels are used for chapter titles. Complex layouts are not fully preserved. Alignment is automatic. Sentence highlighting follows the available alignment groups and may highlight multiple sentences for split or merged passages. Long or substantially different editions may need manual correction, which is not yet available.

## Browser smoke test

Run the production preview on port 4173, then run `node scripts/smoke.mjs`. The test uses an installed Google Chrome and downloads the real model on first run. Set `TAVU_URL` to test another server.

## macOS

Both apps use the same Rust crate, lockfile and example catalog. The browser builds
WebAssembly and macOS links a static library. The shared matcher combines model
embeddings with 96 structural features, then scores spans with the same chapter
anchors, penalties and adaptive search radius. Swift retains its EPUB importer,
segmentation, structural fallback, quality checks and native layout logic. Different
input segmentation and model backends can produce different matches.

Build on Apple silicon with Xcode 26 or newer, Metal tools, Rust via rustup and
Python 3. The first build fetches the pinned MiniLM model and Swift packages.

```sh
python3 -m venv .venv-model
.venv-model/bin/python -m pip install numpy safetensors
scripts/build-macos-app.sh
TAVU_EDITION=store scripts/build-macos-app.sh
swift test -c release --package-path apps/macos
```

- `dist/macos/community/Tavu.app` supports full books without StoreKit or purchase prompts.
- `dist/macos/store/Tavu.app` includes the 3,000-word preview and StoreKit purchase and restore flows. The command above creates a local test build.
- For signed distribution use `scripts/release-macos-app-store.sh` with `TAVU_PROVISIONING_PROFILE`, `TAVU_APPLE_DISTRIBUTION_IDENTITY` and `TAVU_INSTALLER_DISTRIBUTION_IDENTITY`. Upload is opt-in. Keep signing materials outside the repository.

Only `dist/web` goes to [GitHub Pages](https://bekharsky.github.io/tavu/).

## License

Tavu source code is [MIT licensed](LICENSE). Books, models, icons and third-party
dependencies retain their respective terms. See the example catalog, model card
and bundled third-party notices.

## Examples

Choose **Examples** to select a work and two editions, or use **Choose files** to
supply EPUBs. Choose files is selected on launch. Edition source and rights notes
are recorded in `web/public/library/catalog.json` and the library README.
Copyright status varies by country and translation.

### Example edition rights

See the [edition-by-edition source and rights audit](docs/example-library-rights-audit.md). The library is limited to preliminarily reviewed editions. The audit records excluded editions and remaining limitations.

### Theme switch

The switch uses a native button with switch semantics and local CSS. Its design was informed by [Google Chrome Labs' dark-mode toggle](https://github.com/GoogleChromeLabs/dark-mode-toggle) (Apache-2.0). The included sun and moon icons are from [Lucide](https://lucide.dev/) and are distributed with their [ISC license](web/public/icons/LICENSE).

### MLX integration tests

The regular test suite skips GPU integration tests when `TAVU_TEST_MLX` is unset.
On an Apple silicon Mac with Metal, prepare the model using
`scripts/fetch-macos-models.sh` (see its `TAVU_MODEL_PYTHON` requirement), then run
`scripts/test-macos-mlx.sh`. Set `TAVU_MODEL_DIR` to an existing model directory
or `TAVU_METALLIB` to a matching compiled Metal library if needed. The script
builds the native core and stages the Metal library beside the test executable.
Set both `TAVU_BILINGUAL_SOURCE` and `TAVU_BILINGUAL_TRANSLATION` to include an
external EPUB pair. The manual MLX workflow requires a self-hosted Apple
silicon runner labeled `mlx` with the model available in the checkout.
