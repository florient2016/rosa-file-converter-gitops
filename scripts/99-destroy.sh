#!/usr/bin/env bash
# Decommissions ONE environment, in reverse order of creation:
#   Argo CD applications (their finalizer deletes what they deployed), namespaces,
#   then Terraform 30-edge, 20-cd, 10-infra, and the state bucket with --purge-state.
# The other environments, the shared operators and the ROSA cluster are not touched.
# prod: the deletion protection of RDS is lifted first and a final snapshot
# <env>-infra-postgres-final-<date> is KEPT (delete it by hand when you are sure).
# Usage: 99-destroy.sh <dev|uat|prod> [--purge-state]
source "$(dirname "$0")/lib.sh"
load_env "${1:-}"
purge_state=false
[[ "${2:-}" == "--purge-state" ]] && purge_state=true

log "About to destroy the environment ${ENVIRONMENT} of ${APP_NAME} in account ${ACCOUNT_ID} (${AWS_REGION})"
if [[ "${AUTO_APPROVE:-false}" != "true" ]]; then
  read -r -p "Type the environment name (${ENVIRONMENT}) to confirm: " answer
  [[ "${answer}" == "${ENVIRONMENT}" ]] || die "aborted"
fi

# 1. OpenShift side
if oc whoami >/dev/null 2>&1; then
  check_oc_cluster
  log "Deleting the Argo CD applications of ${ENVIRONMENT} (cascade)"
  for a in cicd monitoring app; do
    oc -n openshift-gitops delete application "${ENVIRONMENT}-${a}" --ignore-not-found --wait=true --timeout=10m || true
  done
  oc -n openshift-gitops delete appproject "${ENVIRONMENT}" --ignore-not-found
  # Grafana operator: the CSV is not always removed with its Subscription.
  oc -n "${MON_NS}" delete csv --all --ignore-not-found >/dev/null 2>&1 || true
  for ns in "${CICD_NS}" "${MON_NS}" "${APP_NS}"; do
    oc delete namespace "${ns}" --ignore-not-found --wait=true --timeout=10m || warn "namespace ${ns} still terminating"
  done
  ok "OpenShift objects of ${ENVIRONMENT} removed"
else
  warn "not logged in with oc: skipping the OpenShift cleanup (PVCs of the pipeline may leave EBS volumes)"
fi

write_common_tfvars
if ! aws s3api head-bucket --bucket "${STATE_BUCKET}" >/dev/null 2>&1; then
  warn "state bucket ${STATE_BUCKET} not found: no Terraform state for ${ENVIRONMENT}"
else
  destroy_stack() { # destroy_stack <stack> <tfvars>
    if [[ ! -f "${GEN_DIR}/$2" ]]; then
      warn ".generated/${ENVIRONMENT}/$2 missing: run the matching script with 'plan' once, then retry"
      return 0
    fi
    log "Destroying ${ENVIRONMENT}/$1"
    tf_init "$1"
    terraform -chdir="${TF_DIR}/$1" destroy -input=false -auto-approve \
      -var-file="${GEN_DIR}/common.tfvars.json" -var-file="${GEN_DIR}/$2"
  }
  [[ -f "${GEN_DIR}/edge.tfvars.json" ]] && destroy_stack 30-edge edge.tfvars.json
  destroy_stack 20-cd cd.tfvars.json

  # prod: lift the protections (database deletion protection, bucket not
  # force_destroy) and name the final snapshot, then destroy.
  if [[ -f "${GEN_DIR}/infra.tfvars.json" ]] && \
     jq -e '.db_deletion_protection or .db_final_snapshot or (.s3_force_destroy == false)' "${GEN_DIR}/infra.tfvars.json" >/dev/null; then
    suffix="final-$(date +%Y%m%d%H%M)"
    jq --arg s "${suffix}" '.db_deletion_protection = false | .s3_force_destroy = true | .db_final_snapshot_suffix = $s' \
      "${GEN_DIR}/infra.tfvars.json" > "${GEN_DIR}/infra-destroy.tfvars.json"
    log "Lifting the protections of ${ENVIRONMENT} (final snapshot: ${ENVIRONMENT}-infra-postgres-${suffix} is kept)"
    tf_init 10-infra
    terraform -chdir="${TF_DIR}/10-infra" apply -input=false -auto-approve \
      -target=aws_db_instance.postgres -target=aws_s3_bucket.app \
      -var-file="${GEN_DIR}/common.tfvars.json" -var-file="${GEN_DIR}/infra-destroy.tfvars.json"
    mv "${GEN_DIR}/infra-destroy.tfvars.json" "${GEN_DIR}/infra.tfvars.json"
  fi
  destroy_stack 10-infra infra.tfvars.json
fi

if ${purge_state}; then
  log "Destroying the state bucket ${STATE_BUCKET}"
  terraform -chdir="${TF_DIR}/00-bootstrap" init -input=false >/dev/null
  terraform -chdir="${TF_DIR}/00-bootstrap" workspace select "${ENVIRONMENT}"
  terraform -chdir="${TF_DIR}/00-bootstrap" destroy -input=false -auto-approve -var-file="${GEN_DIR}/common.tfvars.json"
  rm -rf "${GEN_DIR}"
fi

for attempt in 1 2 3 4 5 6; do
  "${REPO_ROOT}/scripts/check-leftovers.sh" "${ENVIRONMENT}" --clean && break
  [[ ${attempt} -lt 6 ]] && { log "waiting 60s for deletions in progress (${attempt}/5)"; sleep 60; }
done || true
ok "environment ${ENVIRONMENT} decommissioned"
