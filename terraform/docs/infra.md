# Infrastructure — Diagram Notes (text points for drawing)

Use these points to draw the architecture diagram. Organized as **layers**,
**boxes (nodes)**, and **arrows (connections)**.

---

## Layers (top → bottom)

1. **Internet / Users**
2. **DNS + TLS edge** (Route53, ACM)
3. **Load balancing** (ALB, target groups)
4. **Compute** (ECS cluster on EC2 / t3.medium, inside VPC private subnets)
5. **Data & messaging** (RDS, S3, SQS, SNS)
6. **Ops / automation** (Lambdas, CloudWatch, EventBridge)

---

## Region & network container

- **Region:** ap-southeast-1 (Singapore).
- **VPC:** 10.20.0.0/16, spanning **2 Availability Zones (AZ-a, AZ-b)**.
- Subnet tiers (per AZ):
  - **Public subnets** → ALB + NAT Gateway.
  - **Private subnets** → ECS EC2 instances.
  - **Isolated subnets** → RDS (no internet route).
- **Internet Gateway** attached to VPC (public subnets → IGW).
- **NAT Gateway** (1, in a public subnet) → private subnets' outbound internet.
- **S3 Gateway VPC Endpoint** → private/isolated route tables (S3 traffic bypasses NAT).

---

## Boxes (nodes to draw)

### Edge
- **Users / Browser**
- **Route53 Hosted Zone** (your-email.com) — 6 A-alias records.
- **ACM Certificate** (attached to ALB HTTPS listener).

### Load balancer
- **Application Load Balancer (ALB)** — public, port 443 (HTTPS) + 80 (redirect→443).
- **5 Target Groups:**
  - TG-frontend (:80, health `/`)
  - TG-backend (:8000, health `/up`)
  - TG-ai-grading (:8001, health `/health`)
  - TG-ai-interview-web (:3000, health `/`)
  - TG-ai-interview-api (:4000, health `/health`, sticky sessions)

### Compute (ECS cluster "your-project-name-prod-cluster")
- **Auto Scaling Group** of **EC2 t3.medium** (min 2 / desired 2 / max 5), spread
  across AZ-a and AZ-b. Draw 2–3 instance boxes.
- **ECS Capacity Provider** (managed scaling → drives ASG size).
- **5 ECS Services** (each a box; note tasks min 1 / max 2):
  - frontend (1 container, :80)
  - backend (1 container, :8000)
  - backend-queue (1 container, no port — SQS worker)
  - ai-grading (1 container, :8001)
  - ai-interview (1 container running web:3000 + api:4000 via supervisor)
- Note: tasks are **bin-packed** onto the EC2 instances (a service's tasks may sit
  on different instances; one instance hosts tasks from many services).

### Data & messaging
- **RDS PostgreSQL 16** (single-AZ by default: one instance in one AZ; optional
  Multi-AZ standby via `rds_multi_az=true`) with 3 DBs:
  `your-project-name`, `ai_grading`, `ai_interview`.
- **S3 buckets:** `uploads`, `interview-media`, `alb-logs`. (Object storage is
  **AWS S3 only — no MinIO in prod**. `backend` → `uploads`, `ai-interview` →
  `interview-media`, both authenticated by the service's **ECS task IAM role**;
  no static S3 keys.)
- **SQS:** main queue `your-project-name-prod` + **DLQ**.
- **SNS topic:** `alerts` → **email** subscriber.
- **SSM Parameter Store** (SecureString secrets) + **KMS key**.
- **ECR** (4 image repos).

### Ops / automation
- **Lambda: ecs-drain** (graceful scale-in).
- **Lambda: scaling-monitor** (watchdog, every 2 min).
- **EventBridge rules:** ASG lifecycle → drain Lambda; schedule(2min) → monitor Lambda.
- **ASG Lifecycle Hook** (instance terminating).
- **CloudWatch:** Log Group (all services), Alarms (~30), Dashboard, Container Insights.

---

## Arrows (connections to draw)

### Request path (solid arrows)
1. Users → Route53 → resolves to ALB.
2. Users → **HTTPS 443** → ALB (ACM cert terminates TLS).
3. ALB → host-based routing → the 5 Target Groups:
   - `your-email.com`, `www` → TG-frontend
   - `api.your-email.com` → TG-backend
   - `grading.your-email.com` → TG-ai-grading
   - `interview.your-email.com` → TG-ai-interview-web
   - `api.interview.your-email.com` → TG-ai-interview-api
4. Target Groups → ECS tasks on EC2 instances (bridge net, **dynamic host ports**).

### App → data (solid arrows)
5. backend, ai-grading, ai-interview → **RDS** (Postgres 5432, private).
6. backend + backend-queue ↔ **SQS** (dispatch / consume); failures → DLQ.
7. backend → **S3 uploads**; ai-interview → **S3 interview-media**.
8. backend → **SES** (email) — via NAT to SES endpoint.
9. ai-grading → **OpenAI API** (outbound via NAT).
10. ai-interview api ← → backend (`api.your-email.com`, grading callback).
11. tasks read **secrets** from SSM (via task execution role) at start.

### Internal service call
12. ai-interview **web (3000)** → **api (4000)** on `127.0.0.1` (same container/task loopback).

