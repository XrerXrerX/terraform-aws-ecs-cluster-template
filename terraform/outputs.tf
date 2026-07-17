output "alb_dns_name" {
  description = "ALB DNS name (point DNS here if not using the managed Route53 records)."
  value       = aws_lb.main.dns_name
}

output "route53_name_servers" {
  description = "Set these as your domain's nameservers at the registrar (if the zone was created here)."
  value       = var.create_route53_zone ? aws_route53_zone.main[0].name_servers : []
}

output "ecr_repository_urls" {
  description = "Push images here (CI/CD)."
  value       = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "ecs_service_names" {
  value = {
    frontend      = module.frontend.service_name
    backend       = module.backend.service_name
    backend_queue = module.backend_queue.service_name
    ai_grading    = module.ai_grading.service_name
    ai_interview  = module.ai_interview.service_name
  }
}

output "rds_endpoint" {
  value = aws_db_instance.main.address
}

output "rds_master_username" {
  value = var.rds_master_username
}

output "sqs_queue_url" {
  value = aws_sqs_queue.main.url
}

output "s3_buckets" {
  value = {
    uploads         = aws_s3_bucket.uploads.id
    interview_media = aws_s3_bucket.interview_media.id
    alb_logs        = aws_s3_bucket.alb_logs.id
  }
}

output "sns_alert_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "service_urls" {
  value = {
    frontend         = "https://${local.fqdn.frontend}"
    backend          = "https://${local.fqdn.backend}"
    ai_interview     = "https://${local.fqdn.ai_interview}"
    ai_interview_api = "https://${local.fqdn.ai_interview_api}"
    ai_grading       = "https://${local.fqdn.ai_grading}"
  }
}
