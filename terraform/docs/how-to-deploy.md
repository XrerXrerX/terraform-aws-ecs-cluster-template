# How to Deploy — Step by Step

Detailed, ordered runbook: everything to **prepare** and **run**, before, during,
and after `terraform apply`.

---

## Part A — Prerequisites (install & prepare BEFORE anything)

### A1. Tools on your machine
| Tool | Version | Check |
|---|---|---|
| Terraform | ≥ 1.6 | `terraform version` |
| AWS CLI v2 | latest | `aws --version` |
| Docker | latest | `docker version` |
| psql (postgres client) | 16.x | `psql --version` (for the one-time DB init) |
| git | any | `git --version` |

### A2. AWS account prep
1. An AWS account with **admin** (or equivalent) credentials for the first apply.
2. Configure the CLI: `aws configure` (or SSO). Confirm:
   `aws sts get-caller-identity` returns your account.
3. Set the region: `export AWS_REGION=ap-southeast-1`.
4. **Check service quotas** (raise if low): vCPU for On-Demand Standard (need ≥ ~20),
   Elastic IPs (NAT needs 1), VPCs per region.

### A3. Domain
1. You must own **your-email.com** (or your chosen `root_domain`) at a registrar.
2. You will change its **nameservers** after apply (Terraform creates the zone).
   Make sure you can edit NS records at the registrar.

### A4. Credentials/keys you must have ready (to put in SSM after apply)
Gather these values now so step D is quick:
- **Laravel:** `APP_KEY` (generate later), `JWT_SECRET`, `CRON_SECRET`.
- **Stripe:** `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET` (+ publishable if used).
- **PayPal:** `PAYPAL_CLIENT_SECRET` (+ client id/mode in env).
- **SES:** nothing to gather — email uses the ECS task role (`MAIL_MAILER=ses`).
  You only verify the domain in SES (step D5).
- **OpenAI:** `OPENAI_API_KEY` (for ai-grading).
- **AI interview:** `INTERVIEW_SESSION_CREATE_API_KEY`, `AI_INTERVIEW_INTERNAL_SECRET`,
  `AI_INTERVIEW_API_KEY`. (No S3 keys — S3 access uses the ECS task IAM role.)

### A5. (Recommended) Remote state backend
Create a state bucket + lock table **once**, then enable the backend:
```bash
aws s3api create-bucket --bucket your-project-name-tfstate-prod \
  --region ap-southeast-1 --create-bucket-configuration LocationConstraint=ap-southeast-1
aws s3api put-bucket-versioning --bucket your-project-name-tfstate-prod \
  --versioning-configuration Status=Enabled
aws dynamodb create-table --table-name your-project-name-tflock-prod \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST --region ap-southeast-1
```
Then uncomment the `backend "s3"` block in `versions.tf`.

---

## Part B — Configure Terraform

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
```
Edit `terraform.tfvars`:
- `root_domain`, `alert_emails` (your email), region.
- `asg_min_size`/`max_size`, `rds_multi_az`, `rds_deletion_protection` as desired.
- Leave `app_secrets` as placeholders (real values go into SSM in Part D).

```bash
terraform init      # (add -migrate-state if you enabled remote state)
terraform validate
terraform plan      # review what will be created
```

---

## Part C — First apply (creates all infrastructure)

```bash
terraform apply
```
This creates VPC, RDS, ECS cluster + ASG, ALB, S3, SQS, SNS, ECR, Route53 zone,
ACM cert, Lambdas, alarms. **Services will show as PENDING/unhealthy until images
exist and secrets are set — that's expected.**

Save these outputs:
```bash
terraform output ecr_repository_urls
terraform output route53_name_servers
terraform output alb_dns_name
terraform output rds_endpoint
```

---

## Part D — Post-apply configuration (in order)

### D1. Point the domain
At your registrar, set the domain's **nameservers** to the 4 values from
`terraform output route53_name_servers`. Wait for propagation (minutes–hours).
ACM DNS validation and the ALB alias records then resolve automatically.

### D2. Confirm the alert email
Open the email sent by AWS SNS to `alert_emails` and click **Confirm subscription**.
(Until confirmed, you get no alerts.)

### D3. Set real secrets in SSM
Placeholders were seeded; overwrite with real values (Terraform won't clobber them):
```bash
PREFIX=/your-project-name-prod
aws ssm put-parameter --overwrite --type SecureString --name $PREFIX/JWT_SECRET       --value '...'
aws ssm put-parameter --overwrite --type SecureString --name $PREFIX/OPENAI_API_KEY   --value 'sk-...'
aws ssm put-parameter --overwrite --type SecureString --name $PREFIX/STRIPE_SECRET_KEY --value 'sk_live_...'
# ...repeat for every secret in Part A4
```
Generate `APP_KEY` (Laravel) and store it:
```bash
# once you can run the backend image locally:
docker run --rm <backend-image> php artisan key:generate --show
aws ssm put-parameter --overwrite --type SecureString --name $PREFIX/APP_KEY --value 'base64:...'
```

### D4. Create the extra databases (one-time)
RDS is private, so run from **inside the VPC**. Easiest: SSM Session Manager onto
an ECS instance.
```bash
# get the DB password
DB_PW=$(aws ssm get-parameter --name /your-project-name-prod/DB_PASSWORD --with-decryption \
  --query Parameter.Value --output text)
