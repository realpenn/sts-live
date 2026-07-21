#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/release-common.sh
# shellcheck disable=SC1091
source "$ROOT/scripts/release-common.sh"

DRY_RUN=false
MODELS_DIR="${STS_MODELS_DIR:-$ROOT/.artifacts/models}"
MODEL_MANIFEST="${STS_MODEL_MANIFEST:-$ROOT/Models/manifest.json}"
DATA_ROOT="${STS_IINA_DATA_ROOT:-$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live}"
PLUGIN_ROOT="${STS_IINA_PLUGIN_ROOT:-$HOME/Library/Application Support/com.colliderli.iina/plugins}"

usage() {
  cat <<'EOF'
Usage: scripts/install-local.sh [--dry-run] [--models-dir PATH]

Builds the release sidecar and plugin, verifies local models, installs only in
the IINA plugin @data directory, and links the development plugin. It never
installs a launch agent or downloads a runtime executable.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --models-dir)
      [[ $# -ge 2 ]] || sts_die "--models-dir requires a path"
      MODELS_DIR="$2"
      shift 2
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

if [[ "$DRY_RUN" == true ]]; then
  printf 'DRY_RUN install %s\n' "$DATA_ROOT/bin/sts-live-sidecar"
  printf 'DRY_RUN install %s\n' "$DATA_ROOT/models"
  printf 'DRY_RUN ensure  %s\n' "$DATA_ROOT/run"
  printf 'DRY_RUN link    %s\n' "$ROOT/plugin"
  exit 0
fi

[[ -n "$DATA_ROOT" && "$DATA_ROOT" != / && "$DATA_ROOT" != "$HOME" ]] || \
  sts_die "unsafe IINA data root: $DATA_ROOT"

IINA_PLUGIN_CLI="$(sts_iina_plugin_cli)" || sts_die "IINA 1.4.4 plugin CLI was not found"

sts_swift_release_build "$ROOT"
npm --prefix "$ROOT/plugin" ci
npm --prefix "$ROOT/plugin" run typecheck
npm --prefix "$ROOT/plugin" run build

BINARY="$(sts_release_binary "$ROOT")" || sts_die "release sidecar was not produced"
mkdir -p "$DATA_ROOT/bin" "$DATA_ROOT/run"
chmod 700 "$DATA_ROOT" "$DATA_ROOT/bin" "$DATA_ROOT/run"

STAGING="$(mktemp -d "$DATA_ROOT/.install.XXXXXX")"
BACKUP="$DATA_ROOT/.models.previous.$$"
cleanup() {
  rm -rf "$STAGING"
}
trap cleanup EXIT

cp "$BINARY" "$STAGING/sts-live-sidecar"
chmod 700 "$STAGING/sts-live-sidecar"
sts_stage_models "$MODEL_MANIFEST" "$MODELS_DIR" "$STAGING/models"
chmod -R go-rwx "$STAGING/models"

mv -f "$STAGING/sts-live-sidecar" "$DATA_ROOT/bin/sts-live-sidecar"
if [[ -e "$DATA_ROOT/models" ]]; then
  mv "$DATA_ROOT/models" "$BACKUP"
fi
if mv "$STAGING/models" "$DATA_ROOT/models"; then
  rm -rf "$BACKUP"
else
  [[ ! -e "$BACKUP" ]] || mv "$BACKUP" "$DATA_ROOT/models"
  sts_die "could not atomically install models"
fi
mkdir -p "$DATA_ROOT/run"
chmod 700 "$DATA_ROOT/models" "$DATA_ROOT/run"

sts_link_development_plugin "$IINA_PLUGIN_CLI" "$ROOT/plugin" "$PLUGIN_ROOT"
printf 'Installed sidecar and verified models under %s\n' "$DATA_ROOT"
printf 'Linked development plugin %s\n' "$ROOT/plugin"
