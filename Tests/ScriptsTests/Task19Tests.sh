#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sts-live-task19.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

git -C "$ROOT" check-ignore -q .env || fail "root .env is not ignored"
if git -C "$ROOT" ls-files --error-unmatch .env >/dev/null 2>&1; then
  fail "root .env must not be tracked"
fi

grep -Eq 'brew install .*ripgrep' "$ROOT/.github/workflows/ci.yml" || \
  fail "packaging CI does not install ripgrep required by security-scan.sh"

dry_run="$({
  HOME="$TMP/home" "$ROOT/scripts/install-local.sh" --dry-run
} 2>&1)"
data_root="$TMP/home/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live"

grep -Fq "$data_root/bin/sts-live-sidecar" <<<"$dry_run" || fail "missing sidecar path"
grep -Fq "$data_root/models" <<<"$dry_run" || fail "missing models path"
grep -Fq "$data_root/run" <<<"$dry_run" || fail "missing run path"
grep -Fq "$ROOT/plugin" <<<"$dry_run" || fail "missing plugin development link"
if grep -Eiq 'LaunchAgents|launchctl|Login Item|curl|wget' <<<"$dry_run"; then
  fail "dry run includes a forbidden install mechanism"
fi

credential_fixture="$(printf '%s%s' 'AIza' '1234567890abcdefghijklmnop')"
mkdir -p \
  "$TMP/scan-safe/.superpowers/sdd" \
  "$TMP/scan-safe/.omo/evidence" \
  "$TMP/scan-secret"
printf 'ordinary diagnostic line\n' >"$TMP/scan-safe/app.log"
printf '%s\n' "$credential_fixture" >"$TMP/scan-safe/.env"
printf '%s\n' "$credential_fixture" >"$TMP/scan-safe/.superpowers/sdd/review.diff"
printf '%s\n' "$credential_fixture" >"$TMP/scan-safe/.omo/evidence/review.md"
"$ROOT/scripts/security-scan.sh" "$TMP/scan-safe"

printf '%s\n' "$credential_fixture" >"$TMP/scan-secret/leak.log"
if "$ROOT/scripts/security-scan.sh" "$TMP/scan-secret" >"$TMP/scan.out" 2>&1; then
  fail "injected credential was not rejected"
fi
grep -Fq 'leak.log' "$TMP/scan.out" || fail "scanner did not identify the affected file"
if grep -Fq "$credential_fixture" "$TMP/scan.out"; then
  fail "scanner echoed credential contents"
fi

# shellcheck source=scripts/release-common.sh
# shellcheck disable=SC1091
source "$ROOT/scripts/release-common.sh"
mkdir -p "$TMP/plugin-root"
ln -s "$ROOT/plugin" "$TMP/plugin-root/plugin.iinaplugin-dev"
cat >"$TMP/fail-if-called" <<'EOF'
#!/usr/bin/env bash
exit 9
EOF
chmod +x "$TMP/fail-if-called"
sts_link_development_plugin \
  "$TMP/fail-if-called" \
  "$ROOT/plugin" \
  "$TMP/plugin-root"

model_root="$TMP/models"
mkdir -p \
  "$model_root/separator" \
  "$model_root/vad" \
  "$model_root/router/YAMNet.mlpackage"
printf 'separator\n' >"$model_root/separator/weights.dat"
printf 'vad\n' >"$model_root/vad/model.dat"
printf 'router source\n' >"$model_root/router/source.dat"
printf 'converted runtime\n' >"$model_root/router/YAMNet.mlpackage/model.dat"
separator_sha="$(shasum -a 256 "$model_root/separator/weights.dat" | awk '{print $1}')"
vad_sha="$(shasum -a 256 "$model_root/vad/model.dat" | awk '{print $1}')"
router_sha="$(shasum -a 256 "$model_root/router/source.dat" | awk '{print $1}')"
runtime_sha="$(python3 -c '
import hashlib, pathlib, sys
root = pathlib.Path(sys.argv[1])
value = hashlib.sha256()
for path in sorted(item for item in root.rglob("*") if item.is_file()):
    value.update(str(path.relative_to(root)).encode("utf-8"))
    value.update(b"\0")
    value.update(hashlib.sha256(path.read_bytes()).digest())
print(value.hexdigest())
' "$model_root/router/YAMNet.mlpackage")"
cat >"$TMP/model-manifest.json" <<EOF
{
  "selected_separator": "separator",
  "candidates": [{
    "identifier": "separator",
    "status": "ready",
    "artifacts": [{"filename": "weights.dat", "sha256": "$separator_sha"}]
  }],
  "vad": {
    "identifier": "vad",
    "artifacts": [{"filename": "model.dat", "sha256": "$vad_sha"}]
  },
  "router": {
    "identifier": "router",
    "artifacts": [{"filename": "source.dat", "sha256": "$router_sha"}],
    "conversion": {
      "output": "YAMNet.mlpackage",
      "output_sha256": "$runtime_sha"
    }
  }
}
EOF
sts_stage_models "$TMP/model-manifest.json" "$model_root" "$TMP/staged-models"
printf 'tampered\n' >>"$model_root/router/YAMNet.mlpackage/model.dat"
if sts_stage_models \
    "$TMP/model-manifest.json" \
    "$model_root" \
    "$TMP/staged-tampered" \
    >"$TMP/model-scan.out" 2>&1
then
  fail "tampered converted runtime was not rejected"
fi

printf 'Task 19 script tests passed\n'
