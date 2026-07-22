# ---------------------------------------------------------------------------
# ECS services (1 container per service). All use the ec2 capacity provider.
# Service-layer autoscaling: min 1 / max 2 (per your requirement).
# ---------------------------------------------------------------------------
locals {
  image = {
    frontend     = "${aws_ecr_repository.this["frontend"].repository_url}:${local.tags.frontend}"
    backend      = "${aws_ecr_repository.this["backend"].repository_url}:${local.tags.backend}"
    ai_grading   = "${aws_ecr_repository.this["ai_grading"].repository_url}:${local.tags.ai_grading}"
    ai_interview = "${aws_ecr_repository.this["ai_interview"].repository_url}:${local.tags.ai_interview}"
  }

  # ---- Backend (Laravel) shared config: web + queue worker use the same ----
  backend_env = {
    APP_NAME                           = "your-project-name"
    APP_ENV                            = "production"
    APP_DEBUG                          = "false"
    APP_URL                            = "https://${local.fqdn.backend}"
    FRONTEND_URL                       = "https://${local.fqdn.frontend}"
    FRONTEND_VERIFICATION_REGISTRATION = "https://${local.fqdn.frontend}"
    LOG_CHANNEL                        = "stderr"
    LOG_LEVEL                          = "info"

    # Browser origins allowed to call the API (comma-separated, no trailing slash).
    CORS_ALLOWED_ORIGINS = "https://${local.fqdn.frontend},https://${local.fqdn.frontend_www},https://${local.fqdn.ai_interview}"

    DB_CONNECTION = "pgsql"
    DB_HOST       = aws_db_instance.main.address
    DB_PORT       = "5432"
    DB_DATABASE   = "your-project-name"
    DB_USERNAME   = var.rds_master_username
    DB_SSLMODE    = "require"

    SESSION_DRIVER       = "database"
    SESSION_DOMAIN       = ".${var.root_domain}"
    CACHE_STORE          = "database"
    BROADCAST_CONNECTION = "log"

    QUEUE_CONNECTION    = "sqs"
    SQS_PREFIX          = "https://sqs.${var.aws_region}.amazonaws.com/${local.account_id}"
    SQS_QUEUE           = aws_sqs_queue.main.name
    QUEUE_FAILED_DRIVER = "database-uuids"

    FILESYSTEM_DISK             = "s3"
    FILESYSTEM_UPLOADS_DISK     = "s3"
    AWS_BUCKET                  = aws_s3_bucket.uploads.id
    AWS_DEFAULT_REGION          = var.aws_region
    AWS_USE_PATH_STYLE_ENDPOINT = "false"

    # SES via the ECS task role (ses:SendEmail) — no SMTP username/password.
    # services.ses reads AWS_DEFAULT_REGION; empty key/secret => SDK uses task role.
    MAIL_MAILER       = "ses"
    MAIL_FROM_ADDRESS = "no-reply@${var.root_domain}"
    MAIL_FROM_NAME    = "your-project-name"

    # PayPal (live). CLIENT_ID/SECRET/WEBHOOK_ID come from secrets below.
    PAYPAL_MODE     = var.paypal_mode
    PAYPAL_CURRENCY = var.paypal_currency

    AI_GRADING_ENABLED         = "true"
    AI_GRADING_BASE_URL        = "https://${local.fqdn.ai_grading}"
    AI_INTERVIEW_ENABLED       = "true"
    AI_INTERVIEW_BASE_URL      = "https://${local.fqdn.ai_interview_api}"
    AI_INTERVIEW_JOIN_URL_BASE = "https://${local.fqdn.ai_interview}"
  }

  backend_secrets = {
    APP_KEY                      = local.secret_arns["APP_KEY"]
    JWT_SECRET                   = local.secret_arns["JWT_SECRET"]
    DB_PASSWORD                  = local.secret_arns["DB_PASSWORD"]
    STRIPE_SECRET_KEY            = local.secret_arns["STRIPE_SECRET_KEY"]
    STRIPE_WEBHOOK_SECRET        = local.secret_arns["STRIPE_WEBHOOK_SECRET"]
    PAYPAL_CLIENT_SECRET         = local.secret_arns["PAYPAL_CLIENT_SECRET"]
    PAYPAL_CLIENT_ID             = local.secret_arns["PAYPAL_CLIENT_ID"]
    PAYPAL_WEBHOOK_ID            = local.secret_arns["PAYPAL_WEBHOOK_ID"]
    CRON_SECRET                  = local.secret_arns["CRON_SECRET"]
    AI_INTERVIEW_API_KEY         = local.secret_arns["AI_INTERVIEW_API_KEY"]
    AI_INTERVIEW_INTERNAL_SECRET = local.secret_arns["AI_INTERVIEW_INTERNAL_SECRET"]
  }
}

