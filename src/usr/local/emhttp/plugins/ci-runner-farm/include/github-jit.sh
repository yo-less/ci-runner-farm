#!/bin/bash
# Called under the fleet lock. Each journal entry is durable before GitHub or
# Docker mutations, and contains only runner metadata, never a JIT credential.
JIT_LABEL=net.unraid.ci-runner-farm.jit
JIT_STATE="$CFGDIR/github-jit"
JIT_STATUS="$RUNDIR/github-jit-status.json"
JIT_LOCK="$RUNDIR/github-jit-daemon.lock"
JIT_LOG="$RUNDIR/github-jit.log"

jit_timestamp_lines() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    printf '[%(%Y-%m-%dT%H:%M:%S%z)T] %s\n' -1 "$line"
  done
}

jit_diagnostic() {
  local message="$1" active="${2:-0}" queued="${3:--1}" repo="${4:-}"
  local severity="${5:-info}" tmp previous
  tmp="$(mktemp "$RUNDIR/jit-status.XXXXXX")" || return 1
  previous="$(jq -r '[.severity // "info", .reason, .repository, (.active | tostring)] | join("|")' "$JIT_STATUS" 2>/dev/null)" || previous=''
  jq -n --arg reason "$message" --arg repository "$repo" --arg severity "$severity" --argjson active "$active" \
    --argjson queued "$queued" --argjson updated "$(date +%s)" --argjson workers "${JIT_WORKERS:-[]}" \
    --arg owner "${JIT_DISCOVERY_OWNER:-}" --argjson discovered "${JIT_DISCOVERED:-0}" --argjson discovery_errors "${JIT_DISCOVERY_ERRORS:-0}" \
    '{reason:$reason, severity:$severity, repository:$repository, active:$active, queued:$queued, updated:$updated, workers:$workers,
      discovery:{enabled:($owner != ""),owner:$owner,additional_repositories:$discovered,errors:$discovery_errors}}' > "$tmp" &&
    mv -f -- "$tmp" "$JIT_STATUS" || { rm -f -- "$tmp"; return 1; }
  if [ "$previous" != "$severity|$message|$repo|$active" ]; then
    local prefix=''
    if [ "$severity" = info ]; then
      case "$previous" in error\|*|warning\|*) prefix='Recovered · ' ;; esac
    fi
    printf '%s%s%s (%s allocated)\n' "$prefix" "$message" "${repo:+ [$repo]}" "$active" | jit_timestamp_lines >>"$JIT_LOG"
  fi
}

jit_pending() {
  local record
  for record in "$JIT_STATE"/ci-runner-jit-*.json; do
    [ ! -e "$record" ] || return 0
  done
  return 1
}

jit_daemon_running() {
  [ -r "$JIT_LOCK" ] && ! (flock -n 6) 6<"$JIT_LOCK"
}

jit_status_json() {
  local state=stopped snapshot='{}'
  if jit_daemon_running; then
    state=started
    [ ! -e "$JIT_STATE/drain" ] || state=draining
  fi
  [ ! -r "$JIT_STATUS" ] || snapshot="$(cat "$JIT_STATUS")"
  local deployment='{"enabled":false}'
  if declare -F deploy_status_json >/dev/null; then
    deployment="$(deploy_status_json)" || deployment='{"enabled":false}'
  fi
  jq -c --arg state "$state" --argjson deployment "$deployment" '. + {state:$state,deployment:$deployment}' <<< "$snapshot"
}

