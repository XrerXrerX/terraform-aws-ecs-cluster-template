# infra-template

Reusable **Terraform + deploy helper** template for running a small fleet of
containerized services on **AWS ECS-on-EC2**, behind a single ALB, with one
shared RDS PostgreSQL, S3, SQS, SES, autoscaling, graceful drain, and
monitoring. Derived from a working production stack — genericize the variables
below and it stands up a new environment end-to-end.

```
infra-template/
├── deploy.sh          # step-by-step deploy helper (ECR → build/push → apply → secrets → db → rollout)
└── terraform/         # all infrastructure as code
    ├── *.tf           # network, alb, ecs_*, rds, s3, sqs, ses, sns, iam, secrets, monitoring, ...
    ├── modules/ecs-service/   # reusable ECS service (task def + service + autoscaling)
    ├── lambdas/               # ecs_drain + scaling_monitor (python)
    ├── cicd/                  # GitHub Actions workflows + CI/CD docs
    ├── docs/                  # infra / cost / how-to-deploy / load-test notes
    ├── scripts/               # create-databases.sql, loadtest.sh, watch-scaling.sh
    └── terraform.tfvars.example
```

> This is a **template**. State and generated artifacts are intentionally NOT
> included (`.terraform/`, `.build/`, `terraform.tfstate*`, `tfplan`) — they are
> recreated by `terraform init` / `apply`.

---

## Prerequisites

- **Terraform** ≥ 1.5, **AWS CLI v2** (configured: `aws configure` / SSO), **Docker**.
- An AWS account + a **Route53 hosted zone** for your domain (or let Terraform
  create it — see `create_route53_zone`).
- The **SES domain identity** verified out-of-band (the SES config references it by name).

---

## Quick start

### 1. Configure

```bash
cd infra-template/terraform
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars — see "Variables to change" below
```

### 2. Deploy (guided, one step at a time)

`deploy.sh` wraps the whole flow. Run each step yourself, in order:

```bash
cd infra-template
bash deploy.sh ecr                 # 1. create ONLY the ECR repos (cheap)
bash deploy.sh login               # 2. docker login to ECR
bash deploy.sh build-push all      # 3. build + push all service images
bash deploy.sh apply               # 4. full terraform apply (VPC, RDS, ALB, ECS, Lambdas, alarms)
bash deploy.sh secrets-interview   # 5a. auto-set the matched service-to-service secrets
bash deploy.sh secrets-list        # 5b. print the secrets you must set manually
bash deploy.sh db-init             # 6. create the non-default databases on RDS (via SSM)
bash deploy.sh rollout all         # 7. force services to pull images + read new secrets
bash deploy.sh status              # 8. running vs desired
bash deploy.sh verify              # 9. curl all public endpoints
```

Override defaults via env, e.g. `AWS_REGION=ap-southeast-1 bash deploy.sh ecr`.

> `deploy.sh`'s `build-push` targets point at sibling service source folders
> (e.g. `../<service>`). Adjust those paths in `deploy.sh` to match your repo layout.

### 3. Or run Terraform directly

```bash
cd infra-template/terraform
terraform init
terraform plan
terraform apply
```

---

## Variables to change (make it yours)

Edit `terraform/terraform.tfvars` (full list + defaults in `terraform/variables.tf`):

| Variable | What it is | Example |
|---|---|---|
| `project` | Prefix for every resource name | `"acme"` |
| `environment` | Environment name | `"prod"` |
| `aws_region` | Region (must match app configs) | `"ap-southeast-1"` |
| `root_domain` | Root domain; all subdomains derive from it | `"acme.com"` |
| `create_route53_zone` | `true` to create the zone, `false` to reuse an existing one | `false` |
| `subdomains` | Per-service labels (frontend/backend/ai_interview/ai_interview_api/ai_grading) | see example |
| `alert_emails` | Ops SNS alert recipients | `["ops@acme.com"]` |
| `paypal_mode` / `paypal_currency` | Payments (if used) | `"live"` / `"USD"` |
| `enable_github_oidc` + `github_repositories` | Keyless CI/CD deploy role for app repos | `["org/repo", ...]` |
| `service_image_tags` / `image_tag` | Per-service image tag (CI sets these) | `"production-latest"` |

Sizing knobs (sensible defaults, override only if needed): `instance_type`,
`asg_min_size` / `asg_max_size` / `asg_desired_capacity`, `rds_instance_class`,
`rds_multi_az`, `rds_backup_retention_days`, backup GFS retentions.

**Secrets are NOT in tfvars.** They live in SSM SecureString (see below); Terraform
only seeds `CHANGEME` placeholders and never overwrites real values afterward.

---

## Architecture overview

```
Internet ──HTTPS──> ALB (host-based routing)
   ├─ <root>, www.<root>        → frontend        (:80,   nginx SPA)
   ├─ api.<root>                → backend          (:8000, API)          ─┬─> RDS
   ├─ api.interview.<root>      → ai-interview API (:4000, sticky/WS)     ├─> SQS ─> backend-queue worker
   ├─ interview.<root>          → ai-interview web (:3000)                ├─> S3 · SES · payments
   └─ grading.<root>            → ai-grading       (:8001)               └─> (services also reach RDS/S3)
```

