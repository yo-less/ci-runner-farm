#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf -- "$temp"' EXIT
export CRF_CFGDIR="$temp/config" CRF_RUNDIR="$temp/run" CRF_SOURCE_ONLY=1
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR"
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh
CI_PROVIDER=github; GH_SCOPE=repo; GH_OWNER=yo-less
GH_REPOS="yo-less/compass yo-less/verso"; DIND=true; SHARE_DOCKER_SOCK=false
GITHUB_ALLOCATION=jit
security_cache_put "public: yo-less/verso"
security_cache_write "$RUNDIR/sec.cache" "public: yo-less/verso"
[ "$(security_cache_get)" = "public: yo-less/verso" ]
[ "$(security_cache_read "$RUNDIR/sec.cache")" = "public: yo-less/verso" ]
GH_REPOS="yo-less/compass"
if security_cache_get; then exit 1; fi
if security_cache_read "$RUNDIR/sec.cache"; then exit 1; fi
security_cache_put ""
security_cache_write "$RUNDIR/sec.cache" ""
[ -z "$(security_cache_get)" ]
DIND=false
if security_cache_get; then exit 1; fi
if security_cache_read "$RUNDIR/sec.cache"; then exit 1; fi
DIND=true
security_cache_put "test"
touch -d '10 minutes ago' "$SECURITY_CACHE"
if security_cache_get; then exit 1; fi
printf 'github\nlegacy warning\n' > "$SECURITY_CACHE"
if security_cache_get; then exit 1; fi
CI_PROVIDER=gitlab
security_cache_put "GitLab warning"
[ "$(security_cache_get)" = "GitLab warning" ]
GITLAB_PROJECTS="owner/changed"
if security_cache_get; then exit 1; fi
printf '%s\n' 'security-cache: repository, privilege, provider, TTL and legacy invalidation passed'
