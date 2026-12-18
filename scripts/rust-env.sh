# Prefer the active rustup toolchain over a separate system Rust installation.
if command -v rustup >/dev/null 2>&1; then
  RUSTC_PATH=$(rustup which rustc 2>/dev/null || true)
  if [ -n "$RUSTC_PATH" ]; then
    PATH="$(dirname "$RUSTC_PATH"):$PATH"
    export PATH
  fi
fi