- **Compute:** ECS on EC2 (`ecs_cluster.tf`). One ASG (`instance_type`, min/max),
  a **Capacity Provider** with managed scaling (INSTANCE layer), and per-service
  **Application Auto Scaling** target-tracking CPU/mem (SERVICE layer, fast-out /
  slow-in). Bridge networking + **dynamic host ports**. Deployment **circuit breaker
  + auto-rollback**. Every service is one instance of `modules/ecs-service`.
- **Graceful scale-in (`lambda_scaling.tf`):** Lambda `ecs-drain` (ASG lifecycle
  hook) drains tasks off an instance before it terminates; Lambda `scaling-monitor`
  (every 2 min) watches for stuck PENDING/DRAINING and capacity starvation, and can
  nudge ASG desired capacity up.
- **Data (`rds.tf`):** single PostgreSQL 16 (`db.t3.medium`, gp3 autoscaling,
  KMS-encrypted), hosting multiple databases (`var.databases`). PITR + **AWS Backup
  GFS** archival (`backup.tf`). Non-default DBs are created by `deploy.sh db-init`
  (`scripts/create-databases.sql`).
- **Storage (`s3.tf`):** app uploads bucket (versioned), media bucket (lifecycle
  expiry), ALB access-logs bucket. All private + encrypted.
- **Async (`sqs.tf`):** main queue + DLQ; consumed by a dedicated queue-worker service.
- **Email (`ses.tf`):** SES send via IAM task role (no SMTP creds), with bounce/complaint
  → SNS and account-level suppression.
- **Edge/DNS (`alb.tf`, `route53.tf`):** ACM DNS-validated cert (SANs per subdomain),
  HTTP→HTTPS redirect, host-header listener rules, A-alias records per service.
- **Observability (`monitoring.tf`):** CloudWatch Container Insights, ~13 alarm
  families → SNS (ALB 5xx/latency/unhealthy, service-down, CPU/mem, RDS
  cpu/storage/connections, SQS DLQ/backlog, app-error spikes), and a dashboard.

---

## Networking (`network.tf`, `security_groups.tf`)

**3-tier VPC**, spread across `az_count` AZs. Default `vpc_cidr = 10.20.0.0/16`,
carved into deterministic `/20` blocks via `cidrsubnet(cidr, 4, n)`:

| Tier | Route | Purpose | CIDRs (2 AZ default) |
|---|---|---|---|
| **public** | → Internet Gateway | ALB + NAT gateway; `map_public_ip_on_launch` | `10.20.0.0/20`, `10.20.16.0/20` |
| **private** | → NAT gateway (egress only) | ECS EC2 container instances | `10.20.64.0/20`, `10.20.80.0/20` |
| **isolated** | no internet route | RDS only | `10.20.128.0/20`, `10.20.144.0/20` |

- **NAT:** `single_nat_gateway = true` (default) uses one shared NAT (cheaper); set
  `false` for one NAT per AZ (max HA). All private route tables point at the NAT(s).
- **S3 Gateway VPC endpoint:** keeps S3 / ECR-layer traffic off the NAT (attached to
  private + isolated route tables) — cheaper and faster.
- **Security groups (least privilege):**
  - `alb-sg` — inbound 80/443 from `0.0.0.0/0`; egress all.
  - `ecs-instances-sg` — inbound **only from the ALB** on the ephemeral port range
    `32768–65535` (dynamic host ports), plus intra-cluster (self); egress all.
    **No SSH (22), no public inbound.**
  - `rds-sg` — inbound `5432` **only from `ecs-instances-sg`**; never from the internet.
- **Admin access:** via **SSM Session Manager** (IAM-authenticated, agent-based) —
  there is no public entry point and no open SSH port. Instances use **IMDSv2 only**.

---

## Secrets model (`secrets.tf`)

- KMS key (rotation on) + **SSM SecureString** parameters at `/${project}-${environment}/<NAME>`.
- Terraform seeds **placeholders** (`CHANGEME`) with `lifecycle { ignore_changes = [value] }`
  — so real values set out-of-band are never clobbered by later applies.
- RDS master password + per-service DSNs are **auto-generated** by Terraform.
- ECS task definitions reference these ARNs as container `secrets` (injected as env at runtime).
- Set the rest after apply: `bash deploy.sh secrets-list` prints exactly which, plus a
  one-liner to find any still on the `CHANGEME` placeholder.

---

## CI/CD (`terraform/cicd/`, `cicd_oidc.tf`)

- **GitHub OIDC** (keyless — no long-lived AWS keys). `enable_github_oidc = true` +
  `github_repositories = [...]` creates a narrow deploy role (ECR push + ECS update +
  PassRole for the task roles). Set the role ARN as a repo variable and use the sample
  workflows in `cicd/` (build → push ECR → `ecs update-service --force-new-deployment`).
- An optional broad Terraform-CI role is scaffolded (`enable_terraform_oidc`, disabled
  by default) — see `cicd/TERRAFORM-CICD.md`.

---

## Notes & gotchas

- **Region is baked into app configs**, not just Terraform — keep `aws_region`, the
  `terraform/locals.tf` FQDNs, and each service's build-args in sync when you change domains.
- The **default DB** (`var.databases[0]`) is created by RDS; the others are created by
  `deploy.sh db-init`. Re-runnable / idempotent.
- Image tag `production-latest` is **mutable** — the ECS launch config uses
  `ECS_IMAGE_PULL_BEHAVIOR=default` so rollouts always attempt a fresh pull.
- Before destroying: RDS has `deletion_protection` + `skip_final_snapshot = false`
  (a final snapshot is taken). ALB also has deletion protection tied to the same flag.
