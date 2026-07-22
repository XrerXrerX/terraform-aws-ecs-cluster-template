# Deployment Preparation Guide — your-project-name on AWS

The master runbook: **decisions → preparation → step-by-step deploy → AWS best
practices** (autoscaling, HA, security, cost, DR). Companion to `how-to-deploy.md`
(exact commands) and `infra.md` (architecture).

> Read this top-to-bottom once before your first deploy. Sections 0–5 are
> *preparation*, 6–9 are *execution*, 10 is *best practices / hardening*.

---

## 0. Decisions to lock before you start

| Decision | This stack's default | Change via |
|---|---|---|
| Region | `ap-southeast-1` (Singapore) | `var.aws_region` |
| Availability Zones | 2 (a + b) | `var.az_count` |
| NAT gateways | 1 shared | `var.single_nat_gateway` |
| Compute | ECS on EC2, `t3.medium`, bridge net | `var.instance_type` |
| Instance autoscaling | min 2 / desired 2 / max 5 | `var.asg_*` |
| Service autoscaling | min 1 / max 2 per service | module `min/max_capacity` |
| RDS | 1 × Postgres 16, single-AZ, 3 DBs | `var.rds_*` (set `rds_multi_az=true` for HA) |
| Object storage | AWS S3 (no MinIO), task-role auth | (code + IAM) |
| Domain | `your-email.com`, zone created by TF | `var.root_domain`, `var.create_route53_zone` |
| Alerts | email via SNS | `var.alert_emails` |

If any of these don't fit, change them **before** the first `apply` — several
(region, VPC CIDR, AZ count) are painful to change after resources exist.

---

## 1. AWS account & identity preparation

1. **Dedicated account (recommended).** Use a separate AWS account (or at least a
   separate region) for prod. Isolates blast radius and billing.
2. **Admin identity for bootstrap.** The first `terraform apply` needs broad
   permissions (creates IAM roles, VPC, RDS, etc.). Use an admin role/user.
   - Prefer **IAM Identity Center (SSO)** over long-lived access keys.
   - Verify: `aws sts get-caller-identity`.
3. **Billing guardrails.** Turn on a **Budget** + budget alert (e.g. $500/mo) and
   Cost Explorer. See `cost-estimation.md` for expected spend.
4. **Enable foundational security** (once per account): CloudTrail (all regions),
   AWS Config, GuardDuty, Security Hub. Not created by this stack but recommended.

---

## 2. Region & Availability Zones — what to pick and why

- **Region = `ap-southeast-1`** because the app configs (SES host, S3 region) are
  already Singapore-based and it's closest to the user base. All resources live in
  one region.
- **AZs = 2.** An AZ is an isolated datacenter. Spreading across 2 AZs means:
  - ECS instances run in **both** AZ-a and AZ-b (ASG balances them).
  - RDS is **single-AZ by default** (one instance in one AZ — lower cost, but no
    automatic failover; an AZ outage means DB downtime until restore). The DB
    subnet group still spans both AZs, so you can flip `rds_multi_az = true` later
    to add a standby without redoing the network.
  - ALB has a node in each AZ.
  - **Why not 1 AZ?** A single-AZ outage would take everything down. 2 AZs is the
    minimum for production HA.
  - **Why not 3?** For this workload size, 2 covers HA; 3 adds NAT/complexity cost
    with little benefit. Raise `az_count` to 3 only for stricter HA/quorum needs.
- Terraform auto-selects the first `az_count` AZs returned as *available* — no
  hardcoding. Subnets are carved deterministically from `var.vpc_cidr`
  (`10.20.0.0/16`): public / private / isolated tiers per AZ.

---

## 3. Domain & Route53 hosted zone — detailed

This stack **creates the hosted zone** (`create_route53_zone = true`) and all
records + the ACM certificate. Steps:

