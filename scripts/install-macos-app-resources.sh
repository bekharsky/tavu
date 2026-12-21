#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
resources_dir="${1:?usage: install-macos-app-resources.sh RESOURCES_DIR}"
model_name="paraphrase-multilingual-MiniLM-L12-v2"
model_source="$repo_root/data/macos/models/$model_name"
app_resources="$repo_root/apps/macos/Resources"

required_files=(
  "$app_resources/AppIcon/AppIcon.icns"
  "$app_resources/PrivacyInfo.xcprivacy"
  "$model_source/config.json"
  "$model_source/model.safetensors"
  "$model_source/tokenizer.json"
  "$model_source/tokenizer_config.json"
  "$model_source/README.md"
  "$model_source/1_Pooling/config.json"
)
for required in "${required_files[@]}"; do
  [[ -s "$required" ]] || {
    printf 'Missing macOS application resource: %s\n' "$required" >&2
    exit 1
  }
done

model_destination="$resources_dir/Models/$model_name"
mkdir -p "$model_destination/1_Pooling"
install -m 0644 "$app_resources/AppIcon/AppIcon.icns" "$resources_dir/AppIcon.icns"
install -m 0644 "$app_resources/PrivacyInfo.xcprivacy" "$resources_dir/PrivacyInfo.xcprivacy"
install -m 0644 \
  "$model_source/config.json" \
  "$model_source/model.safetensors" \
  "$model_source/tokenizer.json" \
  "$model_source/tokenizer_config.json" \
  "$model_source/README.md" \
  "$model_destination/"
install -m 0644 "$model_source/1_Pooling/config.json" "$model_destination/1_Pooling/config.json"
"$repo_root/scripts/generate-macos-third-party-notices.sh" \
  "$resources_dir/ThirdPartyNotices.txt" >/dev/null

install -m 0644 "$repo_root/LICENSE" "$resources_dir/LICENSE"
mkdir -p "$resources_dir/ExampleLibrary"
cp -R "$repo_root/web/public/library/." "$resources_dir/ExampleLibrary/"
