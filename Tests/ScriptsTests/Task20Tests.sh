#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sts-live-task20.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

api_key_fixture='task-3-secret-fixture'
configure_data_root="$TMP/configure-data"
configure_output="$TMP/configure.out"
printf '%s\n' "$api_key_fixture" | \
  STS_IINA_DATA_ROOT="$configure_data_root" \
  "$ROOT/scripts/configure-api-key.sh" >"$configure_output" 2>&1
if grep -Fq "$api_key_fixture" "$configure_output"; then
  fail "configure-api-key echoed the API key"
fi
grep -Fxq "GEMINI_API_KEY=$api_key_fixture" "$configure_data_root/.env" || \
  fail "configure-api-key did not persist the API key"
[[ "$(stat -f '%Lp' "$configure_data_root/.env")" == '600' ]] || \
  fail "configure-api-key did not set dotenv permissions to 0600"

multiline_first_fixture='task-3-multiline-first-fixture'
multiline_second_fixture='task-3-multiline-second-fixture'
multiline_output="$TMP/configure-multiline.out"
if printf '%s\n%s\n' "$multiline_first_fixture" "$multiline_second_fixture" | \
  STS_IINA_DATA_ROOT="$configure_data_root" \
  "$ROOT/scripts/configure-api-key.sh" >"$multiline_output" 2>&1
then
  fail "configure-api-key accepted multiline stdin"
fi
grep -Fxq "GEMINI_API_KEY=$api_key_fixture" "$configure_data_root/.env" || \
  fail "configure-api-key changed dotenv after rejecting multiline stdin"
if grep -Fq "$multiline_first_fixture" "$multiline_output" \
  || grep -Fq "$multiline_second_fixture" "$multiline_output"
then
  fail "configure-api-key echoed multiline API key input"
fi

project_root="$TMP/project-copy"
mkdir -p "$project_root/scripts"
cp "$ROOT/scripts/configure-api-key.sh" "$project_root/scripts/configure-api-key.sh"
printf '%s\n' "$api_key_fixture" | \
  "$project_root/scripts/configure-api-key.sh" --project \
  >"$TMP/configure-project.out" 2>&1
grep -Fxq "GEMINI_API_KEY=$api_key_fixture" "$project_root/.env" || \
  fail "configure-api-key --project did not write the copied project root"
if grep -Fq "$api_key_fixture" "$TMP/configure-project.out"; then
  fail "configure-api-key --project echoed the API key"
fi

if printf '\n' | STS_IINA_DATA_ROOT="$TMP/configure-empty" \
  "$ROOT/scripts/configure-api-key.sh" >"$TMP/configure-empty.out" 2>&1
then
  fail "configure-api-key accepted an empty API key"
fi
[[ ! -e "$TMP/configure-empty/.env" ]] || \
  fail "configure-api-key wrote dotenv after rejecting an empty API key"

for invalid_api_key in 'contains space' 'contains/slash' 'contains:colon'; do
  invalid_root="$TMP/configure-invalid-${invalid_api_key//[^A-Za-z]/-}"
  invalid_output="$invalid_root.out"
  if printf '%s\n' "$invalid_api_key" | STS_IINA_DATA_ROOT="$invalid_root" \
    "$ROOT/scripts/configure-api-key.sh" >"$invalid_output" 2>&1
  then
    fail "configure-api-key accepted a value rejected by DotEnvCredentialStore"
  fi
  [[ ! -e "$invalid_root/.env" ]] || \
    fail "configure-api-key wrote dotenv after rejecting literal grammar"
  if grep -Fq "$invalid_api_key" "$invalid_output"; then
    fail "configure-api-key echoed an invalid credential"
  fi
done

export STS_IINA_DATA_ROOT="$TMP/plugin-data"
mkdir -p "$STS_IINA_DATA_ROOT"
chmod 700 "$STS_IINA_DATA_ROOT"
acceptance_root="$TMP/acceptance-root"
mkdir -p "$acceptance_root/scripts"
cp "$ROOT/scripts/run-acceptance.sh" "$acceptance_root/scripts/run-acceptance.sh"
acceptance_script="$acceptance_root/scripts/run-acceptance.sh"

missing_report="$TMP/missing.json"
GEMINI_API_KEY='must-not-be-considered' \
  "$acceptance_script" \
    --mode real-api-smoke \
    --minutes 3 \
    --report "$missing_report"

python3 - "$missing_report" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["mode"] == "real-api-smoke"
assert report["status"] == "NOT_RUN_MISSING_USER_CREDENTIAL"
assert report["credential_source"] == "fixed dotenv file"
assert "must-not-be-considered" not in json.dumps(report)
PY

acceptance_api_key_fixture='task-4-secret-fixture'
printf 'GEMINI_API_KEY=%s\n' "$acceptance_api_key_fixture" \
  >"$STS_IINA_DATA_ROOT/.env"