1. **Own the domain** at any registrar (GoDaddy, Namecheap, Route53 Registrar…).
2. **First `apply` creates the Route53 hosted zone** for `your-email.com` and
   outputs 4 nameservers:
   ```bash
   terraform output route53_name_servers
   # e.g. ns-123.awsdns-45.com, ns-678.awsdns-90.net, ...
   ```
3. **Point the registrar at those nameservers.** In your registrar's DNS/NS
   settings, replace the existing NS records with the 4 AWS ones. This *delegates*
   the whole domain to Route53.
   - Propagation: minutes to a few hours (up to 48h worst case, rarely).
   - Verify: `dig NS your-email.com +short` should return the AWS nameservers.
4. **ACM certificate validates automatically.** Terraform requests a cert for the
   apex + all subdomains and writes the DNS validation `CNAME`s into the zone;
   `aws_acm_certificate_validation` waits until AWS confirms. No manual step —
   *provided the nameservers are delegated* (do step 3 promptly, or the first
   apply may sit waiting on validation).
5. **Records created for you** (A-alias → ALB):
   `your-email.com`, `www`, `api`, `interview`, `api.interview`, `grading`.

> **Alternative:** if the zone already exists elsewhere, set
> `create_route53_zone = false` — Terraform will look it up and just add records.
> If you don't use Route53 at all, set it false and manually CNAME your subdomains
> to `terraform output alb_dns_name` and import/validate a cert.

**Email deliverability (do while DNS is being set up):** in SES, verify the domain
and add its **DKIM CNAMEs + SPF TXT + DMARC** into the same Route53 zone. This is
required for `no-reply@your-email.com` mail to land.

---

## 4. Service quotas to check (raise early — approvals take time)

Check in **Service Quotas** console (region ap-southeast-1) and request increases
if near the limit:

| Service | Quota | Why |
|---|---|---|
| EC2 | Running On-Demand Standard vCPUs | ASG up to 5 × t3.medium = 10 vCPU + headroom |
| VPC | Elastic IPs | NAT gateway needs 1 |
| VPC | VPCs per region | This creates 1 |
| RDS | DB instances | 1 |
| ELB | ALBs per region | 1 |
| ECS | Tasks / services | small; usually fine |

New accounts often have low vCPU limits — request the increase **before** apply.

---

## 5. Remote state bootstrap (strongly recommended)

Don't keep state on your laptop. Create the backend once:
```bash
aws s3api create-bucket --bucket your-project-name-tfstate-prod --region ap-southeast-1 \
  --create-bucket-configuration LocationConstraint=ap-southeast-1
aws s3api put-bucket-versioning --bucket your-project-name-tfstate-prod \
  --versioning-configuration Status=Enabled
aws dynamodb create-table --table-name your-project-name-tflock-prod \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST --region ap-southeast-1
```
Then uncomment the `backend "s3"` block in `versions.tf` and
`terraform init -migrate-state`. This gives locking (no concurrent-apply
corruption) and versioned, durable state.

---

