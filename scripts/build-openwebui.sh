#!/usr/bin/env bash
# Build the Open-WebUI wheel (frontend + backend, platform-agnostic) and
# prefetch the assets the offline kiosk needs at runtime.
#
# Outputs:
#   dist/wheel/open_webui-<v>-py3-none-any.whl   (frontend force-included)
#   vendor/ow-assets/hf/                          (sentence-transformers model)
#   vendor/ow-assets/nltk/                        (nltk punkt_tab)
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TAG="$(ow_version)"
SRC="$VENDOR_DIR/open-webui/$TAG/src"
WHEEL_OUT="$DIST_DIR/wheel"
ASSETS="$VENDOR_DIR/ow-assets"
EMBED_MODEL="${RAG_EMBEDDING_MODEL:-sentence-transformers/all-MiniLM-L6-v2}"

# A SIGKILLed child leaves no message of its own: the CI runner's OOM killer surfaces as
# `line 26: 73167 Killed` plus ninja's `[code=137]`, which reads like a crash. Report the
# failing command and the cgroup ceiling beside it, so the next occurrence is attributable
# (job 8814, 2026-11-17: vite killed mid-`rendering chunks` at the 18 GiB limit).
on_err() {
  local rc=$?
  printf '[open-webui] failed (rc=%s) at: %s\n' "$rc" "${BASH_COMMAND:-?}" >&2
  if [ -r /sys/fs/cgroup/memory.current ] && [ -r /sys/fs/cgroup/memory.max ]; then
    printf '[open-webui] cgroup memory.current=%s memory.max=%s bytes\n' \
      "$(cat /sys/fs/cgroup/memory.current)" \
      "$(cat /sys/fs/cgroup/memory.max)" >&2
  fi
  # memory.current is a total: it cannot say whether this step was killed by its
  # own heap or by neighbours holding the container. Job 9052 (2026-11-24) died
  # here with the cgroup pinned at 18431/18432MiB by page cache and unlisted
  # compilers, so name the split (`anon` = processes, `file` = reclaimable
  # cache, `shmem` = tmpfs, not reclaimable without swap) next to the total.
  if [ -r /sys/fs/cgroup/memory.stat ]; then
    awk '$1=="anon" || $1=="file" || $1=="shmem" || $1=="slab" {
           printf "[open-webui] cgroup %s=%dMiB\n", $1, $2 / 1048576 }' \
      /sys/fs/cgroup/memory.stat >&2 2>/dev/null || true
  fi
  return "$rc"
}
trap on_err ERR

[ -d "$SRC" ] || die "open-webui source missing — run scripts/download-openwebui.sh first"
need node; need npm; need uv

# onnxruntime-node's postinstall downloads the CUDA EP binaries from the
# microsoft/onnxruntime GitHub release on linux/x64 (only the CPU libs are in the
# npm tarball). The wheel built here is platform-agnostic (py3-none-any) and the
# kiosk is CPU-only — native deps are resolved per-platform in make-runtime.sh —
# so the download buys nothing and adds a hard external dependency to the build:
# job 8869 (2026-11-17) failed at this exact step with a GitHub 404. Skip it.
export ONNXRUNTIME_NODE_INSTALL_CUDA=skip

# 1. Frontend build (pyodide:fetch + vite build). Output is force-included into
#    open_webui/frontend by the hatch build backend (see pyproject force-include).
log "open-webui: npm ci"
( cd "$SRC" && npm ci )
log "open-webui: npm run build (pyodide:fetch + vite build)"
( cd "$SRC" && npm run build )

# 2. Build the wheel. py3-none-any: the built frontend is bundled; native deps
#    are resolved later per-platform in make-runtime.sh.
log "open-webui: uv build --wheel"
mkdir -p "$WHEEL_OUT"
( cd "$SRC" && uv build --wheel --out-dir "$WHEEL_OUT" )
WHEEL="$(ls -t "$WHEEL_OUT"/open_webui-*.whl | head -1)"
[ -n "$WHEEL" ] || die "wheel build produced no artifact in $WHEEL_OUT"
log "wheel: $WHEEL"

# 3. Prefetch offline kiosk assets using transient uv environments so the
#    devshell python stays clean.
log "prefetch embedding model: $EMBED_MODEL -> $ASSETS/hf"
mkdir -p "$ASSETS/hf"
HF_HOME="$ASSETS/hf" uv run --quiet --with huggingface_hub python - "$EMBED_MODEL" <<'PY'
import os, sys
from huggingface_hub import snapshot_download
snapshot_download(repo_id=sys.argv[1], cache_dir=os.environ["HF_HOME"])
print("ok:", sys.argv[1])
PY

log "prefetch nltk punkt_tab -> $ASSETS/nltk"
mkdir -p "$ASSETS/nltk"
uv run --quiet --with nltk python - "$ASSETS/nltk" <<'PY'
import sys, nltk
nltk.download("punkt_tab", download_dir=sys.argv[1])
print("ok: punkt_tab")
PY

log "build-openwebui: done (wheel + offline assets ready)"
