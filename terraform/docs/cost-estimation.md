# Cost Estimation

Region: **ap-southeast-1 (Singapore)**. On-demand pricing, **USD/month**, ~730 h/mo.
These are **planning estimates** — actual cost varies with traffic, storage growth,
and data transfer. Verify with the [AWS Pricing Calculator](https://calculator.aws).

> TL;DR typical steady-state (single-AZ RDS default): **~$325–395 / month**.
> Floor ~$275, busy ~$510+. Enabling Multi-AZ RDS adds ~$54/mo.

---

## How instances/tasks map to cost

- Compute cost is driven by the number of **EC2 instances** the ASG runs, NOT the
  number of services or tasks directly. Tasks are bin-packed onto instances.
- **Min 2 instances** (baseline, all services at 1 task).
- **~3 instances** when services scale toward max (memory-bound).
- **Max 5 instances** ceiling (rolling-deploy + burst headroom).

| Load | Instances | Why |
|---|---|---|
| Baseline (all services 1 task) | 2 | 5 tasks = 4096 MiB > one t3.medium (~3.8 GiB) |
| Typical peak (some services 2 tasks) | 3 | memory-bound |
| Full scale-out (all services 2 tasks) | 3–4 | +1 for deploy headroom |
| Ceiling | 5 | configured `asg_max_size` |

---

## Line items (typical month, 2–3 instances)

| Component | Spec | Est. $/mo | Notes |
|---|---|---:|---|
| **EC2 (ECS hosts)** | 2–3 × t3.medium (~$0.058/h) | **$85–127** | Biggest lever. Savings Plan ≈ −40%. |
| EBS (root vols) | 40 GB gp3 × instances | $8–12 | $0.096/GB-mo |
| **RDS PostgreSQL** | db.t3.medium **single-AZ** (~$0.085/h) | **$70** | Multi-AZ ≈ $124 (`rds_multi_az=true`, +$54). |
| RDS storage | 50 GB gp3 + backups | $15 | Grows with data. |
| AWS Backup (GFS) | RDS recovery points (30d/12w/12m) | $5–20 | Backup storage ~$0.05/GB-mo beyond free tier; grows with DB size & retention. |
| **ALB** | 1 ALB + LCUs | $22–30 | $0.0252/h + traffic LCUs. |
| **NAT Gateway** | 1 shared NAT | $45–60 | $0.059/h + $0.059/GB processed. |
| S3 | uploads + interview media + logs | $10–30 | Media grows; 90-day lifecycle set. |
| CloudWatch | logs + ~30 alarms + Insights + dashboard | $20–40 | Log volume dependent. |
| SQS + SNS | main + DLQ + email alerts | $0–5 | Mostly within free tier. |
| Lambda (scaling) | drain + monitor | ~$1 | Negligible. |
| ECR | image storage (~20 imgs) | $2–5 | Lifecycle keeps last 20. |
| Route53 | 1 zone + queries | ~$1 | $0.50/zone + queries. |
| ACM | TLS cert | $0 | Free with ACM. |
| Data transfer out | egress to internet | $10–40 | Traffic dependent. |
| **TOTAL (typical)** | | **~$325–395** | single-AZ RDS (default) |

### Scenarios
| Scenario | Est. $/mo |
|---|---:|
| **Floor** (2 instances, quiet, single-AZ RDS) | **~$250–280** |
| **Typical** (2–3 instances, single-AZ RDS — default) | **~$325–395** |
| **Typical + Multi-AZ RDS** (`rds_multi_az=true`) | **~$380–450** |
| **Busy / max scale** (4–5 instances, high traffic) | **~$510–630** |

---

## Ways to cut cost (biggest → smallest)

1. **Compute Savings Plan / EC2 Reserved (1-yr, no upfront)** → EC2 ~ **−40%**
   (saves ~$35–50/mo). Best single win once load is predictable.
2. **RDS Reserved Instance (1-yr)** → RDS ~ **−35–40%** (saves ~$45/mo).
3. **RDS single-AZ (current default)** → already saving ~$54/mo vs Multi-AZ.
   Trade-off: no automatic failover (rely on backups + PITR). Enable Multi-AZ
   (`rds_multi_az=true`) if DB uptime becomes critical.
4. **Add VPC interface endpoints** (ECR api/dkr, CloudWatch Logs, SSM, Secrets) to
   cut NAT data-processing charges if egress is heavy. Endpoints cost ~$7/endpoint/mo
   each, so only worth it above a few hundred GB of NAT traffic.
5. **Right-size log retention** (currently 30 days) and drop noisy debug logs.
6. **Consider ARM (t4g.medium) instances** → ~20% cheaper than t3.medium, if you
   build multi-arch images.
7. **Fargate Spot** for the queue worker (interruptible) — optional alternative.

> Prices as of 2026 planning; AWS list prices change. Always re-check the
> calculator before committing to Reserved/Savings Plans.
