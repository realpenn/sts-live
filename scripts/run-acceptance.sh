#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_ROOT="${STS_IINA_DATA_ROOT:-$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live}"
MODE=""
DURATION=""
MINUTES=""
REPORT=""
REQUIRE_COST_CONFIRMATION=0

usage() {
  cat <<'EOF'
usage: scripts/run-acceptance.sh --mode MODE [options]

Modes:
  offline         --duration 90m [--report FILE]
  real-api-smoke  --minutes 3 [--report FILE]
  real-api-long   --duration 90m --require-cost-confirmation [--report FILE]
  final           [--report FILE]

The real API modes use a fixed .env file from the repository or IINA data directory.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      [[ $# -ge 2 ]] || die "--mode requires a value"
      MODE="$2"
      shift 2
      ;;
    --duration)
      [[ $# -ge 2 ]] || die "--duration requires a value"
      DURATION="$2"
      shift 2
      ;;
    --minutes)
      [[ $# -ge 2 ]] || die "--minutes requires a value"
      MINUTES="$2"
      shift 2
      ;;
    --report)
      [[ $# -ge 2 ]] || die "--report requires a value"
      REPORT="$2"
      shift 2
      ;;
    --require-cost-confirmation)
      REQUIRE_COST_CONFIRMATION=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

case "$MODE" in
  offline|real-api-smoke|real-api-long|final) ;;
  "") die "--mode is required" ;;
  *) die "unknown mode: $MODE" ;;
esac

if [[ -z "$REPORT" ]]; then
  case "$MODE" in
    offline) REPORT="$ROOT/.artifacts/acceptance-offline.json" ;;
    real-api-smoke) REPORT="$ROOT/.artifacts/acceptance-real-api.json" ;;
    real-api-long) REPORT="$ROOT/.artifacts/acceptance-real-long.json" ;;
    final) REPORT="$ROOT/.artifacts/acceptance-final.json" ;;
  esac
fi
mkdir -p "$(dirname "$REPORT")"

write_status() {
  local status="$1"
  local reason="${2:-}"
  local cost_confirmation="${3:-false}"
  python3 - "$REPORT" "$MODE" "$status" "$reason" "$cost_confirmation" <<'PY'
import datetime
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
payload = {
    "schema_version": 1,
    "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "mode": sys.argv[2],
    "status": sys.argv[3],
    "credential_source": "fixed dotenv file",
}
if sys.argv[4]:
    payload["reason"] = sys.argv[4]
if sys.argv[2] == "real-api-long":
    payload["cost_confirmation"] = sys.argv[5].lower() == "true"
path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
}

credential_file() {
  if [[ -f "$ROOT/.env" ]]; then
    printf '%s\n' "$ROOT/.env"
  elif [[ -f "$DATA_ROOT/.env" ]]; then
    printf '%s\n' "$DATA_ROOT/.env"
  else
    return 1
  fi
}

real_api_runner() {
  local cache="$ROOT/.build/module-cache"
  local candidate
  for candidate in \
    "$ROOT/.build/release/sts-real-api-acceptance" \
    "$ROOT/.build/arm64-apple-macosx/release/sts-real-api-acceptance" \
    "$ROOT/.build/x86_64-apple-macosx/release/sts-real-api-acceptance"
  do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  mkdir -p "$cache"
  env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift build --disable-sandbox --package-path "$ROOT" -c release \
      --product sts-real-api-acceptance >&2 || return 1
  for candidate in \
    "$ROOT/.build/release/sts-real-api-acceptance" \
    "$ROOT/.build/arm64-apple-macosx/release/sts-real-api-acceptance" \
    "$ROOT/.build/x86_64-apple-macosx/release/sts-real-api-acceptance"
  do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}

prepare_real_api_pcm() {
  local kind="$1"
  local work="$ROOT/.artifacts/acceptance-real-input"
  local source=""
  local aiff="$work/smoke-ja.aiff"
  local pcm="$work/$kind-s16le-16k-mono.pcm"
  mkdir -p "$work"
  command -v ffmpeg >/dev/null 2>&1 || return 1

  if [[ "$kind" == "long" ]]; then
    source="${STS_REAL_API_LONG_MEDIA:-$ROOT/.artifacts/acceptance-long-media.mkv}"
    [[ -f "$source" ]] || {
      printf 'error: set STS_REAL_API_LONG_MEDIA to a local media file of at least 90 minutes\n' >&2
      return 1
    }
  elif [[ -n "${STS_REAL_API_SMOKE_MEDIA:-}" ]]; then
    source="$STS_REAL_API_SMOKE_MEDIA"
    [[ -f "$source" ]] || return 1
  else
    command -v say >/dev/null 2>&1 || return 1
    say -v Kyoko -o "$aiff" \
      'これはリアルタイム中国語吹き替えの接続確認です。音声、文字起こし、再接続を確認します。'
    source="$aiff"
  fi

  ffmpeg -hide_banner -loglevel error -y \
    -i "$source" -map 0:a:0 -ar 16000 -ac 1 -f s16le "$pcm"
  [[ -s "$pcm" ]] || return 1
  printf '%s\n' "$pcm"
}

