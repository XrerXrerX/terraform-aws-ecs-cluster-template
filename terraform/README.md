# your-project-name — Production Infrastructure (Terraform)

Production-grade AWS infrastructure for all four services, on **ECS (EC2 launch
type, t3.medium)** with two autoscaling layers, RDS, S3, SQS, SNS alerting,
Lambda-assisted scale-in, ALB host-based routing, Route53 + ACM, and CI/CD.

---

## 📖 Documentation Index — read in this order

| # | When | Document | What it's for |
|---|---|---|---|
| **1** | **Start here** | [`docs/deployment-preparation.md`](docs/deployment-preparation.md) | Master guide: decisions (region/AZ, Route53 zone, quotas) → prep → step-by-step → **best practices** (autoscaling, HA, security, cost, DR). Has a print-ready checklist (§11). |
| **2** | While running commands | [`docs/how-to-deploy.md`](docs/how-to-deploy.md) | Exact command runbook (Part A–F): `init`/`plan`/`apply`, set SSM secrets, create DBs, build & push images, verify. |
| **3** | Setting up CI/CD (optional) | [`cicd/README.md`](cicd/README.md) | App CI/CD: GitHub Actions + OIDC → ECR → ECS auto-deploy. |
| **3b** | Infra CI/CD (optional) | [`cicd/TERRAFORM-CICD.md`](cicd/TERRAFORM-CICD.md) | Terraform plan-on-PR + apply-on-approval via GitHub Actions + OIDC. |
| **4** | After it's live | [`docs/load-test.md`](docs/load-test.md) | Prove autoscaling: run a load test, watch a service scale 1→2 and back (`scripts/loadtest.sh` + `scripts/watch-scaling.sh`). |

**Reference docs (read as needed):**

| Document | What it's for |
|---|---|
| [`docs/infra.md`](docs/infra.md) | Architecture / diagram notes + `bridge` vs `awsvpc` comparison. |
| [`docs/cost-estimation.md`](docs/cost-estimation.md) | Monthly cost estimate + savings levers. |
| This `README.md` | Quick overview of everything below. |

> **In short:** understand & prepare → `deployment-preparation.md`; run the
> commands → `how-to-deploy.md`; test autoscaling → `load-test.md`.

---

## 1. What gets deployed

| Service | Source folder | Container | Port | Health | URL |
|---|---|---|---|---|---|
| Frontend (React/nginx) | `your-project-name-frontend` | 1 | 80 | `/` | `https://your-email.com` |
| Backend (Laravel) | `your-project-name-backend` | 1 | 8000 | `/up` | `https://api.your-email.com` |
| Backend queue worker | `your-project-name-backend` | 1 | — | — | (SQS consumer, no ALB) |
| AI Grading (FastAPI) | `telephony-ai-grading` | 1 | 8001 | `/health` | `https://grading.your-email.com` |
| AI Interview (Next+Express) | `your-project-name-ai-interview` | 1 | 3000+4000 | `/` , `/health` | `https://interview.your-email.com` , `https://api.interview.your-email.com` |

> **Note on the queue worker:** the Laravel backend is non-functional without an
> SQS consumer, so a dedicated single-container `backend-queue` service is
> included. Everything else is exactly one container per service as requested.
> The AI-Interview "combined" image (web+api under supervisor) is run as **one
> service / one container** exposing two ports to two target groups.

### Backing services
- **RDS PostgreSQL 16** — one single-AZ instance (set `rds_multi_az = true` for HA), 3 databases: `your-project-name`, `ai_grading`, `ai_interview`.
- **S3** — `uploads` (Laravel private files), `interview-media` (recordings), `alb-logs`.
- **SQS** — main queue `your-project-name-prod` + dead-letter queue.
- **SNS** — ops alert topic → email.
- **ECR** — one repo per image.
- **ACM + Route53** — wildcard-ish SAN cert + hosted zone + alias records.

---

## 2. Architecture

