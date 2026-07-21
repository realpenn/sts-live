#!/usr/bin/env bash
set -euo pipefail

if [[ $# -eq 0 ]]; then
  set -- .
fi

command -v rg >/dev/null 2>&1 || {
  printf 'error: ripgrep (rg) is required\n' >&2
  exit 2
}

patterns=(
  'AIza[0-9A-Za-z_-]{20,}'
  'Authorization:[[:space:]]*(Token|Bearer)[[:space:]]+[A-Za-z0-9._~+/-]{16,}'
  'x-goog-api-key:[[:space:]]*[A-Za-z0-9_-]{16,}'
  'ephemeral[_-]?token[[:space:]]*[:=][[:space:]]*[A-Za-z0-9._~+/-]{16,}'
  '-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----'
)

MATCHES="$(mktemp "${TMPDIR:-/tmp}/sts-live-security-scan.XXXXXX")"
trap 'rm -f "$MATCHES"' EXIT

scan_pattern() {
  local pattern="$1"
  shift
  local output
  local status
  if output="$(rg -I --files-with-matches --hidden --no-ignore \
      --glob '!.git/**' \
      --glob '!.build/**' \
      --glob '!**/.superpowers/**' \
      --glob '!**/.omo/**' \
      --glob '!node_modules/**' \
      --glob '!.env' \
      --glob '!*.caf' \
      --glob '!*.flac' \
      --glob '!*.mkv' \
      --glob '!*.onnx' \
      --glob '!*.safetensors' \
      --glob '!*.h5' \
      --glob '!*.bin' \
      --glob '!*.mlmodel' \
      -e "$pattern" -- "$@" 2>/dev/null)"; then
    [[ -z "$output" ]] || printf '%s\n' "$output" >>"$MATCHES"
  else
    status=$?
    [[ $status -eq 1 ]] || return "$status"
  fi
}

for pattern in "${patterns[@]}"; do
  scan_pattern "$pattern" "$@"
done

if [[ -s "$MATCHES" ]]; then
  printf 'credential-like material found in:\n' >&2
  sort -u "$MATCHES" | sed 's/^/  /' >&2
  exit 1
fi

printf 'Security scan passed: no credential-like material found\n'
