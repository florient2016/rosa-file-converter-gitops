#!/usr/bin/env bash
# Shared helpers, sourced by every script.
# Every script takes the environment as first argument: dev, uat or prod.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${REPO_ROOT}/terraform"
APP_NAME="file-converter"
ENVIRONMENTS=(dev uat prod)

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# check_env <name>: dies unless the name is dev, uat or prod.
check_env() {
  local e
  for e in "${ENVIRONMENTS[@]}"; do [[ "${1:-}" == "${e}" ]] && return 0; done
  die "first argument must be the environment: ${ENVIRONMENTS[*]} (got '${1:-}')"
}

# load_config <env>: reads config/common.env then config/<env>.env, no AWS call.
# CONFIG_SUFFIX=".example" reads the example files (used by scripts/lint.sh).
load_config() {
  check_env "$1"
  ENVIRONMENT="$1"
  local suffix="${CONFIG_SUFFIX:-}"
  local common="${REPO_ROOT}/config/common.env${suffix}" envfile="${REPO_ROOT}/config/${ENVIRONMENT}.env${suffix}"
  [[ -f "${common}" ]] || die "config/common.env missing: cp config/common.env.example config/common.env"
  [[ -f "${envfile}" ]] || die "config/${ENVIRONMENT}.env missing: cp config/${ENVIRONMENT}.env.example config/${ENVIRONMENT}.env"
  # shellcheck source=/dev/null
  source "${common}"
  # shellcheck source=/dev/null
  source "${envfile}"
  : "${OWNER:?}" "${AWS_REGION:?}" "${CLUSTER_NAME:?}" "${GIT_REPO_URL:?}"
  GIT_BRANCH="${GIT_BRANCH:-main}"
  BASE_DOMAIN="${BASE_DOMAIN:-}"
  ACME_ENV="${ACME_ENV:-staging}"
  APP_HOSTNAME="${APP_HOSTNAME:-}"
  if [[ -n "${BASE_DOMAIN}" && -z "${APP_HOSTNAME}" ]]; then
    APP_HOSTNAME="${APP_NAME}-${ENVIRONMENT}.${BASE_DOMAIN}"
  fi
  CONTAINER_ENGINE="${CONTAINER_ENGINE:-podman}"
  DB_SUBNET_CIDRS="${DB_SUBNET_CIDRS:-auto}"
  CI_ENABLED="${CI_ENABLED:-false}"
  ARGOCD_AUTO_SYNC="${ARGOCD_AUTO_SYNC:-true}"

  # Names derived from the environment (same rule as in Terraform).
  APP_NS="${ENVIRONMENT}-app"
  MON_NS="${ENVIRONMENT}-monitoring"
  CICD_NS="${ENVIRONMENT}-cicd"
  GEN_DIR="${REPO_ROOT}/.generated/${ENVIRONMENT}"
  mkdir -p "${GEN_DIR}"
  export ENVIRONMENT OWNER AWS_REGION CLUSTER_NAME APP_NS MON_NS CICD_NS GEN_DIR APP_HOSTNAME
}

# load_env <env>: load_config + AWS identity and state bucket name.
load_env() {
  load_config "$1"
  export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
  STATE_BUCKET="${ENVIRONMENT}-tfstate-${ACCOUNT_ID}-${AWS_REGION}"
  export ACCOUNT_ID STATE_BUCKET
}

require() {
  local missing=0 c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || { warn "missing command: $c"; missing=1; }
  done
  [[ ${missing} -eq 0 ]] || die "install the missing tools first (scripts/install-prereqs.sh)"
}

confirm() {
  [[ "${AUTO_APPROVE:-false}" == "true" ]] && return 0
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "${answer}" =~ ^[yYoO] ]]
}

# ------------------------------------------------------------------ Terraform

write_common_tfvars() {
  jq -n --arg environment "${ENVIRONMENT}" --arg owner "${OWNER}" --arg aws_region "${AWS_REGION}" \
    '{environment:$environment, owner:$owner, aws_region:$aws_region}' > "${GEN_DIR}/common.tfvars.json"
}