```
                            Internet
                               │
                     Route53 (your-email.com)
                               │  A-alias
                     ┌─────────▼─────────┐
                     │   ALB (443, TLS)   │  access logs → S3
                     └─────────┬─────────┘
        host-based routing rules (5 target groups)
   ┌──────────┬──────────┬───────────┬────────────┬───────────┐
   ▼          ▼          ▼           ▼            ▼
 frontend  backend   ai-grading  iv-web:3000  iv-api:4000
   :80      :8000      :8001      (ai-interview one task)
   └──────────┴──────────┴───────────┴────────────┘
                   ECS cluster (EC2 / t3.medium, bridge net, dynamic ports)
                   ├─ Auto Scaling Group  min 2 / max 5   (INSTANCE autoscaling)
                   │    ├─ Capacity Provider managed scaling (scale-out)
                   │    └─ Lifecycle hook → Lambda drain    (graceful scale-in)
                   └─ App Auto Scaling per service min 1 / max 2 (SERVICE autoscaling)
                               │
        ┌──────────────────────┼───────────────────────┐
        ▼                      ▼                        ▼
   RDS Postgres (private)   S3 buckets              SQS + DLQ
   single-AZ                                            ▲
                                                        │
                          Lambda scaling-monitor (every 2 min) ── SNS email
                          CloudWatch alarms (ALB/ECS/RDS/logs) ── SNS email
```

---

## 3. Two autoscaling layers (and the Lambda)

You asked for smooth scaling with **instance** and **container** autoscaling, plus
a Lambda because scale-**down** sometimes gets stuck with tasks PENDING.

### Layer 1 — INSTANCE (EC2 Auto Scaling Group)
- `t3.medium`, **min 2 / desired 2 / max 5** across 2 AZs.
- Driven by the **ECS Capacity Provider managed scaling** (`target_capacity = 100`)
  — it raises/lowers ASG desired capacity based on task demand. Smooth scale-out
  with `instance_warmup_period = 120s` and `maximum_scaling_step_size = 2`.

**Why min 2 / max 5?** At service minimums (1 task each) the fleet needs
~2048 CPU units + ~4 GiB across frontend(256/512), backend(512/1024),
queue(256/512), ai-grading(512/1024), ai-interview(512/1024). A t3.medium gives
~2 vCPU (2048 units) and ~3.7 GiB usable, so **2 instances** cover the baseline
with room. At service maximums (2 tasks each) demand roughly doubles, needing
**~4 instances**; `max 5` adds one instance of headroom for rolling deploys
(`deployment_maximum_percent = 200`). Scale up `asg_max_size` if you raise task
counts or sizes.

### Layer 2 — SERVICE (Application Auto Scaling)
- Every service: **min 1 / desired 1 / max 2** (your requirement).
- Target tracking on **CPU 60%** and **Memory 75%**.
- Smoothness: `scale_out_cooldown = 60s` (react fast), `scale_in_cooldown = 300s`
  (slow, anti-flap).

### The scaling Lambdas (`lambda_scaling.tf`)
1. **`ecs-drain`** — triggered by the ASG **termination lifecycle hook**. On
   scale-in it puts the instance into `DRAINING`, waits (with heartbeats) for its
   tasks to reschedule elsewhere, then completes the lifecycle action so the
   instance terminates cleanly. **This is what stops scale-down from hanging.**
2. **`scaling-monitor`** — runs every 2 minutes. If tasks are stuck **PENDING**
   because of insufficient EC2 capacity, it bumps ASG desired capacity (bounded
   by max) and emails you; it also flags instances stuck `DRAINING`. Safety net.

Managed *termination protection* is intentionally **DISABLED** so the drain
Lambda (not ECS) owns graceful scale-in — matching your mental model and
avoiding conflicts.

---

## 4. Monitoring & alerting (`monitoring.tf`)

All alarms publish to the SNS topic → your email (`alert_emails`). Coverage:
- **Server down:** ALB `UnHealthyHostCount > 0` per target group; ECS
  `RunningTaskCount < 1` per service.
