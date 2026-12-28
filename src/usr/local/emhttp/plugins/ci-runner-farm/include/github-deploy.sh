#!/bin/bash
# Host-only, opt-in deployment of explicitly configured Compose services.
# Never accept a command, filesystem path or image name from CI output.
DEPLOY_STATUS="$RUNDIR/deployment-status.json"
DEPLOY_HISTORY="$CFGDIR/deployment-last.json"
DEPLOY_LOCK="$RUNDIR/deployment.lock"
DEPLOY_POLL="$RUNDIR/deployment-poll"

deploy_rule_id() {
  {
    printf '%s\0' "$DEPLOY_REPO" "$DEPLOY_BRANCH" "$DEPLOY_WORKFLOW" "$DEPLOY_PUBLISH_STEP" \
      "$DEPLOY_PROJECT" "$DEPLOY_SERVICE" "$DEPLOY_DIRECTORY"
    if [ -n "${DEPLOY_SUFFIX:-}" ]; then printf 'image=%s\0' "$DEPLOY_SUFFIX"; fi
    # Preserve the legacy Notenmanager identity and journal when migrating.
    if [ "${DEPLOY_TAG:-latest}" != latest ] || [ "${DEPLOY_SHA_LENGTH:-12}" != 12 ]; then
      printf '%s\0' "${DEPLOY_TAG:-latest}" "${DEPLOY_SHA_LENGTH:-12}"
    fi
  } | sha256sum | cut -d' ' -f1
}

deploy_window_valid() {
  local w="${DEPLOY_WINDOW:-}" clock='([01][0-9]|2[0-3]):[0-5][0-9]'
  [ -z "$w" ] || { [[ "$w" =~ ^$clock-$clock$ ]] && [ "${w%-*}" != "${w#*-}" ]; }
}

