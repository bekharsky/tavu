#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
model_revision="e8f8c211226b894fcb81acc59f3b34ba3efd5f42"
model_name="paraphrase-multilingual-MiniLM-L12-v2"
model_base="https://huggingface.co/sentence-transformers/$model_name/resolve/$model_revision"
destination="$repo_root/data/macos/models/$model_name"
mlx_source="$destination/model.float32.safetensors"
mlx_model="$destination/model.safetensors"

verify_sha256() {
  local expected="$1"
  local file="$2"
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    printf 'SHA-256 mismatch for %s\nexpected: %s\nactual:   %s\n' "$file" "$expected" "$actual" >&2
    exit 1
  fi
}

mkdir -p "$destination/1_Pooling"
curl --fail --location --retry 3 "$model_base/tokenizer.json?download=true" --output "$destination/tokenizer.json"
curl --fail --location --retry 3 "$model_base/tokenizer_config.json?download=true" --output "$destination/tokenizer_config.json"
# MiniLM uses XLM-R's SentencePiece tokenizer, although the generic upstream
# config labels its fast Python wrapper rather than the underlying tokenizer.
sed -i '' 's/PreTrainedTokenizerFast/XLMRobertaTokenizerFast/' "$destination/tokenizer_config.json"

curl --fail --location --retry 3 "$model_base/config.json?download=true" --output "$destination/config.json"
curl --fail --location --retry 3 "$model_base/1_Pooling/config.json?download=true" --output "$destination/1_Pooling/config.json"
curl --fail --location --retry 3 "$model_base/README.md?download=true" --output "$destination/README.md"
verify_sha256 "2c3387be76557bd40970cec13153b3bbf80407865484b209e655e5e4729076b8" "$destination/tokenizer.json"
verify_sha256 "639c382c7f2ee131a7ed8add5bb30e67626df4ef98dc4cf241bbec9402cff483" "$destination/tokenizer_config.json"
verify_sha256 "6300193cb75e01cf80c96decef7187dfb33094d97cc1490b7ead6ff134476e4e" "$destination/config.json"
verify_sha256 "4be450dde3b0273bb9787637cfbd28fe04a7ba6ab9d36ac48e92b11e350ffc23" "$destination/1_Pooling/config.json"
verify_sha256 "1e98ea05b0de579fcaad3d625b62ea55647142ed674d5f5ebf1440e4bbbb6f23" "$destination/README.md"
if [[ ! -s "$mlx_model" ]]; then
  if [[ ! -s "$mlx_source" ]]; then
    curl --fail --location --retry 3 "$model_base/model.safetensors?download=true" --output "$mlx_source"
  fi
  verify_sha256 "eaa086f0ffee582aeb45b36e34cdd1fe2d6de2bef61f8a559a1bbc9bd955917b" "$mlx_source"
  python_bin="${TAVU_MODEL_PYTHON:-$repo_root/.venv-model/bin/python}"
  if [[ ! -x "$python_bin" ]]; then
    printf 'Set TAVU_MODEL_PYTHON to Python with numpy and safetensors installed.\n' >&2
    exit 1
  fi
  "$python_bin" "$repo_root/scripts/mlx/convert_sentence_embeddings.py" "$mlx_source" "$mlx_model"
  rm -f "$mlx_source"
fi
verify_sha256 "d4b04f05f4f651af6ae9c4970cec4a7ba005f73eb3fd80dd1cbfd2615aee9b9b" "$mlx_model"

printf '%s\n' "$destination"