chmod 600 "$STS_IINA_DATA_ROOT/.env"
printf 'GEMINI_API_KEY=%s\n' "$acceptance_api_key_fixture" \
  >"$acceptance_root/.env"
chmod 600 "$acceptance_root/.env"

mkdir -p "$acceptance_root/.build/release"
cat >"$acceptance_root/.build/release/sts-real-api-acceptance" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${STS_RUNNER_ARGS_LOG:?}"
exit 97
EOF
chmod +x "$acceptance_root/.build/release/sts-real-api-acceptance"

no_flag_report="$TMP/no-cost-flag.json"
no_flag_output="$TMP/no-cost-flag.out"
no_flag_runner_args="$TMP/no-cost-flag-runner-args.log"
if STS_RUNNER_ARGS_LOG="$no_flag_runner_args" \
  "$acceptance_script" \
    --mode real-api-long \
    --duration 90m \
    --report "$no_flag_report" >"$no_flag_output" 2>&1
then
  fail "real API long run without cost flag unexpectedly passed"
fi
python3 - "$no_flag_report" "$acceptance_api_key_fixture" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["mode"] == "real-api-long"
assert report["status"] == "NOT_RUN_COST_NOT_CONFIRMED"
assert report["cost_confirmation"] is False
assert report["credential_source"] == "fixed dotenv file"
assert sys.argv[2] not in json.dumps(report)
PY
[[ ! -e "$no_flag_runner_args" ]] || \
  fail "real API runner started without cost confirmation"
if grep -Fq "$acceptance_api_key_fixture" "$no_flag_output"; then
  fail "cost confirmation failure exposed the credential fixture"
fi

cost_report="$TMP/cost.json"
if "$acceptance_script" \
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
assert report["credential_source"] == "fixed dotenv file"
PY

failure_root="$TMP/failure-root"
mkdir -p \
  "$failure_root/scripts" \
  "$failure_root/.build/release" \
  "$failure_root/fake-bin"