deploy_window_open() {
  local w="${DEPLOY_WINDOW:-}" now start end
  [ -n "$w" ] || return 0
  deploy_window_valid || return 1
  now="${1:-$(TZ=Europe/Berlin date +%H:%M)}"
  [[ "$now" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || return 1
  start="${w%-*}"; end="${w#*-}"
  if [[ "$start" < "$end" ]]; then
    [[ ! "$now" < "$start" && "$now" < "$end" ]]
  else
    [[ ! "$now" < "$start" || "$now" < "$end" ]]
  fi
}

deploy_config_valid() {
  deploy_window_valid &&
  [[ "${DEPLOY_SUFFIX:-}" =~ ^(-[a-z0-9]+([._-][a-z0-9]+)*)?$ ]] &&
  [[ "$DEPLOY_REPO" =~ ^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9_.-]*$ ]] &&
  [[ "$DEPLOY_BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] &&
  [[ "${DEPLOY_MODE:-manual}" =~ ^(manual|auto)$ ]] &&
  { [[ "$DEPLOY_WORKFLOW" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.ya?ml$ ]] || [ "${DEPLOY_MODE:-manual}:$DEPLOY_WORKFLOW" = auto:auto ]; } &&
  [[ "$DEPLOY_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] &&
  [[ "$DEPLOY_SERVICE" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] &&
  [[ "$DEPLOY_DIRECTORY" = /mnt/* && "$DEPLOY_DIRECTORY" != *$'\n'* && "$DEPLOY_DIRECTORY" != *$'\r'* ]] &&
  [[ "${DEPLOY_TAG:-latest}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] &&
  [[ "${DEPLOY_SHA_LENGTH:-12}" =~ ^(7|12|40)$ ]] &&
  { [ "${DEPLOY_MODE:-manual}" = auto ] || [ -n "$DEPLOY_PUBLISH_STEP" ]; } || return 1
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
  local state="$1" message="$DEPLOY_SERVICE · $2" tmp old
  tmp="$(mktemp "$RUNDIR/deploy-status.XXXXXX")" || return 1
  old="$(jq -r '[.state,.message] | join("|")' "$DEPLOY_STATUS" 2>/dev/null)" || old=''
  jq -cn --arg rule "$rule" --arg state "$state" --arg message "$message" \
    '{rule:$rule,state:$state,message:$message}' >"$tmp" &&
    mv -f -- "$tmp" "$DEPLOY_STATUS" || { rm -f -- "$tmp"; return 1; }
  if [ "$old" != "$state|$message" ]; then
    printf 'Deployment · %s: %s\n' "$DEPLOY_REPO" "$message" | jit_timestamp_lines >>"$JIT_LOG"
  fi
}

deploy_single_status_json() {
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
  jq -cn --arg repository "$DEPLOY_REPO" --arg service "$DEPLOY_SERVICE" --argjson snapshot "$snapshot" --argjson last "$last" \
    '{enabled:true,repository:$repository,service:$service,state:"monitoring",message:"Waiting for a successful production build."} + ($snapshot | del(.rule)) + {last:$last}'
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

# Names are discovery hints, not proof of publication: the registry's
# exact source, revision, commit tag and production image are checked later.
deploy_publication_steps() {
  jq -cs '
    if length==0 or any(.[];(.jobs|type)!="array") then error("invalid job list")
    else [map(.jobs[])[] | select(.status=="completed" and .conclusion=="success" and
      ((["self-hosted","arcon"] - ((.labels // [])|map(ascii_downcase)))|length)==0) |
      .steps[]? | select(.status=="completed" and .conclusion=="success") | .name | strings] | unique end'
}

deploy_publish_verified() {
  local run="$1" attempt="$2" jobs steps
  jobs="$(gh_api_pages "/repos/$DEPLOY_REPO/actions/runs/$run/attempts/$attempt/jobs?per_page=100" jobs)" || return 2
  steps="$(deploy_publication_steps <<<"$jobs")" || return 2
  jq -e --arg step "$DEPLOY_PUBLISH_STEP" --arg mode "${DEPLOY_MODE:-manual}" '
    any(.[]; if $mode=="manual" then .==$step
      else (ascii_downcase | test("\\b(publish|push)\\b") and
        test("\\b(image|images|docker|container|build|version|commit|ghcr|registry)\\b") and
        (test("\\b(cache|artifact|report|documentation|docs|test results|runtime|base image)\\b")|not)) end)
  ' <<<"$steps" >/dev/null
}

deploy_branch_head() {
  local response
  response="$(GH_API_NO_CACHE=1 gh_api GET "/repos/$DEPLOY_REPO/git/ref/heads/$DEPLOY_BRANCH")" || return 1
  jq -er 'select(.object.type=="commit") | .object.sha | strings | select(test("^[a-f0-9]{40}$"))' <<<"$response"
}

# Full discovery is explicit opt-in. Consider only the newest attempt of
# each workflow on the current production commit; ambiguity fails closed.
deploy_discover_run() {
  local response="$1" head rows row runid attempt rc=0 selected='' count=0
  head="$(deploy_branch_head)" || return 2
  rows="$(jq -c --arg repo "$DEPLOY_REPO" --arg branch "$DEPLOY_BRANCH" --arg head "$head" '
    if (.workflow_runs|type)!="array" then error("invalid run list")
    else [.workflow_runs[] | select(
      ((.head_repository.full_name // "")|ascii_downcase)==$repo and .head_branch==$branch and
      .head_sha==$head and (.event=="push" or .event=="workflow_dispatch") and
      (.path|type)=="string" and (.path|test("^\\.github/workflows/[A-Za-z0-9][A-Za-z0-9._-]*\\.ya?ml$")))] |
      group_by(.path) | map(max_by([.run_number,.run_attempt])) end' <<<"$response")" || return 2
  [ "$(jq length <<<"$rows")" -le 12 ] || return 3
  while IFS= read -r row; do
    jq -e '.status=="completed" and .conclusion=="success"' <<<"$row" >/dev/null || continue
    runid="$(jq -er '.id|numbers|select(.>0 and .==floor)' <<<"$row")" || return 2
    attempt="$(jq -er '.run_attempt|numbers|select(.>0 and .==floor)' <<<"$row")" || return 2
    rc=0
    deploy_publish_verified "$runid" "$attempt" || rc=$?
    [ "$rc" -ne 2 ] || return 2
    if [ "$rc" = 0 ]; then
      count=$((count+1)); selected="$row"
    fi
  done < <(jq -c '.[]' <<<"$rows")
  [ "$count" -le 1 ] || return 3
  printf '%s\n' "${selected:-null}"
}

# Read-only discovery for Settings. Never expose token, logs or workflow source.
# Limit to the explicitly monitored repositories and recent branch runs.
deploy_choices() {
  local DEPLOY_REPO="$1" DEPLOY_BRANCH="$2" workflow="$3" repo response rows runid attempt jobs steps='[]' workflows
  [[ "$DEPLOY_REPO" =~ ^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9_.-]*$ && "$DEPLOY_BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  [[ "$workflow" = auto || "$workflow" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.ya?ml$ ]] || return 1
  local allowed=false
  for repo in $GH_REPOS; do [ "${repo,,}" != "$DEPLOY_REPO" ] || allowed=true; done
  [ "$allowed" = true ] && [ "$CI_PROVIDER" = github ] || return 1
  response="$(gh_api GET "/repos/$DEPLOY_REPO/actions/runs?per_page=100")" || return 1
  rows="$(jq -ce --arg repo "$DEPLOY_REPO" --arg branch "$DEPLOY_BRANCH" '
    if (.workflow_runs|type)!="array" then error("invalid runs")
    else [.workflow_runs[] | select(((.head_repository.full_name // "")|ascii_downcase)==$repo and
      .head_branch==$branch and (.event=="push" or .event=="workflow_dispatch") and
      (.path|type)=="string" and (.path|test("^\\.github/workflows/[A-Za-z0-9][A-Za-z0-9._-]*\\.ya?ml$")))] end' <<<"$response")" || return 1
  workflows="$(jq -c '[.[] | .path|split("/")|last] | unique' <<<"$rows")" || return 1
  if [ "$workflow" != auto ]; then
    local run
    run="$(jq -c --arg path ".github/workflows/$workflow" '[.[]|select(.path==$path and .status=="completed" and .conclusion=="success")]|max_by([.run_number,.run_attempt]) // null' <<<"$rows")" || return 1
    if [ "$run" != null ]; then
      runid="$(jq -er '.id|numbers|select(.>0 and .==floor)' <<<"$run")" || return 1
      attempt="$(jq -er '.run_attempt|numbers|select(.>0 and .==floor)' <<<"$run")" || return 1
      jobs="$(gh_api_pages "/repos/$DEPLOY_REPO/actions/runs/$runid/attempts/$attempt/jobs?per_page=100" jobs)" || return 1
      steps="$(deploy_publication_steps <<<"$jobs")" || return 1
    fi
  fi
  jq -cn --argjson workflows "$workflows" --argjson steps "$steps" '{ok:true,workflows:$workflows,steps:$steps}'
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
  config="$(cd "$stack" && deploy_docker "${DEPLOY_COMPOSE[@]}" --profile '*' config --format json 2>/dev/null)" || return 1
  jq -e --arg service "$DEPLOY_SERVICE" --arg image "$image:${DEPLOY_TAG:-latest}" '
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

# Aurora aliases unchanged images under the new commit. Require the exact
# head tag, production tag AND the original verified build tag to agree.
deploy_verify_build() {
  local ref="$1" revision original data comparison
  if expected="$(deploy_image_id "$ref")"; then return 0; fi
  [ "$DEPLOY_REPO" = yo-less/aurora ] && [ "$DEPLOY_BRANCH" = main ] &&
    [ "${DEPLOY_SHA_LENGTH:-12}" = 12 ] || return 1
  data="$(deploy_docker image inspect "$ref")" || return 1
  revision="$(jq -er '.[0].Config.Labels["org.opencontainers.image.revision"] | strings | select(test("^[a-f0-9]{40}$"))' <<<"$data")" || return 1
  [ "$revision" != "$sha" ] || return 1
  original="$image:sha-${revision:0:12}"
  expected="$(sha="$revision" deploy_image_id "$ref")" || return 1
  deploy_docker pull "$original" >/dev/null 2>&1 || return 1
  [ "$(sha="$revision" deploy_image_id "$original")" = "$expected" ] || return 1
  comparison="$(gh_api GET "/repos/$DEPLOY_REPO/compare/$revision...$sha?per_page=1")" || return 1
  jq -e --arg rev "$revision" '.status=="ahead" and .merge_base_commit.sha==$rev' <<<"$comparison" >/dev/null || return 1
  build_sha="$revision"
}

deploy_update() {
  local expected current_rule latest final ids build_sha="$sha"
  local DEPLOY_STACK DEPLOY_CONTAINER DEPLOY_CURRENT_IMAGE DEPLOY_CURRENT_HEALTH
  local -a DEPLOY_COMPOSE=()
  # Verify the host target before accessing the registry. Never start a stopped
  # service or deploy into a newly guessed Compose project.
  if ! deploy_target 2>/dev/null; then
    deploy_notice error "Target not verified. Check the running Compose project, service, directory and latest image."
    return 1
  fi
  deploy_notice deploying "Verifying published commit image." || return 1
  if ! deploy_docker pull "$image:sha-${sha:0:${DEPLOY_SHA_LENGTH:-12}}" >/dev/null 2>&1 ||
     ! deploy_verify_build "$image:sha-${sha:0:${DEPLOY_SHA_LENGTH:-12}}" ||
     ! deploy_docker pull "$image:${DEPLOY_TAG:-latest}" >/dev/null 2>&1 ||
     ! latest="$(sha="$build_sha" deploy_image_id "$image:${DEPLOY_TAG:-latest}")" || [ "$latest" != "$expected" ]; then
    deploy_notice error "Published tags or OCI labels do not match, or the host cannot pull GHCR. No service changed."
    return 1
  fi
  # Reload the settings and credentials before the mutation; disabling the
  # rule, stopping the fleet or changing target while pulling fences deployment.
  if ! deploy_rule_still_enabled "$rule" || ! jit_daemon_running ||
     ! deploy_head_matches "$sha"; then
    deploy_notice monitoring "Production branch or deployment configuration changed. No service changed."
    return 0
  fi
  # Re-inspect to protect against a manual stop or target reconfiguration.
  if ! deploy_target 2>/dev/null || [ "$(sha="$build_sha" deploy_image_id "$image:${DEPLOY_TAG:-latest}")" != "$expected" ]; then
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
  if ! deploy_window_open; then
    deploy_notice monitoring "Window closed during verification. Waiting for $DEPLOY_WINDOW Europe/Berlin."
    return 0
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
  local GH_API_BACKGROUND=1 rule run last key sha id attempt image response now old last_poll rc=0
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
  response="$(gh_api GET "/repos/$DEPLOY_REPO/actions/runs?per_page=100")" && [ -n "$response" ] ||
    { deploy_notice error "Cannot check GitHub deployment workflow. Check Actions read access."; return 1; }
  if [ "${DEPLOY_MODE:-manual}:$DEPLOY_WORKFLOW" = auto:auto ]; then
    run="$(deploy_discover_run "$response")" || rc=$?
    case "$rc" in
      0) ;;
      3) deploy_notice error "Multiple publishing workflows or too many candidates. Select a specific workflow in Settings."; return 1 ;;
      *) deploy_notice error "Cannot verify image-publishing workflows on GitHub."; return 1 ;;
    esac
    if [ "$run" = null ]; then
      deploy_notice monitoring "No successful image-publishing workflow detected for the current production commit."
      return 0
    fi
  else
    run="$(deploy_select_run <<<"$response")" ||
      { deploy_notice error "Cannot read GitHub workflow metadata."; return 1; }
    if [ "$run" = null ]; then
      deploy_notice error "No recent production runs found for $DEPLOY_WORKFLOW. Check workflow filename and branch in Settings."
      return 1
    fi
  fi
  if ! jq -e '.status=="completed" and .conclusion=="success"' <<<"$run" >/dev/null; then
    deploy_notice monitoring "Waiting for the newest production workflow to succeed."
    return 0
  fi
  id="$(jq -er '.id | numbers | select(.>0 and .==floor)' <<<"$run")" &&
    attempt="$(jq -er '.run_attempt | numbers | select(.>0 and .==floor)' <<<"$run")" &&
    sha="$(jq -er '.head_sha | strings | select(test("^[a-f0-9]{40}$"))' <<<"$run")" ||
    { deploy_notice error "Invalid GitHub run metadata. No deployment."; return 1; }
  key="$id/$attempt"
  image="ghcr.io/$DEPLOY_REPO${DEPLOY_SUFFIX:-}"
  last="$(deploy_last "$rule")" || { deploy_notice error "Deployment journal unreadable; refusing to mutate service."; return 1; }
  if jq -e --arg key "$key" '.key==$key' <<<"$last" >/dev/null; then
    if jq -e '.result=="success"' <<<"$last" >/dev/null; then
      deploy_notice success "Latest successful workflow already handled."
    else
      deploy_notice error "This workflow attempt has an unfinished or failed deployment. Inspect the service or run a new build."
    fi
    return 0
  fi
  if ! deploy_head_matches "$sha"; then
    deploy_notice monitoring "The production branch has advanced. Waiting for its current build."
    return 0
  fi
  rc=0
  deploy_publish_verified "$id" "$attempt" || rc=$?
  if [ "$rc" != 0 ]; then
    if [ "$rc" = 2 ]; then
      deploy_notice error "Cannot verify publishing job metadata. Check GitHub access or retry later."
    elif [ "${DEPLOY_MODE:-manual}" = auto ]; then
      deploy_notice error "No successful image publication step detected on an Arcon runner. Select the workflow and publication step manually if necessary."
    else
      deploy_notice error "Publication step '$DEPLOY_PUBLISH_STEP' not verified. Check its exact name and Arcon runner labels, or use automatic detection."
    fi
    return 0
  fi
  if ! deploy_window_open; then
    deploy_notice monitoring "Waiting for $DEPLOY_WINDOW Europe/Berlin."
    return 0
  fi
  deploy_update
}

deploy_tick() {
  # Separate lock from fleet scheduling; no overlapping host deployments.
  (flock -n 7 || exit 0; deploy_each_rule deploy_tick_locked) 7>"$DEPLOY_LOCK"
}

# Rules are stored as base64 JSON (never sourced or eval'd). All values
# remain strings to avoid shell arithmetic injection and INI quoting issues.
deploy_rules_json() {
  if [ -z "${DEPLOY_RULES:-}" ]; then
    jq -cn --arg enabled "$DEPLOY_ENABLED" --arg repo "$DEPLOY_REPO" \
      --arg branch "$DEPLOY_BRANCH" --arg workflow "$DEPLOY_WORKFLOW" \
      --arg step "$DEPLOY_PUBLISH_STEP" --arg project "$DEPLOY_PROJECT" \
      --arg service "$DEPLOY_SERVICE" --arg directory "$DEPLOY_DIRECTORY" \
      '[{enabled:$enabled,repo:$repo,branch:$branch,workflow:$workflow,step:$step,project:$project,service:$service,directory:$directory,tag:"latest",shaLength:"12"}]'
    return
  fi
  [ "${#DEPLOY_RULES}" -le 32768 ] || return 1
  printf '%s' "$DEPLOY_RULES" | base64 -d | jq -sce '
    if length!=1 then error("invalid deployment encoding") else .[0] end |
    if type!="array" or length>20 then error("invalid deployment list")
    elif any(.[]; type!="object" or
      ([.enabled,.repo,.branch,.workflow,.step,.project,.service,.directory,.tag,.shaLength,(.suffix // ""),(.window // "")] |
       any(.[]; if type!="string" then true else length>1024 or (explode|any(.<32)) end)) or
      (.enabled!="true" and .enabled!="false") or
      ((.mode // "manual")!="manual" and (.mode // "manual")!="auto")) then error("invalid deployment rule")
    elif ([.[] | select(.enabled=="true") | [.project,.service]] | length) !=
         ([.[] | select(.enabled=="true") | [.project,.service]] | unique | length) then error("duplicate enabled target")
    else . end'
}

deploy_bind_rule() {
  local row="$1"
  DEPLOY_ENABLED="$(jq -er '.enabled' <<<"$row")" &&
  DEPLOY_REPO="$(jq -er '.repo' <<<"$row")" &&
  DEPLOY_BRANCH="$(jq -er '.branch' <<<"$row")" &&
  DEPLOY_WORKFLOW="$(jq -er '.workflow' <<<"$row")" &&
  DEPLOY_PUBLISH_STEP="$(jq -er '.step' <<<"$row")" &&
  DEPLOY_PROJECT="$(jq -er '.project' <<<"$row")" &&
  DEPLOY_SERVICE="$(jq -er '.service' <<<"$row")" &&
  DEPLOY_DIRECTORY="$(jq -er '.directory' <<<"$row")" &&
  DEPLOY_SUFFIX="$(jq -er '.suffix // ""' <<<"$row")" &&
  DEPLOY_WINDOW="$(jq -er '.window // ""' <<<"$row")" &&
  DEPLOY_TAG="$(jq -er '.tag' <<<"$row")" &&
  DEPLOY_SHA_LENGTH="$(jq -er '.shaLength' <<<"$row")" &&
  DEPLOY_MODE="$(jq -er '.mode // "manual" | select(.=="manual" or .=="auto")' <<<"$row")"
}

deploy_rule_still_enabled() (
  local wanted="$1" rows row expected_window="${DEPLOY_WINDOW:-}" expected_mode="${DEPLOY_MODE:-manual}"
  # The reload runs in a subshell: never clobber the active rule's values.
  load_cfg
  reload_secret_files || return 1
  rows="$(deploy_rules_json)" || return 1
  while IFS= read -r row; do
    deploy_bind_rule "$row" || return 1
    if deploy_active && deploy_config_valid && [ "$(deploy_rule_id)" = "$wanted" ] &&
      [ "${DEPLOY_WINDOW:-}" = "$expected_window" ] && [ "${DEPLOY_MODE:-manual}" = "$expected_mode" ]; then
      return 0
    fi
  done < <(jq -c '.[]' <<<"$rows")
  return 1
)

deploy_each_rule() {
  local callback="$1" rows row failed=0
  # Keep the legacy state paths until the user applies the new list.
  if [ -z "${DEPLOY_RULES:-}" ]; then "$callback"; return; fi
  rows="$(deploy_rules_json)" || return 1
  while IFS= read -r row; do
    (
      deploy_bind_rule "$row" || exit 1
      [ "$DEPLOY_ENABLED" = true ] || exit 0
      local identity
      identity="$(deploy_rule_id)" || exit 1
      [[ "$identity" =~ ^[a-f0-9]{64}$ ]] || exit 1
      DEPLOY_STATUS="$RUNDIR/deployment-status.$identity.json"
      DEPLOY_POLL="$RUNDIR/deployment-poll.$identity"
      DEPLOY_HISTORY="$CFGDIR/deployment-last.$identity.json"
      # Copy the old journal once, only when its identity matches, so a failed
      # attempt cannot be replayed merely by installing the multi-target UI.
      if [ "$callback" = deploy_tick_locked ] && [ ! -e "$DEPLOY_HISTORY" ] &&
         [ -e "$CFGDIR/deployment-last.json" ]; then
        local legacy
        legacy="$(jq -er '.rule' "$CFGDIR/deployment-last.json")" || exit 1
        if [ "$legacy" = "$identity" ]; then
          local tmp
          tmp="$(mktemp "$CFGDIR/.deployment-migrate.XXXXXX")" || exit 1
          cp -- "$CFGDIR/deployment-last.json" "$tmp" && mv -- "$tmp" "$DEPLOY_HISTORY" && sync -f "$CFGDIR" || { rm -f -- "$tmp"; exit 1; }
        fi
      fi
      "$callback"
    ) || failed=1
  done < <(jq -c '.[]' <<<"$rows")
  return "$failed"
}

deploy_status_json() {
  if [ -z "${DEPLOY_RULES:-}" ]; then deploy_single_status_json; return; fi
  local output
  if ! deploy_rules_json >/dev/null; then
    printf '{"enabled":true,"targets":[{"enabled":true,"repository":"Configuration","state":"error","message":"Invalid or duplicate deployment rules. Review Settings."}]}\n'
    return
  fi
  output="$(deploy_each_rule deploy_single_status_json)" || return 1
  jq -cs '{enabled:(length>0),targets:.}' <<<"$output"
}

# Read-only inventory for the settings editor. Only return repository identity
# and Compose metadata; never return environment values or health-check output.
deploy_catalog_targets() {
  local repo="$1" ids raw
  [[ "$repo" =~ ^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9_.-]*$ ]] || return 1
  ids="$(deploy_docker ps -q --no-trunc --filter label=com.docker.compose.project)" || return 1
  if [ -z "$ids" ]; then printf '[]\n'; return; fi
  local -a containers=()
  local id
  for id in $ids; do
    [[ "$id" =~ ^[a-f0-9]{12,64}$ ]] || return 1
    containers+=("$id")
  done
  raw="$(deploy_docker inspect "${containers[@]}")" || return 1
  jq -ce --arg repo "$repo" '
    if type!="array" then error("invalid inventory") else
    [ .[] | select(.State.Running==true) |
      .Config.Labels as $l | .Config.Image as $image |
      ("ghcr.io/"+$repo) as $base |
      select(($image|type)=="string" and ($image|startswith($base)) and ($image|contains("@")|not)) |
      ($image|ltrimstr($base)|split(":")) as $parts |
      select(($parts|length)==2 and ($parts[0]|test("^(-[a-z0-9]+([._-][a-z0-9]+)*)?$"))) |
      select($parts[0]!="" or (.State.Health.Status|type)=="string") |
      {project:$l["com.docker.compose.project"],service:$l["com.docker.compose.service"],
       directory:$l["com.docker.compose.project.working_dir"],tag:$parts[1]} +
       (if $parts[0]=="" then {} else {suffix:$parts[0]} end) |
      select(([.project,.service,.directory,.tag]|all(.[];type=="string" and length>0)) and
        (.directory|startswith("/mnt/")) and (.tag|test("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$"))) ] |
    group_by([.project,.service]) | map(select(length==1)|.[0]) end' <<<"$raw"
}

deploy_catalog_repos() {
  local owner="${GH_OWNER,,}" page response rows count endpoint all='[]' truncated=false
  [[ "$owner" =~ ^[a-z0-9][a-z0-9-]*$ ]] && [ "$CI_PROVIDER" = github ] || return 1
  if [ -n "${GH_APP_ID:-}" ]; then
    endpoint="/installation/repositories?per_page=100"
  elif [ "$GH_SCOPE" = org ]; then
    endpoint="/orgs/$owner/repos?type=all&per_page=100"
  else
    endpoint="/user/repos?affiliation=owner&visibility=all&per_page=100"
  fi
  for page in {1..10}; do
    response="$(gh_api GET "$endpoint&page=$page")" || return 1
    rows="$(jq -ce 'if type=="array" then . elif (.repositories|type)=="array" then .repositories else error("invalid repository response") end' <<<"$response")" || return 1
    count="$(jq length <<<"$rows")" || return 1
    rows="$(jq -c --arg owner "$owner" '
      [.[] | select((.owner.login//""|ascii_downcase)==$owner and .archived!=true and .disabled!=true) |
       {repo:(.full_name|ascii_downcase),branch:.default_branch,private:(.private==true)} |
       select((.repo|test("^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9_.-]*$")) and
         (.branch|type)=="string")]' <<<"$rows")" || return 1
    all="$(jq -cn --argjson a "$all" --argjson b "$rows" '$a+$b|unique_by(.repo)')" || return 1
    [ "$count" -ge 100 ] || break
    [ "$page" -ne 10 ] || truncated=true
  done
  jq -cn --argjson repositories "$all" --argjson truncated "$truncated" '{ok:true,repositories:$repositories,truncated:$truncated}'
}
