output "service_name" {
  value = aws_ecs_service.this.name
}

output "service_arn" {
  value = aws_ecs_service.this.id
}

output "task_definition_arn" {
  value = aws_ecs_task_definition.this.arn
}

output "scalable_target_resource_id" {
  value = aws_appautoscaling_target.this.resource_id
}

output "scalable_dimension" {
  value = aws_appautoscaling_target.this.scalable_dimension
}

output "service_namespace" {
  value = aws_appautoscaling_target.this.service_namespace
}