run_real_api() {
  local kind="$1"
  local amount_flag="$2"
  local amount="$3"
  local runner
  local input_pcm
  local credentials
  local runner_report="${REPORT%.json}.runner.json"
  local runner_log="${REPORT%.json}.runner.log"
  local runner_time="${REPORT%.json}.runner.time"

  if ! credentials="$(credential_file)"; then
    write_status "NOT_RUN_MISSING_USER_CREDENTIAL"
    printf '%s: fixed dotenv credential file is not configured\n' "$MODE"
    return 0
  fi

  if ! runner="$(real_api_runner)"; then
    write_status \
      "NOT_RUN_RUNNER_UNAVAILABLE" \
      "headless real API acceptance runner is unavailable"
    printf 'error: headless real API acceptance runner is unavailable\n' >&2
    return 1
  fi
  if ! input_pcm="$(prepare_real_api_pcm "$kind")"; then
    if [[ "$kind" == "long" ]]; then
      write_status \
        "NOT_RUN_MISSING_LONG_MEDIA" \
        "set STS_REAL_API_LONG_MEDIA to a local media file of at least 90 minutes"
    else
      write_status "NOT_RUN_INPUT_PREPARATION_FAILED"
    fi
    return 1
  fi

  local repeat_arguments=()
  if [[ "$kind" == "smoke" ]]; then
    repeat_arguments+=(--repeat-input)
  fi
  rm -f "$runner_report"
  local runner_succeeded=1
  if /usr/bin/time -l "$runner" \
      --credentials-file "$credentials" \
      --mode "$kind" \
      "$amount_flag" "$amount" \
      --input-pcm "$input_pcm" \
      "${repeat_arguments[@]}" \
      --report "$runner_report" \
      >"$runner_log" 2>"$runner_time"
  then
    runner_succeeded=1
  else
    runner_succeeded=0
  fi
  if [[ ! -f "$runner_report" ]]; then
    if ! "$ROOT/scripts/security-scan.sh" "$runner_log" "$runner_time"; then
      write_status "FAIL" "credential-like material found in failed real API artifacts"
    else
      write_status "FAIL" "real API acceptance runner failed"
    fi
    return 1
  fi
  if ! "$ROOT/scripts/security-scan.sh" \
      "$runner_report" "$runner_log" "$runner_time"
  then
    write_status "FAIL" "credential-like material found in real API artifacts"
    return 1
  fi
  local synthesis_status=0
  python3 - \
    "$runner_report" \
    "$runner_time" \
    "$REPORT" \
    "$MODE" \
    "$runner_succeeded" <<'PY' || synthesis_status=$?
import datetime
import json
import pathlib
import re
import sys

source = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
required = {
    "model_valid",
    "translation_direction_valid",
    "input_pcm_16000_mono_s16le",
    "output_pcm_24000_mono_s16le",
    "ephemeral_token_valid",
    "transcription_received",
    "recovery_connection_valid",
    "sequence_integrity",
    "source_binding_valid",
    "generation_isolation",
    "no_translation_faults",
}
if sys.argv[4] == "real-api-long":
    required.add("connection_rotations_at_least_9")
checks = source.get("checks", {})
time_text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8", errors="replace")
resident_match = re.search(r"(?m)^\s*(\d+)\s+maximum resident set size\s*$", time_text)
peak_match = re.search(r"(?m)^\s*(\d+)\s+peak memory footprint\s*$", time_text)
if not resident_match or not peak_match:
    raise SystemExit("real API memory metrics are missing")
stable_upper_bound = int(resident_match.group(1))
peak_working_set = int(peak_match.group(1))
checks["stable_working_set_below_4gb"] = stable_upper_bound < 4 * 1024**3
checks["peak_working_set_at_most_8gb"] = peak_working_set <= 8 * 1024**3
required.update({"stable_working_set_below_4gb", "peak_working_set_at_most_8gb"})
status = "PASS" if (
    sys.argv[5] == "1"
    and
    source.get("status") == "PASS"
    and required.issubset(checks)
    and all(checks[key] is True for key in required)
) else "FAIL"
payload = {
    "schema_version": 1,
    "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "mode": sys.argv[4],
    "status": status,
    "credential_source": "fixed dotenv file",
    "checks": {key: checks.get(key, False) for key in sorted(required)},
    "metrics": {
        **source.get("metrics", {}),
        "stable_working_set_upper_bound_bytes": stable_upper_bound,
        "peak_working_set_bytes": peak_working_set,
    },
}
pathlib.Path(sys.argv[3]).write_text(
    json.dumps(payload, indent=2, sort_keys=True) + "\n",
    encoding="utf-8",
)
if status != "PASS":
    raise SystemExit(1)
PY
  if [[ $runner_succeeded -ne 1 || $synthesis_status -ne 0 ]]; then
    return 1
  fi
}

