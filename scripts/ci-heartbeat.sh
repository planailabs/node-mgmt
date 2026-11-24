#!/usr/bin/env bash
# Keep a long, quiet CI step visible to GitLab.
#
# GitLab drops a *running* job as `no_updates_running` once it sees no activity
# for 30 minutes (docs: "Job dropped after being stuck or exceeding its
# timeout"). `update-tarball` runs `make bundles`, i.e. ninja, which buffers
# every edge's output until that edge finishes, and the mac dmg packers are
# serialised into `[pools] dmg = 1` (loader.toml) because each VM packer needs
# several GiB. A single `runtime-mac-arm64` dmg edge therefore runs for tens of
# minutes with *nothing* on the trace, and the whole job can be silent for much
# longer than the threshold while it is working perfectly:
#
#   job 8750 (pipeline 3508): last trace line 01:28:02 (`runtime linux-x64`,
#   node 18/43), job dropped at 04:15:08 as `no_updates_running` — 2h47m of
#   silence, 8h cap untouched, no error anywhere.
#
# This wrapper runs the command unchanged and prints one status line per
# interval, so the trace keeps moving and the next failure is attributable to a
# node and an elapsed time instead of a wall of silence.
#
# Each line carries: elapsed, completed-node count + newest stamp, how long that
# stamp has not moved (`idle`), the container's RSS leaders, the summed RSS of
# every build process, cgroup memory (total plus the anon/file/shmem/slab
# breakdown, so a ceiling held by page cache is distinguishable from one held by
# process memory) and free disk. A killed job (job 9008: SIGTERM 51 minutes into
# a single buffered edge) then names both the node class that was running and how
# long it had been running, instead of only the last thing that *finished*.
#
# Usage: scripts/ci-heartbeat.sh [--interval SECONDS] [--watch DIR] -- CMD [ARG...]
#
#   --interval  seconds between status lines (default 60)
#   --watch     directory whose *.stamp files mark completed nodes
#               (default dist/.ninja; skipped when absent)
#
# Exit status is the command's own.
set -euo pipefail

interval=60
watch=dist/.ninja
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) interval=${2:?--interval needs a value}; shift 2 ;;
    --watch)    watch=${2:?--watch needs a value}; shift 2 ;;
    --)         shift; break ;;
    *)          break ;;
  esac
done
if [ $# -eq 0 ]; then
  echo "usage: $0 [--interval SECONDS] [--watch DIR] -- CMD [ARG...]" >&2
  exit 2
fi

started=$SECONDS
child=

elapsed() {
  local s=$(( SECONDS - started ))
  printf '%dm%02ds' $(( s / 60 )) $(( s % 60 ))
}

# Seconds -> 12m34s, for ages that are not relative to $started (stamp idleness).
hms() {
  local s=${1:-0}
  [ "$s" -ge 0 ] || s=0
  printf '%dm%02ds' $(( s / 60 )) $(( s % 60 ))
}

# Memory view for the container ceiling (cgroup v2, then v1); the CI runner is a
# cgroup with no swap, so `memory.current/max` is the number that killed the
# earlier packers. Falls back to nothing on hosts without either file.
#
# `memory.current` alone does not say *what* filled the ceiling, and that gap cost
# a run: job 9052 (2026-11-24) pinned at `mem=18431/18432MiB` for 34 minutes
# before the open-webui `npm run build` was SIGKILLed, while the RSS leaders were
# only rustc/node/nix at ~1 GiB each - i.e. the total was dominated by something
# the top-3 could not name (page cache from npm's ~30 GiB of writes, or many
# unlisted compilers). So print the cgroup v2 breakdown beside the total:
# `anon` = process memory (unreclaimable, ~the RSS sum), `file` = reclaimable
# page cache, `shmem` = tmpfs/shmem (anonymously backed, NOT reclaimable
# without swap). A ceiling held by `file` is being reclaimed on demand; one held
# by `anon`/`shmem` is what OOM-kills the next allocator.
memory() {
  local cur max
  if [ -r /sys/fs/cgroup/memory.current ] && [ -r /sys/fs/cgroup/memory.max ]; then
    cur=$(cat /sys/fs/cgroup/memory.current 2>/dev/null || echo 0)
    max=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo 0)
  elif [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then
    cur=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || echo 0)
    max=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo 0)
  else
    return 0
  fi
  case "$max" in ''|*[!0-9]*) max=0 ;; esac
  if [ "$max" -gt 0 ]; then
    printf ' mem=%d/%dMiB' $(( cur / 1048576 )) $(( max / 1048576 ))
  else
    printf ' mem=%dMiB' $(( cur / 1048576 ))
  fi
  if [ -r /sys/fs/cgroup/memory.stat ]; then
    awk '$1=="anon" || $1=="file" || $1=="shmem" || $1=="slab" {
           printf " %s=%dMiB", $1, $2 / 1048576 }' /sys/fs/cgroup/memory.stat 2>/dev/null || true
  fi
}

