#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf -- "$temp"' EXIT
CFGDIR="$temp/config"; RUNDIR="$temp/run"
mkdir -p "$CFGDIR" "$RUNDIR"
JIT_STATE="$CFGDIR/jit"; JIT_LOG="$RUNDIR/jit.log"
source src/usr/local/emhttp/plugins/ci-runner-farm/include/github-deploy.sh
DEPLOY_ENABLED=true; CI_PROVIDER=github; GITHUB_ALLOCATION=jit
DEPLOY_REPO=yo-less/notenmanager; DEPLOY_BRANCH=main; DEPLOY_WORKFLOW=build.yml
DEPLOY_PUBLISH_STEP="Publish version, commit and latest"
DEPLOY_PROJECT=notenmanager; DEPLOY_SERVICE=notenmanager
DEPLOY_DIRECTORY=/mnt/main/docker/compose-files/notenmanager
GH_REPOS="yo-less/compass yo-less/notenmanager"
sha=573e9a5aed78d85bced682627f731a11cd2af1c4
jit_daemon_running() { return 0; }
jit_timestamp_lines() { cat; }
deploy_config_valid
GH_REPOS=yo-less/compass
if deploy_config_valid; then exit 1; fi
GH_REPOS="yo-less/notenmanager"
runs="$(jq -cn --arg sha "$sha" '
  {workflow_runs:[
    {id:9,run_number:9,run_attempt:1,event:"pull_request",head_repository:{full_name:"yo-less/notenmanager"},head_branch:"main",path:".github/workflows/build.yml",status:"completed",conclusion:"success",head_sha:$sha},
    {id:8,run_number:8,run_attempt:1,event:"push",head_repository:{full_name:"yo-less/notenmanager"},head_branch:"main",path:".github/workflows/build.yml",status:"completed",conclusion:"success",head_sha:$sha},
    {id:10,run_number:10,run_attempt:1,event:"push",head_repository:{full_name:"yo-less/notenmanager"},head_branch:"main",path:".github/workflows/build.yml",status:"queued",head_sha:$sha}
  ]}')"
[ "$(deploy_select_run <<<"$runs" | jq .id)" = 10 ]
gh_api() {
  case "$2" in
    */actions/runs\?*) printf '%s\n' "$runs" ;;
    */git/ref/heads/main) jq -cn --arg sha "$sha" '{object:{type:"commit",sha:$sha}}' ;;
    *) return 1 ;;
  esac
}
gh_api_pages() {
  [[ "$1" = */attempts/1/jobs\?* ]] || return 1
  jq -cn --arg step "$DEPLOY_PUBLISH_STEP" --arg conclusion "${MOCK_PUBLISH:-success}" \
    '{jobs:[{status:"completed",conclusion:"success",labels:["self-hosted","linux","x64","arcon"],steps:[{name:$step,status:"completed",conclusion:$conclusion}]}]}'
}
deploy_publish_verified 10 1
# The new minimum runner routing labels must also be accepted by publication
# discovery; preserve rejection when either required label is absent.
for labels in '["self-hosted","arcon"]' '["Self-Hosted","ARCON"]' '["self-hosted","unraid","build","arcon"]' '["self-hosted","linux","x64","arcon"]'; do
  jq -cn --argjson labels "$labels" '{jobs:[{status:"completed",conclusion:"success",labels:$labels,steps:[{name:"Publish Docker image",status:"completed",conclusion:"success"}]}]}' |
    deploy_publication_steps | jq -e 'index("Publish Docker image")!=null' >/dev/null
done
for labels in '["arcon"]' '["self-hosted"]' '["ubuntu-latest"]'; do
  jq -cn --argjson labels "$labels" '{jobs:[{status:"completed",conclusion:"success",labels:$labels,steps:[{name:"Publish Docker image",status:"completed",conclusion:"success"}]}]}' |
    deploy_publication_steps | jq -e 'length==0' >/dev/null