run_measured() {
  local label="$1"
  shift
  local work="$ROOT/.artifacts/acceptance-work"
  mkdir -p "$work"
  if ! /usr/bin/time -l "$@" \
      >"$work/$label.log" \
      2>"$work/$label.time"
  then
    write_status "FAIL" "offline command failed: $label"
    printf 'error: offline command failed: %s\n' "$label" >&2
    return 1
  fi
}

run_offline() {
  [[ "$DURATION" == "90m" ]] || die "offline mode requires --duration 90m"
  command -v swift >/dev/null 2>&1 || die "swift is required"
  command -v python3 >/dev/null 2>&1 || die "python3 is required"
  [[ -x /usr/bin/time ]] || die "/usr/bin/time is required"

  local required
  for required in \
    "$ROOT/.artifacts/models" \
    "$ROOT/.artifacts/audio-fixtures" \
    "$ROOT/.artifacts/router-fixtures" \
    "$ROOT/.artifacts/yamnet-reference.json" \
    "$ROOT/.artifacts/vad-reference.json"
  do
    [[ -e "$required" ]] || die "offline acceptance artifact not found: $required"
  done

  local cache="$ROOT/.build/module-cache"
  local work="$ROOT/.artifacts/acceptance-work"
  local separator="$work/separator-report.json"
  local router="$work/router-report.json"
  mkdir -p "$cache" "$work"
  write_status "RUNNING"

  run_measured acceptance-tests \
    env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift test --disable-sandbox --package-path "$ROOT" -c release \
      --filter AcceptanceTests
  run_measured silero-parity \
    env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift test --disable-sandbox --package-path "$ROOT" -c release \
      --filter SileroParityTests.matchesPythonReferenceOnSixWrittenFixtures
  run_measured virtual-90m \
    env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift test --disable-sandbox --package-path "$ROOT" -c release \
      --filter virtualNinetyMinuteRunRotatesAtLeastNineTimesWithoutSequenceDamage
  run_measured separator \
    env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift run --disable-sandbox --package-path "$ROOT" -c release sts-model-bench \
      --fixtures "$ROOT/Fixtures/audio/manifest.json" \
      --models "$ROOT/.artifacts/models" \
      --json "$separator"
  run_measured router \
    env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift run --disable-sandbox --package-path "$ROOT" -c release sts-model-bench \
      --router \
      --fixtures "$ROOT/Fixtures/audio/manifest.json" \
      --models "$ROOT/.artifacts/models" \
      --reference "$ROOT/.artifacts/yamnet-reference.json" \
      --json "$router"
  if ! "$ROOT/scripts/security-scan.sh" "$ROOT" >"$work/security-scan.log" 2>&1; then
    write_status "FAIL" "credential scan found one or more files"
    return 1
  fi

  python3 "$ROOT/scripts/compose-acceptance-report.py" \
    --manifest "$ROOT/Fixtures/audio/manifest.json" \
    --separator "$separator" \
    --router "$router" \
    --work "$work" \
    --output "$REPORT"
}

