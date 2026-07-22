# ---------------------------------------------------------------------------
# Global / project variables
# ---------------------------------------------------------------------------
variable "project" {
  type        = string
  default     = "your-project-name"
  description = "Project name, used as a prefix for most resources."
}

variable "environment" {
  type        = string
  default     = "prod"
  description = "Deployment environment name."
}

variable "aws_region" {
  type        = string
  default     = "ap-southeast-1"
  description = "AWS region. Matches the region baked into the app configs."
}

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------
variable "vpc_cidr" {
  type        = string
  default     = "10.20.0.0/16"
  description = "CIDR block for the VPC."
}

variable "az_count" {
  type        = number
  default     = 2
  description = "Number of Availability Zones to spread subnets across."
}

variable "single_nat_gateway" {
  type        = bool
  default     = true
  description = "Balanced default: one shared NAT gateway. Set false for one NAT per AZ (max HA)."
}

# ---------------------------------------------------------------------------
# DNS / TLS
# ---------------------------------------------------------------------------
variable "root_domain" {
  type        = string
  default     = "your-email.com"
  description = "Root domain. Subdomains for each service are derived from this."
}

variable "create_route53_zone" {
  type        = bool
  default     = true
  description = "Create the Route53 hosted zone (point your registrar NS records at it afterwards)."
}

variable "subdomains" {
  type = object({
    frontend         = string # SPA
    backend          = string # Laravel API
    ai_interview     = string # Next.js web
    ai_interview_api = string # Express API
    ai_grading       = string # FastAPI
  })
  default = {
    frontend         = "" # empty => apex (root_domain)
    backend          = "api"
    ai_interview     = "interview"
    ai_interview_api = "api.interview"
    ai_grading       = "grading"
  }
  description = "Subdomain labels (relative to root_domain) per service."
}

# ---------------------------------------------------------------------------
# EC2 / ECS cluster capacity
# ---------------------------------------------------------------------------
variable "instance_type" {
  type        = string
  default     = "t3.medium"
  description = "EC2 instance type for ECS container instances."
}

variable "asg_min_size" {
  type        = number
  default     = 2
  description = "Minimum number of EC2 container instances."
}

variable "asg_max_size" {
  type        = number
  default     = 5
  description = "Maximum number of EC2 container instances (headroom for rolling deploys + scale-out)."
}

variable "asg_desired_capacity" {
  type        = number
  default     = 2
  description = "Initial desired EC2 container instances (Capacity Provider managed scaling adjusts this)."
}

variable "capacity_provider_target" {
  type        = number
  default     = 100
  description = "Target capacity utilization (%) for ECS managed scaling of the ASG. 100 = pack tightly."
}

# ---------------------------------------------------------------------------
# RDS PostgreSQL
# ---------------------------------------------------------------------------
variable "rds_engine_version" {
  type        = string
  default     = "16.9"
  description = "PostgreSQL engine version (must be available in the region; 16.4 was deprecated)."
}

variable "rds_instance_class" {
  type        = string
  default     = "db.t3.medium"
  description = "RDS instance class."
}

variable "rds_allocated_storage" {
  type        = number
  default     = 50
  description = "Initial storage (GiB)."
}

variable "rds_max_allocated_storage" {
  type        = number
  default     = 200
  description = "Storage autoscaling ceiling (GiB)."
}

variable "rds_multi_az" {
  type        = bool
  default     = false
  description = "Multi-AZ deployment. Default false = single-AZ (lower cost, no auto-failover). Set true for HA."
}

variable "rds_deletion_protection" {
  type        = bool
  default     = true
  description = "Protect the DB from accidental deletion."
}

variable "rds_backup_retention_days" {
  type        = number
  default     = 14
  description = "Automated backup retention (PITR window), in days. RDS max 35."
}

