#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/release-common.sh
# shellcheck disable=SC1091
source "$ROOT/scripts/release-common.sh"

MODELS_DIR="${STS_MODELS_DIR:-$ROOT/.artifacts/models}"
MODEL_MANIFEST="${STS_MODEL_MANIFEST:-$ROOT/Models/manifest.json}"
ARTIFACT_DIR="${STS_ARTIFACT_DIR:-$ROOT/.artifacts}"
SKIP_MODELS=false
SKIP_BUILD=false

usage() {
  cat <<'EOF'
Usage: scripts/package.sh [--models-dir PATH] [--artifact-dir PATH]
                          [--skip-models] [--skip-build]

Creates .artifacts/sts-live.iinaplgz plus release-data/bin and verified models.
--skip-models exists only for CI packaging-mechanics checks and is reported.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --models-dir)
      [[ $# -ge 2 ]] || sts_die "--models-dir requires a path"
      MODELS_DIR="$2"
      shift 2
      ;;
    --artifact-dir)
      [[ $# -ge 2 ]] || sts_die "--artifact-dir requires a path"
      ARTIFACT_DIR="$2"
      shift 2
      ;;
    --skip-models)
      SKIP_MODELS=true
      shift
      ;;
    --skip-build)
      SKIP_BUILD=true
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      sts_die "unknown argument: $1"
      ;;
  esac
done

[[ -n "$ARTIFACT_DIR" && "$ARTIFACT_DIR" != / ]] || \
  sts_die "unsafe artifact directory: $ARTIFACT_DIR"

IINA_PLUGIN_CLI="$(sts_iina_plugin_cli)" || sts_die "IINA 1.4.4 plugin CLI was not found"

if [[ "$SKIP_BUILD" == false ]]; then
  sts_swift_release_build "$ROOT"
  npm --prefix "$ROOT/plugin" ci
  npm --prefix "$ROOT/plugin" run typecheck
  npm --prefix "$ROOT/plugin" run build
fi

BINARY="$(sts_release_binary "$ROOT")" || sts_die "release sidecar was not produced"
[[ -f "$ROOT/plugin/dist/main.js" ]] || sts_die "plugin/dist/main.js was not produced"

mkdir -p "$ARTIFACT_DIR"
STAGING="$(mktemp -d "$ARTIFACT_DIR/.package.XXXXXX")"
cleanup() {
  rm -rf "$STAGING"
}
trap cleanup EXIT

PLUGIN_STAGE="$STAGING/com.realpenn.sts-live.iinaplugin"
DATA_STAGE="$STAGING/release-data"
mkdir -p "$PLUGIN_STAGE/dist" "$DATA_STAGE/bin"
cp "$ROOT/plugin/Info.json" "$ROOT/plugin/preferences.html" "$PLUGIN_STAGE/"
cp "$ROOT/plugin/dist/main.js" "$PLUGIN_STAGE/dist/main.js"
cp "$BINARY" "$DATA_STAGE/bin/sts-live-sidecar"
chmod 700 "$DATA_STAGE/bin/sts-live-sidecar"

if [[ "$SKIP_MODELS" == true ]]; then
  printf 'MODEL_STATUS=SKIPPED_FOR_CI_PACKAGING_CHECK\n' >"$DATA_STAGE/MODELS_SKIPPED.txt"
else
  sts_stage_models "$MODEL_MANIFEST" "$MODELS_DIR" "$DATA_STAGE/models"
  chmod -R go-rwx "$DATA_STAGE/models"
fi

# IINA 1.4.4 resolves the pack argument relative to the current directory;
# passing an absolute directory reports a misleading package-content error.
(
  cd "$STAGING"
  "$IINA_PLUGIN_CLI" pack "$(basename "$PLUGIN_STAGE")"
)
ARCHIVE="$(find "$STAGING" -maxdepth 1 -type f -name '*.iinaplgz' -print -quit)"
[[ -n "$ARCHIVE" ]] || sts_die "IINA plugin CLI did not produce an archive"

rm -rf "$ARTIFACT_DIR/release-data"
mv "$DATA_STAGE" "$ARTIFACT_DIR/release-data"
mv -f "$ARCHIVE" "$ARTIFACT_DIR/sts-live.iinaplgz"

printf 'Created %s\n' "$ARTIFACT_DIR/sts-live.iinaplgz"
printf 'Created %s\n' "$ARTIFACT_DIR/release-data"