run_final() {
  local offline="$ROOT/.artifacts/acceptance-offline.json"
  local smoke="$ROOT/.artifacts/acceptance-real-api.json"
  local long="$ROOT/.artifacts/acceptance-real-long.json"
  local record="$ROOT/docs/acceptance/2026-07-15-m5-max-results.md"

  if ! python3 - "$offline" "$smoke" "$long" "$record" "$REPORT" <<'PY'
import datetime
import json
import pathlib
import re
import sys

paths = [pathlib.Path(value) for value in sys.argv[1:4]]
record_path = pathlib.Path(sys.argv[4])
output = pathlib.Path(sys.argv[5])
statuses = {}
reports = {}
for name, path in zip(("offline", "real_api_smoke", "real_api_long"), paths):
    reports[name] = (
        json.loads(path.read_text(encoding="utf-8")) if path.is_file() else {}
    )
    statuses[name] = reports[name].get("status", "MISSING")

subjective = {"status": "MISSING", "passed": 0, "required": 6}
if record_path.is_file():
    text = record_path.read_text(encoding="utf-8")
    match = re.search(
        r"<!--\s*sts-live-acceptance\s*(\{.*?\})\s*-->",
        text,
        flags=re.DOTALL,
    )
    if match:
        subjective = json.loads(match.group(1))["end_to_end_subjective"]

strict_smoke_checks = {
    "source_binding_valid",
    "sequence_integrity",
}
smoke_checks = reports["real_api_smoke"].get("checks", {})
checks = {
    "offline": statuses["offline"] == "PASS",
    "real_api_smoke": statuses["real_api_smoke"] == "PASS"
        and all(smoke_checks.get(key) is True for key in strict_smoke_checks),
    "end_to_end_subjective_6_of_6":
        subjective.get("status") == "PASS"
        and subjective.get("passed") == 6
        and subjective.get("required") == 6,
}
optional_checks = {
    "real_api_long": statuses["real_api_long"] == "PASS",
}
status = "READY_FOR_FINAL_REGRESSION" if all(checks.values()) else "BLOCKED_ACCEPTANCE_GATES"
payload = {
    "schema_version": 1,
    "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "mode": "final",
    "status": status,
    "checks": checks,
    "optional_checks": optional_checks,
    "source_statuses": statuses,
    "end_to_end_subjective": subjective,
}
output.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
if status != "READY_FOR_FINAL_REGRESSION":
    raise SystemExit(1)
PY
  then
    printf 'Final acceptance remains blocked; see %s\n' "$REPORT" >&2
    return 1
  fi

  local cache="$ROOT/.build/module-cache"
  mkdir -p "$cache"
  env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift test --disable-sandbox --package-path "$ROOT" --parallel
  npm --prefix "$ROOT/plugin" test
  npm --prefix "$ROOT/plugin" run typecheck
  npm --prefix "$ROOT/plugin" run build
  env CLANG_MODULE_CACHE_PATH="$cache" SWIFTPM_MODULECACHE_OVERRIDE="$cache" \
    swift build --disable-sandbox --package-path "$ROOT" -c release
  shellcheck "$ROOT"/scripts/*.sh "$ROOT"/Tests/ScriptsTests/*.sh
  bash "$ROOT/Tests/ScriptsTests/Task19Tests.sh"
  bash "$ROOT/Tests/ScriptsTests/Task20Tests.sh"
  "$ROOT/scripts/security-scan.sh" "$ROOT"
  python3 - "$REPORT" <<'PY'
import datetime
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
payload = json.loads(path.read_text(encoding="utf-8"))
payload["status"] = "PASS"
payload["completed_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
}

case "$MODE" in
  offline)
    run_offline
    ;;
  real-api-smoke)
    [[ "$MINUTES" == "3" ]] || die "real-api-smoke mode requires --minutes 3"
    run_real_api smoke --minutes "$MINUTES"
    ;;
  real-api-long)
    [[ "$DURATION" == "90m" ]] || die "real-api-long mode requires --duration 90m"
    if ! credential_file >/dev/null; then
      write_status "NOT_RUN_MISSING_USER_CREDENTIAL"
      printf '%s: fixed dotenv credential file is not configured\n' "$MODE"
      exit 0
    fi
    if [[ $REQUIRE_COST_CONFIRMATION -ne 1 ]]; then
      write_status "NOT_RUN_COST_NOT_CONFIRMED"
      die "real-api-long requires --require-cost-confirmation"
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
      write_status "NOT_RUN_COST_NOT_CONFIRMED"
      printf 'error: real API long run requires an interactive terminal for cost confirmation\n' >&2
      exit 3
    fi
    printf '%s\n' \
      'WARNING: this 90-minute Gemini Live test can incur API charges.' \
      'Type I ACCEPT GEMINI API COST to continue:'
    IFS= read -r confirmation
    if [[ "$confirmation" != "I ACCEPT GEMINI API COST" ]]; then
      write_status "NOT_RUN_COST_NOT_CONFIRMED"
      printf 'Real API long run cancelled\n' >&2
      exit 3
    fi
    run_real_api long --duration "$DURATION"
    if [[ -f "$REPORT" ]]; then
      python3 - "$REPORT" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
payload = json.loads(path.read_text(encoding="utf-8"))
payload["cost_confirmation"] = True
path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
    fi
    ;;
  final)
    run_final
    ;;
esac
