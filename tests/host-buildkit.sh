#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf -- "$temp"' EXIT
RUNDIR="$temp"; GITHUB_ALLOCATION=jit; JIT_LOG="$temp/jit.log"
JIT_STATE="$temp/jit"; JIT_STATUS="$temp/jit-status"; JIT_LABEL=jit; MANAGED_LABEL=managed=true
JIT_POLL_INTERVAL=30
mkdir -p "$JIT_STATE"
HOST_BUILDKIT_GC=false
HOST_BUILDKIT_AGE_DAYS=7
HOST_BUILDKIT_RESERVED_GB=10
HOST_BUILDKIT_MAX_GB=30
HOST_BUILDKIT_FREE_GB=40
HOST_BUILDKIT_INTERVAL_MIN=15
source src/usr/local/emhttp/plugins/ci-runner-farm/include/host-buildkit.sh
jit_daemon_running(){ return 0; }
load_cfg(){ if [ "${MOCK_DISABLED_ON_RELOAD:-0}" = 1 ]; then HOST_BUILDKIT_GC=false; fi; }
host_buildkit_docker(){
  case "$1" in
    ps) printf '%s' "${MOCK_CONTAINERS:-}" ;;
    info) printf '%s\n' "$temp" ;;
    *) return 1 ;;
  esac
}
pgrep(){ return 1; }
host_buildkit_free(){ printf '%s\n' 50000000000; }
host_buildkit_api(){
  printf '%s\n' "$*" >>"$temp/calls"
  case "$1" in
    /version) printf '{"ApiVersion":"%s"}\n' "${MOCK_VERSION:-1.52}" ;;
    /v*/build/prune)
      [ "${MOCK_FAIL:-0}" = 0 ] || return 1
      printf '{"SpaceReclaimed":123}\n' ;;
    *) return 1 ;;
  esac
}
jq -cn --argjson now "$(date +%s)" '{active:0,queued:0,updated:$now,severity:"info"}' >"$JIT_STATUS"
host_buildkit_tick
[ ! -e "$temp/calls" ]
HOST_BUILDKIT_GC=true
host_buildkit_valid
if HOST_BUILDKIT_RESERVED_GB=40 host_buildkit_valid; then exit 1; fi
if HOST_BUILDKIT_MAX_GB='a[evil]' host_buildkit_valid; then exit 1; fi
MOCK_CONTAINERS=123456789012 host_buildkit_tick
[ ! -e "$temp/calls" ]
jq '.queued=1' "$JIT_STATUS" >"$temp/next"; mv "$temp/next" "$JIT_STATUS"
host_buildkit_tick
[ ! -e "$temp/calls" ]
jq '.queued=0' "$JIT_STATUS" >"$temp/next"; mv "$temp/next" "$JIT_STATUS"
MOCK_DISABLED_ON_RELOAD=1 host_buildkit_tick
[ "$(wc -l <"$temp/calls")" = 1 ]
[ ! -e "$HOST_GC_DAILY" ]
rm -f "$HOST_GC_ATTEMPT" "$temp/calls"
host_buildkit_tick
grep -F '/v1.52/build/prune --get -X POST --data-urlencode all=false --data-urlencode reserved-space=10000000000 --data-urlencode filters={"until":["168h"]}' "$temp/calls"
grep -F 'max-used-space=30000000000 --data-urlencode min-free-space=40000000000' "$temp/calls"
host_buildkit_status_json | jq -e '.enabled and .state=="success" and .reclaimed_bytes==246 and .free_bytes==50000000000' >/dev/null
[ "$(wc -l <"$temp/calls")" = 3 ]
host_buildkit_tick
[ "$(wc -l <"$temp/calls")" = 3 ]
rm -f "$HOST_GC_ATTEMPT"
host_buildkit_tick
[ "$(wc -l <"$temp/calls")" = 5 ]
rm -f "$HOST_GC_ATTEMPT" "$HOST_GC_DAILY"
MOCK_VERSION=1.44 host_buildkit_tick
grep -F 'keep-storage=10000000000 --data-urlencode filters={"until":["168h"]}' "$temp/calls"
host_buildkit_status_json | jq -e '.message|contains("Legacy Engine")' >/dev/null
rm -f "$HOST_GC_ATTEMPT" "$HOST_GC_DAILY"
if MOCK_FAIL=1 host_buildkit_tick; then exit 1; fi
[ ! -e "$HOST_GC_DAILY" ]
host_buildkit_status_json | jq -e '.state=="error"' >/dev/null
touch "$RUNDIR/deployment-paused"
rm -f "$HOST_GC_ATTEMPT"
count="$(wc -l <"$temp/calls")"
host_buildkit_tick
[ "$(wc -l <"$temp/calls")" = "$count" ]
printf '%s\n' 'host-buildkit: opt-in, idle gating, daily retention, pressure limits, rate bound, legacy fallback and failure paths passed'
