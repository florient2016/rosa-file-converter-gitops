#!/usr/bin/env bash
# Lists the AWS resources of ONE environment that REALLY still exist
# (tags Environment=<env> and Application=file-converter, plus names "<env>-...").
# The tagging API keeps deleted resources indexed for a while, so every ARN is
# checked against its service before being reported.
#   check-leftovers.sh <env>          report, exit 1 if something real is left
#   check-leftovers.sh <env> --clean  also delete orphan EBS volumes and retained RDS automated backups
source "$(dirname "$0")/lib.sh"
load_env "${1:-}"
clean=false
[[ "${2:-}" == "--clean" ]] && clean=true

exists() {
  local arn="$1" svc type
  svc="$(cut -d: -f3 <<<"${arn}")"
  type="$(cut -d: -f6- <<<"${arn}")"
  case "${svc}:${type}" in
    ec2:instance/*)
      [[ "$(aws ec2 describe-instances --instance-ids "${type#instance/}" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null)" =~ ^(pending|running|stopping|stopped|shutting-down)$ ]] ;;
    ec2:volume/*) aws ec2 describe-volumes --volume-ids "${type#volume/}" >/dev/null 2>&1 ;;
    ec2:security-group-rule/*) aws ec2 describe-security-group-rules --security-group-rule-ids "${type#security-group-rule/}" >/dev/null 2>&1 ;;
    ec2:security-group/*) aws ec2 describe-security-groups --group-ids "${type#security-group/}" >/dev/null 2>&1 ;;
    ec2:subnet/*) aws ec2 describe-subnets --subnet-ids "${type#subnet/}" >/dev/null 2>&1 ;;
    ec2:route-table/*) aws ec2 describe-route-tables --route-table-ids "${type#route-table/}" >/dev/null 2>&1 ;;
    rds:snapshot:*) aws rds describe-db-snapshots --db-snapshot-identifier "${type#snapshot:}" >/dev/null 2>&1 ;;
    rds:db:*) aws rds describe-db-instances --db-instance-identifier "${type#db:}" >/dev/null 2>&1 ;;
    s3:*) aws s3api head-bucket --bucket "${arn##*:}" >/dev/null 2>&1 ;;
    ecr:repository/*) aws ecr describe-repositories --repository-names "${type#repository/}" >/dev/null 2>&1 ;;
    sqs:*) aws sqs get-queue-url --queue-name "${arn##*:}" >/dev/null 2>&1 ;;
    *) return 0 ;;
  esac
}

log "Resources of ${APP_NAME} / ${ENVIRONMENT} in ${AWS_REGION}"
real=() stale=0
while read -r arn stack; do
  [[ -z "${arn}" ]] && continue
  if exists "${arn}"; then real+=("${arn} ${stack}"); else stale=$((stale + 1)); fi
done < <(aws resourcegroupstaggingapi get-resources \
           --tag-filters "Key=Environment,Values=${ENVIRONMENT}" "Key=Application,Values=${APP_NAME}" \
           --query 'ResourceTagMappingList[].[ResourceARN, Tags[?Key==`Stack`].Value | [0]]' --output text)
[[ ${stale} -gt 0 ]] && ok "${stale} ARN(s) only left in the tagging index (already deleted)"

if ${clean}; then
  for vol in $(aws ec2 describe-volumes --filters "Name=tag:Environment,Values=${ENVIRONMENT}" \
                 "Name=tag:Application,Values=${APP_NAME}" "Name=status,Values=available" --query 'Volumes[].VolumeId' --output text); do
    log "Deleting orphan EBS volume ${vol}"; aws ec2 delete-volume --volume-id "${vol}"
  done
fi

backups="$(aws rds describe-db-instance-automated-backups \
  --query "DBInstanceAutomatedBackups[?starts_with(DBInstanceIdentifier, '${ENVIRONMENT}-infra-')].[DbiResourceId, DBInstanceIdentifier]" --output text)"
if [[ -n "${backups}" && "${backups}" != "None" ]]; then
  if ${clean} && [[ "${ENVIRONMENT}" != "prod" ]]; then
    while read -r rid name; do
      log "Deleting retained automated backups of ${name}"
      aws rds delete-db-instance-automated-backup --dbi-resource-id "${rid}" >/dev/null
    done <<<"${backups}"
  else
    real+=("retained RDS automated backups: ${backups//$'\n'/, }")
  fi
fi

roles="$(aws iam list-roles --query "Roles[?starts_with(RoleName, '${ENVIRONMENT}-cd-') || starts_with(RoleName, '${ENVIRONMENT}-edge-') || starts_with(RoleName, '${ENVIRONMENT}-infra-')].Arn" --output text)"
[[ -n "${roles}" && "${roles}" != "None" ]] && for r in ${roles}; do real+=("IAM role ${r}"); done

if [[ ${#real[@]} -eq 0 ]]; then
  ok "nothing left for ${ENVIRONMENT}"
  exit 0
fi
printf '%s\n' "${real[@]}"
warn "${#real[@]} resource(s) of ${ENVIRONMENT} still exist (a prod final snapshot is expected; re-run in a few minutes if a deletion is in progress)"
exit 1
