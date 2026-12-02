#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf -- "$temp"' EXIT
CFGDIR="$temp/config"
RUNDIR="$temp/run"
mkdir -p "$CFGDIR" "$RUNDIR"
source src/usr/local/emhttp/plugins/ci-runner-farm/include/github-jit.sh
mkdir -p "$JIT_STATE"
RUNNER_LABELS="ArCon, arcon, build"
GH_REPOS="owner/alpha owner/beta"

gh_api() {
  [ "$1" = GET ] || return 1
  case "$2" in
    */actions/runs\?per_page=100)
      case "${MOCK_RECENT:-normal}" in
        normal) printf '%s\n' '{"workflow_runs":[{"id":11,"status":"queued"},{"id":22,"status":"in_progress"},{"id":99,"status":"completed"}]}' ;;
        malformed) printf '%s\n' '{"workflow_runs":null}' ;;
        failed) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
}
gh_api_pages() {
  case "$1" in
    *status=queued*) if [ "${MOCK_FILTER_EMPTY:-0}" = 1 ]; then printf '%s\n' '{"workflow_runs":[]}'; else printf '%s\n' '{"workflow_runs":[{"id":11}]}'; fi ;;
    *status=in_progress*) if [ "${MOCK_FILTER_EMPTY:-0}" = 1 ]; then printf '%s\n' '{"workflow_runs":[]}'; else printf '%s\n' '{"workflow_runs":[{"id":11},{"id":22}]}'; fi ;;
    */11/jobs*) printf '%s\n' '{"jobs":[{"id":41,"status":"queued","labels":["X64","Self-Hosted","ARCON"],"created_at":"2026-04-01"},{"id":42,"status":"queued","labels":["ubuntu-latest"]},{"id":43,"status":"queued","labels":["self-hosted","gpu"]},{"id":44,"status":"in_progress","runner_name":"alpha-1","name":"Build image","started_at":"2026-04-01T10:00:00Z","steps":[{"name":"Checkout","status":"completed"},{"name":"Build layers","status":"in_progress"}]}]}' ;;
    */22/jobs*) printf '%s\n' '{"jobs":[{"id":45,"status":"queued","labels":["self-hosted","build"],"created_at":"2026-04-02"}]}' ;;
    *) return 1 ;;
  esac
}
labels="$(jit_label_set)"
[ "$(jq length <<< "$labels")" = 5 ]
[ "$(jit_list_jobs owner/alpha "$labels" | jq -sc 'map(select(.status == "queued") | .id) | sort')" = '[41,45]' ]
# Regression: filtered API requests incorrectly return no runs, while the
# unfiltered response still contains the queued/running workflows.
[ "$(MOCK_FILTER_EMPTY=1 jit_list_jobs owner/alpha "$labels" | jq -sc 'map(select(.status == "queued") | .id) | sort')" = '[41,45]' ]
if MOCK_RECENT=malformed jit_list_jobs owner/alpha "$labels" >/dev/null 2>&1; then exit 1; fi
if MOCK_RECENT=failed jit_list_jobs owner/alpha "$labels" >/dev/null 2>&1; then exit 1; fi
declare -A JIT_IDLE=([owner/alpha]=2)
JIT_WORKERS='[{"repository":"owner/alpha","name":"alpha-1","phase":"Running job"},{"repository":"owner/beta","name":"alpha-1","phase":"Waiting for a job"}]'
jit_candidate "$labels"
[ "$JIT_CANDIDATE" = owner/beta ]
[ "$JIT_QUEUED" = 4 ]
jq -e '.[0].job == "Build image" and .[0].step == "Build layers" and .[0].job_started == "2026-04-01T10:00:00Z" and .[1].job == null' <<< "$JIT_WORKERS" >/dev/null
JIT_WORKERS='[]'
JIT_IDLE=()
echo 100 > "$JIT_STATE/served.owner+alpha"
jit_candidate "$labels"
[ "$JIT_CANDIDATE" = owner/beta ]
echo 200 > "$JIT_STATE/served.owner+beta"
jit_candidate "$labels"
[ "$JIT_CANDIDATE" = owner/alpha ]

