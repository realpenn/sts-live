#!/bin/zsh
set -euo pipefail

CONFIG="${1:-release}"
if [[ "$CONFIG" != "release" && "$CONFIG" != "debug" ]]; then
  print -u2 "usage: scripts/build-mlx-metallib.sh [debug|release]"
  exit 2
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MLX_SWIFT_DIR="$ROOT/.build/checkouts/mlx-swift"
KERNELS_DIR="$MLX_SWIFT_DIR/Source/Cmlx/mlx/mlx/backend/metal/kernels"

if [[ ! -d "$KERNELS_DIR" ]]; then
  print -u2 "error: MLX Metal kernels are missing; run swift build first"
  exit 1
fi

cd "$ROOT"
swift build -c "$CONFIG" --product sts-model-bench
OUT_DIR="$(cd "$ROOT" && swift build -c "$CONFIG" --show-bin-path)"
METAL_SRCS=("${(@f)$(find "$KERNELS_DIR" -type f -name '*.metal' ! -name '*_nax.metal' | LC_ALL=C sort)}")
if (( ${#METAL_SRCS[@]} == 0 )); then
  print -u2 "error: no Metal sources found under $KERNELS_DIR"
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/mlx-metallib.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

METAL_FLAGS=(
  -x metal
  -Wall
  -Wextra
  -fno-fast-math
  -Wno-c++17-extensions
  -Wno-c++20-extensions
)

print "Compiling ${#METAL_SRCS[@]} MLX Metal sources..."
AIR_FILES=()
for SRC in "${METAL_SRCS[@]}"; do
  REL="${SRC#$KERNELS_DIR/}"
  KEY="$(print -rn -- "$REL" | shasum -a 256 | awk '{print $1}' | cut -c1-16)"
  OUT_AIR="$TMP/$KEY.air"
  xcrun -sdk macosx metal "${METAL_FLAGS[@]}" -c "$SRC" \
    -I"$KERNELS_DIR" -I"$MLX_SWIFT_DIR/Source/Cmlx/mlx" -o "$OUT_AIR"
  AIR_FILES+=("$OUT_AIR")
done

OUT_METALLIB="$OUT_DIR/mlx.metallib"
xcrun -sdk macosx metallib "${AIR_FILES[@]}" -o "$OUT_METALLIB"
print "Wrote $OUT_METALLIB"