cp "$ROOT/scripts/run-acceptance.sh" "$failure_root/scripts/run-acceptance.sh"
cat >"$failure_root/scripts/security-scan.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$failure_root/fake-bin/ffmpeg" <<'EOF'
#!/usr/bin/env bash
output="${!#}"
printf '\0\0' >"$output"
EOF
cat >"$failure_root/.build/release/sts-real-api-acceptance" <<'EOF'
#!/usr/bin/env bash
report=''
printf '%s\n' "$@" >"${STS_RUNNER_ARGS_LOG:?}"
while [[ $# -gt 0 ]]; do
  if [[ "$1" == '--report' ]]; then
    report="$2"
    break
  fi
  shift
done
if [[ "${STS_FAKE_RUNNER_SKIP_REPORT:-0}" == '1' ]]; then
  printf '%s\n' \
    '1048576 maximum resident set size' \
    '2097152 peak memory footprint' >&2
  exit 1
fi
cat >"$report" <<'JSON'
{
  "status": "FAIL",
  "checks": {
    "model_valid": true,
    "translation_direction_valid": true,
    "input_pcm_16000_mono_s16le": true,
    "output_pcm_24000_mono_s16le": true,
    "ephemeral_token_valid": true,
    "transcription_received": true,
    "recovery_connection_valid": true,
    "sequence_integrity": true,
    "source_binding_valid": false,
    "generation_isolation": true,
    "no_translation_faults": true
  },
  "metrics": {"completed_response_count": 0}
}
JSON
printf '%s\n' \
  '1048576 maximum resident set size' \
  '2097152 peak memory footprint' >&2
exit 1
EOF
chmod +x \
  "$failure_root/scripts/run-acceptance.sh" \
  "$failure_root/scripts/security-scan.sh" \
  "$failure_root/fake-bin/ffmpeg" \
  "$failure_root/.build/release/sts-real-api-acceptance"
: >"$failure_root/media.mkv"
failure_report="$failure_root/outer.json"
if STS_RUNNER_ARGS_LOG="$TMP/failure-runner-args.log" \
  STS_REAL_API_SMOKE_MEDIA="$failure_root/media.mkv" \
  PATH="$failure_root/fake-bin:/usr/bin:/bin" \
  "$failure_root/scripts/run-acceptance.sh" \
    --mode real-api-smoke \
    --minutes 3 \
    --report "$failure_report"
then
  fail "failed strict runner unexpectedly passed"
fi
python3 - "$failure_report" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["status"] == "FAIL"
assert report["checks"]["source_binding_valid"] is False
assert report["metrics"]["completed_response_count"] == 0
PY
python3 - \
  "$TMP/failure-runner-args.log" \
  "$STS_IINA_DATA_ROOT/.env" \
  "$acceptance_api_key_fixture" <<'PY'
import pathlib
import sys

arguments = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
credential_index = arguments.index("--credentials-file")
assert pathlib.Path(arguments[credential_index + 1]).resolve() == pathlib.Path(
    sys.argv[2]
).resolve(), arguments
assert all(sys.argv[3] not in argument for argument in arguments), arguments
PY

project_acceptance_fixture='task-4-project-secret-fixture'
printf 'GEMINI_API_KEY=%s\n' "$project_acceptance_fixture" \
  >"$failure_root/.env"
chmod 600 "$failure_root/.env"
stale_report="$failure_root/stale-outer.json"
cat >"${stale_report%.json}.runner.json" <<'JSON'
{
  "status": "PASS",
  "checks": {
    "source_binding_valid": true
  },
  "metrics": {"completed_response_count": 99}
}
JSON
if STS_RUNNER_ARGS_LOG="$TMP/stale-runner-args.log" \
  STS_REAL_API_SMOKE_MEDIA="$failure_root/media.mkv" \
  STS_FAKE_RUNNER_SKIP_REPORT=1 \
  PATH="$failure_root/fake-bin:/usr/bin:/bin" \
  "$failure_root/scripts/run-acceptance.sh" \
    --mode real-api-smoke \
    --minutes 3 \
    --report "$stale_report"
then
  fail "runner crash unexpectedly reused stale PASS evidence"
fi
python3 - "$stale_report" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["status"] == "FAIL"
assert report["reason"] == "real API acceptance runner failed"
assert "checks" not in report
assert "metrics" not in report
PY
python3 - \
  "$TMP/stale-runner-args.log" \
  "$failure_root/.env" \
  "$project_acceptance_fixture" <<'PY'
import pathlib
import sys

arguments = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
credential_index = arguments.index("--credentials-file")
assert pathlib.Path(arguments[credential_index + 1]).resolve() == pathlib.Path(
    sys.argv[2]
).resolve(), arguments
assert all(sys.argv[3] not in argument for argument in arguments), arguments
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
assert report["credential_source"] == "fixed dotenv file"
PY

mkdir -p \
  "$acceptance_root/.artifacts" \
  "$acceptance_root/docs/acceptance"
cat >"$acceptance_root/.artifacts/acceptance-offline.json" <<'EOF'
{"status":"PASS"}
EOF
cat >"$acceptance_root/.artifacts/acceptance-real-api.json" <<'EOF'
{"status":"PASS","checks":{"source_binding_valid":true,"sequence_integrity":true}}
EOF
cat >"$acceptance_root/.artifacts/acceptance-real-long.json" <<'EOF'
{"status":"NOT_RUN_OPTIONAL"}
EOF
cat >"$acceptance_root/docs/acceptance/2026-07-15-m5-max-results.md" <<'EOF'
<!-- sts-live-acceptance
{"end_to_end_subjective":{"status":"PASS","passed":6,"required":6}}
-->
EOF
mkdir -p \
  "$acceptance_root/fake-bin" \
  "$acceptance_root/plugin" \
  "$acceptance_root/Tests/ScriptsTests"
for command in swift npm shellcheck; do
  cat >"$acceptance_root/fake-bin/$command" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$acceptance_root/fake-bin/$command"
done
for gate in Task19Tests.sh Task20Tests.sh; do
  cat >"$acceptance_root/Tests/ScriptsTests/$gate" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$acceptance_root/Tests/ScriptsTests/$gate"
done
cat >"$acceptance_root/scripts/security-scan.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$acceptance_root/scripts/security-scan.sh"
final_report="$TMP/final-optional-long.json"
PATH="$acceptance_root/fake-bin:$PATH" \
  "$acceptance_script" --mode final --report "$final_report"
python3 - "$final_report" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["status"] == "PASS"
assert report["checks"]["offline"] is True
assert report["checks"]["real_api_smoke"] is True
assert report["checks"]["end_to_end_subjective_6_of_6"] is True
assert report["optional_checks"]["real_api_long"] is False
assert report["source_statuses"]["real_api_long"] == "NOT_RUN_OPTIONAL"
PY

[[ -f "$ROOT/Sources/STSRealAPIAcceptance/main.swift" ]] || \
  fail "built-in real API acceptance runner source is missing"
grep -Fq '.executable(name: "sts-real-api-acceptance"' "$ROOT/Package.swift" || \
  fail "built-in real API acceptance runner product is missing"
grep -Fq 'let credentialsFile = value(after: "--credentials-file")' \
  "$ROOT/Sources/STSRealAPIAcceptance/main.swift" || \
  fail "real API runner does not parse --credentials-file"
grep -Fq '"source_binding_valid"' "$ROOT/scripts/run-acceptance.sh" || \
  fail "outer real API report must retain source-binding evidence"
grep -Fq '"sequence_integrity"' "$ROOT/scripts/run-acceptance.sh" || \
  fail "outer real API report must retain sequence-integrity evidence"
if grep -Fq '"response_completion_observed"' "$ROOT/scripts/run-acceptance.sh"; then
  fail "outer real API report must not require response completion"
fi
grep -Fq 'strict_smoke_checks' "$ROOT/scripts/run-acceptance.sh" || \
  fail "final acceptance must reject pre-hardening smoke reports"
printf 'Task 20 script tests passed\n'