jit_validate() {
  [ "$CI_PROVIDER" = github ] && [ "$GH_SCOPE" = repo ] &&
    [ "$RUNNER_MODE" = single ] && [ "$AUTOSCALE" = false ] &&
    [ "$IMAGE_AUTOUPDATE" = false ] && [ "$PODMAN_POOL_STORAGE" = false ] &&
    [ "$DOCKER_STORE_BUDGET_GIB" = 0 ] && [ -z "$USER_SHARE_MOUNTS" ] &&
    [ -n "$WORK_TMPFS_SIZE" ] && [ "$SHARE_DOCKER_SOCK" = false ] &&
    [ "$RUNNER_COUNT" -ge 1 ] && [ "$RUNNER_COUNT" -le 20 ] &&
    [ "$JIT_POLL_INTERVAL" -ge 15 ] && [ "$JIT_POLL_INTERVAL" -le 600 ] &&
    [ "$JIT_RUNNER_GROUP_ID" -ge 1 ] && command -v jq >/dev/null ||
    { err "JIT requires GitHub repository scope, single fleet, workspace tmpfs, and valid limits. Disable static autoscale, automatic image updates, host socket, share mounts, pooled Podman and per-store budgets."; return 1; }
  [ "$(uname -m)" = x86_64 ] || { err "This JIT runner profile requires Linux x64."; return 1; }
  { [ -n "$GH_REPOS" ] || [ -n "${JIT_DISCOVERY_OWNER:-}" ]; } && [ -n "$RUNNER_LABELS" ] || return 1
  if [ -n "${JIT_DISCOVERY_OWNER:-}" ]; then
    [[ "$JIT_DISCOVERY_OWNER" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] ||
      { err "JIT auto-discovery requires a valid GitHub personal account login."; return 1; }
    [ -z "${GH_APP_ID:-}" ] ||
      { err "JIT auto-discovery is restricted to personal access token authentication."; return 1; }
  fi
  local repo
  for repo in $GH_REPOS; do
    [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && "${repo#*/}" != . && "${repo#*/}" != .. ]] || return 1
  done
}

jit_label_set() {
  jq -cn --arg labels "$RUNNER_LABELS" \
    '(["self-hosted","linux","x64"] + ($labels | split(",") | map(gsub("^ +| +$";"") | select(length > 0)))) | unique_by(ascii_downcase)'
}