## 6. Configure & plan

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
```
Edit `terraform.tfvars`:
- `root_domain`, `alert_emails` (your email).
- `asg_min_size / asg_max_size`, `rds_multi_az`, `rds_deletion_protection`.
- Keep `app_secrets` as placeholders (real values → SSM after apply).

```bash
terraform init          # add -migrate-state if you enabled remote state
terraform validate
terraform plan -out tf.plan   # READ this carefully: ~120 resources expected
```

---

## 7. Apply (order & what happens)

```bash
terraform apply tf.plan
```
Terraform builds, roughly in this dependency order:
1. VPC, subnets, IGW, NAT, route tables, S3 gateway endpoint.
2. Security groups, IAM roles, KMS, SSM secrets, ECR, SQS, SNS, S3 buckets.
3. RDS (takes ~10 min, single-AZ), Route53 zone + ACM (waits for DNS delegation).
4. ALB + target groups + listeners.
5. ECS cluster, launch template, ASG (instances boot & join), capacity provider.
6. ECS services (start PENDING until images exist), autoscaling targets.
7. Lambdas (drain + monitor), EventBridge rules, CloudWatch alarms, dashboard.

**Services will be unhealthy until you push images + set secrets — expected.**
Save outputs: `terraform output`.

---

## 8. Post-apply configuration (ordered)

Full commands in `how-to-deploy.md` Part D–E. Summary:
1. **DNS:** set registrar nameservers → `route53_name_servers` (§3).
2. **SNS:** confirm the email subscription (click link in inbox).
3. **Secrets:** overwrite SSM placeholders with real values
   (`aws ssm put-parameter --overwrite ...`): `APP_KEY`, `JWT_SECRET`, Stripe,
   PayPal, `OPENAI_API_KEY`, `CRON_SECRET`, interview keys. (No SES creds — email
   uses the task role.)
4. **Databases:** run `scripts/create-databases.sql` once (creates `ai_grading`,
   `ai_interview`) from inside the VPC (SSM Session Manager onto an ECS instance).
5. **SES:** verify domain + leave sandbox only (email uses the task role — no SMTP creds).
6. **S3:** nothing to do — task-role auth (no keys).
7. **Images:** build + push all 4 to ECR (mind build-time args: frontend
   `VITE_API_URL`, ai-interview `NEXT_PUBLIC_*`), then
   `aws ecs update-service --force-new-deployment` per service.

---

## 9. Verification & smoke tests

```bash
CL=$(terraform output -raw ecs_cluster_name)
aws ecs describe-services --cluster $CL \
  --services your-project-name-prod-frontend your-project-name-prod-backend \
    your-project-name-prod-ai-grading your-project-name-prod-ai-interview your-project-name-prod-backend-queue \
  --query 'services[].{name:serviceName,running:runningCount,desired:desiredCount,status:status}'

