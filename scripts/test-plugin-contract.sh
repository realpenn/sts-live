#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

swift build --product sts-fake-sidecar
swift test --filter PluginContractTests

TEMP_DIRECTORY=$(mktemp -d "${TMPDIR:-/tmp}/sts-live-contract.XXXXXX")
RENDEZVOUS="$TEMP_DIRECTORY/sidecar.json"
CLIENT_BUNDLE="$TEMP_DIRECTORY/plugin-contract-client.mjs"
SCENARIO="$ROOT/Fixtures/protocol/plugin-contract.json"
SIDECAR_PID=""

cleanup() {
  if [[ -n "$SIDECAR_PID" ]] && kill -0 "$SIDECAR_PID" 2>/dev/null; then
    kill "$SIDECAR_PID" 2>/dev/null || true
    wait "$SIDECAR_PID" 2>/dev/null || true
  fi
  rm -rf "$TEMP_DIRECTORY"
}
trap cleanup EXIT

"$ROOT/.build/debug/sts-fake-sidecar" \
  --rendezvous "$RENDEZVOUS" \
  --scenario "$SCENARIO" &
SIDECAR_PID=$!

for _ in $(seq 1 200); do
  [[ -f "$RENDEZVOUS" ]] && break
  kill -0 "$SIDECAR_PID" 2>/dev/null || {
    echo "fake sidecar exited before publishing rendezvous" >&2
    exit 1
  }
  sleep 0.01
done
[[ -f "$RENDEZVOUS" ]] || {
  echo "timed out waiting for fake sidecar rendezvous" >&2
  exit 1
}

"$ROOT/plugin/node_modules/.bin/esbuild" \
  "$ROOT/scripts/plugin-contract-client.ts" \
  --bundle \
  --platform=node \
  --format=esm \
  --target=node22 \
  --outfile="$CLIENT_BUNDLE"
node "$CLIENT_BUNDLE" "$RENDEZVOUS" "$SCENARIO"

for _ in $(seq 1 200); do
  kill -0 "$SIDECAR_PID" 2>/dev/null || break
  sleep 0.01
done
if kill -0 "$SIDECAR_PID" 2>/dev/null; then
  echo "fake sidecar did not exit after service.shutdown" >&2
  exit 1
fi
wait "$SIDECAR_PID"
SIDECAR_PID=""

npm --prefix plugin test -- \
  http-client.test.ts \
  main.test.ts \
  session-controller.test.ts