- **Errors:** ALB `5XX` (ELB + target), app **ERROR/Exception/CRITICAL** log
  metric filter spike (>25 / 5 min), Lambda errors.
- **Saturation/latency:** ECS CPU/mem > 90%, ALB p95 latency > 3s.
- **Data layer:** RDS CPU / low storage / connections; SQS DLQ has messages;
  SQS backlog building.
- **Dashboard:** `your-project-name-prod-overview` in CloudWatch.
- Container Insights enabled on the cluster.

---

## 5. Deploy — step by step

### Prerequisites
- Terraform ≥ 1.6, AWS CLI configured with admin-ish credentials.
- Docker (to build & push the four images).
- A registered domain (`your-email.com`) whose nameservers you can change.

### 5.1 (Recommended) remote state
Create an S3 bucket + DynamoDB lock table once, then uncomment the `backend "s3"`
block in `versions.tf` and `terraform init -migrate-state`.

### 5.2 First apply (infra only — services will be pending until images exist)
```bash
cp terraform.tfvars.example terraform.tfvars   # edit as needed
terraform init
terraform apply
```
Outputs include: `ecr_repository_urls`, `route53_name_servers`, `alb_dns_name`,
`rds_endpoint`, `sns_alert_topic_arn`.

### 5.3 Point your domain
Set your registrar's nameservers to the 4 values in `route53_name_servers`.
ACM validation + the ALB records then resolve automatically.

### 5.4 Confirm the alert email
Check the inbox for `alert_emails` and click **Confirm subscription** (SNS).