# Progress = completed nodes. Ninja renames the stamp in only when the edge
# succeeded, so the count and the newest name are the real "what finished last".
#
# `idle` is the age of that newest stamp. A single edge can legitimately hold the
# build for tens of minutes (the serialised mac dmg packers, open-webui's npm
# build) and ninja buffers its output until it ends, so idle - not the absence of
# trace lines - is what separates "slow node" from "wedged".
p_count=0
p_newest=""
p_progress_at=0
progress() {
  [ -d "$watch" ] || return 0
  local count newest now
  count=$(find "$watch" -maxdepth 1 -name '*.stamp' 2>/dev/null | wc -l)
  newest=$(ls -t "$watch"/*.stamp 2>/dev/null | head -1 || true)
  [ -n "${newest:-}" ] || newest=""
  newest=${newest##*/}
  newest=${newest%.stamp}
  now=$(date +%s)
  # Start the idle clock on the first tick: with no stamp at all, idle measures
  # "nothing has completed since the wrapper started", not the unix epoch.
  [ "${p_progress_at:-0}" -gt 0 ] || p_progress_at=$now
  if [ "$count" != "$p_count" ] || [ "$newest" != "$p_newest" ]; then
    p_count=$count
    p_newest=$newest
    p_progress_at=$now
  fi
  printf ' nodes=%d' "$p_count"
  [ -n "$p_newest" ] && printf ' last=%s' "$p_newest"
  printf ' idle=%s' "$(hms $(( now - ${p_progress_at:-$now} )))"
}

# Name the memory leaders in the container. Job 9008 (2026-11-23) was killed by
# SIGTERM 51 minutes after the last completed node with nothing in the trace to
# attribute the window: ninja had one edge in flight and buffers its output.
# An RSS leader names the edge class - `node` = the open-webui wheel, `rustc`/
# `cargo` = a cross leg, `mksquashfs`/`qemu` = a packer, `qemu-system` = a dmg VM.
procs() {
  local out=""
  out=$(ps -eo rss=,comm= --sort=-rss 2>/dev/null | awk 'NR<=3 && $1+0 >= 32768 { printf " %s=%dMiB", $2, $1/1024 }') || out=""
  if [ -z "$out" ]; then
    out=$(ps -eo rss=,comm= 2>/dev/null | sort -rn | awk 'NR<=3 && $1+0 >= 32768 { printf " %s=%dMiB", $2, $1/1024 }') || out=""
  fi
  printf '%s' "$out"
}

# How much of the container's memory the *build* processes hold in total. The
# three RSS leaders above are a sample, not a sum: job 9052 showed three ~1 GiB
# leaders against an 18 GiB ceiling, which could not distinguish "a hundred
# small compilers" from "page cache". Sum every process that belongs to an edge
# (`rustc`/`cargo`/`node`/`nix`/packers/VM) so the next trace can be read
# against `anon=` instead of being inferred.
procs_total() {
  ps -eo rss=,comm= 2>/dev/null | awk '
    $2 ~ /^(rustc|cargo|node|nix|nix-daemon|mksquashfs|ld|ld\.lld|cc1plus|qemu-system.*|python3?|uv)$/ {
      n++; s += $1 }
    END { if (n) printf " build_procs=%d build_rss=%dMiB", n, s / 1024 }' || true
}

disk() {
  local free
  free=$(df -Pk . 2>/dev/null | awk 'NR==2 { print int($4 / 1048576) }' || true)
  [ -n "${free:-}" ] && printf ' disk_free=%sGiB' "$free"
  return 0
}

tick() {
  printf '[heartbeat] elapsed=%s' "$(elapsed)"
  progress
  procs
  procs_total
  memory
  disk
  printf '\n'
}

cleanup() {
  if [ -n "$child" ] && kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 143' TERM INT

printf '[heartbeat] start after %s: %s\n' "$(elapsed)" "$*"
"$@" &
child=$!

# Sleep in one-second slices so a cancelled job tears down promptly instead of
# sitting out the rest of the interval, and so ticks stop the moment the child
# exits.
rc=0
while kill -0 "$child" 2>/dev/null; do
  i=0
  while [ "$i" -lt "$interval" ]; do
    kill -0 "$child" 2>/dev/null || break
    sleep 1
    i=$((i + 1))
  done
  kill -0 "$child" 2>/dev/null && tick
done
wait "$child" || rc=$?
child=
printf '[heartbeat] command exited rc=%d after %s\n' "$rc" "$(elapsed)"
exit "$rc"
