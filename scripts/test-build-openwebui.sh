#!/usr/bin/env bash
# Tests for scripts/build-openwebui.sh — the `wheel` job's npm steps.
#
# `npm ci` in the vendored open-webui source runs onnxruntime-node's postinstall,
# which on linux/x64 downloads the CUDA EP binaries from the microsoft/onnxruntime
# GitHub release. The wheel built here is platform-agnostic (py3-none-any) and the
# kiosk runtime is CPU-only (native deps are resolved per-platform later in
# make-runtime.sh), so that download is pure build-time flakiness: when the
# upstream release went unavailable (2026-11-17, GitHub 404, job 8869) the whole
# `update-tarball` job failed before the frontend build even started.
#
# The script must therefore run every npm invocation with
# ONNXRUNTIME_NODE_INSTALL_CUDA=skip. No Nix, no network: node/npm/uv are stubs.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

PASS=0; FAIL=0
ok()  { printf '\033[1;32m  PASS\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '\033[1;31m  FAIL\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/hermes-ow-npm-XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# A throwaway repo root: the script derives VENDOR_DIR/USB_LOCK from its own path,
# so copying it beside a lib.sh + usb.lock isolates the npm call from the real build.
tag=$(jq -r '."openwebui".version' "$ROOT/usb.lock")
repo="$tmp/repo"
mkdir -p "$repo/scripts" "$repo/vendor/open-webui/$tag/src" "$tmp/bin"
cp "$ROOT/scripts/build-openwebui.sh" "$repo/scripts/build-openwebui.sh"
cp "$ROOT/scripts/lib.sh" "$repo/scripts/lib.sh"
ln -s "$ROOT/third_party" "$repo/third_party"
cp "$ROOT/usb.lock" "$repo/usb.lock"

# Record each npm call's cuda flag, then fail like the upstream 404 did.
cat > "$tmp/bin/npm" <<'STUB'
#!/usr/bin/env bash
printf 'npm %s cuda=%s\n' "$*" "${ONNXRUNTIME_NODE_INSTALL_CUDA:-unset}" >> "$NPM_LOG"
exit 1
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/node"
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bin/uv"
chmod +x "$tmp/bin/npm" "$tmp/bin/node" "$tmp/bin/uv"

set +e
NPM_LOG="$tmp/npm.log" PATH="$tmp/bin:$PATH" \
  "$repo/scripts/build-openwebui.sh" > "$tmp/out.log" 2>&1
rc=$?
set -e

if [ "$rc" != 0 ]; then
  ok "stubbed npm failure propagates (rc=$rc)"
else
  bad "script exited 0 despite a failing npm ci"
fi

calls=$(grep -c '^npm ' "$tmp/npm.log" 2>/dev/null || true)
if [ "$calls" = 1 ] && grep -qx 'npm ci cuda=skip' "$tmp/npm.log"; then
  ok "npm ci runs with ONNXRUNTIME_NODE_INSTALL_CUDA=skip"
else
  bad "expected exactly one 'npm ci cuda=skip' call, got: $(cat "$tmp/npm.log" 2>/dev/null || echo none)"
fi

# The failure must come from npm ci, not from a later step getting the same flag by
# accident: `npm run build` must not have been reached.
if grep -q 'npm run build' "$tmp/npm.log" 2>/dev/null; then
  bad "npm run build ran although npm ci failed"
else
  ok "frontend build not reached after the npm ci failure"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
