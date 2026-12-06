output "app_hostname" {
  value = aws_route53_record.app.fqdn
}

output "hosted_zone_id" {
  value = data.aws_route53_zone.public.zone_id
}

output "cert_manager_role_arn" {
  value = aws_iam_role.cert_manager.arn
}
