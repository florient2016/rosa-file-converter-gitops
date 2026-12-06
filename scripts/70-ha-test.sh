#!/usr/bin/env bash
# High availability drills on one environment, while a probe calls the
# application every second and counts the errors seen by a "user".
#   pods     : deletes a web pod and a worker pod (Kubernetes replaces them)
#   load     : sends N conversions at once and watches KEDA add workers
#   failover : forces a Multi-AZ failover of RDS (the standby becomes primary)
#   all      : the three, in this order
# Usage: 70-ha-test.sh <dev|uat|prod> [pods|load|failover|all] [N=20]
source "$(dirname "$0")/lib.sh"
require oc curl jq aws
load_env "${1:-}"
check_oc_cluster
what="${2:-all}"
count="${3:-20}"
url="$(app_url)"
curl_opts=(-s -o /dev/null -w '%{http_code}' --max-time 10)
[[ -z "${APP_HOSTNAME}" || "${ACME_ENV}" != "production" ]] && curl_opts+=(-k)
tmp="$(mktemp -d)"

# probe <seconds> <name>: one request per second on the page and the history (RDS).
start_probe() {
  ( end=$((SECONDS + $1))
    while [[ ${SECONDS} -lt ${end} ]]; do
      printf '%s %s %s\n' "$(date +%T)" "$(curl "${curl_opts[@]}" "${url}/" || true)" \
        "$(curl "${curl_opts[@]}" "${url}/conversions" || true)" >> "${tmp}/$2.log"
      sleep 1
    done ) &
  probe_pid=$!
}
report() {
  local total errors
  total="$(wc -l < "${tmp}/$1.log")"
  errors="$(awk '$2 != 200 || $3 != 200' "${tmp}/$1.log" | wc -l)"
  if [[ "${errors}" -eq 0 ]]; then
    ok "$1: ${total} probes, no error seen by the users"
  else
    warn "$1: ${errors} failed probes out of ${total}:"
    awk '$2 != 200 || $3 != 200' "${tmp}/$1.log" | head -20 >&2
  fi
}
trap 'kill ${probe_pid:-} 2>/dev/null || true; rm -rf "${tmp}"' EXIT

drill_pods() {
  log "Drill 1: delete a web pod and a worker pod"
  local web
  web="$(oc -n "${APP_NS}" get deploy file-converter-web -o jsonpath='{.status.readyReplicas}')"
  [[ "${web:-0}" -ge 2 ]] || warn "only ${web:-0} web pod: expect errors (dev runs one pod, uat/prod at least 2)"
  start_probe 90 pods
  sleep 5
  oc -n "${APP_NS}" delete "$(oc -n "${APP_NS}" get pod -l component=web -o name | head -1)" --wait=false
  local w
  w="$(oc -n "${APP_NS}" get pod -l component=worker -o name | head -1)"
  [[ -n "${w}" ]] && oc -n "${APP_NS}" delete "${w}" --wait=false
  wait "${probe_pid}" || true
  oc -n "${APP_NS}" get pods -l app=file-converter
  report pods
}

drill_load() {
  log "Drill 2: ${count} conversions at once, watch KEDA scale the workers"
  printf 'charge %s\n' "$(date)" > "${tmp}/load.txt"
  local ids=()
  for _ in $(seq 1 "${count}"); do
    ids+=("$(curl -sS -k -F "file=@${tmp}/load.txt" -F target=pdf "${url}/convert" | jq -r .id)")
  done
  ok "${#ids[@]} conversions queued"
  local done_count=0 max_workers=0 n t
  for t in $(seq 1 90); do
    n="$(oc -n "${APP_NS}" get deploy file-converter-worker -o jsonpath='{.status.readyReplicas}')"
    n="${n:-0}"; [[ ${n} -gt ${max_workers} ]] && max_workers=${n}
    done_count="$(curl -sS -k "${url}/conversions" | jq --argjson ids "$(printf '%s\n' "${ids[@]}" | jq -R . | jq -s .)" \
      '[.[] | select(.id as $i | $ids | index($i)) | select(.status == "done" or .status == "failed")] | length')"
    [[ $((t % 3)) -eq 0 ]] && log "workers ready: ${n}, finished: ${done_count}/${count}"
    [[ "${done_count}" -ge "${count}" ]] && break
    sleep 10
  done
  ok "load: ${done_count}/${count} finished, up to ${max_workers} workers at the same time"
  log "KEDA brings the workers back to the minimum after 5 minutes without messages (cooldownPeriod)."
}

drill_failover() {
  log "Drill 3: RDS Multi-AZ failover"
  local id multi az_before az_after t0
  id="$(jq -r .rds_identifier.value "${GEN_DIR}/infra-outputs.json")"
  multi="$(aws rds describe-db-instances --db-instance-identifier "${id}" --query 'DBInstances[0].MultiAZ' --output text)"
  if [[ "${multi}" != "True" ]]; then
    warn "${id} is not Multi-AZ (DB_MULTI_AZ=false in config/${ENVIRONMENT}.env): a reboot would only show the outage. Skipped."
    return 0
  fi
  az_before="$(aws rds describe-db-instances --db-instance-identifier "${id}" --query 'DBInstances[0].AvailabilityZone' --output text)"
  start_probe 300 failover
  sleep 5
  t0=${SECONDS}
  aws rds reboot-db-instance --db-instance-identifier "${id}" --force-failover >/dev/null
  aws rds wait db-instance-available --db-instance-identifier "${id}"
  az_after="$(aws rds describe-db-instances --db-instance-identifier "${id}" --query 'DBInstances[0].AvailabilityZone' --output text)"
  ok "failover done in $((SECONDS - t0)) s: primary ${az_before} -> ${az_after}, same endpoint"
  wait "${probe_pid}" || true
  report failover
  log "The page (/) never needs the database; /conversions fails only during the switch (about 1 minute)."
}

case "${what}" in
  pods) drill_pods ;;
  load) drill_load ;;
  failover) drill_failover ;;
  all) drill_pods; drill_load; drill_failover ;;
  *) die "unknown drill ${what}: pods, load, failover or all" ;;
esac
