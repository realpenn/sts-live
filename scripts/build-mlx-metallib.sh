#!/usr/bin/env bash
set -euo pipefail

CONFIG="${1:-release}"
if [[ "$CONFIG" != "release" && "$CONFIG" != "debug" ]]; then
  printf 'usage: scripts/build-mlx-metallib.sh [debug|release]\n' >&2
  exit 2
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MLX_SWIFT_DIR="$ROOT/.build/checkouts/mlx-swift"
KERNELS_DIR="$MLX_SWIFT_DIR/Source/Cmlx/mlx/mlx/backend/metal/kernels"
MODULE_CACHE="${STS_MODULE_CACHE_DIR:-$ROOT/.build/module-cache}"

if [[ ! -d "$KERNELS_DIR" ]]; then
  printf 'error: MLX Metal kernels are missing; run swift build first\n' >&2
  exit 1
fi

cd "$ROOT"
mkdir -p "$MODULE_CACHE" "$MODULE_CACHE/metal"
SWIFT_ENV=(
  env
  CLANG_MODULE_CACHE_PATH="$MODULE_CACHE"
  SWIFTPM_MODULECACHE_OVERRIDE="$MODULE_CACHE"
)
"${SWIFT_ENV[@]}" swift build --disable-sandbox -c "$CONFIG" --product sts-model-bench
OUT_DIR="$("${SWIFT_ENV[@]}" swift build --disable-sandbox -c "$CONFIG" --show-bin-path)"
METAL_SRCS=()
while IFS= read -r source; do
  METAL_SRCS+=("$source")
done < <(find "$KERNELS_DIR" -type f -name '*.metal' ! -name '*_nax.metal' | LC_ALL=C sort)
if (( ${#METAL_SRCS[@]} == 0 )); then
  printf 'error: no Metal sources found under %s\n' "$KERNELS_DIR" >&2
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/mlx-metallib.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

METAL_FLAGS=(
  -x metal
  -Wall
  -Wextra
  -fno-fast-math
  "-fmodules-cache-path=$MODULE_CACHE/metal"
  -Wno-c++17-extensions
  -Wno-c++20-extensions
)

printf 'Compiling %s MLX Metal sources...\n' "${#METAL_SRCS[@]}"
AIR_FILES=()
for SRC in "${METAL_SRCS[@]}"; do
  REL="${SRC#"$KERNELS_DIR"/}"
  KEY="$(printf '%s' "$REL" | shasum -a 256 | awk '{print $1}' | cut -c1-16)"
  OUT_AIR="$TMP/$KEY.air"
  xcrun -sdk macosx metal "${METAL_FLAGS[@]}" -c "$SRC" \
    -I"$KERNELS_DIR" -I"$MLX_SWIFT_DIR/Source/Cmlx/mlx" -o "$OUT_AIR"
  AIR_FILES+=("$OUT_AIR")
done

OUT_METALLIB="$OUT_DIR/mlx.metallib"
xcrun -sdk macosx metallib "${AIR_FILES[@]}" -o "$OUT_METALLIB"
printf 'Wrote %s\n' "$OUT_METALLIB"
