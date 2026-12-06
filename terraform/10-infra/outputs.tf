output "environment" {
  value = var.environment
}

output "vpc_id" {
  value = local.vpc_id
}

output "rds_endpoint" {
  description = "Hostname of the PostgreSQL instance (unchanged after a Multi-AZ failover)."
  value       = aws_db_instance.postgres.address
}

output "rds_port" {
  value = aws_db_instance.postgres.port
}

output "rds_db_name" {
  value = aws_db_instance.postgres.db_name
}

output "rds_identifier" {
  value = aws_db_instance.postgres.identifier
}

output "rds_multi_az" {
  value = aws_db_instance.postgres.multi_az
}

output "rds_master_secret_arn" {
  description = "Secrets Manager secret managed by RDS (username / password)."
  value       = aws_db_instance.postgres.master_user_secret[0].secret_arn
}

output "rds_subnet_group" {
  value = aws_db_subnet_group.this.name
}

output "rds_security_group_id" {
  value = aws_security_group.rds.id
}

output "rds_parameter_group" {
  value = aws_db_parameter_group.this.name
}

output "app_bucket_name" {
  value = aws_s3_bucket.app.bucket
}

output "app_bucket_arn" {
  value = aws_s3_bucket.app.arn
}

output "queue_url" {
  value = aws_sqs_queue.conversions.url
}

output "queue_arn" {
  value = aws_sqs_queue.conversions.arn
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.url
}

output "dlq_arn" {
  value = aws_sqs_queue.dlq.arn
}

output "queue_visibility_timeout" {
  value = var.queue_visibility_timeout
}

output "queue_max_receives" {
  value = var.queue_max_receives
}

output "bastion_instance_id" {
  value = var.enable_bastion ? aws_instance.bastion[0].id : null
}
