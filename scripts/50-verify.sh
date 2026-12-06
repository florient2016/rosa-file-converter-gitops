#!/usr/bin/env bash
# End to end check of one environment: Argo CD in sync, pods, a real conversion
# through the queue, then the traces in RDS (history), S3, SQS, metrics, KEDA.
# Usage: 50-verify.sh <dev|uat|prod>
source "$(dirname "$0")/lib.sh"
require oc curl jq aws
load_env "${1:-}"
check_oc_cluster
[[ -f "${GEN_DIR}/infra-outputs.json" ]] || die "run 20-infra.sh ${ENVIRONMENT} first"
curl_opts=(-sS --fail --max-time 60)
# Let's Encrypt "staging" certificates are not trusted by curl.
[[ -z "${APP_HOSTNAME}" || "${ACME_ENV}" != "production" ]] && curl_opts+=(-k)

for a in app monitoring; do
  st="$(oc -n openshift-gitops get application "${ENVIRONMENT}-${a}" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || echo missing)"
  [[ "${st}" == "Synced/Healthy" ]] && ok "Argo CD ${ENVIRONMENT}-${a}: ${st}" || warn "Argo CD ${ENVIRONMENT}-${a}: ${st}"
done

tag="$(oc -n "${APP_NS}" get deploy file-converter-web -o jsonpath='{.spec.template.spec.containers[0].image}')"
ok "image deployed: ${tag##*/} (Git says $(overlay_tag "${ENVIRONMENT}"))"
oc -n "${APP_NS}" get pods -l app=file-converter -o wide

url="$(app_url)"
log "Waiting for ${url}/status"
for _ in $(seq 1 30); do
  curl "${curl_opts[@]}" "${url}/status" >/dev/null 2>&1 && break
  sleep 10
done
curl "${curl_opts[@]}" "${url}/status" | jq . || die "the application does not answer or a dependency is down"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
printf 'Test de conversion (%s)\nlancé par %s le %s\n' "${ENVIRONMENT}" "$(whoami)" "$(date -Iseconds)" > "${tmp}/verify.txt"

log "Sending verify.txt -> pdf (asynchronous: 202 then follow the status)"
code="$(curl "${curl_opts[@]}" -o "${tmp}/queued.json" -w '%{http_code}' -F "file=@${tmp}/verify.txt" -F target=pdf "${url}/convert")"
[[ "${code}" == "202" ]] || die "expected HTTP 202, got ${code}: $(cat "${tmp}/queued.json")"
id="$(jq -r .id "${tmp}/queued.json")"
ok "queued: ${id}"

status=""
for i in $(seq 1 60); do
  curl "${curl_opts[@]}" "${url}/conversions/${id}" > "${tmp}/status.json"
  status="$(jq -r .status "${tmp}/status.json")"
  [[ "${status}" == "done" || "${status}" == "failed" ]] && break
  [[ $((i % 5)) -eq 0 ]] && log "status ${status} (workers: $(oc -n "${APP_NS}" get deploy file-converter-worker -o jsonpath='{.status.readyReplicas}' || true))"
  sleep 5
done
[[ "${status}" == "done" ]] || die "conversion not done: $(cat "${tmp}/status.json")"
ok "converted in $(jq -r .duration_ms "${tmp}/status.json") ms by a worker"

curl "${curl_opts[@]}" -o "${tmp}/verify.pdf" "${url}/conversions/${id}/download"
head -c 5 "${tmp}/verify.pdf" | grep -q '%PDF-' && ok "downloaded file is a real PDF"

bucket="$(jq -r .app_bucket_name.value "${GEN_DIR}/infra-outputs.json")"
aws s3api head-object --bucket "${bucket}" --key "uploads/${id}/verify.txt" >/dev/null && ok "original in s3://${bucket}/uploads/${id}/"
aws s3api head-object --bucket "${bucket}" --key "converted/${id}/verify.pdf" >/dev/null && ok "result in s3://${bucket}/converted/${id}/"
q="$(jq -r .queue_url.value "${GEN_DIR}/infra-outputs.json")"
dlq="$(jq -r .dlq_url.value "${GEN_DIR}/infra-outputs.json")"
ok "SQS: $(aws sqs get-queue-attributes --queue-url "${q}" --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages --output text) waiting, DLQ: $(aws sqs get-queue-attributes --queue-url "${dlq}" --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages --output text)"

oc -n "${APP_NS}" get scaledobject file-converter-worker -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' | grep -q True \
  && ok "KEDA ScaledObject ready ($(oc -n "${APP_NS}" get hpa keda-hpa-file-converter-worker -o jsonpath='{.spec.minReplicas}-{.spec.maxReplicas}') workers)" \
  || warn "KEDA ScaledObject not ready: oc -n ${APP_NS} describe scaledobject file-converter-worker"
oc -n "${APP_NS}" get hpa file-converter-web --no-headers
oc -n "${APP_NS}" get prometheusrule file-converter-alerts >/dev/null && ok "alerts loaded (console: Observe > Alerting, filter ${APP_NS})"

if [[ -n "${APP_HOSTNAME}" ]]; then
  oc -n "${APP_NS}" get certificate file-converter-tls -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True \
    && ok "Let's Encrypt certificate (${ACME_ENV}) ready for ${APP_HOSTNAME}" \
    || warn "certificate not ready yet: oc -n ${APP_NS} describe certificate file-converter-tls"
fi

ok "Web page: ${url}"
ghost="$(oc -n "${MON_NS}" get route grafana-route -o jsonpath='{.spec.host}' 2>/dev/null || true)"
[[ -n "${ghost}" ]] && ok "Grafana: https://${ghost} (admin password: oc -n ${MON_NS} extract secret/grafana-admin-credentials --to=-)"
exit 0