name=ci-runner-jit-test
# Read journals from releases that used the container name at GitHub as well.
jq -n --argjson created "$(date +%s)" '{repository:"owner/alpha", created:$created}' > "$JIT_STATE/$name.json"
docker() { [ "$*" = "rm -v $name" ] || return 1; touch "$temp/removed"; }
jit_registrations() { printf '[{"name":"%s","status":"online","busy":true,"id":2}]\n' "$name"; }
jit_reconcile "$name|running"
[ "$JIT_ACTIVE" = 1 ]
jq -e --arg name "$name" '.[0] | .name == $name and .phase == "Running job"' <<< "$JIT_WORKERS" >/dev/null
[ ! -e "$temp/removed" ]
jit_pending
jit_reconcile "$name|exited"
[ "$JIT_ACTIVE" = 1 ]
[ -e "$temp/removed" ]
jit_pending
jq '.created -= 180' "$JIT_STATE/$name.json" > "$temp/old"
mv "$temp/old" "$JIT_STATE/$name.json"
jit_registrations() { printf '[{"name":"%s","status":"offline","busy":false,"id":2}]\n' "$name"; }
gh_api() { [ "$*" = "DELETE /repos/owner/alpha/actions/runners/2" ] || return 1; touch "$temp/deregistered"; }
jit_reconcile ""
[ "$JIT_ACTIVE" = 0 ]
[ -e "$temp/deregistered" ]
if jit_pending; then exit 1; fi

jit_registrations() { printf '%s\n' '[{"name":"ALPHA-1","status":"offline","busy":false,"id":2}]'; }
jit_journal "$name" owner/alpha alpha-2 3
[ "$(jit_runner_name owner/alpha)" = alpha-3 ]
[ "$(jit_runner_name owner/beta)" = beta-1 ]
jit_journal "$name" owner/alpha alpha-2 3 "$(( $(date +%s)-180 ))"
jit_registrations() { printf '%s\n' '[{"name":"alpha-2","status":"offline","busy":false,"id":4}]'; }
gh_api() { echo "unexpected API request" >&2; return 1; }
jit_reconcile ""
if jit_pending; then exit 1; fi
[ "$(jit_runner_name owner/alpha)" = alpha-1 ]

jit_journal "$name" owner/alpha alpha-2 null "$(( $(date +%s)-180 ))"
jit_reconcile ""
[ "$JIT_ACTIVE" = 1 ]
jit_pending
rm "$JIT_STATE/$name.json"

runner_starts_allowed() { return 0; }
crf_storage_start_admit() { return 0; }
growth_gate_admit() { [ "$AUTOSCALE/$AUTOSCALE_MIN/$GROWTH_BACKPRESSURE" = true/0/true ]; }
jit_admit 1
growth_gate_admit() { return 1; }
if jit_admit 1; then exit 1; fi

docker() { [ "$1" = ps ]; }
touch "$JIT_STATE/drain"
jit_tick
jq -e '.active == 0 and .reason == "Stopped. Drain complete." and .workers == []' "$JIT_STATUS" >/dev/null
jit_diagnostic "Stopped. Drain complete." 0 -1 '' state
[ "$(wc -l < "$JIT_LOG")" -eq 1 ]
grep -Eq '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[-+][0-9]{4}\] Stopped\. Drain complete\.' "$JIT_LOG"
jit_status_json | jq -e '.state == "stopped" and .active == 0' >/dev/null
(
  flock -n 6
  jit_status_json | jq -e '.state == "draining"' >/dev/null
  rm "$JIT_STATE/drain"
  jit_diagnostic "Checking GitHub for queued jobs"
  jit_status_json | jq -e '.state == "started" and .active == 0 and .queued == -1' >/dev/null
) 6>"$JIT_LOCK"
jit_status_json | jq -e '.state == "stopped"' >/dev/null
jit_diagnostic "Runner start failed." 0 1 owner/alpha error
jq -e '.severity == "error"' "$JIT_STATUS" >/dev/null
jit_diagnostic "Started a single-job runner" 1 1 owner/alpha
jq -e '.severity == "info"' "$JIT_STATUS" >/dev/null
tail -n 1 "$JIT_LOG" | grep -F 'Recovered · Started a single-job runner'
printf '%s\n' 'github-jit: naming, routing, fairness, admission, drain and reconciliation passed'
