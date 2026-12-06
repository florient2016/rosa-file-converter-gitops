#!/usr/bin/env bash
# Data tier of one environment: RDS PostgreSQL (Multi-AZ in prod), S3 bucket,
# SQS queue + dead letter queue, database subnets, SSM bastion.
# Usage: 20-infra.sh <dev|uat|prod> [plan]
source "$(dirname "$0")/lib.sh"
load_env "${1:-}"
action="${2:-apply}"
write_common_tfvars
discover_cluster

mapfile -t priv < <(private_subnets)
[[ ${#priv[@]} -ge 1 ]] || die "no private subnet found for the cluster"
log "Cluster private subnets: ${priv[*]}"

# Database subnets: each environment gets its own two /24. The subnets of
# this environment are not counted as "used", so a re-run keeps the same CIDRs.
vpc_id="$(aws ec2 describe-subnets --subnet-ids "${priv[0]}" --query 'Subnets[0].VpcId' --output text)"
vpc_cidrs="$(aws ec2 describe-vpcs --vpc-ids "${vpc_id}" \
  --query 'Vpcs[0].CidrBlockAssociationSet[?CidrBlockState.State==`associated`].CidrBlock' --output json)"
used_cidrs="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${vpc_id}" \
  --query "Subnets[?!(Tags[?Key=='Environment' && Value=='${ENVIRONMENT}'] && Tags[?Key=='Application' && Value=='${APP_NAME}'] && Tags[?Key=='Tier' && Value=='data'])].CidrBlock" --output json)"
db_cidrs="$(python3 "${REPO_ROOT}/scripts/pick-db-cidrs.py" "${DB_SUBNET_CIDRS}" "${vpc_cidrs}" "${used_cidrs}")" \
  || die "cannot find free CIDRs for the database subnets in ${vpc_id} (${vpc_cidrs})"
log "VPC ${vpc_id} -> ${ENVIRONMENT} DB subnets ${db_cidrs}"

jq -n --arg cluster "${CLUSTER_NAME}" --argjson cidrs "${db_cidrs}" \
  --argjson subnets "$(printf '%s\n' "${priv[@]}" | jq -R . | jq -s .)" \
  --arg class "${DB_INSTANCE_CLASS:-db.t4g.micro}" \
  --argjson multi_az "${DB_MULTI_AZ:-false}" \
  --argjson backups "${DB_BACKUP_RETENTION_DAYS:-1}" \
  --argjson protect "${DB_DELETION_PROTECTION:-false}" \
  --argjson final "${DB_FINAL_SNAPSHOT:-false}" \
  --argjson s3_force "${S3_FORCE_DESTROY:-true}" \
  --argjson retention "${FILES_RETENTION_DAYS:-7}" \
  --argjson bastion "${ENABLE_BASTION:-true}" \
  '{cluster_name:$cluster, cluster_private_subnet_ids:$subnets, db_subnet_cidrs:$cidrs,
    db_instance_class:$class, db_multi_az:$multi_az, db_backup_retention_days:$backups,
    db_deletion_protection:$protect, db_final_snapshot:$final, s3_force_destroy:$s3_force,
    files_retention_days:$retention, enable_bastion:$bastion}' \
  > "${GEN_DIR}/infra.tfvars.json"

tf_init 10-infra
args=(-input=false -var-file="${GEN_DIR}/common.tfvars.json" -var-file="${GEN_DIR}/infra.tfvars.json")
if [[ "${action}" == "plan" ]]; then
  terraform -chdir="${TF_DIR}/10-infra" plan "${args[@]}"
  exit 0
fi
log "Applying ${ENVIRONMENT}/10-infra (RDS takes about 10 minutes, 15 to 20 in Multi-AZ)"
terraform -chdir="${TF_DIR}/10-infra" apply -auto-approve "${args[@]}"
tf_output_json 10-infra > "${GEN_DIR}/infra-outputs.json"
ok "RDS ${ENVIRONMENT}: $(jq -r .rds_endpoint.value "${GEN_DIR}/infra-outputs.json") (Multi-AZ: $(jq -r .rds_multi_az.value "${GEN_DIR}/infra-outputs.json"))"
ok "SQS: $(jq -r .queue_url.value "${GEN_DIR}/infra-outputs.json")"
