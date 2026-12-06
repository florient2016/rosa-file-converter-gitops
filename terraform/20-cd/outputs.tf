output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "ecr_repository_name" {
  value = aws_ecr_repository.app.name
}

output "ecr_registry" {
  value = split("/", aws_ecr_repository.app.repository_url)[0]
}

output "web_role_arn" {
  value = aws_iam_role.web.arn
}

output "worker_role_arn" {
  value = aws_iam_role.worker.arn
}

output "grafana_role_arn" {
  value = aws_iam_role.grafana.arn
}

output "pipeline_role_arn" {
  value = var.ci_enabled ? aws_iam_role.pipeline[0].arn : ""
}

output "app_namespace" {
  value = local.app_namespace
}

output "monitoring_namespace" {
  value = local.monitoring_namespace
}

output "cicd_namespace" {
  value = local.cicd_namespace
}
