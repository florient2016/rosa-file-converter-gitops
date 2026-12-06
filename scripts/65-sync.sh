#!/usr/bin/env bash
# Asks Argo CD to apply Git now, and waits until the environment is Synced and Healthy.
# Needed for prod (no automatic sync), handy elsewhere to avoid waiting for the
# 3 minute poll of Git.
# Usage: 65-sync.sh <dev|uat|prod> [app|monitoring|cicd]   (default: app and monitoring)
source "$(dirname "$0")/lib.sh"
require oc jq
load_config "${1:-}"
check_oc_cluster
apps=("${2:-app}")
[[ -z "${2:-}" ]] && apps=(app monitoring)

for a in "${apps[@]}"; do
  name="${ENVIRONMENT}-${a}"
  log "Sync ${name} to the head of ${GIT_BRANCH}"
  oc -n openshift-gitops annotate application "${name}" argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  sleep 5
  oc -n openshift-gitops patch application "${name}" --type merge -p "$(jq -n --arg who "$(oc whoami)" \
    '{operation: {initiatedBy: {username: $who}, sync: {prune: true, syncStrategy: {hook: {}}}}}')" >/dev/null
  for _ in $(seq 1 60); do
    phase="$(oc -n openshift-gitops get application "${name}" -o jsonpath='{.status.operationState.phase}')"
    state="$(oc -n openshift-gitops get application "${name}" -o jsonpath='{.status.sync.status}/{.status.health.status}')"
    [[ "${phase}" == "Succeeded" && "${state}" == "Synced/Healthy" ]] && break
    [[ "${phase}" == "Failed" || "${phase}" == "Error" ]] && die "${name}: $(oc -n openshift-gitops get application "${name}" -o jsonpath='{.status.operationState.message}')"
    sleep 10
  done
  ok "${name}: ${state} at revision $(oc -n openshift-gitops get application "${name}" -o jsonpath='{.status.sync.revision}' | cut -c1-7)"
done
