#!/usr/bin/env bash
# Public name of one environment: Route 53 record file-converter-<env>.<domain>
# -> OpenShift router, and IAM role for cert-manager (Let's Encrypt DNS-01).
# Skipped when BASE_DOMAIN is empty (the app then stays on the *.apps domain).
# Usage: 35-edge.sh <dev|uat|prod> [plan]
source "$(dirname "$0")/lib.sh"
load_env "${1:-}"
action="${2:-apply}"
if [[ -z "${BASE_DOMAIN}" ]]; then
  warn "BASE_DOMAIN empty in config/common.env: no custom domain, nothing to do"
  rm -f "${GEN_DIR}/edge-outputs.json"
  exit 0
fi
write_common_tfvars
[[ -f "${GEN_DIR}/cluster.json" ]] || discover_cluster
check_oc_cluster

router="$(oc -n openshift-ingress get service router-default -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
[[ -n "${router}" ]] || die "cannot read the load balancer of the default router (oc -n openshift-ingress get svc router-default)"
log "Router load balancer: ${router}"

jq -n --arg cluster "${CLUSTER_NAME}" --arg domain "${BASE_DOMAIN}" --arg host "${APP_HOSTNAME}" --arg router "${router}" \
  --arg oidc "$(jq -r '.aws.sts.oidc_endpoint_url' "${GEN_DIR}/cluster.json")" \
  '{cluster_name:$cluster, base_domain:$domain, app_hostname:$host, router_hostname:$router, oidc_endpoint_url:$oidc}' \
  > "${GEN_DIR}/edge.tfvars.json"

tf_init 30-edge
args=(-input=false -var-file="${GEN_DIR}/common.tfvars.json" -var-file="${GEN_DIR}/edge.tfvars.json")
if [[ "${action}" == "plan" ]]; then
  terraform -chdir="${TF_DIR}/30-edge" plan "${args[@]}"
  exit 0
fi
terraform -chdir="${TF_DIR}/30-edge" apply -auto-approve "${args[@]}"
tf_output_json 30-edge > "${GEN_DIR}/edge-outputs.json"
ok "DNS ${APP_HOSTNAME} -> ${router}"
