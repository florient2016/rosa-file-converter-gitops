#!/usr/bin/env bash
# CD layer of one environment on AWS: ECR repository <env>/file-converter,
# IAM roles of the pods (web, worker, Grafana) and of the CI pipeline (dev).
# No image is built here: the Tekton pipeline builds dev, 60-promote.sh copies to uat / prod.
# Usage: 30-cd.sh <dev|uat|prod> [plan]
source "$(dirname "$0")/lib.sh"
load_env "${1:-}"
action="${2:-apply}"
write_common_tfvars
[[ -f "${GEN_DIR}/cluster.json" ]] || discover_cluster

jq -n --arg cluster "${CLUSTER_NAME}" --arg bucket "${STATE_BUCKET}" \
  --arg oidc "$(jq -r '.aws.sts.oidc_endpoint_url' "${GEN_DIR}/cluster.json")" \
  --arg worker "$(jq -r '.aws.sts.instance_iam_roles.worker_role_arn' "${GEN_DIR}/cluster.json")" \
  --argjson ci "${CI_ENABLED}" --argjson ecr_pull "${ATTACH_ECR_PULL:-true}" \
  '{cluster_name:$cluster, state_bucket:$bucket, oidc_endpoint_url:$oidc, worker_role_arn:$worker,
    ci_enabled:$ci, attach_ecr_pull_to_worker_role:$ecr_pull}' \
  > "${GEN_DIR}/cd.tfvars.json"
jq -e '.oidc_endpoint_url != "null" and .worker_role_arn != "null"' "${GEN_DIR}/cd.tfvars.json" >/dev/null \
  || die "could not read OIDC endpoint or worker role from rosa describe cluster"

tf_init 20-cd
args=(-input=false -var-file="${GEN_DIR}/common.tfvars.json" -var-file="${GEN_DIR}/cd.tfvars.json")
if [[ "${action}" == "plan" ]]; then
  terraform -chdir="${TF_DIR}/20-cd" plan "${args[@]}"
  exit 0
fi
terraform -chdir="${TF_DIR}/20-cd" apply -auto-approve "${args[@]}"
tf_output_json 20-cd > "${GEN_DIR}/cd-outputs.json"
ok "ECR ${ENVIRONMENT}: $(jq -r .ecr_repository_url.value "${GEN_DIR}/cd-outputs.json")"