# The bootstrap stack keeps a local state per environment (terraform.tfstate.d via workspaces).
bootstrap_state_bucket() {
  write_common_tfvars
  local stack="${TF_DIR}/00-bootstrap"
  log "Bootstrap: state bucket ${STATE_BUCKET}"
  terraform -chdir="${stack}" init -input=false >/dev/null
  terraform -chdir="${stack}" workspace select -or-create "${ENVIRONMENT}"
  terraform -chdir="${stack}" apply -input=false -auto-approve -var-file="${GEN_DIR}/common.tfvars.json"
  local _
  for _ in $(seq 1 12); do
    aws s3api head-bucket --bucket "${STATE_BUCKET}" >/dev/null 2>&1 && break
    sleep 5
  done
  ok "state bucket: ${STATE_BUCKET}"
}

ensure_state_bucket() {
  aws s3api head-bucket --bucket "${STATE_BUCKET}" >/dev/null 2>&1 && return 0
  warn "state bucket ${STATE_BUCKET} not found: creating it now (00-bootstrap)"
  bootstrap_state_bucket
}

# tf_init <stack>: one state key per environment and stack: <env>/<stack>/terraform.tfstate.
tf_init() {
  local stack="$1"
  ensure_state_bucket
  terraform -chdir="${TF_DIR}/${stack}" init -input=false -reconfigure \
    -backend-config="bucket=${STATE_BUCKET}" \
    -backend-config="key=${ENVIRONMENT}/${stack}/terraform.tfstate" \
    -backend-config="region=${AWS_REGION}" \
    -backend-config="encrypt=true" \
    -backend-config="use_lockfile=true" >/dev/null
}

tf_output_json() {
  terraform -chdir="${TF_DIR}/$1" output -json
}

# ------------------------------------------------------------------ ROSA

discover_cluster() {
  local out="${GEN_DIR}/cluster.json"
  log "Reading cluster ${CLUSTER_NAME} from ROSA"
  rosa describe cluster -c "${CLUSTER_NAME}" -o json > "${out}"
  [[ "$(jq -r '.hypershift.enabled // false' "${out}")" == "true" ]] || warn "cluster is not HCP, the lab was written for ROSA HCP"
  [[ "$(jq -r '.region.id' "${out}")" == "${AWS_REGION}" ]] || die "cluster region differs from AWS_REGION"
}

# The oc session must point to the cluster of this environment.
check_oc_cluster() {
  oc whoami >/dev/null 2>&1 || die "not logged in: oc login <api-url of ${CLUSTER_NAME}>"
  [[ -f "${GEN_DIR}/cluster.json" ]] || discover_cluster
  local want have
  want="$(jq -r '.api.url' "${GEN_DIR}/cluster.json")"
  have="$(oc whoami --show-server)"
  [[ "${want%/}" == "${have%/}" ]] || die "oc is logged in to ${have}, but ${ENVIRONMENT} runs on ${CLUSTER_NAME} (${want})"
}

# Keep only the subnets whose route table has no Internet Gateway route.
private_subnets() {
  local s rt
  for s in $(jq -r '.aws.subnet_ids[]' "${GEN_DIR}/cluster.json"); do
    rt="$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=${s}" \
          --query 'RouteTables[0].Routes[?GatewayId!=null && starts_with(GatewayId, `igw-`)] | length(@)' --output text)"
    if [[ "${rt}" == "None" ]]; then
      local vpc
      vpc="$(aws ec2 describe-subnets --subnet-ids "${s}" --query 'Subnets[0].VpcId' --output text)"
      rt="$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${vpc}" "Name=association.main,Values=true" \
            --query 'RouteTables[0].Routes[?GatewayId!=null && starts_with(GatewayId, `igw-`)] | length(@)' --output text)"
    fi
    [[ "${rt}" == "0" ]] && echo "${s}"
  done
}

# Public address of the application in this environment.
app_url() {
  local host
  if [[ -n "${APP_HOSTNAME}" ]]; then
    host="${APP_HOSTNAME}"
  else
    host="$(oc -n "${APP_NS}" get route "${APP_NAME}" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
  fi
  [[ -n "${host}" ]] || die "no route found in ${APP_NS} (is the Argo CD application synced?)"
  echo "https://${host}"
}

# Current image tag of an environment, read from its overlay in Git.
overlay_tag() {
  sed -n 's/.*newTag: "\{0,1\}\([^"]*\)"\{0,1\} # ci:image-tag.*/\1/p' \
    "${REPO_ROOT}/deploy/app/overlays/$1/kustomization.yaml" 2>/dev/null | head -1 || true
}
