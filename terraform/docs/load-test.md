# Load Test — prove autoscaling works

Goal: push enough traffic to make one service's CPU cross **60%**, watch
Application Auto Scaling grow it from **1 → 2 tasks**, then watch it scale back
down after the load stops. Optionally see the EC2 ASG add an instance if tasks
need room.

---

## Where does the load test run? (important)

The **client** (the thing generating traffic) runs **outside the VPC** and hits
the **public HTTPS URL** exposed by the ALB (e.g. `https://api.your-email.com`).
The ALB is internet-facing, so you drive it from the internet side — never from
inside the private subnets.

Best places to run the client, in order:

| Where | Pros | Notes |
|---|---|---|
| **AWS CloudShell** (region ap-southeast-1) | Free, no setup, in-region low latency, high throughput | Open CloudShell in the AWS console; install `hey` or `k6`. **Recommended.** |
| **Small EC2 in ap-southeast-1** | Sustained high load, own bandwidth | Spin up a t3.small, run the test, terminate after. |
| **Your laptop** | Zero infra | Fine for a light demo; your home upload speed is the ceiling. |

> The **`watch-scaling.sh`** monitor can run anywhere with AWS credentials (it only
> calls AWS APIs) — laptop or a second CloudShell tab.

---

## Which endpoint to target (so CPU actually rises)

Autoscaling triggers on **CPU / memory**, so hit an endpoint that *does work per
request*:

- ✅ **`https://api.your-email.com/up`** (backend / PHP-FPM) — each request boots
  Laravel, so it's CPU-ish; good default. Even better: a real cheap API endpoint
  that runs app code (no writes).
- ✅ **`https://api.interview.your-email.com/health`** (Express) — does DB + S3 +
  backend probes, so it's relatively heavy per request.
- ⚠️ **`https://your-email.com/` (frontend)** — static nginx, extremely light; hard
  to push CPU high enough to scale. Not a good scaling demo.
- ⚠️ **`https://grading.your-email.com/health`** — intentionally cheap (no DB). Use a
  real grading endpoint if you want it to work, but avoid hitting paid OpenAI calls.

**Do not** load test endpoints that cost money per call (OpenAI grading, Stripe,
sending real email) or that write data.

---

## Run it

Two terminals.

**Terminal 1 — generate load** (from CloudShell/EC2/laptop):
```bash
cd terraform/scripts
chmod +x loadtest.sh watch-scaling.sh
# URL, duration(s), concurrency
./loadtest.sh https://api.your-email.com/up 180 80
```

**Terminal 2 — watch scaling** (anywhere with AWS creds):
```bash
cd terraform/scripts
./watch-scaling.sh your-project-name-prod-backend
```

### Alternative tool: k6 (if you prefer)
```bash
# install k6 (https://k6.io), then:
cat > load.js <<'EOF'
import http from 'k6/http';
import { sleep } from 'k6';
export const options = {
  stages: [
    { duration: '1m', target: 80 },  // ramp up
    { duration: '2m', target: 80 },  // hold (this is what triggers scale-out)
    { duration: '1m', target: 0 },   // ramp down (watch scale-in after)
  ],
};
export default function () {
  http.get('https://api.your-email.com/up');
  sleep(0.2);
}
EOF
k6 run load.js
```

---

## What you should observe

1. **~1–3 min in:** service CPU climbs past 60% (Terminal 2 shows it).
2. **App Auto Scaling** logs a scale-out activity; `desiredCount` goes **1 → 2**;
   a second task starts (`pending` briefly, then `running` = 2).
3. If the two tasks don't fit on existing instances, the **Capacity Provider**
   raises the **ASG** and a new EC2 instance joins (INSTANCE-layer scaling). The
   `scaling-monitor` Lambda would email you only if tasks got *stuck* pending.
4. **After load stops:** CPU falls; after the **300s scale-in cooldown**, the
   service returns **2 → 1**. The ASG scales in later; the **`ecs-drain` Lambda**
   drains the instance before it terminates (graceful, no stuck PENDING).

Tuning knobs if it doesn't scale: raise concurrency, target a heavier endpoint, or
lower the CPU target (`cpu_target` in the ecs-service module) for a more sensitive
demo.

---

## Cost & safety

- Scaling out adds tasks and possibly **one more EC2 instance for a while** —
  small, short-lived cost. It scales back automatically.
- Keep the test short (a few minutes). Terminate any EC2 client you created.
- This exercises the last checklist item in `deployment-preparation.md` §11
  ("load-test one service, watch it scale 1→2 and back").
