#!/usr/bin/env bash
# Installs the shared operators, ONCE per cluster (not per environment):
# OpenShift GitOps, OpenShift Pipelines, Custom Metrics Autoscaler (KEDA), cert-manager.
# Usage: 05-platform.sh <dev|uat|prod>   (any environment of the cluster: it only selects the cluster)
source "$(dirname "$0")/lib.sh"
require oc jq
load_config "${1:-}"
check_oc_cluster

log "Subscribing to the operators (platform/operators)"
oc apply -k "${REPO_ROOT}/platform/operators"

wait_csv() {
  local ns="$1" sub="$2" csv phase _
  for _ in $(seq 1 60); do
    csv="$(oc -n "${ns}" get subscription "${sub}" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)"
    if [[ -n "${csv}" ]]; then
      phase="$(oc -n "${ns}" get csv "${csv}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      [[ "${phase}" == "Succeeded" ]] && { ok "${sub}: ${csv}"; return 0; }
    fi
    sleep 10
  done
  die "operator ${sub} not ready after 10 minutes (oc -n ${ns} get subscription,csv,installplan)"
}
wait_csv openshift-gitops-operator openshift-gitops-operator
wait_csv openshift-operators openshift-pipelines-operator-rh
wait_csv openshift-keda openshift-custom-metrics-autoscaler-operator
wait_csv cert-manager-operator openshift-cert-manager-operator

log "Starting KEDA (KedaController)"
oc apply -k "${REPO_ROOT}/platform/instances"
oc -n openshift-keda rollout status deploy/keda-operator --timeout=300s
oc -n openshift-keda rollout status deploy/keda-metrics-apiserver --timeout=300s

log "Waiting for the default Argo CD instance (openshift-gitops)"
for _ in $(seq 1 60); do
  oc -n openshift-gitops get deploy openshift-gitops-server >/dev/null 2>&1 && break
  sleep 10
done
oc -n openshift-gitops rollout status deploy/openshift-gitops-server --timeout=300s
oc -n openshift-pipelines get task git-clone buildah >/dev/null \
  || die "tasks git-clone / buildah missing in openshift-pipelines (OpenShift Pipelines >= 1.17 needed)"
oc -n cert-manager rollout status deploy/cert-manager --timeout=300s

# Alerts and KEDA use the user workload monitoring (enabled by default on ROSA).
oc -n openshift-user-workload-monitoring get pods -l app.kubernetes.io/name=prometheus -o name | grep -q . \
  || warn "user workload monitoring does not seem enabled: alerts and KEDA scaling will not work"

ok "platform ready. Argo CD: https://$(oc -n openshift-gitops get route openshift-gitops-server -o jsonpath='{.spec.host}')"
