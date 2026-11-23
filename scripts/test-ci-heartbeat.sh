#!/usr/bin/env bash
# Tests for scripts/ci-heartbeat.sh — the wrapper that keeps `update-tarball`
# alive on GitLab while ninja sits on a long, silent dmg edge.
#
# GitLab's StuckCiJobsWorker drops a running job with no activity as
# `no_updates_running` after 30 minutes, so the wrapper must (a) emit a status
# line per interval while the child is quiet, (b) pass the child's output and
# exit status through unchanged, and (c) tear the child down on SIGTERM instead
# of waiting out the interval. No Nix, no network: a few `sleep`s.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HB="$ROOT/scripts/ci-heartbeat.sh"

PASS=0; FAIL=0
ok()  { printf '\033[1;32m  PASS\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '\033[1;31m  FAIL\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/hermes-ci-heartbeat-XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/stamps"
# Distinct mtimes: the wrapper reports the newest stamp, and two files written
# in the same instant would make "newest" arbitrary.
touch -t 202601010101 "$tmp/stamps/comp-one.stamp"
: > "$tmp/stamps/comp-two.stamp"

# A fast child must not produce any tick, and its output/status must pass through.
out=$("$HB" --interval 5 --watch "$tmp/stamps" -- bash -c 'echo child-line; exit 0')
if [ "$(printf '%s\n' "$out" | grep -c '^child-line$')" = 1 ] && \
   [ "$(printf '%s\n' "$out" | grep -c '\[heartbeat\] elapsed=')" = 0 ]; then
  ok "fast child: output passed through, no tick"
else
  bad "fast child: unexpected output: $out"
fi

# A quiet child longer than the interval must tick, and report node progress.
out=$("$HB" --interval 1 --watch "$tmp/stamps" -- bash -c 'sleep 3')
ticks=$(printf '%s\n' "$out" | grep -c '\[heartbeat\] elapsed=' || true)
if [ "$ticks" -ge 2 ] && printf '%s\n' "$out" | grep -q 'nodes=2 last=comp-two'; then
  ok "quiet child: $ticks ticks, node progress reported"
else
  bad "quiet child: expected >=2 ticks with nodes=2, got: $out"
fi

# A failing child's status must be the wrapper's status (GitLab reads it).
set +e
"$HB" --interval 5 --watch "$tmp/stamps" -- bash -c 'exit 7' > "$tmp/fail.log" 2>&1
rc=$?
set -e
if [ "$rc" = 7 ] && grep -q 'command exited rc=7' "$tmp/fail.log"; then
  ok "failing child: rc=7 propagated and reported"
else
  bad "failing child: expected rc=7 with a report line, got rc=$rc: $(cat "$tmp/fail.log")"
fi

# SIGTERM must stop the child rather than letting the interval run out: the
# marker the child would write after 5s must never appear.
marker="$tmp/child-survived"
"$HB" --interval 5 --watch "$tmp/stamps" -- bash -c "sleep 5; : > '$marker'" > "$tmp/term.log" 2>&1 &
hb=$!
sleep 1
kill -TERM "$hb" 2>/dev/null || true
set +e
wait "$hb"; term_rc=$?
set -e
sleep 5
if [ "$term_rc" = 143 ] && [ ! -e "$marker" ]; then
  ok "SIGTERM: wrapper exited 143 and killed the child"
else
  bad "SIGTERM: rc=$term_rc marker=$([ -e "$marker" ] && echo present || echo absent)"
fi

# Diagnostics for a job killed mid-edge (job 9008, 2026-11-23): ninja buffers the
# in-flight edge's output, so the trace named only the last completed node while a
# single unknown edge ran for 51 minutes. Every tick must also carry how long the
# newest stamp has been idle and the container's RSS leaders, so the next kill is
# attributable. `ps`/`df` are stubbed for a deterministic table.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/ps" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' ' 921600 node' ' 409600 rustc' '   2048 bash'
STUB
cat > "$tmp/bin/df" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' \
  'Filesystem     1024-blocks      Used Available Capacity Mounted on' \
  '/dev/nvme0n1p2 1953260672 1600000000 353260672      82% /'
STUB
chmod +x "$tmp/bin/ps" "$tmp/bin/df"

out=$(PATH="$tmp/bin:$PATH" "$HB" --interval 1 --watch "$tmp/stamps" -- bash -c 'sleep 3')
if printf '%s\n' "$out" | grep -q 'idle=0m0'; then
  ok "reports idle age of the newest stamp"
else
  bad "missing idle field: $(printf '%s\n' "$out" | grep -m2 'elapsed' | tr '\n' ' ')"
fi
if printf '%s\n' "$out" | grep -q 'node=900MiB rustc=400MiB'; then
  ok "reports the top RSS processes"
else
  bad "missing RSS leaders: $(printf '%s\n' "$out" | grep -m1 'node=' || echo none)"
fi
if printf '%s\n' "$out" | grep -q 'disk_free=336GiB'; then
  ok "still reports free disk"
else
  bad "missing disk field: $(printf '%s\n' "$out" | grep -m1 'disk_free' || echo none)"
fi

# Idle must grow while nothing completes — that is the "slow node vs wedged" signal.
out=$(PATH="$tmp/bin:$PATH" "$HB" --interval 1 --watch "$tmp/stamps" -- bash -c 'sleep 4')
if printf '%s\n' "$out" | grep -qE 'idle=0m01s' && printf '%s\n' "$out" | grep -qE 'idle=0m02s'; then
  ok "idle grows while no node completes"
else
  bad "idle never grew: $(printf '%s\n' "$out" | grep -m3 'idle=' | tr '\n' ' ')"
fi

# With a watch dir but no stamps at all, idle must count from the wrapper start,
# not from the unix epoch (a 1.7e9-second "idle" would be noise, not a signal).
mkdir -p "$tmp/empty-watch"
out=$(PATH="$tmp/bin:$PATH" "$HB" --interval 1 --watch "$tmp/empty-watch" -- bash -c 'sleep 2')
if printf '%s\n' "$out" | grep -q 'nodes=0 idle=0m0' && \
   ! printf '%s\n' "$out" | grep -qE 'idle=[0-9]{6,}m'; then
  ok "no stamps: idle counts from the wrapper start"
else
  bad "no stamps: bogus idle: $(printf '%s\n' "$out" | grep -m2 'idle=' | tr '\n' ' ')"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
