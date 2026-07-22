# ---------------------------------------------------------------------------
# RDS PostgreSQL — single instance hosting the databases in var.databases
# (your-project-name, ai_grading, ai_interview). See scripts/create-databases.sql for
# the one-time step that creates the non-default databases.
# ---------------------------------------------------------------------------
resource "aws_db_subnet_group" "main" {
  name       = "${local.name_prefix}-db-subnets"
  subnet_ids = aws_subnet.isolated[*].id
  tags       = { Name = "${local.name_prefix}-db-subnets" }
}

resource "aws_db_parameter_group" "main" {
  name   = "${local.name_prefix}-pg16"
  family = "postgres16"

  parameter {
    name  = "log_min_duration_statement"
    value = "1000" # log queries slower than 1s
  }

  # Do NOT force SSL: the ai-grading (asyncpg) client connects without TLS.
  # Traffic stays inside the isolated private subnets. Clients that request TLS
  # (backend sslmode=require, ai-interview DATABASE_SSL=true) still get it.
  # Set to "1" once every client is TLS-configured to enforce in-transit crypto.
  parameter {
    name  = "rds.force_ssl"
    value = "0"
  }

  tags = { Name = "${local.name_prefix}-pg16" }
}

# IAM role for RDS Enhanced Monitoring.
data "aws_iam_policy_document" "rds_monitoring_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_monitoring" {
  name               = "${local.name_prefix}-rds-monitoring"
  assume_role_policy = data.aws_iam_policy_document.rds_monitoring_assume.json
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

resource "aws_db_instance" "main" {
  identifier     = "${local.name_prefix}-postgres"
  engine         = "postgres"
  engine_version = var.rds_engine_version
  instance_class = var.rds_instance_class

  allocated_storage     = var.rds_allocated_storage
  max_allocated_storage = var.rds_max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = aws_kms_key.secrets.arn

  # Default database created by RDS; the rest are created by the init script.
  db_name  = var.databases[0]
  username = var.rds_master_username
  password = random_password.rds_master.result
  port     = 5432

  multi_az               = var.rds_multi_az
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  parameter_group_name   = aws_db_parameter_group.main.name
  publicly_accessible    = false

  backup_retention_period   = var.rds_backup_retention_days # PITR window
  backup_window             = "17:00-18:00"                 # UTC (~midnight WIB)
  maintenance_window        = "sun:18:30-sun:19:30"
  copy_tags_to_snapshot     = true
  deletion_protection       = var.rds_deletion_protection
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.name_prefix}-postgres-final"

  performance_insights_enabled    = true
  monitoring_interval             = 60
  monitoring_role_arn             = aws_iam_role.rds_monitoring.arn
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  auto_minor_version_upgrade = true
  apply_immediately          = false

  tags = { Name = "${local.name_prefix}-postgres" }

  lifecycle {
    ignore_changes = [password] # rotate out-of-band if needed
  }
}
