#!/bin/bash
# Host default Engine BuildKit only. Never select a named/remote Buildx
# builder, touch a runner's DinD store, or prune general Docker resources.
HOST_GC_STATE="$RUNDIR/host-buildkit.json"
HOST_GC_ATTEMPT="$RUNDIR/host-buildkit-attempt"
HOST_GC_DAILY="$RUNDIR/host-buildkit-daily"
HOST_GC_LOCK="$RUNDIR/host-buildkit.lock"
HOST_GC_LOG="$RUNDIR/host-buildkit.log"

host_buildkit_valid() {
  local n
  for n in "$HOST_BUILDKIT_AGE_DAYS" "$HOST_BUILDKIT_RESERVED_GB" "$HOST_BUILDKIT_MAX_GB" "$HOST_BUILDKIT_FREE_GB" "$HOST_BUILDKIT_INTERVAL_MIN"; do
    [[ "$n" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  done
  [ "$HOST_BUILDKIT_AGE_DAYS" -le 3650 ] &&
  [ "$HOST_BUILDKIT_RESERVED_GB" -le "$HOST_BUILDKIT_MAX_GB" ] &&
  [ "$HOST_BUILDKIT_MAX_GB" -le 100000 ] &&
  [ "$HOST_BUILDKIT_FREE_GB" -le 100000 ] &&
  [ "$HOST_BUILDKIT_INTERVAL_MIN" -ge 5 ] &&
  [ "$HOST_BUILDKIT_INTERVAL_MIN" -le 1440 ]
}

host_buildkit_due() {
  local path="$1" interval="$2" now last=0
  now="$(date +%s)"
  if [ -r "$path" ]; then read -r last <"$path" || last=0; fi
  [[ "$last" =~ ^(0|[1-9][0-9]{0,11})$ ]] || last=0
  [ "$now" -lt "$last" ] || [ "$((now-last))" -ge "$interval" ]
}

host_buildkit_note() {
  local state="$1" message="$2" reclaimed="${3:-null}" free="${4:-null}" tmp
  tmp="$(mktemp "$RUNDIR/host-buildkit.XXXXXX")" || return 1
  jq -cn --arg state "$state" --arg message "$message" \
    --argjson reclaimed "$reclaimed" --argjson free "$free" --argjson now "$(date +%s)" \
    '{state:$state,message:$message,reclaimed_bytes:$reclaimed,free_bytes:$free,updated:$now}' >"$tmp" &&
    mv -f -- "$tmp" "$HOST_GC_STATE" || { rm -f -- "$tmp"; return 1; }
  printf '[%(%Y-%m-%dT%H:%M:%S%z)T] %s: %s (%s bytes reclaimed)\n' -1 "$state" "$message" "$reclaimed" >>"$HOST_GC_LOG"
  # Reuse the farm log only for maintenance outcomes, not skipped polls.
  if [ "$GITHUB_ALLOCATION" = jit ] && [ -n "${JIT_LOG:-}" ]; then
    printf '[%(%Y-%m-%dT%H:%M:%S%z)T] BuildKit · %s (%s bytes reclaimed)\n' -1 "$message" "$reclaimed" >>"$JIT_LOG"
  fi
}

host_buildkit_status_json() {
  if [ "${HOST_BUILDKIT_GC:-false}" != true ]; then printf '{"enabled":false}\n'; return; fi
  local status='{}'
  if [ -r "$HOST_GC_STATE" ]; then
    status="$(jq -ce 'select(type=="object")' "$HOST_GC_STATE" 2>/dev/null)" || status='{}'
  fi
  jq -cn --argjson status "$status" '{enabled:true,state:"waiting",message:"Waiting for an idle maintenance window."}+$status'
}

host_buildkit_api() {
  # Explicit Unix socket; ignore HTTP proxies, Docker contexts and curlrc.
  local path="$1"; shift
  curl -q --noproxy '*' --unix-socket /var/run/docker.sock --connect-timeout 5 --max-time 120 \
    --fail --silent --show-error "$@" "http://localhost$path"
}

host_buildkit_docker() {
  timeout -k 2 15 env -u DOCKER_HOST -u DOCKER_CONTEXT -u DOCKER_CONFIG \
    docker --host unix:///var/run/docker.sock "$@"
}

host_buildkit_idle() {
  local snapshot containers id inspected name
  [ ! -e "$RUNDIR/deployment-paused" ] || return 1
  # The JIT scheduler's last confirmed snapshot must be idle and current.
  if [ "$GITHUB_ALLOCATION" = jit ]; then
    [ ! -e "$JIT_STATE/drain" ] && jit_daemon_running || return 1
    [ -r "$JIT_STATUS" ] || return 1
    snapshot="$(cat "$JIT_STATUS")" || return 1
    jq -e --argjson now "$(date +%s)" --argjson ttl "$((JIT_POLL_INTERVAL*2+30))" '
      .active==0 and .queued==0 and .severity!="error" and .severity!="warning" and
      (.updated|type)=="number" and .updated<=$now and ($now-.updated)<=$ttl' <<<"$snapshot" >/dev/null || return 1
  else
    pgrep -f '[r]unner-farm.sh lifecycle-daemon' >/dev/null 2>&1 || return 1
  fi
  # No live JIT runner may be consuming host space, even with a stale snapshot.
  containers="$(host_buildkit_docker ps -q --filter "label=$JIT_LABEL=true")" || return 1
  [ -z "$containers" ] || return 1
  containers="$(host_buildkit_docker ps -q --filter "label=$MANAGED_LABEL")" || return 1
  for id in $containers; do
    [[ "$id" =~ ^[a-f0-9]{12,64}$ ]] || return 1
    inspected="$(host_buildkit_docker inspect "$id")" || return 1
    # Never prune when a live farm container could start using the host
    # Docker socket. Static private DinD runners also need a verified idle state.
    jq -e 'length==1 and .[0].State.Running==true and
      (.[0].Mounts|type)=="array" and
      (.[0].Mounts|all(.[]; ((.Source // "")|test("(^|/)docker\\.sock$")|not) and
                              ((.Destination // "")|test("(^|/)docker\\.sock$")|not)))' <<<"$inspected" >/dev/null || return 1
    name="$(jq -er '.[0].Name | ltrimstr("/") | select(test("^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$"))' <<<"$inspected")" || return 1
    [ "$GITHUB_ALLOCATION" != jit ] && [ "$(runner_state "$name")" = idle ] || return 1
  done
  ! pgrep -f '[r]unner-farm.sh build-image' >/dev/null 2>&1
}

host_buildkit_version() {
  local version
  version="$(host_buildkit_api /version)" || return 1
  jq -er '.ApiVersion | strings | select(test("^1\\.[1-9][0-9]?$"))' <<<"$version"
}

host_buildkit_free() {
  local root result
  root="$(host_buildkit_docker info --format '{{.DockerRootDir}}')" || return 1
  [[ "$root" = /* && -d "$root" ]] || return 1
  result="$(df -PB1 -- "$root" 2>/dev/null | awk 'NR==2 && $4 ~ /^[0-9]+$/ {print $4}')" || return 1
  [[ "$result" =~ ^[0-9]{1,18}$ ]] || return 1
  printf '%s\n' "$result"
}

host_buildkit_prune() {
  local version="$1" mode="$2" result reserve max free filters
  reserve=$((HOST_BUILDKIT_RESERVED_GB*1000000000))
  max=$((HOST_BUILDKIT_MAX_GB*1000000000))
  free=$((HOST_BUILDKIT_FREE_GB*1000000000))
  local -a params=(--get -X POST --data-urlencode 'all=false')
  if [ "${version#1.}" -ge 48 ]; then
    params+=(--data-urlencode "reserved-space=$reserve")
  else
    [ "$mode" = age ] || return 1
    params+=(--data-urlencode "keep-storage=$reserve")
  fi
  if [ "$mode" = age ]; then
    filters="$(jq -cn --arg age "$((HOST_BUILDKIT_AGE_DAYS*24))h" '{until:[$age]}')" || return 1
    params+=(--data-urlencode "filters=$filters")
  else
    params+=(--data-urlencode "max-used-space=$max" --data-urlencode "min-free-space=$free")
  fi
  result="$(host_buildkit_api "/v$version/build/prune" "${params[@]}")" || return 1
  jq -er '.SpaceReclaimed | numbers | select(.>=0 and .==floor)' <<<"$result"
}

host_buildkit_policy_id() {
  printf '%s|' "$HOST_BUILDKIT_GC" "$HOST_BUILDKIT_AGE_DAYS" "$HOST_BUILDKIT_RESERVED_GB" "$HOST_BUILDKIT_MAX_GB" "$HOST_BUILDKIT_FREE_GB" "$HOST_BUILDKIT_INTERVAL_MIN" "$GITHUB_ALLOCATION"
}

host_buildkit_policy_matches() (
  local expected="$1"
  load_cfg
  [ "$HOST_BUILDKIT_GC" = true ] && host_buildkit_valid &&
    [ "$(host_buildkit_policy_id)" = "$expected" ] && host_buildkit_idle
)

host_buildkit_tick_locked() {
  local now version daily=false amount=0 bytes free=null message policy
  [ "${HOST_BUILDKIT_GC:-false}" = true ] || return 0
  [ ! -e "$RUNDIR/deployment-paused" ] || return 0
  if ! host_buildkit_valid; then
    if host_buildkit_due "$HOST_GC_ATTEMPT" 900; then
      date +%s >"$HOST_GC_ATTEMPT"
      host_buildkit_note error "Invalid host BuildKit cache settings; no cleanup."
    fi
    return 1
  fi
  host_buildkit_due "$HOST_GC_ATTEMPT" "$((HOST_BUILDKIT_INTERVAL_MIN*60))" || return 0
  host_buildkit_idle || return 0
  policy="$(host_buildkit_policy_id)" || return 1
  # Stamp before any mutation: an unavailable engine or timeout cannot spin.
  now="$(date +%s)"
  printf '%s\n' "$now" >"$HOST_GC_ATTEMPT" || return 1
  version="$(host_buildkit_version)" || { host_buildkit_note error "Host Docker Engine API unavailable."; return 1; }
  if [ "${version#1.}" -lt 31 ]; then
    host_buildkit_note error "Docker Engine API is too old for safe cache retention; no cleanup."
    return 1
  fi
  host_buildkit_due "$HOST_GC_DAILY" 86400 && daily=true
  # Validate the filesystem before touching the local builder.
  free="$(host_buildkit_free)" || { host_buildkit_note error "Docker data-root capacity unavailable; no cleanup."; return 1; }
  if [ "$daily" = true ]; then
    host_buildkit_policy_matches "$policy" || return 0
    bytes="$(host_buildkit_prune "$version" age)" ||
      { host_buildkit_note error "Daily BuildKit age cleanup failed; no further cleanup this pass." null "$free"; return 1; }
    amount="$bytes"
    printf '%s\n' "$now" >"$HOST_GC_DAILY" || return 1
  fi
  if [ "${version#1.}" -ge 48 ]; then
    if ! host_buildkit_policy_matches "$policy"; then
      host_buildkit_note success "Pressure pass deferred; settings or fleet state changed." "$amount" "$free"
      return 0
    fi
    bytes="$(host_buildkit_prune "$version" pressure)" ||
      { host_buildkit_note error "BuildKit pressure cleanup failed." "$amount" "$free"; return 1; }
    amount=$((amount+bytes))
    message="BuildKit retention and pressure policy checked."
  else
    message="Legacy Engine: daily age cleanup only; pressure limits need API 1.48+."
  fi
  free="$(host_buildkit_free)" || free=null
  if [ "$free" != null ] && [ "$free" -lt "$((HOST_BUILDKIT_FREE_GB*1000000000))" ]; then
    host_buildkit_note warning "$message Free-space target not reached; active or unrelated Docker storage may remain." "$amount" "$free"
  else
    host_buildkit_note success "$message" "$amount" "$free"
  fi
}

host_buildkit_tick() {
  # Distinct from fleet.lock: slow GC cannot stall runner provisioning.
  (flock -n 7 || exit 0; host_buildkit_tick_locked) 7>"$HOST_GC_LOCK"
}

host_buildkit_maybe_start() {
  [ "${HOST_BUILDKIT_GC:-false}" = true ] || return 0
  local interval=900
  host_buildkit_valid && interval=$((HOST_BUILDKIT_INTERVAL_MIN*60))
  host_buildkit_due "$HOST_GC_ATTEMPT" "$interval" || return 0
  # Cheap snapshot gate avoids launching a process every JIT poll during builds.
  if [ "$GITHUB_ALLOCATION" = jit ]; then
    [ ! -e "$JIT_STATE/drain" ] && jq -e '.active==0 and .queued==0' "$JIT_STATUS" >/dev/null 2>&1 || return 0
  fi
  ("$0" host-buildkit-tick </dev/null >/dev/null 2>&1) 6>&- 7>&- 8>&- 9>&- &
}