RDS=$(terraform output -raw rds_endpoint)

# from an in-VPC host with psql:
PGPASSWORD=$DB_PW psql "host=$RDS user=rhadmin dbname=your-project-name" -f scripts/create-databases.sql
```
(Creates `ai_grading` and `ai_interview`; `your-project-name` already exists.)

### D5. Set up SES (email) — task-role auth, no SMTP creds
The backend uses `MAIL_MAILER=ses` with the ECS task role, so there are **no SMTP
username/password to create**. You only need to:
1. In SES console, **verify your domain** (`your-email.com`) — add the DKIM/SPF/DMARC
   records into the Route53 zone.
2. **Request production access** (leave the SES sandbox).
That's it — sending is authorized by the task role (`ses:SendEmail`).

### D6. Object storage (S3) — no action needed
All services use **AWS S3** (no MinIO in prod). `ai-interview` accesses its bucket
via the **ECS task IAM role**, and `backend` via its task role + native S3 disk —
so there are **no S3 access keys to create**. Just verify the buckets exist:
`terraform output s3_buckets`.

---

## Part E — Build & push images, then deploy

### Option 1: Manual (first bring-up)
```bash
ACCT=$(aws sts get-caller-identity --query Account --output text)
REG=$ACCT.dkr.ecr.ap-southeast-1.amazonaws.com
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS --password-stdin $REG

# frontend — API URL is BAKED at build time
docker build -f ../your-project-name-frontend/Dockerfile.production \
  --build-arg VITE_API_URL=https://api.your-email.com \
  -t $REG/your-project-name/frontend:production-latest ../your-project-name-frontend
docker push $REG/your-project-name/frontend:production-latest

# backend
docker build -f ../your-project-name-backend/Dockerfile.production \
  -t $REG/your-project-name/backend:production-latest ../your-project-name-backend
docker push $REG/your-project-name/backend:production-latest

# ai-grading
docker build -t $REG/your-project-name/ai-grading:production-latest ../telephony-ai-grading
docker push $REG/your-project-name/ai-grading:production-latest

# ai-interview — NEXT_PUBLIC_* BAKED at build time
docker build -f ../your-project-name-ai-interview/Dockerfile \
  --build-arg NEXT_PUBLIC_API_URL=https://api.interview.your-email.com \
  --build-arg NEXT_PUBLIC_FRONTEND_URL=https://your-email.com \
  -t $REG/your-project-name/ai-interview:production-latest ../your-project-name-ai-interview
docker push $REG/your-project-name/ai-interview:production-latest
```
Then force the services to pull:
```bash
CL=$(terraform output -raw ecs_cluster_name)
for S in frontend backend backend-queue ai-grading ai-interview; do
  aws ecs update-service --cluster $CL --service your-project-name-prod-$S --force-new-deployment
done
```

### Option 2: CI/CD (recommended, ongoing)
1. `terraform apply -var enable_github_oidc=true -var 'github_repositories=["ORG/your-project-name-backend", ...]'`
2. Put `terraform output github_deploy_role_arn` into each repo as the Actions
   variable `AWS_DEPLOY_ROLE_ARN`.
3. Copy `cicd/deploy-*.yml` into each repo's `.github/workflows/`.
4. Push to `production` → auto build + migrate + deploy. See `cicd/README.md`.

---

## Part F — Verify

```bash
# services stable?
aws ecs describe-services --cluster $CL \
  --services your-project-name-prod-frontend your-project-name-prod-backend \
  your-project-name-prod-ai-grading your-project-name-prod-ai-interview \
  --query 'services[].{name:serviceName,running:runningCount,desired:desiredCount}'

# endpoints (after DNS + cert validate)
curl -I https://your-email.com
curl -s https://api.your-email.com/up
curl -s https://grading.your-email.com/health
curl -s https://api.interview.your-email.com/health
```
Check CloudWatch dashboard `your-project-name-prod-overview` and confirm no alarms in ALARM.

---

## Ordered checklist (tick as you go)

- [ ] A1 tools installed
- [ ] A2 AWS creds + region + quotas
- [ ] A3 domain access confirmed
- [ ] A4 secrets gathered
- [ ] A5 remote state (optional)
- [ ] B configure `terraform.tfvars`, `init`, `plan`
- [ ] C `terraform apply`; outputs saved
- [ ] D1 nameservers pointed
- [ ] D2 SNS email confirmed
- [ ] D3 real secrets in SSM
- [ ] D4 extra databases created
- [ ] D5 SES verified + out of sandbox
- [ ] D6 S3 buckets verified (no keys needed — task-role auth)
- [ ] E images built/pushed + services rolled
- [ ] F endpoints verified, no alarms