done
if MOCK_PUBLISH=skipped deploy_publish_verified 10 1; then exit 1; fi
deploy_head_matches "$sha"
if deploy_head_matches 0000000000000000000000000000000000000000; then exit 1; fi
# Use a stub at the mutation boundary to exercise scheduler/journal semantics.
deploy_update() { printf '%s\n' "$key" >>"$temp/updates"; deploy_record success; deploy_notice success "Mock deployed"; }
deploy_tick
[ ! -e "$temp/updates" ]
rm -f "$DEPLOY_POLL"
runs="$(jq '.workflow_runs[2].status="completed" | .workflow_runs[2].conclusion="failure"' <<<"$runs")"
deploy_tick
[ ! -e "$temp/updates" ]
rm -f "$DEPLOY_POLL"
runs="$(jq '.workflow_runs[2].conclusion="success"' <<<"$runs")"
MOCK_PUBLISH=skipped deploy_tick
[ ! -e "$temp/updates" ]
rm -f "$DEPLOY_POLL"
deploy_tick
[ "$(cat "$temp/updates")" = 10/1 ]
rm -f "$DEPLOY_POLL"
deploy_tick
[ "$(wc -l <"$temp/updates")" = 1 ]
deploy_status_json | jq -e '.enabled==true and .last.result=="success" and .state=="success"' >/dev/null
rm -f "$DEPLOY_POLL"
DEPLOY_ENABLED=false
deploy_tick
deploy_status_json | jq -e '.enabled==false' >/dev/null
DEPLOY_ENABLED=true
touch "$RUNDIR/deployment-paused"
deploy_tick
deploy_status_json | jq -e '.state=="paused"' >/dev/null
printf '%s\n' 'github-deploy: production workflow, publication, branch, disabled/paused and durable deduplication passed'

# Test the real mutation decision with a mocked host and registry. The real
# implementation is restored after the scheduler-only stub above.
source src/usr/local/emhttp/plugins/ci-runner-farm/include/github-deploy.sh
rm -f "$RUNDIR/deployment-paused"
rule="$(deploy_rule_id)"
key=20/1
image=ghcr.io/yo-less/notenmanager
expected_id="sha256:$(printf 'a%.0s' {1..64})"
old_id="sha256:$(printf 'b%.0s' {1..64})"
new_id="$expected_id"
load_cfg() { :; }
reload_secret_files() { :; }
deploy_target() {
  DEPLOY_STACK="$temp"
  DEPLOY_COMPOSE=(compose --project-directory "$temp" -p notenmanager -f "$temp/docker-compose.yml" -f "$temp/docker-compose.override.yml")
  DEPLOY_CONTAINER=123456789012
  DEPLOY_CURRENT_IMAGE="$old_id"
  DEPLOY_CURRENT_HEALTH=healthy
}
deploy_image_id() {
  if [[ "$1" = *:latest ]]; then printf '%s\n' "$new_id"; else printf '%s\n' "$expected_id"; fi
}
deploy_docker() {
  printf '%s\n' "$*" >>"$temp/docker-calls"
  case "$1" in
    pull) return 0 ;;
    compose)
      [[ "$*" == *"up -d --no-deps --no-build --pull never --wait --wait-timeout 120 notenmanager" ]] || return 1
      [ "${MOCK_UP_FAIL:-0}" = 0 ] ;;
    ps) printf '%s\n' 123456789012 ;;
    inspect) jq -cn --arg img "$expected_id" '[{Image:$img,State:{Running:true,Health:{Status:"healthy"}}}]' ;;
    *) return 1 ;;
  esac
}
# A racing latest tag must never result in a Compose mutation.
new_id="$old_id"
if deploy_update; then exit 1; fi
if grep -q '^compose ' "$temp/docker-calls"; then exit 1; fi
new_id="$expected_id"
deploy_update
grep -q 'docker-compose.override.yml up -d --no-deps --no-build --pull never --wait --wait-timeout 120 notenmanager$' "$temp/docker-calls"
jq -e '.key=="20/1" and .result=="success"' "$DEPLOY_HISTORY" >/dev/null
# The same image is already running: do not recreate.
key=21/1
old_id="$expected_id"
rm -f "$temp/docker-calls"
deploy_update
if grep -q '^compose ' "$temp/docker-calls"; then exit 1; fi
# A failed update is journalled and cannot be reattempted by the same run.
key=22/1
old_id="sha256:$(printf 'b%.0s' {1..64})"
if MOCK_UP_FAIL=1 deploy_update; then exit 1; fi
jq -e '.key=="22/1" and .result=="failed"' "$DEPLOY_HISTORY" >/dev/null
printf '%s\n' 'github-deploy: matching image, compose override, service-only update, health verification and failed mutation passed'

