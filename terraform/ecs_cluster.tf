# ---------------------------------------------------------------------------
# ECS cluster on EC2 (t3.medium) with an Auto Scaling Group and a Capacity
# Provider. Two autoscaling layers:
#   1. INSTANCE layer  -> Capacity Provider managed scaling drives ASG desired
#                         between asg_min_size and asg_max_size.
#   2. SERVICE layer   -> per-service Application Auto Scaling (see modules).
#
# Managed termination protection is DISABLED on purpose: instance draining on
# scale-in is handled by our Lambda + ASG lifecycle hook (see lambda_scaling.tf)
# so scale-down never gets stuck with tasks in PENDING.
# ---------------------------------------------------------------------------
resource "aws_ecs_cluster" "main" {
  name = "${local.name_prefix}-cluster"

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = { Name = "${local.name_prefix}-cluster" }
}

# Latest ECS-optimized Amazon Linux 2023 AMI.
data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id"
}

resource "aws_launch_template" "ecs" {
  name_prefix   = "${local.name_prefix}-ecs-"
  image_id      = data.aws_ssm_parameter.ecs_ami.value
  instance_type = var.instance_type

  iam_instance_profile {
    arn = aws_iam_instance_profile.ecs_instance.arn
  }

  vpc_security_group_ids = [aws_security_group.ecs_instances.id]

  monitoring { enabled = true }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 2          # allow container -> IMDS if ever needed
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 40
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  user_data = base64encode(<<-EOF
    #!/bin/bash
    echo "ECS_CLUSTER=${aws_ecs_cluster.main.name}" >> /etc/ecs/ecs.config
    echo "ECS_ENABLE_CONTAINER_METADATA=true" >> /etc/ecs/ecs.config
    echo "ECS_CONTAINER_STOP_TIMEOUT=120s" >> /etc/ecs/ecs.config
    # 'default' = always attempt to pull, fall back to cache. Required for mutable
    # tags like :production-latest (prefer-cached would keep stale images).
    echo "ECS_IMAGE_PULL_BEHAVIOR=default" >> /etc/ecs/ecs.config
  EOF
  )

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name             = "${local.name_prefix}-ecs-instance"
      AmazonECSManaged = "true"
    }
  }

  lifecycle { create_before_destroy = true }
}

resource "aws_autoscaling_group" "ecs" {
  name                  = "${local.name_prefix}-ecs-asg"
  vpc_zone_identifier   = aws_subnet.private[*].id
  min_size              = var.asg_min_size
  max_size              = var.asg_max_size
  desired_capacity      = var.asg_desired_capacity
  protect_from_scale_in = false # Lambda + lifecycle hook handles draining

  health_check_type         = "EC2"
  health_check_grace_period = 120
  default_cooldown          = 60

  launch_template {
    id      = aws_launch_template.ecs.id
    version = "$Latest"
  }

  # Required for Capacity Provider managed scaling to discover the group.
  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  tag {
    key                 = "Name"
    value               = "${local.name_prefix}-ecs-instance"
    propagate_at_launch = true
  }

  # New instances must pass ELB checks slowly; instance replacement is rolling.
  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  lifecycle {
    create_before_destroy = true
    # desired_capacity is managed by the ECS capacity provider at runtime.
    ignore_changes = [desired_capacity]
  }
}

# Graceful scale-in: on terminate, hold the instance in Terminating:Wait until
# the drain Lambda has drained its ECS tasks and completes the lifecycle action.
resource "aws_autoscaling_lifecycle_hook" "drain" {
  name                   = "${local.name_prefix}-drain-hook"
  autoscaling_group_name = aws_autoscaling_group.ecs.name
  lifecycle_transition   = "autoscaling:EC2_INSTANCE_TERMINATING"
  default_result         = "CONTINUE"
  heartbeat_timeout      = 300
}

# ------------------------------ Capacity Provider --------------------------
resource "aws_ecs_capacity_provider" "ec2" {
  name = "${local.name_prefix}-ec2-cp"

  auto_scaling_group_provider {
    auto_scaling_group_arn         = aws_autoscaling_group.ecs.arn
    managed_termination_protection = "DISABLED"

    managed_scaling {
      status                    = "ENABLED"
      target_capacity           = var.capacity_provider_target
      minimum_scaling_step_size = 1
      maximum_scaling_step_size = 2
      instance_warmup_period    = 120
    }
  }

  tags = { Name = "${local.name_prefix}-ec2-cp" }
}

resource "aws_ecs_cluster_capacity_providers" "main" {
  cluster_name       = aws_ecs_cluster.main.name
  capacity_providers = [aws_ecs_capacity_provider.ec2.name]

  default_capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.ec2.name
    weight            = 1
    base              = 0
  }
}

# Shared CloudWatch log group for all services.
resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/${local.name_prefix}"
  retention_in_days = 30
  tags              = { Name = "${local.name_prefix}-logs" }
}