# The authenticated owner's private repository list is separate from the
# explicit monitoring list: never persist discovered repos to GH_REPOS or
# enable Compose deployment rules as a side effect. A complete paginated
# result is required. GitHub's existing ETag/rate-budget helper handles GETs.
jit_discover_repos() {
  local owner="${JIT_DISCOVERY_OWNER,,}" identity response page count eligible matches=''
  [[ "$owner" =~ ^[a-z0-9][a-z0-9-]{0,38}$ ]] || return 1
  [ -z "${GH_APP_ID:-}" ] || return 1
  identity="$(gh_api GET "/user")" || return 1
  jq -e --arg owner "$owner" '
    type == "object" and ((.login // "" | ascii_downcase) == $owner)
  ' <<< "$identity" >/dev/null || return 1
  for page in {1..20}; do
    response="$(gh_api GET "/user/repos?affiliation=owner&visibility=private&per_page=100&page=$page")" || return 1
    count="$(jq -er 'if type == "array" then length else error("Invalid repository list") end' <<< "$response")" || return 1
    [ "$count" -le 100 ] || return 1
    eligible="$(jq -r --arg owner "$owner" '
      .[] |
      select(.private == true and .archived == false and .disabled == false and
        .permissions.admin == true and (.owner.login | type) == "string" and
        (.owner.login | ascii_downcase) == $owner and (.full_name | type) == "string") |
      .full_name | ascii_downcase |
      select(startswith($owner + "/") and test("^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9_.-]*$"))
    ' <<< "$response")" || return 1
    matches+="$eligible"$'\n'
    if [ "$count" -lt 100 ]; then
      printf '%s' "$matches" | sed '/^$/d' | sort -u
      return 0
    fi
  done
  # Do not silently schedule from a truncated enumeration.
  return 1
}

# Re-check visibility and ownership at the point of admission, bypassing a
# cached repository response. Explicit targets retain their existing private
# check; discovered ones must still belong to the configured account and be
# administerable. This prevents a transferred or made-public repo from using
# a slot on the strength of the earlier list.
jit_verify_repository() {
  local repo="$1" discovered="${2:-false}" response
  response="$(GH_API_NO_CACHE=1 gh_api GET "/repos/$repo")" || return 1
  if [ "$discovered" = true ]; then
    jq -e --arg repo "${repo,,}" --arg owner "${JIT_DISCOVERY_OWNER,,}" '
      .private == true and .archived == false and .disabled == false and
      .permissions.admin == true and
      ((.owner.login // "" | ascii_downcase) == $owner) and
      ((.full_name // "" | ascii_downcase) == $repo)
    ' <<< "$response" >/dev/null
  else
    jq -e '.private == true' <<< "$response" >/dev/null
  fi
}

jit_list_jobs() {
  local repo="$1" labels="$2" status runs ids id jobs recent all_runs
  # GitHub can omit active runs from a status-filtered listing. Always inspect
  # the latest unfiltered page as well, selecting active statuses locally.
  # Keep paginated filtered queries for older queued and in-progress runs.
  recent="$(gh_api GET "/repos/$repo/actions/runs?per_page=100")" || return 1
  [ -n "$recent" ] || return 1
  # A repository that has never run a workflow needs no follow-up calls.
  # Check the unfiltered total rather than an empty status-filtered listing.
  if jq -e '.total_count == 0 and (.workflow_runs | type) == "array" and (.workflow_runs | length) == 0' <<< "$recent" >/dev/null; then
    return 0
  fi
  all_runs="$(jq -c '
    if (.workflow_runs | type) != "array" then error("Invalid workflow list")
    else {workflow_runs: [.workflow_runs[] |
      select(.status == "queued" or .status == "in_progress" or
             .status == "waiting" or .status == "requested" or .status == "pending")]} end
  ' <<< "$recent")" || return 1
  [ -n "$all_runs" ] || return 1
  for status in queued in_progress; do
    runs="$(gh_api_pages "/repos/$repo/actions/runs?status=$status&per_page=100" workflow_runs)" || return 1
    [ -n "$runs" ] || return 1
    all_runs+=$'\n'"$runs"
  done
  # A run can appear in both filtered queries and the unfiltered page.
  ids="$(jq -rs '
    if any(.[]; (.workflow_runs | type) != "array") then error("Invalid workflow list")
    else map(.workflow_runs[]) |
      if any(.[]; (.id | type) != "number") then error("Invalid workflow ID")
      else unique_by(.id) | .[].id end
    end
  ' <<< "$all_runs")" || return 1
  for id in $ids; do
      jobs="$(gh_api_pages "/repos/$repo/actions/runs/$id/jobs?filter=latest&per_page=100" jobs)" || return 1
      jq -cs --argjson labels "$labels" '
        ($labels | map(ascii_downcase)) as $have |
        map(.jobs[])[] |
        if .status == "queued" then
          ((.labels // []) | map(ascii_downcase)) as $need |
          select(($need | index("self-hosted")) != null and ($need - $have | length) == 0) |
          {id, status, created_at}
        elif .status == "in_progress" and (.runner_name // "") != "" then
          {id, status, runner_name, job: .name, job_started: .started_at,
            step: ([.steps[]? | select(.status == "in_progress") | .name][0] // null)}
        else empty end' <<< "$jobs" || return 1
  done
}

jit_journal() {
  local name="$1" repo="$2" runner_name="$3" runner_id="${4:-null}" created="${5:-$(date +%s)}" tmp
  tmp="$(mktemp "$JIT_STATE/.journal.XXXXXX")" || return 1
  jq -n --arg repository "$repo" --arg runner_name "$runner_name" \
    --argjson runner_id "$runner_id" --argjson created "$created" \
    '{repository:$repository, runner_name:$runner_name, runner_id:$runner_id, created:$created}' > "$tmp" &&
    mv -f -- "$tmp" "$JIT_STATE/$name.json" && sync -f "$JIT_STATE" ||
    { rm -f -- "$tmp"; return 1; }
}

jit_runner_name() {
  local repo="$1" prefix remote journal reservation index=1
  prefix="${repo##*/}"
  prefix="${prefix,,}"
  prefix="${prefix:0:50}"
  remote="$(GH_API_BACKGROUND=1 jit_registrations "$repo")" || return 1
  # A full paginated result may have hit the API helper's page limit.
  jq -e 'length < 2000' <<< "$remote" >/dev/null || return 1
  local -A occupied=()
  while IFS= read -r reservation; do
    [ -n "$reservation" ] || continue
    occupied["${reservation,,}"]=1
  done < <(jq -r '.[].name' <<< "$remote")
  for journal in "$JIT_STATE"/ci-runner-jit-*.json; do
    [ -f "$journal" ] || continue
    reservation="$(jq -er --arg repo "${repo,,}" '
      if (.repository | ascii_downcase) == $repo then .runner_name // "" else "" end
    ' "$journal")" || return 1
    [ -n "$reservation" ] || continue
    occupied["${reservation,,}"]=1
  done
  while [ "${occupied[$prefix-$index]:-0}" = 1 ]; do
    index=$((index+1))
  done
  printf '%s-%s\n' "$prefix" "$index"
}

jit_launch() {
  local repo="$1" labels="$2" name runner_name runner_id created body response config
  name="ci-runner-jit-$(tr -d '-' < /proc/sys/kernel/random/uuid)"
  runner_name="$(jit_runner_name "$repo")" || return 1
  local image
  image="$(effective_image)" || return 1
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    [ "$IMAGE_SOURCE" = remote ] && github_prepare_remote_image "$image" >/dev/null || return 1
  fi
  local EPHEMERAL=true NO_REGISTER=1 GH_REPOS="$repo" ARGS_TMPDIR='' ARGS=() arg rebuilt=()
  github_build_args 1 "$name" || return 1
  if [ "$DIND" = true ]; then
    rmdir -- "$CACHE_ROOT/docker/$name" "$CACHE_ROOT/dind-logs/$name" || return 1
  fi
  local index
  for ((index=0; index<${#ARGS[@]}-1; index++)); do
    arg="${ARGS[index]}"
    case "$arg" in
      "${MANAGED_LABEL%=*}=true") arg="$JIT_LABEL=true" ;;
      "$GITHUB_RUNNER_NAME_LABEL="*) arg="$GITHUB_RUNNER_NAME_LABEL=$runner_name" ;;
      RUNNER_NAME=*) arg="RUNNER_NAME=$runner_name" ;;
      "$CACHE_ROOT/docker/$name:/var/lib/docker") arg="/var/lib/docker" ;;
      -v)
        if [ "${ARGS[index+1]}" = "$CACHE_ROOT/dind-logs/$name:/var/log/dind" ]; then
          index=$((index+1))
          continue
        fi ;;
    esac
    rebuilt+=("$arg")
  done
  # This is an anonymous volume. Removing the container with -v reclaims it.
  # The configured package caches and registry mirror remain available.
  image="${ARGS[-1]}"
  created="$(date +%s)"
  jit_journal "$name" "$repo" "$runner_name" null "$created" || return 1
  body="$(jq -cn --arg name "$runner_name" --argjson labels "$labels" --argjson group "$JIT_RUNNER_GROUP_ID" \
    '{name:$name,labels:$labels,runner_group_id:$group,work_folder:"_work"}')" || return 1
  response="$(GH_API_BACKGROUND=1 gh_api POST "/repos/$repo/actions/runners/generate-jitconfig" "$body")" || return 1
  runner_id="$(jq -er --arg name "$runner_name" '.runner | select(.name == $name) | .id | numbers | select(. > 0 and . == floor)' <<< "$response")" || return 1
  jit_journal "$name" "$repo" "$runner_name" "$runner_id" "$created" || return 1
  config="$(jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=_-]+$"))' <<< "$response")" || return 1
  docker run "${rebuilt[@]}" --pull=never --init --entrypoint /bin/bash \
    --mount "type=bind,src=$JIT_ENTRYPOINT,dst=/crf-jit-entrypoint.sh,readonly" \
    --env-file <(printf 'CRF_JIT_CONFIG=%s\n' "$config") --label "$JIT_LABEL.repository=$repo" \
    "$image" /crf-jit-entrypoint.sh >/dev/null 2>&1
}

jit_registrations() {
  gh_api_pages "/repos/$1/actions/runners?per_page=100" runners |
    jq -cs 'map(.runners[]) | unique_by(.id)'
}

jit_record_worker() {
  JIT_WORKERS="$(jq -c --arg name "$1" --arg repository "$2" --arg phase "$3" \
    '. + [{name:$name, repository:$repository, phase:$phase}]' <<< "${JIT_WORKERS:-[]}")"
}

jit_reconcile() {
  local containers="$1" journal name repo state remote registered id now created runner_name runner_id phase
  local -A registry=()
  now="$(date +%s)"
  JIT_ACTIVE=0
  JIT_IDLE=()
  for journal in "$JIT_STATE"/ci-runner-jit-*.json; do
    [ -f "$journal" ] || continue
    name="${journal##*/}"; name="${name%.json}"
    repo="$(jq -er '.repository | strings | select(test("^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$"))' "$journal")" || return 1
    created="$(jq -er '.created | numbers | floor' "$journal")" || return 1
    runner_name="$(jq -er --arg legacy "$name" '.runner_name // $legacy | strings' "$journal")" || return 1
    runner_id="$(jq -er 'if has("runner_name") then (.runner_id // "pending") else "legacy" end' "$journal")" || return 1
    state="$(awk -F'|' -v name="$name" '$1 == name {print $2}' <<< "$containers")"
    if [ "$state" = exited ] || [ "$state" = created ] || [ "$state" = dead ]; then
      # Docker refuses removal if a concurrent start put this container back
      # into running state. Never force-remove or stop a live listener.
      docker rm -v "$name" >/dev/null 2>&1 || return 1
      state=""
    fi
    if [ "$state" = "" ] && [ "$((now-created))" -lt 120 ]; then
      JIT_ACTIVE=$((JIT_ACTIVE+1))
      JIT_IDLE["$repo"]=$((${JIT_IDLE[$repo]:-0}+1))
      jit_record_worker "$runner_name" "$repo" "Waiting for registration cleanup" || return 1
      continue
    fi
    if [ -z "${registry[$repo]:-}" ]; then
      registry["$repo"]="$(GH_API_BACKGROUND=1 jit_registrations "$repo")" || return 1
    fi
    remote="${registry[$repo]}"
    registered="$(jq -c --arg name "$runner_name" --arg id "$runner_id" '
      [.[] | select(.name == $name and ($id == "legacy" or $id == "pending" or (.id | tostring) == $id))]
      | last // null
    ' <<< "$remote")" || return 1
    if [ -n "$state" ]; then
      JIT_ACTIVE=$((JIT_ACTIVE+1))
      if [ "$(jq -r '.busy // false' <<< "$registered")" = false ]; then
        JIT_IDLE["$repo"]=$((${JIT_IDLE[$repo]:-0}+1))
      fi
      phase="$(jq -r '
        if .busy == true then "Running job"
          elif .status == "online" then "Waiting for a job"
          else "Starting or reconnecting" end
      ' <<< "$registered")" || return 1
      jit_record_worker "$runner_name" "$repo" "$phase" || return 1
      continue
    fi
    # A lost registration response leaves an ambiguous name collision. Only a
    # returned ID (or a legacy random name) is proof that it is ours to delete.
    id="$(jq -r --arg owner "$runner_id" 'select($owner != "pending" and .status == "offline" and .busy == false) | .id' <<< "$registered")" || return 1
    if [ -n "$id" ]; then
      GH_API_BACKGROUND=1 gh_api DELETE "/repos/$repo/actions/runners/$id" >/dev/null || return 1
    elif [ "$registered" != null ]; then
      JIT_ACTIVE=$((JIT_ACTIVE+1))
      jit_record_worker "$runner_name" "$repo" "Waiting for GitHub to release the registration" || return 1
      continue
    fi
    rm -f -- "$journal" || return 1
  done
  # An unjournaled container must still count against capacity. Leave it alone
  # and require operator investigation before admitting any new work.
  for name in $(cut -d'|' -f1 <<< "$containers"); do
    [ -f "$JIT_STATE/$name.json" ] && continue
    state="$(awk -F'|' -v name="$name" '$1 == name {print $2}' <<< "$containers")"
    case "$state" in
      exited|created|dead) docker inspect "$name" >/dev/null 2>&1 || continue ;;
    esac
    return 1
  done
}

jit_candidate() {
  # Least recently served repository wins. Queue age breaks ties. The cursor
  # is persisted before launch so a repeatedly failing repository cannot lead
  # every poll. Idle and booting runners cover demand for their own repository.
  local repo jobs count oldest served candidates='' discovered='' key
  local -A targets=() explicit=()
  JIT_QUEUED=0
  JIT_DISCOVERED=0
  JIT_DISCOVERY_ERRORS=0
  JIT_CANDIDATE_DISCOVERED=false
  for repo in $GH_REPOS; do
    key="${repo,,}"
    targets["$key"]="$repo"
    explicit["$key"]=1
  done
  if [ -n "${JIT_DISCOVERY_OWNER:-}" ]; then
    if discovered="$(jit_discover_repos)"; then
      while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        key="${repo,,}"
        [ -z "${targets[$key]+set}" ] || continue
        targets["$key"]="$repo"
        JIT_DISCOVERED=$((JIT_DISCOVERED+1))
      done <<< "$discovered"
    else
      # Incomplete discovery never widens the target set. Explicitly monitored
      # repositories should still receive jobs during a catalogue/API outage.
      JIT_DISCOVERY_ERRORS=$((JIT_DISCOVERY_ERRORS+1))
    fi
  fi
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    repo="${targets[$key]}"
    if ! jobs="$(jit_list_jobs "$repo" "$1")"; then
      # An automatically discovered repository can disable Actions or deny
      # API access; it must not block all other owned repositories.
      [ -z "${explicit[$key]+set}" ] || return 1
      JIT_DISCOVERY_ERRORS=$((JIT_DISCOVERY_ERRORS+1))
      continue
    fi
    jobs="$(jq -cs 'unique_by(.id)' <<< "$jobs")" || return 1
    if [ "${JIT_WORKERS:-[]}" != '[]' ]; then
      JIT_WORKERS="$(jq -c --arg repo "$repo" --argjson jobs "$jobs" '
        ($jobs | map(select(.status == "in_progress")) | INDEX(.runner_name)) as $running |
        map(if .repository == $repo and .phase == "Running job" and $running[.name] then
          . + ($running[.name] | {job, step, job_started})
        else . end)' <<< "$JIT_WORKERS")" || return 1
    fi
    jobs="$(jq -c 'map(select(.status == "queued")) | sort_by(.created_at)' <<< "$jobs")" || return 1
    count="$(jq 'length' <<< "$jobs")" || return 1
    JIT_QUEUED=$((JIT_QUEUED+count))
    [ "$count" -gt "${JIT_IDLE[$repo]:-0}" ] || continue
    oldest="$(jq -r '.[0].created_at // ""' <<< "$jobs")"
    served="$(cat "$JIT_STATE/served.${repo//\//+}" 2>/dev/null || true)"
    [[ "$served" =~ ^[0-9]{1,14}$ ]] || served=0
    candidates+="$served|$oldest|$repo"$'\n'
  done < <(printf '%s\n' "${!targets[@]}" | sed '/^$/d' | sort)
  JIT_CANDIDATE="$(printf %s "$candidates" | sort -t'|' -k1,1n -k2,2 -k3,3 | head -1 | cut -d'|' -f3)"
  if [ -n "$JIT_CANDIDATE" ] && [ -z "${explicit[${JIT_CANDIDATE,,}]+set}" ]; then
    JIT_CANDIDATE_DISCOVERED=true
  fi
}

jit_admit() {
  # The existing growth gate normally protects capacity above the static floor.
  # JIT has no floor, so every allocation passes through the same gate.
  local AUTOSCALE=true AUTOSCALE_MIN=0 GROWTH_BACKPRESSURE=true
  runner_starts_allowed && crf_storage_start_admit "JIT runner" &&
    growth_gate_admit default "$1" "JIT runner"
}

jit_tick() {
  local containers labels static active=0 JIT_WORKERS='[]'
  local -A JIT_IDLE=()
  local JIT_ACTIVE JIT_QUEUED JIT_CANDIDATE JIT_CANDIDATE_DISCOVERED=false
  local JIT_DISCOVERED=0 JIT_DISCOVERY_ERRORS=0
  containers="$(docker ps -a --filter "label=$JIT_LABEL=true" --format '{{.Names}}|{{.State}}')" ||
    { jit_diagnostic "Docker inventory unavailable" 0 -1 '' error; return 1; }
  jit_reconcile "$containers" ||
    { jit_diagnostic "Reconciliation paused. Check GitHub access, API limits and runner inventory." 0 -1 '' error; return 1; }
  active="$JIT_ACTIVE"
  if [ -e "$JIT_STATE/drain" ] || [ "$GITHUB_ALLOCATION" != jit ]; then
    if [ "$active" = 0 ]; then
      jit_diagnostic "Stopped. Drain complete." "$active" -1 '' state
    else
      jit_diagnostic "Draining. Existing listeners can finish and no new runners are provisioned." "$active" -1 '' state
    fi
    return 0
  fi
  jit_validate || { jit_diagnostic "JIT configuration is invalid" "$active" -1 '' error; return 1; }
  static="$(managed_names)" || return 1
  [ -z "$static" ] || { jit_diagnostic "Static workers must be stopped before JIT can allocate" "$active" -1 '' warning; return 1; }
  labels="$(jit_label_set)" || return 1
  GH_API_BACKGROUND=1 jit_candidate "$labels" ||
    { jit_diagnostic "Job polling paused. Check Actions read access and API limits." "$active" -1 '' error; return 1; }
  if [ "$active" -ge "$RUNNER_COUNT" ]; then
    jit_diagnostic "Concurrent runner limit reached" "$active" "$JIT_QUEUED"
  elif [ "$JIT_QUEUED" = 0 ] && [ "$JIT_DISCOVERY_ERRORS" -gt 0 ]; then
    jit_diagnostic "Owned repository discovery incomplete. Check account, Actions permissions and API limits." "$active" "$JIT_QUEUED" '' warning
  elif [ "$JIT_QUEUED" = 0 ] && [ -n "${JIT_DISCOVERY_OWNER:-}" ]; then
    jit_diagnostic "Waiting for a matching GitHub job · $JIT_DISCOVERED additional owned repositories discovered" "$active" "$JIT_QUEUED"
  elif [ "$JIT_QUEUED" = 0 ]; then
    jit_diagnostic "Waiting for a matching GitHub job" "$active" "$JIT_QUEUED"
  elif [ -z "$JIT_CANDIDATE" ]; then
    jit_diagnostic "Queued jobs already have runners starting or waiting" "$active" "$JIT_QUEUED"
  elif ! jit_admit "$((active+1))"; then
    jit_diagnostic "Host resource policy paused new allocations" "$active" "$JIT_QUEUED" "$JIT_CANDIDATE" warning
  elif ! printf '%s\n' "$(date +%s%3N)" > "$JIT_STATE/served.${JIT_CANDIDATE//\//+}"; then
    jit_diagnostic "Could not persist repository scheduling order" "$active" "$JIT_QUEUED" '' error
  elif ! GH_API_BACKGROUND=1 jit_verify_repository "$JIT_CANDIDATE" "$JIT_CANDIDATE_DISCOVERED"; then
    jit_diagnostic "JIT requires a verified private repository" "$active" "$JIT_QUEUED" "$JIT_CANDIDATE" error
    return 1
  elif jit_launch "$JIT_CANDIDATE" "$labels"; then
    jit_diagnostic "Started a single-job runner" "$((active+1))" "$JIT_QUEUED" "$JIT_CANDIDATE"
  else
    jit_diagnostic "Runner start failed. Check JIT administration permissions and the runner image." "$active" "$JIT_QUEUED" "$JIT_CANDIDATE" error
    return 1
  fi
}

jit_daemon() {
  { exec 8>&- 7>&- 9>&-; } 2>/dev/null || true
  (
    flock -n 6 || exit 0
    printf '%s\n' 'JIT scheduler started' | jit_timestamp_lines >>"$JIT_LOG"
    while true; do
      with_fleet_lock try jit_tick 2>&1 | jit_timestamp_lines >>"$JIT_LOG"
      load_cfg
      if { [ "$GITHUB_ALLOCATION" != jit ] || [ -e "$JIT_STATE/drain" ]; } && ! jit_pending; then
        break
      fi
      # Deployment checks run in a separate process/lock. Slow image pulls
      # and health checks must never occupy the scheduler's fleet lock.
      if [ "$GITHUB_ALLOCATION" = jit ] && { [ -n "${DEPLOY_RULES:-}" ] || [ "${DEPLOY_ENABLED:-false}" = true ]; } && [ ! -e "$JIT_STATE/drain" ]; then
        "$0" github-jit-deploy-tick 6>&- >/dev/null 2>&1 &
      fi
      host_buildkit_maybe_start 6>&-
      local delay="$JIT_POLL_INTERVAL"
      [[ "$delay" =~ ^[1-9][0-9]{1,2}$ ]] && [ "$delay" -ge 15 ] && [ "$delay" -le 600 ] || delay=30
      sleep "$delay"
    done
  ) 6>"$JIT_LOCK"
}

jit_start() {
  jit_validate && pool_tokens_ready || return 1
  local names
  names="$(managed_names)" || return 1
  [ -z "$names" ] || { err "Stop the static fleet at an idle maintenance window before starting JIT."; return 1; }
  [ -r "$JIT_ENTRYPOINT" ] || { err "JIT runner entrypoint is missing"; return 1; }
  if jit_pending; then
    provision_base && firewall_prepare_replacement || return 1
  else
    provision_preflight || return 1
  fi
  (umask 077; mkdir -p "$JIT_STATE") || return 1
  rm -f -- "$JIT_STATE/drain" || return 1
  if ! jit_daemon_running && ! jit_pending; then
    jit_diagnostic "Checking GitHub for queued jobs" 0 -1 '' state
  fi
  nohup "$0" github-jit-daemon >>"$JIT_LOG" 2>&1 &
  log "GitHub JIT scheduler requested"
}

jit_drain() {
  (umask 077; mkdir -p "$JIT_STATE" && touch "$JIT_STATE/drain") || return 1
  nohup "$0" github-jit-daemon >>"$JIT_LOG" 2>&1 &
  log "JIT provisioning paused. Existing listeners and their builds can finish."
}