# Multi-target rules preserve legacy identity, use independent journals,
# and keep running later rules if an earlier target fails.
DEPLOY_RULES="$(jq -cn '[
{enabled:"true",repo:"yo-less/notenmanager",branch:"main",workflow:"build.yml",step:"Publish version, commit and latest",project:"notenmanager",service:"notenmanager",directory:"/mnt/main/docker/compose-files/notenmanager",tag:"latest",shaLength:"12"},
{enabled:"true",repo:"yo-less/atlas",branch:"main",workflow:"build-current.yml",step:"Build and publish Current",project:"atlas-current",service:"current",directory:"/mnt/main/docker/compose-files/atlas-current",tag:"current-latest",shaLength:"12"},
{enabled:"false",repo:"yo-less/compass",branch:"main",workflow:"image.yml",step:"Build and publish",project:"compass",service:"compass",directory:"/mnt/main/docker/compose-files/compass",tag:"latest",shaLength:"12"}]' | base64 -w0)"
GH_REPOS="yo-less/notenmanager yo-less/atlas yo-less/compass"
deploy_rules_json | jq -e 'length==3' >/dev/null
visit_rule(){
  printf '%s %s %s\n' "$DEPLOY_REPO" "$DEPLOY_TAG" "$DEPLOY_HISTORY" >>"$temp/visited"
  [ "$DEPLOY_REPO" != yo-less/notenmanager ]
}
if deploy_each_rule visit_rule; then exit 1; fi
[ "$(wc -l <"$temp/visited")" = 2 ]
grep -q "yo-less/atlas current-latest $CFGDIR/deployment-last\\." "$temp/visited"
deploy_status_json | jq -e '.enabled and (.targets|length)==2' >/dev/null
if DEPLOY_RULES=garbage deploy_rules_json >/dev/null 2>&1; then exit 1; fi
dup="$(deploy_rules_json | jq -c '.[0] as $r | .+[$r]' | base64 -w0)"
if DEPLOY_RULES="$dup" deploy_rules_json >/dev/null 2>&1; then exit 1; fi
printf '%s\n' 'github-deploy: multi-target isolation, disabled target and duplicate validation passed'

# Automatic detection does not rely on the configured legacy publication name.
DEPLOY_MODE=auto
DEPLOY_REPO=yo-less/compass
DEPLOY_WORKFLOW=image.yml
DEPLOY_PUBLISH_STEP="Outdated step name"
GH_REPOS="yo-less/compass yo-less/notenmanager"
gh_api_pages() {
  local name="Publish commit-addressable image"
  [[ "$1" = */attempts/1/jobs\?* ]] || return 1
  jq -cn --arg name "${MOCK_STEP:-$name}" --arg conclusion "${MOCK_PUBLISH:-success}" \
    '{jobs:[{status:"completed",conclusion:"success",labels:["self-hosted","linux","x64","arcon"],steps:[{name:$name,status:"completed",conclusion:$conclusion}]}]}'
}
deploy_publish_verified 10 1
if MOCK_STEP="Publish runtime image" deploy_publish_verified 10 1; then exit 1; fi
if MOCK_STEP="Push build cache" deploy_publish_verified 10 1; then exit 1; fi
MOCK_STEP="Build and publish Current" deploy_publish_verified 10 1
MOCK_STEP="Publish version, commit and latest" deploy_publish_verified 10 1
if MOCK_STEP="Upload test results" deploy_publish_verified 10 1; then exit 1; fi
if MOCK_PUBLISH=skipped deploy_publish_verified 10 1; then exit 1; fi
DEPLOY_MODE=manual
if deploy_publish_verified 10 1; then exit 1; fi
DEPLOY_MODE=auto
DEPLOY_WORKFLOW=auto
deploy_config_valid
runs="$(jq -cn --arg sha "$sha" '{workflow_runs:[
  {id:11,run_number:1,run_attempt:1,event:"push",head_repository:{full_name:"yo-less/compass"},head_branch:"main",path:".github/workflows/image.yml",status:"completed",conclusion:"success",head_sha:$sha},
  {id:12,run_number:2,run_attempt:1,event:"push",head_repository:{full_name:"yo-less/compass"},head_branch:"main",path:".github/workflows/test.yml",status:"completed",conclusion:"failure",head_sha:$sha}
]}')"
[ "$(deploy_discover_run "$runs"|jq .id)" = 11 ]
ambiguous="$(jq '.workflow_runs[1].conclusion="success"' <<<"$runs")"
rc=0
deploy_discover_run "$ambiguous" || rc=$?
[ "$rc" = 3 ]
choices="$(deploy_choices yo-less/compass main image.yml)"
jq -e '.ok and (.workflows|index("image.yml"))!=null and (.steps|index("Publish commit-addressable image"))!=null' <<<"$choices" >/dev/null
if deploy_choices yo-less/unmonitored main auto; then exit 1; fi
printf '%s\n' 'github-deploy: automatic publication, ambiguous discovery, manual override and read-only workflow choices passed'

