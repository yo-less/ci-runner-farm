#!/bin/bash
set -euo pipefail

cd /actions-runner
jit_config=$CRF_JIT_CONFIG
unset CRF_JIT_CONFIG ACCESS_TOKEN RUNNER_TOKEN APP_PRIVATE_KEY APP_PRIVATE_KEY_FILE
export RUNNER_ALLOW_RUNASROOT=1
if [ -n "${KVM_GID:-}" ]; then
  [ -c /dev/kvm ] && [ "$(stat -c %g /dev/kvm)" = "$KVM_GID" ]
  group=$(getent group "$KVM_GID" | cut -d: -f1)
  if [ -z "$group" ]; then
    group=host-kvm
    groupadd -g "$KVM_GID" "$group"
  fi
  usermod -aG "$group" runner
fi
if [ "${START_DOCKER_SERVICE:-false}" = true ]; then
  /usr/local/bin/unraid-cgroup-bootstrap.sh
  service docker start
  for ((attempt=0; attempt<90; attempt++)); do
    docker info >/dev/null 2>&1 && break
    sleep 1
  done
  docker info >/dev/null
fi

mkdir -p /_work
ln -sT /_work /actions-runner/_work
if [ "${RUN_AS_ROOT:-false}" = true ]; then
  exec ./run.sh --jitconfig "$jit_config"
fi
mkdir -p /_work /opt/hostedtoolcache
chown runner /actions-runner /_work /opt/hostedtoolcache
find /actions-runner -mindepth 1 -maxdepth 1 ! -name bin ! -name externals -exec chown -R runner {} +
exec sudo -E -H -u runner ./run.sh --jitconfig "$jit_config"
