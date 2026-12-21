#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
mlx_checkout="$repo_root/apps/macos/.build/checkouts/mlx-swift"
metal_root="$mlx_checkout/Source/Cmlx/mlx-generated/metal"
output="${1:-$repo_root/data/macos/mlx/default.metallib}"
air_root="$(mktemp -d)"
trap 'rm -rf "$air_root"' EXIT

if [[ ! -d "$metal_root" ]]; then
  printf 'Build the macOS Swift package once before compiling MLX shaders.\n' >&2
  exit 1
fi
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  printf 'Installing the Xcode Metal Toolchain…\n'
  xcodebuild -downloadComponent MetalToolchain
fi

mkdir -p "$(dirname "$output")"
find "$metal_root" -name '*.metal' -type f | sort | while IFS= read -r source; do
  relative="${source#$metal_root/}"
  air="$air_root/${relative//\//_}"
  air="${air%.metal}.air"
  xcrun -sdk macosx metal -c -I "$metal_root" "$source" -o "$air"
done
xcrun -sdk macosx metallib "$air_root"/*.air -o "$output"
printf '%s\n' "$output"
