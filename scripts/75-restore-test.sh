#!/usr/bin/env bash
# A backup that was never restored is only a hope. This drill:
#   1. restores the database of <env> as it was N minutes ago (point in time
#      recovery) into a NEW instance <env>-infra-postgres-restore-<time>;
#   2. measures the restore time (your RTO for this database size);
#   3. counts the conversions in the copy from the bastion (SSM, no SSH);
#   4. deletes the copy. The production database is never touched.
# Usage: 75-restore-test.sh <dev|uat|prod> [minutes-ago=10] [--keep]
source "$(dirname "$0")/lib.sh"
require aws jq
load_env "${1:-}"
minutes="${2:-10}"
keep=false; [[ "${3:-}" == "--keep" ]] && keep=true
o() { jq -r --arg k "$1" '.[$k].value' "${GEN_DIR}/infra-outputs.json"; }

src="$(o rds_identifier)"
copy="${src}-restore-$(date +%m%d%H%M)"
restore_time="$(date -u -d "-${minutes} minutes" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"${minutes}"M +%Y-%m-%dT%H:%M:%SZ)"
latest="$(aws rds describe-db-instances --db-instance-identifier "${src}" --query 'DBInstances[0].LatestRestorableTime' --output text)"
log "Restoring ${src} as of ${restore_time} (latest restorable: ${latest}) into ${copy}"

t0=${SECONDS}
aws rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier "${src}" \
  --target-db-instance-identifier "${copy}" \
  --restore-time "${restore_time}" \
  --db-instance-class "$(aws rds describe-db-instances --db-instance-identifier "${src}" --query 'DBInstances[0].DBInstanceClass' --output text)" \
  --db-subnet-group-name "$(o rds_subnet_group)" \
  --vpc-security-group-ids "$(o rds_security_group_id)" \
  --db-parameter-group-name "$(o rds_parameter_group)" \
  --no-multi-az --no-publicly-accessible --no-deletion-protection \
  --tags "Key=Environment,Value=${ENVIRONMENT}" "Key=Application,Value=${APP_NAME}" \
         "Key=Stack,Value=${ENVIRONMENT}-restore-test" "Key=Owner,Value=${OWNER}" "Key=ManagedBy,Value=script" >/dev/null
cleanup() {
  ${keep} && { warn "copy ${copy} kept (--keep): delete it yourself, it costs money"; return; }
  log "Deleting the copy ${copy}"
  aws rds delete-db-instance --db-instance-identifier "${copy}" --skip-final-snapshot --delete-automated-backups >/dev/null 2>&1 || true
}
trap cleanup EXIT
aws rds wait db-instance-available --db-instance-identifier "${copy}"
rto=$((SECONDS - t0))
ok "copy available after $((rto / 60)) min $((rto % 60)) s (restore time objective measured)"

# The copy gets its own password, managed by RDS in Secrets Manager.
aws rds modify-db-instance --db-instance-identifier "${copy}" --manage-master-user-password --apply-immediately >/dev/null
for _ in $(seq 1 30); do
  secret="$(aws rds describe-db-instances --db-instance-identifier "${copy}" --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)"
  status="$(aws rds describe-db-instances --db-instance-identifier "${copy}" --query 'DBInstances[0].MasterUserSecret.SecretStatus' --output text)"
  [[ "${status}" == "active" ]] && break
  sleep 10
done
aws rds wait db-instance-available --db-instance-identifier "${copy}"
host="$(aws rds describe-db-instances --db-instance-identifier "${copy}" --query 'DBInstances[0].Endpoint.Address' --output text)"

bastion="$(o bastion_instance_id)"
if [[ -z "${bastion}" || "${bastion}" == "null" ]]; then
  warn "no bastion (ENABLE_BASTION=false): the content of the copy is not checked"
  exit 0
fi
log "Counting the conversions in the copy, from the bastion ${bastion}"
sql="select count(*) as conversions, max(created_at) as last_conversion from conversions"
cmd="set -e; S=\$(aws secretsmanager get-secret-value --region ${AWS_REGION} --secret-id '${secret}' --query SecretString --output text); \
PGPASSWORD=\$(echo \"\$S\" | jq -r .password) psql \"host=${host} dbname=$(o rds_db_name) user=\$(echo \"\$S\" | jq -r .username) sslmode=require\" -c \"${sql}\""
cid="$(aws ssm send-command --instance-ids "${bastion}" --document-name AWS-RunShellScript \
  --parameters "$(jq -n --arg c "${cmd}" '{commands: [$c]}')" --query Command.CommandId --output text)"
aws ssm wait command-executed --command-id "${cid}" --instance-id "${bastion}" || true
aws ssm get-command-invocation --command-id "${cid}" --instance-id "${bastion}" \
  --query '[Status, StandardOutputContent, StandardErrorContent]' --output text
ok "restore drill finished: write the measured time in your runbook"
