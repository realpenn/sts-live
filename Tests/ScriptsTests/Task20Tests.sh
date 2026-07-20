#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sts-live-task20.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

mkdir -p "$TMP/missing-bin" "$TMP/present-bin"
cat >"$TMP/missing-bin/security" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${STS_SECURITY_CALL_LOG:?}"
exit 44
EOF
cat >"$TMP/present-bin/security" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${STS_SECURITY_CALL_LOG:?}"
exit 0
EOF
chmod +x "$TMP/missing-bin/security" "$TMP/present-bin/security"

missing_report="$TMP/missing.json"
STS_SECURITY_CALL_LOG="$TMP/missing-security.log" \
  PATH="$TMP/missing-bin:/usr/bin:/bin" \
  GEMINI_API_KEY='must-not-be-considered' \
  "$ROOT/scripts/run-acceptance.sh" \
    --mode real-api-smoke \
    --minutes 3 \
    --report "$missing_report"

python3 - "$missing_report" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["mode"] == "real-api-smoke"
assert report["status"] == "NOT_RUN_MISSING_USER_CREDENTIAL"
assert report["credential_source"] == "macOS Keychain only"
assert "must-not-be-considered" not in json.dumps(report)
PY

grep -Fq 'find-generic-password -s sts-live.gemini -a api-key' \
  "$TMP/missing-security.log" || fail "script queried the wrong Keychain item"
if grep -Eq '(^|[[:space:]])-w($|[[:space:]])' "$TMP/missing-security.log"; then
  fail "script read the Keychain secret while checking availability"
fi

cost_report="$TMP/cost.json"
if STS_SECURITY_CALL_LOG="$TMP/present-security.log" \
  PATH="$TMP/present-bin:/usr/bin:/bin" \
  "$ROOT/scripts/run-acceptance.sh" \
    --mode real-api-long \
    --duration 90m \
    --require-cost-confirmation \
    --report "$cost_report" </dev/null
then
  fail "noninteractive real API long run bypassed cost confirmation"
fi

python3 - "$cost_report" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["mode"] == "real-api-long"
assert report["status"] == "NOT_RUN_COST_NOT_CONFIRMED"
assert report["cost_confirmation"] is False
PY

if "$ROOT/scripts/run-acceptance.sh" --mode unknown >"$TMP/unknown.out" 2>&1; then
  fail "unknown acceptance mode was accepted"
fi

mkdir -p "$TMP/build-bin" "$TMP/metallib-bin"
cat >"$TMP/build-bin/swift" <<'EOF'
#!/usr/bin/env bash
[[ -n "${CLANG_MODULE_CACHE_PATH:-}" ]] || exit 55
[[ -n "${SWIFTPM_MODULECACHE_OVERRIDE:-}" ]] || exit 56
printf '%s\n' "$CLANG_MODULE_CACHE_PATH" >"${STS_SWIFT_ENV_LOG:?}"
if [[ " $* " == *' --show-bin-path '* ]]; then
  printf '%s\n' "${STS_FAKE_BIN_OUT:?}"
fi
EOF
cat >"$TMP/build-bin/xcrun" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *' metal '* ]] \
  && [[ " $* " != *" -fmodules-cache-path=${STS_EXPECTED_METAL_CACHE:?} "* ]]
then
  exit 58
fi
output=''
while [[ $# -gt 0 ]]; do
  if [[ "$1" == '-o' ]]; then
    output="$2"
    shift 2
  else
    shift
  fi
done
[[ -n "$output" ]] || exit 57
mkdir -p "$(dirname "$output")"
: >"$output"
EOF
chmod +x "$TMP/build-bin/swift" "$TMP/build-bin/xcrun"
if ! STS_SWIFT_ENV_LOG="$TMP/swift-env.log" \
  STS_FAKE_BIN_OUT="$TMP/metallib-bin" \
  STS_EXPECTED_METAL_CACHE="$ROOT/.build/module-cache/metal" \
  PATH="$TMP/build-bin:/usr/bin:/bin" \
  "$ROOT/scripts/build-mlx-metallib.sh" debug \
  >"$TMP/metallib.out" 2>&1
then
  fail "MLX build did not isolate the Swift module cache"
fi
grep -Fq "$ROOT/.build/module-cache" "$TMP/swift-env.log" || \
  fail "MLX build used an unexpected Swift module cache"
[[ -f "$TMP/metallib-bin/mlx.metallib" ]] || \
  fail "MLX build did not emit the requested metallib"

mkdir -p "$TMP/report-work"
cat >"$TMP/report-manifest.json" <<'EOF'
{
  "offline_acceptance": {
    "timeline": {"ordinary_dialogue_start_error_milliseconds": 100},
    "long_session": {
      "virtual_minutes": 90,
      "minimum_rotations": 9,
      "sequence_integrity": true,
      "generation_isolation": true
    },
    "cache": {"gemini_requests_on_revisit": 0}
  }
}
EOF
cat >"$TMP/report-separator.json" <<'EOF'
{
  "accepted": true,
  "selected_separator": "selected",
  "candidates": [{
    "identifier": "selected",
    "qualification": {"realtime_factor": 0.25}
  }]
}
EOF
cat >"$TMP/report-router.json" <<'EOF'
{"accepted": true, "qualification": {"realtime_factor": 0.05}}
EOF
cat >"$TMP/report-work/first.time" <<'EOF'
       3221225472  maximum resident set size
       5368709120  peak memory footprint
EOF
cat >"$TMP/report-work/second.time" <<'EOF'
       2147483648  maximum resident set size
       7516192768  peak memory footprint
EOF
python3 "$ROOT/scripts/compose-acceptance-report.py" \
  --manifest "$TMP/report-manifest.json" \
  --separator "$TMP/report-separator.json" \
  --router "$TMP/report-router.json" \
  --work "$TMP/report-work" \
  --output "$TMP/composed-report.json"
python3 - "$TMP/composed-report.json" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["status"] == "PASS"
assert report["metrics"]["stable_working_set_upper_bound_bytes"] == 3 * 1024**3
assert report["metrics"]["peak_working_set_bytes"] == 7 * 1024**3
assert report["checks"]["stable_working_set_below_4gb"] is True
assert report["checks"]["peak_working_set_at_most_8gb"] is True
PY

[[ -f "$ROOT/Sources/STSRealAPIAcceptance/main.swift" ]] || \
  fail "built-in real API acceptance runner source is missing"
grep -Fq '.executable(name: "sts-real-api-acceptance"' "$ROOT/Package.swift" || \
  fail "built-in real API acceptance runner product is missing"

printf 'Task 20 script tests passed\n'
