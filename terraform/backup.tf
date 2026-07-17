# ---------------------------------------------------------------------------
# AWS Backup — GFS (Grandfather-Father-Son) archival for RDS, on top of the
# instance's automated backups (PITR). These snapshots are independent of the
# RDS instance lifecycle (survive instance deletion) and kept far longer.
#
#   daily   -> keep backup_gfs_daily_days   (default 30)
#   weekly  -> keep backup_gfs_weekly_days  (default 84  = 12 weeks)
#   monthly -> keep backup_gfs_monthly_days (default 365 = 12 months)
#
# Schedules are UTC. 18:00 UTC (~01:00 WIB) sits just after the RDS backup window.
# ---------------------------------------------------------------------------

resource "aws_backup_vault" "main" {
  count       = var.enable_aws_backup ? 1 : 0
  name        = "${local.name_prefix}-vault"
  kms_key_arn = aws_kms_key.secrets.arn
  tags        = { Name = "${local.name_prefix}-vault" }
}

# IAM role AWS Backup assumes to snapshot/restore.
data "aws_iam_policy_document" "backup_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["backup.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "backup" {
  count              = var.enable_aws_backup ? 1 : 0
  name               = "${local.name_prefix}-backup-role"
  assume_role_policy = data.aws_iam_policy_document.backup_assume.json
}

resource "aws_iam_role_policy_attachment" "backup" {
  count      = var.enable_aws_backup ? 1 : 0
  role       = aws_iam_role.backup[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup"
}

resource "aws_iam_role_policy_attachment" "backup_restore" {
  count      = var.enable_aws_backup ? 1 : 0
  role       = aws_iam_role.backup[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForRestores"
}

resource "aws_backup_plan" "main" {
  count = var.enable_aws_backup ? 1 : 0
  name  = "${local.name_prefix}-gfs"

  rule {
    rule_name         = "daily"
    target_vault_name = aws_backup_vault.main[0].name
    schedule          = "cron(0 18 * * ? *)" # every day 18:00 UTC
    start_window      = 60
    completion_window = 360
    lifecycle {
      delete_after = var.backup_gfs_daily_days
    }
  }

  rule {
    rule_name         = "weekly"
    target_vault_name = aws_backup_vault.main[0].name
    schedule          = "cron(0 18 ? * SUN *)" # Sundays 18:00 UTC
    start_window      = 60
    completion_window = 360
    lifecycle {
      delete_after = var.backup_gfs_weekly_days
    }
  }

  rule {
    rule_name         = "monthly"
    target_vault_name = aws_backup_vault.main[0].name
    schedule          = "cron(0 18 1 * ? *)" # 1st of month 18:00 UTC
    start_window      = 60
    completion_window = 360
    lifecycle {
      delete_after = var.backup_gfs_monthly_days
    }
  }

  tags = { Name = "${local.name_prefix}-gfs" }
}

# Select the RDS instance into the plan.
resource "aws_backup_selection" "rds" {
  count        = var.enable_aws_backup ? 1 : 0
  name         = "${local.name_prefix}-rds"
  iam_role_arn = aws_iam_role.backup[0].arn
  plan_id      = aws_backup_plan.main[0].id
  resources    = [aws_db_instance.main.arn]
}