# ------------------------------ Frontend -----------------------------------
module "frontend" {
  source                 = "./modules/ecs-service"
  name                   = "${local.name_prefix}-frontend"
  cluster_id             = aws_ecs_cluster.main.id
  cluster_name           = aws_ecs_cluster.main.name
  region                 = var.aws_region
  capacity_provider_name = aws_ecs_capacity_provider.ec2.name

  image              = local.image.frontend
  cpu                = 256
  memory             = 512
  memory_reservation = 256
  port_mappings      = [80]

  load_balancers = [{ target_group_arn = aws_lb_target_group.frontend.arn, container_port = 80 }]

  task_role_arn      = aws_iam_role.task["frontend"].arn
  execution_role_arn = aws_iam_role.task_execution.arn
  log_group          = aws_cloudwatch_log_group.ecs.name

  desired_count = 1
  min_capacity  = 1
  max_capacity  = 2

  tags = { Service = "frontend" }

  depends_on = [aws_ecs_cluster_capacity_providers.main]
}

# ------------------------------ Backend web --------------------------------
module "backend" {
  source                 = "./modules/ecs-service"
  name                   = "${local.name_prefix}-backend"
  cluster_id             = aws_ecs_cluster.main.id
  cluster_name           = aws_ecs_cluster.main.name
  region                 = var.aws_region
  capacity_provider_name = aws_ecs_capacity_provider.ec2.name

  image              = local.image.backend
  cpu                = 512
  memory             = 1024
  memory_reservation = 768
  port_mappings      = [8000]

  load_balancers = [{ target_group_arn = aws_lb_target_group.backend.arn, container_port = 8000 }]

  environment = local.backend_env
  secrets     = local.backend_secrets

  task_role_arn             = aws_iam_role.task["backend"].arn
  execution_role_arn        = aws_iam_role.task_execution.arn
  log_group                 = aws_cloudwatch_log_group.ecs.name
  health_check_grace_period = 180 # entrypoint runs migrations + config cache

  desired_count = 1
  min_capacity  = 1
  max_capacity  = 2

  tags = { Service = "backend" }

  depends_on = [aws_db_instance.main, aws_ecs_cluster_capacity_providers.main]
}

# ------------------------------ Backend queue worker -----------------------
module "backend_queue" {
  source                 = "./modules/ecs-service"
  name                   = "${local.name_prefix}-backend-queue"
  cluster_id             = aws_ecs_cluster.main.id
  cluster_name           = aws_ecs_cluster.main.name
  region                 = var.aws_region
  capacity_provider_name = aws_ecs_capacity_provider.ec2.name

  image              = local.image.backend
  cpu                = 256
  memory             = 512
  memory_reservation = 384
  entry_point        = ["/usr/local/bin/queue-entrypoint.sh"]

  environment = local.backend_env
  secrets     = local.backend_secrets

  task_role_arn      = aws_iam_role.task["backend"].arn
  execution_role_arn = aws_iam_role.task_execution.arn
  log_group          = aws_cloudwatch_log_group.ecs.name

  # No load balancer (outbound SQS polling only).
  desired_count = 1
  min_capacity  = 1
  max_capacity  = 2

  tags = { Service = "backend-queue" }

  depends_on = [aws_db_instance.main, aws_ecs_cluster_capacity_providers.main]
}

