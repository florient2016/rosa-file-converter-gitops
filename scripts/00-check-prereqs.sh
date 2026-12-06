#!/usr/bin/env bash
# Checks tools, configuration, AWS identity, ROSA and OpenShift sessions.
# Usage: 00-check-prereqs.sh <dev|uat|prod>
source "$(dirname "$0")/lib.sh"
require aws terraform rosa oc jq git curl python3
load_env "${1:-}"

tfv="$(terraform version -json | jq -r .terraform_version)"
[[ "$(printf '%s\n%s\n' 1.10.0 "${tfv}" | sort -V | head -1)" == "1.10.0" ]] \
  || die "Terraform >= 1.10 required (native S3 locking), found ${tfv}"
ok "terraform ${tfv}"
command -v skopeo >/dev/null || command -v "${CONTAINER_ENGINE}" >/dev/null \
  || warn "neither skopeo nor ${CONTAINER_ENGINE}: needed later by 60-promote.sh"

ok "environment ${ENVIRONMENT}: names start with '${ENVIRONMENT}-', namespaces ${APP_NS} / ${MON_NS}$( [[ "${CI_ENABLED}" == true ]] && echo " / ${CICD_NS}")"
ok "AWS account ${ACCOUNT_ID} ($(aws sts get-caller-identity --query Arn --output text))"
rosa whoami >/dev/null || die "run: rosa login --use-auth-code (or --token)"
ok "rosa session"
state="$(rosa describe cluster -c "${CLUSTER_NAME}" -o json | jq -r .state)" || die "cluster ${CLUSTER_NAME} not found"
[[ "${state}" == "ready" ]] || die "cluster ${CLUSTER_NAME} is ${state}, not ready"
ok "cluster ${CLUSTER_NAME} ready"
discover_cluster
check_oc_cluster
oc auth can-i create subscriptions.operators.coreos.com -A >/dev/null || die "current oc user cannot install operators (cluster-admin needed)"
ok "oc logged in as $(oc whoami) on the right cluster"

[[ "${GIT_REPO_URL}" == https://* ]] || die "GIT_REPO_URL must be an https URL"
git -C "${REPO_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || die "${REPO_ROOT} is not a Git repository: Argo CD deploys from Git (see README, step 'votre dépôt')"
remote="$(git -C "${REPO_ROOT}" remote get-url origin 2>/dev/null || true)"
[[ "${remote%.git}" == "${GIT_REPO_URL%.git}" ]] || warn "git remote origin (${remote}) differs from GIT_REPO_URL (${GIT_REPO_URL})"
ok "Git repository ${GIT_REPO_URL} (branch ${GIT_BRANCH})"
if [[ -n "${BASE_DOMAIN}" ]]; then
  aws route53 list-hosted-zones-by-name --dns-name "${BASE_DOMAIN}" \
    --query "HostedZones[?Name=='${BASE_DOMAIN}.' && Config.PrivateZone==\`false\`] | length(@)" --output text | grep -q '^1$' \
    || die "no public Route 53 hosted zone ${BASE_DOMAIN} in this account"
  ok "public zone ${BASE_DOMAIN}, application name ${APP_HOSTNAME}"
fi