### 5.5 Set the real secrets
Placeholders are seeded into SSM (`/your-project-name-prod/*`). Replace with real values,
e.g.:
```bash
aws ssm put-parameter --overwrite --type SecureString \
  --name /your-project-name-prod/OPENAI_API_KEY --value 'sk-...'
# Generate Laravel APP_KEY: docker run --rm laravelimage php artisan key:generate --show
aws ssm put-parameter --overwrite --type SecureString \
  --name /your-project-name-prod/APP_KEY --value 'base64:...'
```
(Terraform `ignore_changes` on the value means it won't clobber these later.)

### 5.6 Create the extra databases (one-time)
RDS is private. From SSM Session Manager onto an ECS instance (or a bastion),
run `scripts/create-databases.sql` against the master connection. See the file
header for the exact command.

### 5.7 Build & push images, then deploy
Either enable CI/CD (§6) or do it manually once:
```bash
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS \
  --password-stdin <acct>.dkr.ecr.ap-southeast-1.amazonaws.com

# frontend (API URL baked at build time!)
docker build -f your-project-name-frontend/Dockerfile.production \
  --build-arg VITE_API_URL=https://api.your-email.com \
  -t <repo>/frontend:production-latest your-project-name-frontend && docker push ...

# backend
docker build -f your-project-name-backend/Dockerfile.production \
  -t <repo>/backend:production-latest your-project-name-backend && docker push ...

# ai-grading
docker build -t <repo>/ai-grading:production-latest telephony-ai-grading && docker push ...

# ai-interview (NEXT_PUBLIC_* baked at build time!)
docker build -f your-project-name-ai-interview/Dockerfile \
  --build-arg NEXT_PUBLIC_API_URL=https://api.interview.your-email.com \
  --build-arg NEXT_PUBLIC_FRONTEND_URL=https://your-email.com \
  -t <repo>/ai-interview:production-latest your-project-name-ai-interview && docker push ...
```
Then `terraform apply` again (services pick up the images) or force a rollout.

### 5.8 SES (email sending)
The backend sends mail via **SES using the ECS task role** (`MAIL_MAILER=ses`) —
**no SMTP username/password needed**. You only need to: verify the domain/identity
in SES, add its DKIM/SPF/DMARC records to Route53, and request production access
(leave the sandbox). The task role already has `ses:SendEmail`.

### 5.8b Object storage (S3) — nothing to configure
Production uses **AWS S3** for all services that need it. `ai-interview`
authenticates to its bucket with the **ECS task IAM role** (already granted), so
there are **no S3 access keys to create or store**. Just confirm the buckets
exist (`terraform output s3_buckets`). MinIO is not used in production.

---

## 6. CI/CD

Templates are in `cicd/`. Recommended flow (see `cicd/README.md` for the full
rationale):

1. Enable OIDC: set `enable_github_oidc = true` and `github_repositories = [...]`,
   `terraform apply`, take `github_deploy_role_arn` and set it as the GitHub repo
   variable `AWS_DEPLOY_ROLE_ARN` in each app repo.
2. Copy the matching `cicd/deploy-*.yml` into each repo's `.github/workflows/`.
3. Merge a PR into `production` (trigger: `pull_request` closed + `merged == true`)
   → builds image → pushes `:<sha>` + `:production-latest`
   → runs migrations (backend, one-off task) → `update-service --force-new-deployment`
   → `wait services-stable`. Deploy failures auto-rollback via the ECS deployment
   circuit breaker.

**No long-lived AWS keys in GitHub** (OIDC). Images are immutably tagged by SHA
for rollback; the mutable `:production-latest` tag is what the task definitions
reference.

---

## 7. Key assumptions & things to review
- **Build-time env vars:** frontend `VITE_API_URL` and ai-interview `NEXT_PUBLIC_*`
  are baked into the JS bundle at `docker build`. Changing them requires a rebuild,
  not a task-env change. The CI templates set them correctly.
- **Object storage = AWS S3 everywhere (no MinIO in prod).** No MinIO server is
  deployed. `backend` uses native S3 (`FILESYSTEM_DISK=s3`). `ai-interview` uses
  S3 via the AWS SDK authenticated by its **ECS task IAM role** — no static keys,
  no custom endpoint (env `S3_BUCKET` + `AWS_REGION`). `ai-grading` and `frontend`
  use no object storage. MinIO remains supported only for local dev (via legacy
  `MINIO_*` env vars). See §5.8b.
- **Migrations** run in container entrypoints; for the backend the CI runs them as
  a one-off task first to avoid multi-task races.
- **`ai-grading`** despite the folder name is a REST grading API (no telephony).

---

## 8. Teardown
```bash
# Disable deletion protection first if you really mean it:
terraform apply -var rds_deletion_protection=false
terraform destroy
```
RDS takes a final snapshot (`your-project-name-prod-postgres-final`). S3 buckets with
objects (uploads/interview-media) must be emptied manually unless you set
`force_destroy`.
```

---

## 9. File map
```
terraform/
├── versions.tf providers.tf variables.tf locals.tf outputs.tf
├── network.tf              VPC, subnets, NAT, endpoints
├── security_groups.tf      ALB / instances / RDS SGs
├── ecr.tf                  image repos + lifecycle
├── iam.tf                  instance/execution/task roles
├── s3.tf sqs.tf sns.tf     storage, queues, alert topic
├── secrets.tf              KMS + SSM SecureString params
├── rds.tf                  Postgres (single-AZ by default, 14-day PITR)
├── backup.tf               AWS Backup GFS plan (daily/weekly/monthly) for RDS
├── alb.tf                  ALB, target groups, listeners, routing
├── ecs_cluster.tf          cluster, launch template, ASG, capacity provider
├── ecs_services.tf         5 services (via module)
├── modules/ecs-service/    reusable task def + service + service autoscaling
├── lambda_scaling.tf       drain + monitor Lambdas, triggers, alarms
├── lambdas/                Python source for the two Lambdas
├── monitoring.tf           CloudWatch alarms + dashboard + log filters
├── route53.tf              hosted zone, ACM cert, alias records
├── cicd_oidc.tf            GitHub OIDC deploy role (optional)
├── cicd/                   GitHub Actions workflow templates
└── scripts/                create-databases.sql
```
