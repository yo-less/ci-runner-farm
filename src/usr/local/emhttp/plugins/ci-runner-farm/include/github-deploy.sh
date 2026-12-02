#!/bin/bash
# Host-only, opt-in deployment of one explicitly configured Compose service.
# Never accept a command, filesystem path or image name from CI output.
DEPLOY_STATUS="$RUNDIR/deployment-status.json"
DEPLOY_HISTORY="$CFGDIR/deployment-last.json"
DEPLOY_LOCK="$RUNDIR/deployment.lock"
DEPLOY_POLL="$RUNDIR/deployment-poll"

deploy_rule_id() {
  printf '%s\0' "$DEPLOY_REPO" "$DEPLOY_BRANCH" "$DEPLOY_WORKFLOW" "$DEPLOY_PUBLISH_STEP" \
    "$DEPLOY_PROJECT" "$DEPLOY_SERVICE" "$DEPLOY_DIRECTORY" | sha256sum | cut -d' ' -f1
}

deploy_config_valid() {
  [[ "$DEPLOY_REPO" =~ ^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9_.-]*$ ]] &&
  [[ "$DEPLOY_BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] &&
  [[ "$DEPLOY_WORKFLOW" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.ya?ml$ ]] &&
  [[ "$DEPLOY_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] &&
  [[ "$DEPLOY_SERVICE" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] &&
  [[ "$DEPLOY_DIRECTORY" = /mnt/* && "$DEPLOY_DIRECTORY" != *$'\n'* && "$DEPLOY_DIRECTORY" != *$'\r'* ]] &&
  [ -n "$DEPLOY_PUBLISH_STEP" ] || return 1
  local repo
  for repo in $GH_REPOS; do
    [ "${repo,,}" != "$DEPLOY_REPO" ] || return 0
  done
  return 1
}

deploy_active() {
  [ "$DEPLOY_ENABLED" = true ] && [ "$CI_PROVIDER" = github ] &&
  [ "$GITHUB_ALLOCATION" = jit ] && [ ! -e "$JIT_STATE/drain" ] &&
  [ ! -e "$RUNDIR/deployment-paused" ]
}

deploy_last() {
  local rule="$1"
  if [ -r "$DEPLOY_HISTORY" ]; then
    jq -c --arg rule "$rule" 'if .rule==$rule then . else null end' "$DEPLOY_HISTORY" 2>/dev/null || return 1
  else
    printf 'null\n'
  fi
}

deploy_notice() {
  local state="$1" message="$2" tmp old
  tmp="$(mktemp "$RUNDIR/deploy-status.XXXXXX")" || return 1
  old="$(jq -r '[.state,.message] | join("|")' "$DEPLOY_STATUS" 2>/dev/null)" || old=''
  jq -cn --arg rule "$rule" --arg state "$state" --arg message "$message" \
    '{rule:$rule,state:$state,message:$message}' >"$tmp" &&
    mv -f -- "$tmp" "$DEPLOY_STATUS" || { rm -f -- "$tmp"; return 1; }
  if [ "$old" != "$state|$message" ]; then
    printf 'Deployment · %s: %s\n' "$DEPLOY_REPO" "$message" | jit_timestamp_lines >>"$JIT_LOG"
  fi
}

deploy_status_json() {
  if [ "$DEPLOY_ENABLED" != true ]; then printf '{"enabled":false}\n'; return; fi
  local rule last snapshot='{}'
  rule="$(deploy_rule_id)" || return 1
  last="$(deploy_last "$rule")" || last=null
  if [ -r "$DEPLOY_STATUS" ]; then
    snapshot="$(jq -c --arg rule "$rule" 'if .rule==$rule then . else {} end' "$DEPLOY_STATUS" 2>/dev/null)" || snapshot='{}'
  fi
  if ! deploy_active || ! jit_daemon_running; then
    snapshot='{"state":"paused","message":"Deployment monitor is paused."}'
  fi
  jq -cn --arg repository "$DEPLOY_REPO" --argjson snapshot "$snapshot" --argjson last "$last" \
    '{enabled:true,repository:$repository,state:"monitoring",message:"Waiting for a successful production build."} + ($snapshot | del(.rule)) + {last:$last}'
}

# Poll the unfiltered recent run list; choose the newest matching workflow
# even if it is queued/failed. Never roll back to an older successful build.
deploy_select_run() {
  jq -c --arg repo "$DEPLOY_REPO" --arg branch "$DEPLOY_BRANCH" \
    --arg path ".github/workflows/$DEPLOY_WORKFLOW" '
      if (.workflow_runs|type)!="array" then error("invalid run list")
      else [.workflow_runs[] | select(
        ((.head_repository.full_name // "")|ascii_downcase)==$repo and
        .head_branch==$branch and .path==$path and
        (.event=="push" or .event=="workflow_dispatch"))] |
        sort_by(.run_number,.run_attempt) | last // null end'
}

deploy_publish_verified() {
  local run="$1" attempt="$2" jobs
  jobs="$(gh_api_pages "/repos/$DEPLOY_REPO/actions/runs/$run/attempts/$attempt/jobs?per_page=100" jobs)" || return 1
  [ -n "$jobs" ] || return 1
  jq -es --arg step "$DEPLOY_PUBLISH_STEP" '
    if any(.[];(.jobs|type)!="array") then error("invalid job list")
    else any(map(.jobs[])[]; .status=="completed" and .conclusion=="success" and
      ((["self-hosted","linux","x64","arcon"] - ((.labels // [])|map(ascii_downcase)))|length)==0 and
      any(.steps[]?; .name==$step and .status=="completed" and .conclusion=="success")) end
  ' <<<"$jobs" >/dev/null
}

deploy_head_matches() {
  local response
  response="$(GH_API_NO_CACHE=1 gh_api GET "/repos/$DEPLOY_REPO/git/ref/heads/$DEPLOY_BRANCH")" || return 1
  jq -e --arg sha "$1" '.object.type=="commit" and .object.sha==$sha' <<<"$response" >/dev/null
}

# Use the host daemon and its normal Docker credential store, not a runner's
# Docker-in-Docker daemon or a CI-supplied credential. Bound each host command.
deploy_docker() {
  timeout --kill-after=5 240 env -u DOCKER_HOST -u DOCKER_CONTEXT -u DOCKER_CONFIG \
    docker --host unix:///var/run/docker.sock "$@"
}

deploy_record() {
  local result="$1" tmp
  tmp="$(mktemp "$CFGDIR/.deployment.XXXXXX")" || return 1
  jq -cn --arg rule "$rule" --arg key "$key" --arg sha "$sha" --arg result "$result" \
    --argjson updated "$(date +%s)" \
    '{rule:$rule,key:$key,sha:$sha,result:$result,updated:$updated}' >"$tmp" &&
    mv -f -- "$tmp" "$DEPLOY_HISTORY" && sync -f "$CFGDIR" ||
    { rm -f -- "$tmp"; return 1; }
}

# Derive and verify the actual Compose file set from the existing container.
# Restrict every file to the operator's configured stack directory.
deploy_target() {
  local ids inspect stack work files f real config
  local -a file_list=()
  stack="$(realpath -e -- "$DEPLOY_DIRECTORY")" || return 1
  [[ "$stack" = /mnt/* && -d "$stack" ]] || return 1
  ids="$(deploy_docker ps -a --no-trunc \
    --filter "label=com.docker.compose.project=$DEPLOY_PROJECT" \
    --filter "label=com.docker.compose.service=$DEPLOY_SERVICE" \
    --format '{{.ID}}')" || return 1
  [[ "$ids" =~ ^[a-f0-9]{12,64}$ ]] || return 1
  inspect="$(deploy_docker inspect "$ids")" || return 1
  jq -e --arg project "$DEPLOY_PROJECT" --arg service "$DEPLOY_SERVICE" '
    length==1 and .[0].State.Running==true and
    .[0].Config.Labels["com.docker.compose.project"]==$project and
    .[0].Config.Labels["com.docker.compose.service"]==$service
  ' <<<"$inspect" >/dev/null || return 1
  work="$(jq -er '.[0].Config.Labels["com.docker.compose.project.working_dir"] | strings' <<<"$inspect")" || return 1
  [ "$(realpath -e -- "$work")" = "$stack" ] || return 1
  files="$(jq -er '.[0].Config.Labels["com.docker.compose.project.config_files"] | strings | select(length>0)' <<<"$inspect")" || return 1
  [[ "$files" != *$'\n'* && "$files" != *, && "$files" != ,* && "$files" != *,,* ]] || return 1
  IFS=',' read -r -a file_list <<<"$files"
  DEPLOY_COMPOSE=(compose --project-directory "$stack" -p "$DEPLOY_PROJECT")
  for f in "${file_list[@]}"; do
    [[ "$f" = /* ]] || return 1
    real="$(realpath -e -- "$f")" || return 1
    [[ "$real" = "$stack/"* && -f "$real" ]] || return 1
    DEPLOY_COMPOSE+=(-f "$real")
  done
  # Use an array, never eval or interpolate Compose paths into a shell.
  config="$(cd "$stack" && deploy_docker "${DEPLOY_COMPOSE[@]}" config --format json 2>/dev/null)" || return 1
  jq -e --arg service "$DEPLOY_SERVICE" --arg image "$image:latest" '
    .services[$service] as $s |
    $s.image==$image and ($s.healthcheck.disable // false)!=true and
    ($s.healthcheck.test[0] // "")!="NONE"
  ' <<<"$config" >/dev/null || return 1
  DEPLOY_STACK="$stack"
  DEPLOY_CONTAINER="$ids"
  DEPLOY_CURRENT_IMAGE="$(jq -er '.[0].Image | strings | select(test("^sha256:[a-f0-9]{64}$"))' <<<"$inspect")" || return 1
  DEPLOY_CURRENT_HEALTH="$(jq -r '.[0].State.Health.Status // "unknown"' <<<"$inspect")" || return 1
}

deploy_image_id() {
  local data
  data="$(deploy_docker image inspect "$1" 2>/dev/null)" || return 1
  jq -er --arg sha "$sha" --arg source "https://github.com/$DEPLOY_REPO" '
    .[0] | select(.Config.Labels["org.opencontainers.image.revision"]==$sha and
      .Config.Labels["org.opencontainers.image.source"]==$source and
      (.Config.Healthcheck.Test|type)=="array" and
      (.Config.Healthcheck.Test|length)>0 and .Config.Healthcheck.Test[0]!="NONE") |
      .Id | strings | select(test("^sha256:[a-f0-9]{64}$"))' <<<"$data"
}

deploy_update() {
  local expected current_rule latest final ids
  local DEPLOY_STACK DEPLOY_CONTAINER DEPLOY_CURRENT_IMAGE DEPLOY_CURRENT_HEALTH
  local -a DEPLOY_COMPOSE=()
  # Verify the host target before accessing the registry. Never start a stopped
  # service or deploy into a newly guessed Compose project.
  if ! deploy_target 2>/dev/null; then
    deploy_notice error "Target not verified. Check the running Compose project, service, directory and latest image."
    return 1
  fi
  deploy_notice deploying "Verifying published commit image." || return 1
  if ! deploy_docker pull "$image:sha-${sha:0:12}" >/dev/null 2>&1 ||
     ! expected="$(deploy_image_id "$image:sha-${sha:0:12}")" ||
     ! deploy_docker pull "$image:latest" >/dev/null 2>&1 ||
     ! latest="$(deploy_image_id "$image:latest")" || [ "$latest" != "$expected" ]; then
    deploy_notice error "Published tags or OCI labels do not match, or the host cannot pull GHCR. No service changed."
    return 1
  fi
  # Reload the settings and credentials before the mutation; disabling the
  # rule, stopping the fleet or changing target while pulling fences deployment.
  load_cfg
  reload_secret_files || return 1
  current_rule="$(deploy_rule_id)" || return 1
  if ! deploy_active || [ "$current_rule" != "$rule" ] || ! jit_daemon_running ||
     ! deploy_head_matches "$sha"; then
    deploy_notice monitoring "Production branch or deployment configuration changed. No service changed."
    return 0
  fi
  # Re-inspect to protect against a manual stop or target reconfiguration.
  if ! deploy_target 2>/dev/null || [ "$(deploy_image_id "$image:latest")" != "$expected" ]; then
    deploy_notice error "Target or local latest image changed during verification. No service changed."
    return 1
  fi
  if [ "$DEPLOY_CURRENT_IMAGE" = "$expected" ]; then
    if [ "$DEPLOY_CURRENT_HEALTH" = healthy ]; then
      deploy_record success && deploy_notice success "Published image already running and healthy." || return 1
      return 0
    fi
    deploy_notice error "Published image is already running but is not healthy. Inspect the service."
    return 1
  fi
  # Journal before recreation. Do not retry an interrupted or failed mutation
  # for the same run attempt, and never roll back a possibly migrated database.
  deploy_record attempted || { deploy_notice error "Could not persist deployment journal. No service changed."; return 1; }
  deploy_notice deploying "Updating the configured Compose service." || return 1
  if (cd "$DEPLOY_STACK" && deploy_docker "${DEPLOY_COMPOSE[@]}" up -d --no-deps --no-build --pull never --wait --wait-timeout 120 "$DEPLOY_SERVICE" >/dev/null 2>&1) &&
     ids="$(deploy_docker ps -a --no-trunc --filter "label=com.docker.compose.project=$DEPLOY_PROJECT" --filter "label=com.docker.compose.service=$DEPLOY_SERVICE" --format '{{.ID}}')" &&
     [[ "$ids" =~ ^[a-f0-9]{12,64}$ ]] &&
     final="$(deploy_docker inspect "$ids")" &&
     jq -e --arg image "$expected" 'length==1 and .[0].Image==$image and .[0].State.Running==true and .[0].State.Health.Status=="healthy"' <<<"$final" >/dev/null; then
    deploy_record success && deploy_notice success "New image deployed; container health check passed." || return 1
  else
    deploy_record failed
    deploy_notice error "Deployment failed or health verification timed out. Inspect the container; no automatic retry or rollback."
    return 1
  fi
}

deploy_tick_locked() {
  local GH_API_BACKGROUND=1 rule run last key sha id attempt image response now old last_poll
  deploy_active && jit_daemon_running || return 0
  rule="$(deploy_rule_id)" || return 1
  if ! deploy_config_valid; then
    deploy_notice error "Invalid deployment settings or repository not monitored."
    return 1
  fi
  now="$(date +%s)"
  old='' last_poll=0
  if [ -r "$DEPLOY_POLL" ]; then read -r old last_poll <"$DEPLOY_POLL" || true; fi
  [[ "$last_poll" =~ ^[0-9]{1,12}$ ]] || last_poll=0
  if [ "$old" = "$rule" ] && [ "$((now-last_poll))" -lt 60 ] && [ "$now" -ge "$last_poll" ]; then return 0; fi
  printf '%s %s\n' "$rule" "$now" >"$DEPLOY_POLL" || return 1
  response="$(gh_api GET "/repos/$DEPLOY_REPO/actions/runs?per_page=100")" &&
    [ -n "$response" ] && run="$(deploy_select_run <<<"$response")" ||
    { deploy_notice error "Cannot check GitHub deployment workflow. Check Actions read access."; return 1; }
  if ! jq -e '.status=="completed" and .conclusion=="success"' <<<"$run" >/dev/null; then
    deploy_notice monitoring "Waiting for the newest production workflow to succeed."
    return 0
  fi
  id="$(jq -er '.id | numbers | select(.>0 and .==floor)' <<<"$run")" &&
    attempt="$(jq -er '.run_attempt | numbers | select(.>0 and .==floor)' <<<"$run")" &&
    sha="$(jq -er '.head_sha | strings | select(test("^[a-f0-9]{40}$"))' <<<"$run")" ||
    { deploy_notice error "Invalid GitHub run metadata. No deployment."; return 1; }
  key="$id/$attempt"
  image="ghcr.io/$DEPLOY_REPO"
  last="$(deploy_last "$rule")" || { deploy_notice error "Deployment journal unreadable; refusing to mutate service."; return 1; }
  if jq -e --arg key "$key" '.key==$key' <<<"$last" >/dev/null; then
    if jq -e '.result=="success"' <<<"$last" >/dev/null; then
      deploy_notice success "Latest successful workflow already handled."
    else
      deploy_notice error "This workflow attempt has an unfinished or failed deployment. Inspect the service or run a new build."
    fi
    return 0
  fi
  if ! deploy_publish_verified "$id" "$attempt" || ! deploy_head_matches "$sha"; then
    deploy_notice monitoring "Waiting for verified Arcon image publication at the current production commit."
    return 0
  fi
  deploy_update
}

deploy_tick() {
  # Separate lock from fleet scheduling; no overlapping host deployments.
  (flock -n 7 || exit 0; deploy_tick_locked) 7>"$DEPLOY_LOCK"
}
