#!/usr/bin/env bash

sts_die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

sts_repo_root() {
  cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd
}

sts_iina_plugin_cli() {
  if [[ -n "${IINA_PLUGIN_CLI:-}" && -x "$IINA_PLUGIN_CLI" ]]; then
    printf '%s\n' "$IINA_PLUGIN_CLI"
    return
  fi
  if [[ -x /Applications/IINA.app/Contents/MacOS/iina-plugin ]]; then
    printf '%s\n' /Applications/IINA.app/Contents/MacOS/iina-plugin
    return
  fi
  command -v iina-plugin 2>/dev/null || return 1
}

sts_release_binary() {
  local root="$1"
  local candidate
  for candidate in \
    "$root/.build/release/sts-live-sidecar" \
    "$root/.build/arm64-apple-macosx/release/sts-live-sidecar" \
    "$root/.build/x86_64-apple-macosx/release/sts-live-sidecar"
  do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}

sts_swift_release_build() {
  local root="$1"
  local module_cache="${STS_MODULE_CACHE_DIR:-$root/.build/module-cache}"
  mkdir -p "$module_cache"
  env \
    CLANG_MODULE_CACHE_PATH="$module_cache" \
    SWIFTPM_MODULECACHE_OVERRIDE="$module_cache" \
    swift build --disable-sandbox --package-path "$root" -c release \
      --product sts-live-sidecar
}

sts_link_development_plugin() {
  local cli="$1"
  local plugin="$2"
  local plugin_root="$3"
  local link
  link="$plugin_root/$(basename "$plugin").iinaplugin-dev"

  mkdir -p "$plugin_root"
  if [[ -L "$link" ]]; then
    if [[ "$(readlink "$link")" == "$plugin" ]]; then
      printf 'Development plugin link already points to %s\n' "$plugin"
      return
    fi
    sts_die "development plugin link already exists with a different target: $link"
  fi
  [[ ! -e "$link" ]] || \
    sts_die "development plugin path already exists and is not a symlink: $link"
  "$cli" link "$plugin"
}

sts_stage_models() {
  local manifest="$1"
  local source_root="$2"
  local destination="$3"

  command -v python3 >/dev/null 2>&1 || sts_die "python3 is required to verify model manifests"
  python3 - "$manifest" "$source_root" "$destination" <<'PY'
import hashlib
import json
import pathlib
import shutil
import sys

manifest_path = pathlib.Path(sys.argv[1]).resolve()
source_root = pathlib.Path(sys.argv[2]).resolve()
destination = pathlib.Path(sys.argv[3]).resolve()

if not manifest_path.is_file():
    raise SystemExit(f"model manifest not found: {manifest_path}")
if not source_root.is_dir():
    raise SystemExit(f"model directory not found: {source_root}")

manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

def digest(path: pathlib.Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()

def tree_digest(path: pathlib.Path) -> str:
    value = hashlib.sha256()
    for entry in sorted(item for item in path.rglob("*") if item.is_file()):
        value.update(str(entry.relative_to(path)).encode("utf-8"))
        value.update(b"\0")
        value.update(bytes.fromhex(digest(entry)))
    return value.hexdigest()

def component(identifier: str, artifacts: list[dict]) -> pathlib.Path:
    root = source_root / identifier
    if not root.is_dir():
        raise SystemExit(f"model component not found: {root}")
    for artifact in artifacts:
        path = root / artifact["filename"]
        if not path.is_file():
            raise SystemExit(f"model artifact not found: {path}")
        actual = digest(path)
        if actual != artifact["sha256"]:
            raise SystemExit(f"model checksum mismatch: {path}")
    return root

selected = manifest["selected_separator"]
separator = next(
    item for item in manifest["candidates"] if item["identifier"] == selected
)
if separator.get("status") != "ready":
    raise SystemExit(f"selected separator is not ready: {selected}")

separator_root = component(selected, separator["artifacts"])
vad = manifest["vad"]
vad_root = component(vad["identifier"], vad["artifacts"])
router = manifest["router"]
router_root = component(router["identifier"], router["artifacts"])

conversion = router.get("conversion", {})
runtime_candidates = [
    router_root / conversion.get("output", "YAMNet.mlpackage"),
    router_root / "YAMNet.mlmodelc",
]
runtime = next((path for path in runtime_candidates if path.exists()), None)
if runtime is None:
    raise SystemExit(f"converted YAMNet runtime not found under: {router_root}")
expected_runtime_digest = conversion.get("output_sha256")
if not expected_runtime_digest:
    raise SystemExit("router conversion output_sha256 is missing from model manifest")
actual_runtime_digest = tree_digest(runtime) if runtime.is_dir() else digest(runtime)
if actual_runtime_digest != expected_runtime_digest:
    raise SystemExit(f"converted YAMNet checksum mismatch: {runtime}")

destination.mkdir(parents=True, exist_ok=False)
for artifact in separator["artifacts"]:
    shutil.copy2(separator_root / artifact["filename"], destination / artifact["filename"])
for artifact in vad["artifacts"]:
    shutil.copy2(vad_root / artifact["filename"], destination / artifact["filename"])

runtime_destination = destination / runtime.name
if runtime.is_dir():
    shutil.copytree(runtime, runtime_destination)
else:
    shutil.copy2(runtime, runtime_destination)
shutil.copy2(manifest_path, destination / "manifest.json")
PY
}