# ------------------------------ AI grading (FastAPI) -----------------------
module "ai_grading" {
  source                 = "./modules/ecs-service"
  name                   = "${local.name_prefix}-ai-grading"
  cluster_id             = aws_ecs_cluster.main.id
  cluster_name           = aws_ecs_cluster.main.name
  region                 = var.aws_region
  capacity_provider_name = aws_ecs_capacity_provider.ec2.name

  image              = local.image.ai_grading
  cpu                = 512
  memory             = 1024
  memory_reservation = 768
  port_mappings      = [8001]

  load_balancers = [{ target_group_arn = aws_lb_target_group.ai_grading.arn, container_port = 8001 }]

  environment = {
    APP_ENV      = "production"
    APP_VERSION  = "1.0.0"
    LLM_PROVIDER = "openai"
    OPENAI_MODEL = "gpt-5.5"
  }
  secrets = {
    OPENAI_API_KEY = local.secret_arns["OPENAI_API_KEY"]
    DATABASE_URL   = local.secret_arns["AI_GRADING_DATABASE_URL"]
  }

  task_role_arn             = aws_iam_role.task["ai_grading"].arn
  execution_role_arn        = aws_iam_role.task_execution.arn
  log_group                 = aws_cloudwatch_log_group.ecs.name
  health_check_grace_period = 120

  desired_count = 1
  min_capacity  = 1
  max_capacity  = 2

  tags = { Service = "ai-grading" }

  depends_on = [aws_db_instance.main, aws_ecs_cluster_capacity_providers.main]
}

# ------------------------------ AI interview (combined web+api) ------------
module "ai_interview" {
  source                 = "./modules/ecs-service"
  name                   = "${local.name_prefix}-ai-interview"
  cluster_id             = aws_ecs_cluster.main.id
  cluster_name           = aws_ecs_cluster.main.name
  region                 = var.aws_region
  capacity_provider_name = aws_ecs_capacity_provider.ec2.name

  image              = local.image.ai_interview
  cpu                = 512
  memory             = 1024
  memory_reservation = 768
  port_mappings      = [3000, 4000]

  load_balancers = [
    { target_group_arn = aws_lb_target_group.ai_interview_web.arn, container_port = 3000 },
    { target_group_arn = aws_lb_target_group.ai_interview_api.arn, container_port = 4000 },
  ]

  environment = {
    NODE_ENV              = "production"
    CORS_ORIGIN           = "https://${local.fqdn.ai_interview},https://${local.fqdn.frontend}"
    your-project-name_BACKEND_URL = "https://${local.fqdn.backend}"
    API_INTERNAL_URL      = "http://127.0.0.1:4000"
    DATABASE_SSL          = "true"

    # Native AWS S3 — no custom endpoint, no static keys. Auth is via the ECS
    # task IAM role (aws_iam_role.task["ai_interview"], which has S3 access to
    # this bucket). Virtual-hosted addressing (path style off).
    S3_BUCKET                  = aws_s3_bucket.interview_media.id
    AWS_REGION                 = var.aws_region
    S3_USE_PATH_STYLE_ENDPOINT = "false"
  }
  secrets = {
    DATABASE_URL                     = local.secret_arns["AI_INTERVIEW_DATABASE_URL"]
    INTERVIEW_SESSION_CREATE_API_KEY = local.secret_arns["INTERVIEW_SESSION_CREATE_API_KEY"]
    AI_INTERVIEW_INTERNAL_SECRET     = local.secret_arns["AI_INTERVIEW_INTERNAL_SECRET"]
  }

  task_role_arn             = aws_iam_role.task["ai_interview"].arn
  execution_role_arn        = aws_iam_role.task_execution.arn
  log_group                 = aws_cloudwatch_log_group.ecs.name
  health_check_grace_period = 150

  desired_count = 1
  min_capacity  = 1
  max_capacity  = 2

  tags = { Service = "ai-interview" }

  depends_on = [aws_db_instance.main, aws_ecs_cluster_capacity_providers.main]
}