# ---- AWS Backup (GFS) for long-term archival, independent of PITR ----
variable "enable_aws_backup" {
  type        = bool
  default     = true
  description = "Create an AWS Backup GFS plan for the RDS instance."
}

variable "backup_gfs_daily_days" {
  type        = number
  default     = 30
  description = "GFS daily backup retention (days)."
}

variable "backup_gfs_weekly_days" {
  type        = number
  default     = 84
  description = "GFS weekly backup retention (days). 84 = 12 weeks."
}

variable "backup_gfs_monthly_days" {
  type        = number
  default     = 365
  description = "GFS monthly backup retention (days). 365 = 12 months."
}

variable "rds_master_username" {
  type        = string
  default     = "rhadmin"
  description = "Master username for the RDS instance."
}

variable "databases" {
  type        = list(string)
  default     = ["your-project-name", "ai_grading", "ai_interview"]
  description = "Databases to create on the single RDS instance (via init script)."
}

# ---------------------------------------------------------------------------
# Payments
# ---------------------------------------------------------------------------
variable "paypal_mode" {
  type        = string
  default     = "live"
  description = "PayPal environment: 'live' or 'sandbox'. Drives PAYPAL_MODE / api_base_url."
  validation {
    condition     = contains(["live", "sandbox"], var.paypal_mode)
    error_message = "paypal_mode must be 'live' or 'sandbox'."
  }
}

variable "paypal_currency" {
  type        = string
  default     = "USD"
  description = "Default PayPal currency (PAYPAL_CURRENCY). Not read by current code; wired for forward-compat."
}

# ---------------------------------------------------------------------------
# Alerting
# ---------------------------------------------------------------------------
variable "alert_emails" {
  type        = list(string)
  default     = ["kiki-devops@your-space-.com"]
  description = "Email addresses subscribed to the ops SNS alert topic."
}

# ---------------------------------------------------------------------------
# Container image tags (set by CI/CD; default to a stable tag)
# ---------------------------------------------------------------------------
variable "image_tag" {
  type        = string
  default     = "production-latest"
  description = "Default image tag pulled for all services unless overridden per service."
}

variable "service_image_tags" {
  type = object({
    frontend     = string
    backend      = string
    ai_grading   = string
    ai_interview = string
  })
  default = {
    frontend     = ""
    backend      = ""
    ai_grading   = ""
    ai_interview = ""
  }
  description = "Per-service image tag overrides. Empty string falls back to image_tag."
}

# ---------------------------------------------------------------------------
# Application secrets (SecureString SSM params; values set out-of-band).
# Defaults are placeholders — real values are set in SSM/Secrets Manager
# after apply (see README). lifecycle ignore_changes keeps manual updates.
# ---------------------------------------------------------------------------
variable "app_secrets" {
  type        = map(string)
  sensitive   = true
  description = "Map of secret name => value. Leave as placeholders and set real values in SSM after apply."
  default = {
    # Laravel backend
    APP_KEY               = "base64:CHANGEME_generate_with_php_artisan_key_generate"
    JWT_SECRET            = "CHANGEME"
    STRIPE_SECRET_KEY     = "CHANGEME"
    STRIPE_WEBHOOK_SECRET = "CHANGEME"
    PAYPAL_CLIENT_SECRET  = "CHANGEME"
    PAYPAL_CLIENT_ID      = "CHANGEME"
    PAYPAL_WEBHOOK_ID     = "CHANGEME"
    CRON_SECRET           = "CHANGEME"
    # Email: MAIL_MAILER=ses uses the ECS task role — no SMTP username/password needed.
    AI_INTERVIEW_API_KEY         = "CHANGEME"
    AI_INTERVIEW_INTERNAL_SECRET = "CHANGEME"
    # ai-grading
    OPENAI_API_KEY = "CHANGEME"
    # ai-interview (S3 uses the ECS task IAM role — no static S3 keys needed)
    INTERVIEW_SESSION_CREATE_API_KEY = "CHANGEME"
  }
}
