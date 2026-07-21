#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_ROOT="${STS_IINA_DATA_ROOT:-$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live}"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

[[ $# -le 1 ]] || die "usage: scripts/configure-api-key.sh [--project]"
[[ $# -eq 0 || "$1" == "--project" ]] || \
  die "usage: scripts/configure-api-key.sh [--project]"

target="$DATA_ROOT/.env"
if [[ "${1:-}" == "--project" ]]; then target="$ROOT/.env"; fi
directory="$(dirname "$target")"
mkdir -p "$directory"
chmod 700 "$directory"
printf 'Gemini API Key: ' >&2
IFS= read -r -s api_key
printf '\n' >&2
[[ -n "$api_key" && "$api_key" != *$'\n'* ]] || \
  die "API key cannot be empty or multiline"
[[ "$api_key" =~ ^[A-Za-z0-9._-]+$ ]] || {
  api_key=''
  die "API key must use only ASCII letters, digits, '-', '.', or '_'"
}
if [[ ! -t 0 ]]; then
  trailing_input=''
  if IFS= read -r -s trailing_input || [[ -n "$trailing_input" ]]; then
    api_key=''
    trailing_input=''
    die "API key cannot be empty or multiline"
  fi
fi
umask 077
temporary="$(mktemp "$directory/.env.XXXXXX")"
trap 'rm -f "$temporary"' EXIT
printf 'GEMINI_API_KEY=%s\n' "$api_key" >"$temporary"
chmod 600 "$temporary"
mv -f "$temporary" "$target"
api_key=''
trap - EXIT
printf 'Gemini API Key saved to %s\n' "$target"
