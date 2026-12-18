#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. ./scripts/rust-env.sh
if [ -x .tools/bin/wasm-pack ]; then
  PACK=.tools/bin/wasm-pack
else
  PACK=wasm-pack
fi
"$PACK" build crates/core --release --target web --out-dir ../../web/pkg --out-name tavu_core
