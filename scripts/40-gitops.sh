#!/usr/bin/env bash
# Hands one environment over to Argo CD.
#   1. renders the overlays (scripts/render-overlays.sh) and commits them in Git;
#   2. creates the namespaces <env>-app, <env>-monitoring (and <env>-cicd in dev),
#      labelled so that the Argo CD instance "openshift-gitops" may manage them;
#   3. dev only: Secrets of the CI pipeline (GitHub token, webhook secret), never in Git;
#   4. creates the Argo CD AppProject "<env>" and the Applications <env>-app,
#      <env>-monitoring (and <env>-cicd);
#   5. dev only: starts the first pipeline run if no image was built yet.
# Usage: 40-gitops.sh <dev|uat|prod>
source "$(dirname "$0")/lib.sh"
require oc git jq
load_env "${1:-}"
check_oc_cluster
oc get crd applications.argoproj.io >/dev/null 2>&1 || die "OpenShift GitOps missing: run scripts/05-platform.sh first"

# ---------------------------------------------------------------- 1. overlays in Git
"${REPO_ROOT}/scripts/render-overlays.sh" "${ENVIRONMENT}"
cd "${REPO_ROOT}"
git add "deploy/app/overlays/${ENVIRONMENT}" "deploy/monitoring/overlays/${ENVIRONMENT}"
[[ -d "deploy/cicd/overlays/${ENVIRONMENT}" ]] && git add "deploy/cicd/overlays/${ENVIRONMENT}"
if ! git diff --cached --quiet; then
  git commit -q -m "${ENVIRONMENT}: overlays rendered from Terraform outputs [skip ci]"
  ok "overlays committed"
fi
pushed=true
if [[ -n "$(git log "origin/${GIT_BRANCH}..HEAD" --oneline 2>/dev/null || echo unknown)" ]]; then
  if confirm "Push ${GIT_BRANCH} to ${GIT_REPO_URL} now (Argo CD reads from there)?"; then
    git push origin "HEAD:${GIT_BRANCH}"
  else
    pushed=false
    warn "not pushed: Argo CD will deploy the overlays of ${ENVIRONMENT} once you push"
  fi
fi

# ---------------------------------------------------------------- 2. namespaces
namespaces=("${APP_NS}" "${MON_NS}")
[[ "${CI_ENABLED}" == "true" ]] && namespaces+=("${CICD_NS}")
for ns in "${namespaces[@]}"; do
  oc create namespace "${ns}" --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc label namespace "${ns}" --overwrite \
    argocd.argoproj.io/managed-by=openshift-gitops \
    environment="${ENVIRONMENT}" app.kubernetes.io/part-of="${APP_NAME}" owner="${OWNER}" >/dev/null
  ok "namespace ${ns}"
done

# ---------------------------------------------------------------- 3. CI secrets (dev)
if [[ "${CI_ENABLED}" == "true" ]]; then
  if ! oc -n "${CICD_NS}" get secret git-credentials >/dev/null 2>&1; then
    token="${GIT_TOKEN:-}"
    if [[ -z "${token}" ]]; then
      read -r -s -p "GitHub token for ${GIT_USER:?GIT_USER missing in config/common.env} (contents: read and write on the repository): " token
      echo
    fi
    [[ -n "${token}" ]] || die "a GitHub token is needed so that the pipeline can push the new image tag"
    oc -n "${CICD_NS}" create secret generic git-credentials \
      --from-literal=username="${GIT_USER}" --from-literal=token="${token}" >/dev/null
    unset token
    ok "secret git-credentials created in ${CICD_NS}"
  fi
  if ! oc -n "${CICD_NS}" get secret github-webhook-secret >/dev/null 2>&1; then
    oc -n "${CICD_NS}" create secret generic github-webhook-secret \
      --from-literal=secret="$(openssl rand -hex 20)" >/dev/null
    ok "secret github-webhook-secret created in ${CICD_NS}"
  fi
fi

# ---------------------------------------------------------------- 4. Argo CD
sync_policy='syncPolicy:
    syncOptions: [CreateNamespace=false, ServerSideApply=true]
    retry: { limit: 5, backoff: { duration: 30s, factor: 2, maxDuration: 5m } }'
if [[ "${ARGOCD_AUTO_SYNC}" == "true" ]]; then
  sync_policy="${sync_policy}
    automated: { prune: true, selfHeal: true }"
fi