curl -I https://your-email.com
curl -s https://api.your-email.com/up
curl -s https://grading.your-email.com/health
curl -s https://api.interview.your-email.com/health
```
- All target groups healthy (ALB → Target Groups console).
- CloudWatch dashboard `your-project-name-prod-overview` shows traffic.
- No alarms in ALARM state. Trigger a test: stop a task and confirm you get an email.
- **Prove autoscaling:** run a small load test and watch a service scale 1→2 and
  back — see `load-test.md` (`scripts/loadtest.sh` + `scripts/watch-scaling.sh`).

---

## 10. AWS best practices baked in (and how to tune)

### 10.1 Autoscaling (two layers) — smooth scaling
- **Instance layer (EC2 ASG):** driven by the **ECS Capacity Provider managed
  scaling** (`target_capacity = 100`). It raises/lowers ASG desired capacity based
  on task resource demand. Tune with `capacity_provider_target` (lower = more spare
  capacity = smoother placement but higher cost) and `instance_warmup_period`.
- **Service layer (App Auto Scaling):** target tracking on **CPU 60% / Mem 75%**,
  `scale_out_cooldown = 60s` (react fast), `scale_in_cooldown = 300s` (slow, anti
  flap). Tune per service in the module call.
- **Graceful scale-in (your Lambda):** ASG termination **lifecycle hook →
  `ecs-drain` Lambda** puts the instance in `DRAINING`, waits for tasks to move,
  then completes termination. Prevents scale-down from hanging / tasks stuck
  PENDING. **`scaling-monitor` Lambda** (every 2 min) bumps the ASG and emails you
  if tasks are stuck for capacity.
- **Rules of thumb:** keep `asg_max_size` ≥ (peak tasks memory ÷ instance memory) +1
  for deploy headroom; keep service `max 2` unless a service is genuinely hot;
  scale *up* the ASG if you ever raise task sizes/counts.

### 10.2 High availability
- 2 AZs, ASG min 2 (survives one instance/AZ loss), ALB multi-AZ, ECS spread
  placement across AZ + instance.
- **RDS is single-AZ by default** — the main HA gap. Mitigated by 14-day automated
  backups + PITR and AWS Backup GFS archival (restore on failure). Set
  `rds_multi_az = true` for automatic failover if you need higher DB availability.
- Deployment circuit breaker auto-rolls-back a bad deploy.

### 10.3 Monitoring & alerting
- Container Insights on; CloudWatch alarms for ALB 5xx/unhealthy/latency, ECS
  down/CPU/mem, RDS CPU/storage/connections, SQS DLQ/backlog, app ERROR log spikes,
  Lambda errors — all → SNS email. Dashboard `your-project-name-prod-overview`.
- Tune alarm thresholds in `monitoring.tf`; add PagerDuty/Slack by adding SNS subs.

### 10.4 Security
- Instances in **private subnets**, RDS in **isolated subnets** (no internet).
- Only the ALB SG can reach instance ports; only instances can reach RDS.
- **IMDSv2 required** on instances; **encryption at rest** (EBS, RDS, S3, SSM via
  KMS); **TLS 1.2/1.3** at the ALB; HTTP→HTTPS redirect.
- Secrets in **SSM SecureString** (KMS) injected as task secrets — never in images.
- **Least-privilege task roles** per service; **OIDC** for CI (no static keys).
- Harden further: enable AWS WAF on the ALB, restrict SES/SG egress, rotate secrets.

### 10.5 Cost optimization
- Biggest levers: **Compute Savings Plan** (EC2 −40%), **RDS Reserved** (−40%),
  single-AZ RDS for non-prod. Shared NAT already on. See `cost-estimation.md`.
- ECR lifecycle keeps last 20 images; log retention 30 days; S3 lifecycle expires
  interview media (90d) and ALB logs (30d).

### 10.6 Backups & disaster recovery
- **RDS operational (PITR): 14-day automated backups** (`rds_backup_retention_days`)
  + continuous logs → point-in-time restore to any second in the window.
  `deletion_protection` on; final snapshot on destroy.
- **RDS long-term (AWS Backup GFS)** (`backup.tf`, `enable_aws_backup`): daily kept
  30d, weekly 12w (84d), monthly 12m (365d), in a dedicated Backup vault —
  independent of the instance (survives deletion). Tune via `backup_gfs_*` vars.
- S3: versioning on `uploads`; consider cross-region replication for DR.
- Terraform state: versioned S3 + DynamoDB lock.
- For regional DR, add cross-region copy to the AWS Backup rules (optional).
- Test a restore periodically (from PITR and from an AWS Backup recovery point).

### 10.7 Deployment safety
- Immutable `:<git-sha>` image tags for rollback + mutable `:production-latest`
  that task defs track. Migrations run as a one-off task (backend) before rollout.
  `aws ecs wait services-stable` gates the pipeline. Circuit breaker auto-rollback.

---

## 11. Pre-deploy checklist (print this)

**Preparation**
- [ ] AWS account + admin identity; `sts get-caller-identity` OK
- [ ] Budget + billing alert on
- [ ] Region confirmed (`ap-southeast-1`), `az_count = 2`
- [ ] Service quotas (vCPU, EIP) sufficient
- [ ] Domain owned; registrar NS editable
- [ ] Remote state bucket + lock table created; backend enabled
- [ ] `terraform.tfvars` filled (domain, alert email, sizing)
- [ ] Secrets gathered (Stripe, PayPal, OpenAI, interview keys)

**Execute**
- [ ] `terraform init && validate && plan` reviewed
- [ ] `terraform apply`; outputs saved
- [ ] Registrar nameservers → Route53; `dig NS` verified
- [ ] SNS email confirmed
- [ ] Real secrets in SSM
- [ ] `create-databases.sql` run
- [ ] SES domain verified + out of sandbox
- [ ] All 4 images built (correct build-args) & pushed; services rolled

**Verify**
- [ ] All services running == desired; target groups healthy
- [ ] All 5 URLs respond over HTTPS
- [ ] No alarms in ALARM; test alert email received
- [ ] Autoscaling: load-test one service, watch it scale 1→2 and back
```