### Autoscaling — INSTANCE layer (dashed arrows)
13. Capacity Provider → adjusts **ASG desired capacity** (scale-out on task demand).
14. ASG scale-in → **Lifecycle Hook** → **EventBridge** → **ecs-drain Lambda**.
15. ecs-drain Lambda → sets instance **DRAINING** in ECS, then **CompleteLifecycleAction** → instance terminates.

### Autoscaling — SERVICE layer (dashed arrows)
16. CloudWatch (CPU/Mem metrics) → **Application Auto Scaling** → each service tasks **1↔2**.

### Monitoring / alerting (dotted arrows)
17. EventBridge schedule (2 min) → **scaling-monitor Lambda**.
18. scaling-monitor → checks ECS/ASG; if tasks PENDING → bumps ASG + publishes SNS.
19. All services → **CloudWatch Logs** (one log group).
20. CloudWatch **Alarms** (ALB 5xx/unhealthy, ECS down/CPU/mem, RDS, SQS, log errors, Lambda errors) → **SNS** → **Email**.

### Egress
21. Private subnets → **NAT Gateway** → Internet (OpenAI, SES, external file URLs, package pulls).
22. ECS instances → **ECR** (image pull) and **S3** via the **S3 Gateway Endpoint** (not NAT).

### CI/CD (optional, dotted)
23. GitHub Actions → (OIDC) assume **deploy role** → push to **ECR** → `update-service` on **ECS**.

---

## Suggested visual grouping (for the drawing)

- Outer box: **AWS Region ap-southeast-1**.
  - Inner box: **VPC 10.20.0.0/16**.
    - Column AZ-a and column AZ-b, each with 3 stacked subnet bands
      (public / private / isolated).
    - ALB straddling the two public bands.
    - EC2 instances in the private bands; ECS service labels on the tasks.
    - RDS instance (AZ-a isolated). Single-AZ by default; if Multi-AZ is enabled,
      add a standby in AZ-b isolated with a sync line.
  - Outside the VPC band but inside the Region: S3, SQS, SNS, ECR, SSM/KMS,
    Lambdas, CloudWatch, Route53, ACM (these are regional/global services).
- Legend: solid = request/data flow, dashed = autoscaling control, dotted =
  monitoring/CI.

---

## Appendix — ECS network mode: `bridge` vs `awsvpc`

This stack uses **`bridge`** networking (with dynamic host ports +
`target_type = instance`). Below is the comparison and the reasoning.

### How each works
- **`bridge`** (current): Docker's built-in bridge network. All containers on an
  instance **share the instance's single ENI/IP**. Container ports are mapped to
  host ports; we use **dynamic ports** (host port 0 → 32768–65535) and the ALB
  targets the instance.
- **`awsvpc`**: **each task gets its own ENI + private IP** directly in the VPC
  subnet (a task behaves like a first-class VPC citizen). No port mapping — the
  ALB targets the task IP + real container port (`target_type = ip`). This is also
  the **mandatory** mode for Fargate.
- (`host` mode also exists — container uses the host network directly; rarely used.)

### Pros / cons
| Aspect | `bridge` | `awsvpc` |
|---|---|---|
| Density (tasks/instance) | ✅ High — limited only by CPU/RAM | ⚠️ Limited by **ENI count**. t3.medium ≈ 2 tasks (no trunking) |
| Cost | ✅ Cheaper (fewer instances needed) | ⚠️ Needs larger/more instances |
| Security / isolation | ⚠️ All tasks share the instance SG | ✅ **Security Group per task**, full isolation |
| IP & observability | ⚠️ Tasks have no own IP | ✅ Per-task IP, VPC Flow Logs, PrivateLink |
| Port management | ⚠️ Dynamic host ports (messy) | ✅ Real ports, clean, no conflicts |
| Simplicity on small instances | ✅ Simple & dense | ⚠️ Must plan ENI limits |
| Migration to Fargate later | ❌ Must convert first | ✅ Already compatible |
| Modern AWS best practice | ⚠️ "Legacy" style | ✅ Recommended by AWS |

### ENI limit note (awsvpc)
A t3.medium fits only **~2 tasks** in awsvpc by default. Enabling **ENI trunking**
(`aws ecs put-account-setting-default --name awsvpcTrunking --value enabled`)
raises this to **~10 tasks** per t3.medium. So awsvpc can still be dense, but
trunking must be enabled.

### Decision for this project
- **Now (cost-sensitive, small t3.medium cluster, EC2): use `bridge`.** ✅
  - Small instances + 5–10 containers → bridge packs them tightly and keeps the
    instance count (min 2) low. awsvpc without trunking would force more instances
    (more cost); with trunking it adds complexity.
  - Isolation is already adequate: instances in private subnets, only the ALB can
    reach them, RDS in isolated subnets.
- **Switch to `awsvpc` when:**
  - You need a **per-service Security Group** (e.g., ai-grading must not be
    reachable by other services).
  - You plan to **migrate to Fargate** (no EC2 management).
  - You need **per-task IPs** for auditing / flow logs.

> Rule of thumb: **cheap + small EC2 cluster → `bridge`**;
> **strict isolation / Fargate path → `awsvpc` (with trunking for density)**.

