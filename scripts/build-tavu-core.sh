#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
if command -v rustup >/dev/null 2>&1; then
  compiler="$(rustup which rustc 2>/dev/null || true)"
  if [[ -n "$compiler" ]]; then export PATH="$(dirname "$compiler"):$PATH"; fi
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "Rust and Cargo are required to build the shared EPUB core." >&2
  exit 1
fi
arch="${TAVU_RUST_ARCH:-${ARCHS:-$(uname -m)}}"
case "$arch" in
  arm64|aarch64) target="aarch64-apple-darwin" ;;
  x86_64) target="x86_64-apple-darwin" ;;
  *) echo "Unsupported Rust architecture: $arch" >&2; exit 1 ;;
esac
if command -v rustup >/dev/null 2>&1 && ! rustup target list --installed | grep -qx "$target"; then
  rustup target add "$target"
fi
export CARGO_TARGET_DIR="$root/target"
cargo build --manifest-path "$root/crates/core/Cargo.toml" --release --locked --lib --target "$target"
mkdir -p "$CARGO_TARGET_DIR/native"
library="$CARGO_TARGET_DIR/$target/release/libtavu_core.a"
destination="$CARGO_TARGET_DIR/native/libtavu_core.a"
if ! cmp -s "$library" "$destination"; then cp "$library" "$destination"; fi
