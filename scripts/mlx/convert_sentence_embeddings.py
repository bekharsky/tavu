#!/usr/bin/env python3
"""Store a Hugging Face sentence encoder as MLX-friendly float16 safetensors."""

from pathlib import Path
import sys

import numpy as np
from safetensors.numpy import load_file, save_file


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: convert_sentence_embeddings.py INPUT OUTPUT")

    source = Path(sys.argv[1]).resolve()
    destination = Path(sys.argv[2]).resolve()
    destination.parent.mkdir(parents=True, exist_ok=True)

    tensors = load_file(source)
    converted = {
        name: value.astype(np.float16) if np.issubdtype(value.dtype, np.floating) else value
        for name, value in tensors.items()
    }
    save_file(converted, destination)
    print(destination)


if __name__ == "__main__":
    main()
