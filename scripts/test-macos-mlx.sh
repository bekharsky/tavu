#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
model="${TAVU_MODEL_DIR:-$root/data/macos/models/paraphrase-multilingual-MiniLM-L12-v2}"
for file in config.json model.safetensors tokenizer.json tokenizer_config.json 1_Pooling/config.json; do
  [[ -s "$model/$file" ]] || { echo "Missing MLX model file: $model/$file" >&2; exit 1; }
done
export TAVU_MODEL_DIR="$model"
"$root/scripts/build-tavu-core.sh"
swift build -c release --build-tests -Xswiftc -enable-testing --package-path "$root/apps/macos"
bin="$(swift build -c release --package-path "$root/apps/macos" --show-bin-path)"
library="${TAVU_METALLIB:-$root/data/macos/mlx/default.metallib}"
for candidate in "$bin/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$bin/mlx-swift_Cmlx.bundle/default.metallib"; do
  if [[ ! -s "$library" && -s "$candidate" ]]; then library="$candidate"; fi
done
if [[ ! -s "$library" ]]; then
  "$root/scripts/build-macos-mlx-metallib.sh" "$library"
fi
# MLX resolves kernels relative to the process executable. Swift Testing can
# run inside the test bundle or from the products directory, depending on Xcode.
staged=()
cleanup() { for file in "${staged[@]}"; do rm -f "$file"; done; }
trap cleanup EXIT
for stage in "$bin/mlx.metallib" "$bin/TavuMacTests.xctest/Contents/MacOS/mlx.metallib"; do
  if [[ ! -e "$stage" ]]; then
    mkdir -p "$(dirname "$stage")"
    cp "$library" "$stage"
    staged+=("$stage")
  fi
done
export TAVU_TEST_MLX=1
swift test -c release --skip-build --package-path "$root/apps/macos" --filter 'multilingualMLXEmbeddingsMatchMeaningAcrossLanguages|cancelledSaveCanRetryWithoutReplacingEitherEdition|buildsExternalBilingualEpubWithMLXWhenProvided'
