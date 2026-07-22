# CI/CD — recommended flow & rationale

## Recommended: GitHub Actions + OIDC → ECR → ECS rolling deploy

This is the best fit for the infrastructure in this repo.

### Why this design
- **OIDC, not access keys.** `enable_github_oidc = true` creates a role GitHub
  assumes per-run via short-lived tokens. No AWS secrets stored in GitHub.
- **Build once, tag twice.** Each build pushes `:<git-sha>` (immutable, for
  rollback/audit) and `:production-latest` (the mutable tag the ECS task
  definitions reference). Deploy = `update-service --force-new-deployment`, which
  re-pulls `:production-latest`. This keeps Terraform authoritative over the task
  definition (env/secrets/sizing) while CI owns image rollout — no state drift.
- **Safe deploys.** The ECS **deployment circuit breaker** (enabled in the
  service module) auto-rolls-back a failed deployment. `aws ecs wait
  services-stable` makes the workflow fail loudly if it doesn't converge.
- **Migrations first.** The backend workflow runs `php artisan migrate --force`
  as a **one-off ECS task** before rolling the web/queue services, so multiple
  starting tasks don't race on migrations. ai-grading (alembic) and ai-interview
  (sequelize) apply migrations in their entrypoints on a single rolling task.

### Setup (once)
1. `terraform apply -var enable_github_oidc=true -var 'github_repositories=["ORG/your-project-name-backend","ORG/your-project-name-frontend","ORG/telephony-ai-grading","ORG/your-project-name-ai-interview"]'`
2. Copy the output `github_deploy_role_arn` into each repo:
   **Settings → Secrets and variables → Actions → Variables** → `AWS_DEPLOY_ROLE_ARN`.
3. Copy each `deploy-*.yml` into that repo's `.github/workflows/`.
4. For ai-interview also add repo **secrets** `NEXT_PUBLIC_SOCKET_AUTH_TOKEN`,
   `NEXT_PUBLIC_SENTRY_DSN` (baked at build).

### Branching model (suggested)
```
feature/* ──PR──▶ staging ──(soak/QA)──▶ production
                    │                        │
             staging workflow          deploy-*.yml (this folder)
```
Keep the existing staging Docker-Hub/SSH workflows if you still run a VM staging
env, or replicate these ECS workflows with a `your-project-name-staging-*` cluster.

## Alternatives (and why not, here)
- **AWS CodePipeline + CodeBuild + CodeDeploy (blue/green).** More AWS-native and
  supports blue/green with ALB test listeners. Heavier to wire; worth it later if
  you want zero-downtime blue/green with automated canary. The current rolling
  deploy + circuit breaker is already safe and much simpler.
- **Terraform-driven deploys** (`terraform apply` sets `service_image_tags`). Clean
  GitOps but couples app CI to infra state/locks and slows deploys. Prefer the
  `update-service` approach above; reserve Terraform for infra changes.
- **Docker Hub + SSH/compose** (your current setup). Replaced by ECR + ECS here;
  no VM to SSH into, autoscaling and rollback are managed.

## Rollback
```bash
# Point the service back at a known-good SHA image and redeploy:
aws ecs update-service --cluster your-project-name-prod-cluster \
  --service your-project-name-prod-backend --force-new-deployment
# (or re-tag that SHA as production-latest, or re-run the older workflow run)
```
The circuit breaker also rolls back automatically on a failed deploy.
```