app() { # app <name> <path> <namespace>
  cat <<APP
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${ENVIRONMENT}-$1
  namespace: openshift-gitops
  labels: { environment: ${ENVIRONMENT}, app.kubernetes.io/part-of: ${APP_NAME} }
  finalizers: [resources-finalizer.argocd.argoproj.io]   # deleting the Application deletes what it deployed
spec:
  project: ${ENVIRONMENT}
  source:
    repoURL: ${GIT_REPO_URL}
    targetRevision: ${GIT_BRANCH}
    path: $2
  destination:
    server: https://kubernetes.default.svc
    namespace: $3
  ${sync_policy}
  ignoreDifferences:
    # The token Secrets are filled by OpenShift, the replicas by the autoscalers.
    - { group: "", kind: Secret, jsonPointers: [/data] }
    - { group: apps, kind: Deployment, jsonPointers: [/spec/replicas] }
APP
}

{
  cat <<PROJECT
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: ${ENVIRONMENT}
  namespace: openshift-gitops
  labels: { environment: ${ENVIRONMENT} }
spec:
  description: "Environment ${ENVIRONMENT} of ${APP_NAME}: may only deploy in the ${ENVIRONMENT}-* namespaces"
  sourceRepos: [${GIT_REPO_URL}]
  destinations:
$(for ns in "${namespaces[@]}"; do echo "    - { server: https://kubernetes.default.svc, namespace: ${ns} }"; done)
  clusterResourceWhitelist: []          # nothing cluster-wide: the platform is installed by 05-platform.sh
  namespaceResourceWhitelist: [{ group: "*", kind: "*" }]
PROJECT
  app app "deploy/app/overlays/${ENVIRONMENT}" "${APP_NS}"
  app monitoring "deploy/monitoring/overlays/${ENVIRONMENT}" "${MON_NS}"
  [[ "${CI_ENABLED}" == "true" ]] && app cicd "deploy/cicd/overlays/${ENVIRONMENT}" "${CICD_NS}"
} > "${GEN_DIR}/argocd.yaml"
oc apply -f "${GEN_DIR}/argocd.yaml"
ok "Argo CD project ${ENVIRONMENT} and applications created (sync: $( [[ "${ARGOCD_AUTO_SYNC}" == true ]] && echo automatic || echo manual, see 65-sync.sh))"

# ---------------------------------------------------------------- 5. first build (dev)
if [[ "${CI_ENABLED}" == "true" ]]; then
  log "Waiting for the pipeline objects (Argo CD sync of ${ENVIRONMENT}-cicd)"
  for _ in $(seq 1 30); do
    oc -n "${CICD_NS}" get pipeline file-converter-ci >/dev/null 2>&1 && break
    sleep 10
  done
  hook="https://$(oc -n "${CICD_NS}" get route file-converter-github-webhook -o jsonpath='{.spec.host}')"
  cat <<HOOK

  GitHub webhook to create once (repository > Settings > Webhooks > Add webhook):
    Payload URL  : ${hook}
    Content type : application/json
    Secret       : oc -n ${CICD_NS} extract secret/github-webhook-secret --keys=secret --to=-
    Events       : Just the push event

HOOK
  if [[ "$(overlay_tag "${ENVIRONMENT}")" == "none" ]] && ! ${pushed}; then
    warn "first build not started: push first, then re-run this script (or push any commit)"
  elif [[ "$(overlay_tag "${ENVIRONMENT}")" == "none" ]]; then
    log "No image yet: starting the first pipeline run on ${GIT_BRANCH}"
    oc -n "${CICD_NS}" create -f - <<RUN
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: file-converter-ci-first-
spec:
  pipelineRef: { name: file-converter-ci }
  taskRunTemplate: { serviceAccountName: ci-builder }
  params:
    - { name: git-url, value: "${GIT_REPO_URL}" }
    - { name: git-revision, value: "${GIT_BRANCH}" }
    - { name: git-branch, value: "${GIT_BRANCH}" }
    - { name: image-repository, value: "$(jq -r .ecr_repository_url.value "${GEN_DIR}/cd-outputs.json")" }
    - { name: overlay, value: "deploy/app/overlays/${ENVIRONMENT}" }
    - { name: max-critical, value: "${MAX_CRITICAL_VULNS:-0}" }
  workspaces:
    - name: shared
      volumeClaimTemplate:
        spec: { accessModes: [ReadWriteOnce], resources: { requests: { storage: 2Gi } } }
RUN
    ok "follow it in the console (Pipelines > ${CICD_NS}) or: tkn -n ${CICD_NS} pipelinerun logs -f --last"
  fi
fi
argocd_url="https://$(oc -n openshift-gitops get route openshift-gitops-server -o jsonpath='{.spec.host}')"
ok "Argo CD: ${argocd_url}/applications?labels=environment%253D${ENVIRONMENT}"
