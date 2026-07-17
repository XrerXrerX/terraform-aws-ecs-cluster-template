# ---------------------------------------------------------------------------
# Application Load Balancer + target groups (instance target type, because
# tasks use bridge networking with dynamic host ports) + host-based routing.
# ---------------------------------------------------------------------------
resource "aws_lb" "main" {
  name               = "${local.name_prefix}-alb"
  load_balancer_type = "application"
  internal           = false
  security_groups    = [aws_security_group.alb.id]
  subnets            = aws_subnet.public[*].id

  idle_timeout               = 300 # long grading requests + websockets
  enable_deletion_protection = var.rds_deletion_protection
  drop_invalid_header_fields = true

  access_logs {
    bucket  = aws_s3_bucket.alb_logs.id
    prefix  = "alb"
    enabled = true
  }

  tags = { Name = "${local.name_prefix}-alb" }
}

# ------------------------------ Target groups -------------------------------
resource "aws_lb_target_group" "frontend" {
  name                 = "${local.name_prefix}-fe"
  port                 = 80
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  target_type          = "instance"
  deregistration_delay = 30

  health_check {
    path                = "/"
    matcher             = "200-399"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    port                = "traffic-port"
  }
  tags = { Name = "${local.name_prefix}-fe-tg" }
}

resource "aws_lb_target_group" "backend" {
  name                 = "${local.name_prefix}-be"
  port                 = 8000
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  target_type          = "instance"
  deregistration_delay = 30

  health_check {
    path                = "/up"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    port                = "traffic-port"
  }
  tags = { Name = "${local.name_prefix}-be-tg" }
}

resource "aws_lb_target_group" "ai_grading" {
  name                 = "${local.name_prefix}-grading"
  port                 = 8001
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  target_type          = "instance"
  deregistration_delay = 30

  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    port                = "traffic-port"
  }
  tags = { Name = "${local.name_prefix}-grading-tg" }
}

resource "aws_lb_target_group" "ai_interview_web" {
  name                 = "${local.name_prefix}-iv-web"
  port                 = 3000
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  target_type          = "instance"
  deregistration_delay = 30

  health_check {
    path                = "/"
    matcher             = "200-399"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    port                = "traffic-port"
  }
  tags = { Name = "${local.name_prefix}-iv-web-tg" }
}

resource "aws_lb_target_group" "ai_interview_api" {
  name                 = "${local.name_prefix}-iv-api"
  port                 = 4000
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  target_type          = "instance"
  deregistration_delay = 30

  # Socket.io: enable stickiness so polling transport lands on same task.
  stickiness {
    type            = "lb_cookie"
    cookie_duration = 3600
    enabled         = true
  }

  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 30
    timeout             = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
    port                = "traffic-port"
  }
  tags = { Name = "${local.name_prefix}-iv-api-tg" }
}

# ------------------------------ Listeners -----------------------------------
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.main.certificate_arn

  # Default: send apex/unmatched traffic to the frontend SPA.
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.frontend.arn
  }
}

# ------------------------------ Routing rules -------------------------------
resource "aws_lb_listener_rule" "frontend" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 10
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.frontend.arn
  }
  condition {
    host_header {
      values = [local.fqdn.frontend, local.fqdn.frontend_www]
    }
  }
}

resource "aws_lb_listener_rule" "backend" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 20
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend.arn
  }
  condition {
    host_header { values = [local.fqdn.backend] }
  }
}

# api.interview.* is more specific than interview.* -> higher priority (lower number).
resource "aws_lb_listener_rule" "ai_interview_api" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 30
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ai_interview_api.arn
  }
  condition {
    host_header { values = [local.fqdn.ai_interview_api] }
  }
}

resource "aws_lb_listener_rule" "ai_interview_web" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 40
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ai_interview_web.arn
  }
  condition {
    host_header { values = [local.fqdn.ai_interview] }
  }
}

resource "aws_lb_listener_rule" "ai_grading" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 50
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ai_grading.arn
  }
  condition {
    host_header { values = [local.fqdn.ai_grading] }
  }
}