# Health, source and digest checks stay mandatory on carried images.
(
  source src/usr/local/emhttp/plugins/ci-runner-farm/include/github-deploy.sh
  DEPLOY_REPO=yo-less/aurora; DEPLOY_BRANCH=main; DEPLOY_SHA_LENGTH=12
  GH_REPOS="$DEPLOY_REPO"; DEPLOY_SERVICE=playout; DEPLOY_SUFFIX=-playout
  DEPLOY_WINDOW=23:30-01:30
  deploy_config_valid
  deploy_window_open 23:30; deploy_window_open 00:30
  if deploy_window_open 01:30 || deploy_window_open 12:00; then exit 1; fi
  DEPLOY_WINDOW=08:00-11:00
  deploy_window_open 08:05
  if deploy_window_open 07:55 || deploy_window_open 11:00; then exit 1; fi
  if DEPLOY_WINDOW=24:10-07:00 deploy_config_valid || DEPLOY_SUFFIX=../bad deploy_config_valid; then exit 1; fi
  image=ghcr.io/yo-less/aurora-playout
  rev="$(printf 'b%.0s' {1..40})"; sha="$(printf 'c%.0s' {1..40})"
  original_id="$expected_id"; health=CMD; branch_status=ahead
  gh_api(){ jq -cn --arg r "$rev" --arg s "$branch_status" '{status:$s,merge_base_commit:{sha:$r}}'; }
  deploy_docker(){
    local img="$expected_id"
    case "$1" in
      ps) echo 123456789012 ;;
      inspect) jq -cn '[["playout","playout"],["weather","weather"],["observations","weather"],["stray","bad/path"]]|map({State:{Running:true},Config:{Image:("ghcr.io/yo-less/aurora-"+.[1]+":latest"),Labels:{"com.docker.compose.project":"aurora","com.docker.compose.service":.[0],"com.docker.compose.project.working_dir":"/mnt/main/docker/compose-files/aurora"}}})' ;;
      pull) return 0 ;;
      image)
        if [[ "$3" = *:sha-${rev:0:12} ]]; then img="$original_id"; fi
        jq -cn --arg r "$rev" --arg img "$img" --arg check "$health" '[{Id:$img,Config:{Healthcheck:{Test:[$check]},Labels:{"org.opencontainers.image.source":"https://github.com/yo-less/aurora","org.opencontainers.image.revision":$r}}}]' ;;
      *) return 1 ;;
    esac
  }
  deploy_catalog_targets yo-less/aurora | jq -e 'length==3 and ([.[] | select(.suffix=="-weather")]|length)==2' >/dev/null
  ref="$image:sha-${sha:0:12}"
  deploy_verify_build "$ref"
  [ "$build_sha" = "$rev" ] && [ "$expected" = "$expected_id" ] || exit 1
  if original_id="$old_id" deploy_verify_build "$ref" || health=NONE deploy_verify_build "$ref" ||
     branch_status=diverged deploy_verify_build "$ref"; then exit 1; fi
)
printf '%s\n' 'github-deploy: multi-image discovery, Berlin windows and carry verification passed'

# Local inventory uses the live Compose labels and tag, not the preset.
deploy_docker(){
  case "$1" in
    ps) printf '%s\n' 123456789012 ;;
    inspect) jq -cn '[{State:{Running:true,Health:{Status:"healthy"}},Config:{Image:"ghcr.io/yo-less/atlas:current-latest",Labels:{"com.docker.compose.project":"atlas-current","com.docker.compose.service":"atlas","com.docker.compose.project.working_dir":"/mnt/main/docker/compose-files/atlas"},Env:["PRIVATE=do-not-expose"]}},{State:{Running:true},Config:{Image:"ghcr.io/yo-less/atlas:current-latest",Labels:{"com.docker.compose.project":"atlas-current","com.docker.compose.service":"helper","com.docker.compose.project.working_dir":"/mnt/main/docker/compose-files/atlas"}}}]' ;;
    *) return 1 ;;
  esac
}
inventory="$(deploy_catalog_targets yo-less/atlas)"
jq -e 'length==1 and .[0].service=="atlas" and .[0].directory=="/mnt/main/docker/compose-files/atlas" and .[0].tag=="current-latest" and (.[0]|keys|length)==4' <<<"$inventory" >/dev/null
[ "$(deploy_catalog_targets yo-less/compass)" = '[]' ]
GH_OWNER=yo-less; GH_SCOPE=repo; GH_APP_ID=''
gh_api(){
  [[ "$2" = '/user/repos?affiliation=owner&visibility=all&per_page=100&page=1' ]] || return 1
  jq -cn '[{owner:{login:"yo-less"},full_name:"yo-less/atlas",default_branch:"main",private:true},{owner:{login:"other"},full_name:"other/private",default_branch:"main",private:true},{owner:{login:"yo-less"},full_name:"yo-less/archived",default_branch:"main",archived:true}]'
}
deploy_catalog_repos | jq -e '.ok and (.repositories|length)==1 and .repositories[0].repo=="yo-less/atlas" and .repositories[0].private' >/dev/null
printf '%s\n' 'github-deploy: repository catalog and safe Compose inventory passed'
