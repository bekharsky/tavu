#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
package_dir="$repo_root/apps/macos"
model_dir="$repo_root/data/macos/models/paraphrase-multilingual-MiniLM-L12-v2"
output="${1:-$repo_root/dist/macos/ThirdPartyNotices.txt}"

if [[ -n "${TAVU_SWIFTPM_CHECKOUTS:-}" ]]; then
  checkout_candidates=("$TAVU_SWIFTPM_CHECKOUTS")
else
  checkout_candidates=("$package_dir/.build/checkouts")
  if [[ "${BUILD_ROOT:-}" == */Build/* ]]; then
    checkout_candidates+=("${BUILD_ROOT%%/Build/*}/SourcePackages/checkouts")
  fi
fi
checkouts=""
for candidate in "${checkout_candidates[@]}"; do
  if [[ -d "$candidate/mlx-swift" ]]; then
    checkouts="$candidate"
    break
  fi
done

if [[ ! -d "$checkouts" || ! -s "$model_dir/README.md" ]]; then
  printf 'Resolve Swift packages and fetch the bundled model before generating notices.\n' >&2
  exit 1
fi

mkdir -p "$(dirname "$output")"
{
  printf 'TAVU THIRD-PARTY NOTICES\n\n'
  printf 'paraphrase-multilingual-MiniLM-L12-v2\n'
  printf 'Source: https://huggingface.co/sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2\n'
  printf 'Revision: e8f8c211226b894fcb81acc59f3b34ba3efd5f42\n'
  printf 'License: Apache License 2.0\n\n'
  # The model card declares Apache-2.0. MLX carries the canonical license text.
  cat "$checkouts/mlx-swift/LICENSE"

  while IFS= read -r checkout; do
    name="$(basename "$checkout")"
    license="$(find "$checkout" -maxdepth 1 -type f \( -iname 'LICENSE' -o -iname 'LICENSE.*' \) | sort | head -1)"
    [[ -n "$license" ]] || continue
    revision="$(git -C "$checkout" rev-parse HEAD)"
    # SwiftPM checkout origins can point to the developer's local cache.
    remote="$(python3 - "$package_dir/Package.resolved" "$name" "$revision" <<'PYTHON'
import json, sys

lockfile, name, revision = sys.argv[1:]
with open(lockfile, encoding="utf-8") as source:
    pins = json.load(source)["pins"]
for pin in pins:
    if pin["identity"] == name.lower() and pin["state"]["revision"] == revision:
        print(pin["location"])
        break
else:
    sys.exit(f"Missing package source for {name} at {revision}")
PYTHON
)"
    printf '\n\n========================================================================\n'
    printf '%s\nSource: %s\nRevision: %s\n\n' "$name" "$remote" "$revision"
    cat "$license"
    while IFS= read -r notice; do
      printf '\n\nNOTICE\n\n'
      cat "$notice"
    done < <(find "$checkout" -maxdepth 1 -type f -iname 'NOTICE*' | sort)
  done < <(find "$checkouts" -mindepth 1 -maxdepth 1 -type d | sort)
} > "$output"

printf '%s\n' "$output"
