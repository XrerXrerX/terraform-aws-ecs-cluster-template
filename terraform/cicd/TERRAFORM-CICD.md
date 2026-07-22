# Terraform CI/CD — GitHub Actions + OIDC (setup & run)

Automates `terraform plan` (on PR) and `terraform apply` (on merge, **after manual
approval**) — keyless via GitHub OIDC. This is for the **infrastructure**; app
image deploys stay in the separate `cicd/deploy-*.yml` workflows.

```
PR (touches terraform/) ──▶ terraform-plan.yml
     fmt-check · init · validate · tfsec · plan ──▶ plan posted as PR comment
                              │
                       merge to main
                              │
                    terraform-apply.yml
        job "plan"  ──▶  job "apply" (Environment: prod = required approval)
                              │  reviewer approves
                       terraform apply <reviewed plan>
```

---

## Prerequisites (one-time bootstrap — done locally by an admin)

These must exist **before** the pipeline can run (chicken-and-egg): the pipeline
needs remote state + the OIDC role, and those are created by a first local apply.

### 1. Remote state backend (S3 + DynamoDB)
```bash
aws s3api create-bucket --bucket your-project-name-tfstate-prod --region ap-southeast-1 \
  --create-bucket-configuration LocationConstraint=ap-southeast-1
aws s3api put-bucket-versioning --bucket your-project-name-tfstate-prod \
  --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket your-project-name-tfstate-prod \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws dynamodb create-table --table-name your-project-name-tflock-prod \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST --region ap-southeast-1
```
Then uncomment the `backend "s3"` block in `versions.tf` and run
`terraform init -migrate-state` locally.

### 2. Create the Terraform-CI OIDC role (local apply, once)
In `terraform.tfvars`:
```hcl
enable_terraform_oidc = true
terraform_repository  = "your-space-/your-project-name-infra"   # the repo holding terraform/
# If a GitHub OIDC provider already exists in the account, add:
# github_oidc_provider_arn = "arn:aws:iam::<acct>:oidc-provider/token.actions.githubusercontent.com"
```
Apply locally, then grab the role ARN:
```bash
terraform apply
terraform output github_terraform_role_arn
# arn:aws:iam::<acct>:role/your-project-name-prod-github-terraform
```

### 3. Configure the GitHub repo (the infra repo)
- **Actions Variable:** Settings → Secrets and variables → Actions → **Variables** →
  add `AWS_TF_ROLE_ARN` = the role ARN from step 2.
- **Environment (approval gate):** Settings → **Environments** → **New environment**
  → name it **`prod`** → enable **Required reviewers** → add yourself/your team.
  (This is what pauses `apply` until someone approves.)

### 4. Add the workflows
Copy into the infra repo:
```
cicd/terraform-plan.yml   ->  .github/workflows/terraform-plan.yml
cicd/terraform-apply.yml  ->  .github/workflows/terraform-apply.yml
```
The workflows assume Terraform lives in `terraform/`. If it's at repo root, change
`TF_DIR` and the `paths:` filters accordingly.

---

## How to run (day-to-day)

1. **Make an infra change** on a branch (edit anything under `terraform/`).
2. **Open a PR** → `terraform-plan.yml` runs automatically → the **plan appears as a
   PR comment**. Review it (and the tfsec findings in the Actions log).
3. **Merge to `main`** → `terraform-apply.yml` starts:
   - Job **plan** runs and uploads the plan.
   - Job **apply** shows as **Waiting** — go to the run → **Review deployments** →
     approve the **`prod`** environment.
   - On approval, `terraform apply` runs the reviewed plan.
4. **Manual run:** Actions → *Terraform Apply* → **Run workflow** (`workflow_dispatch`)
   for out-of-band applies (still gated by approval).

---

## Security & good practices baked in
- **Keyless** (OIDC) — no AWS keys in GitHub.
- Terraform role is **repo-restricted** (OIDC `sub`) and **admin-scoped only because
  it must create IAM/VPC/RDS**; real protection is the **`prod` Environment approval**.
- `apply` runs the **exact plan** produced in the same run (uploaded artifact).
- **Concurrency lock** prevents two applies at once (plus S3/DynamoDB state lock).
- PR gets `fmt -check`, `validate`, `tfsec` before anyone can merge.

### Optional tightening
- Restrict the role trust `sub` to `repo:<repo>:pull_request` + `repo:<repo>:environment:prod`
  (edit `github_terraform_assume` in `cicd_oidc.tf`) instead of `:*`.
- Add branch protection on `main` (require the plan check to pass + PR review).
- Add `tflint` and `checkov` steps.
- Make tfsec blocking (`soft_fail: false`) once the codebase is clean.

---

## Troubleshooting
| Symptom | Fix |
|---|---|
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | `AWS_TF_ROLE_ARN` wrong, or `terraform_repository` sub doesn't match the repo. |
| `EntityAlreadyExists: ...oidc-provider...` on apply | A GitHub OIDC provider already exists → set `github_oidc_provider_arn` and re-apply. |
| Apply job never starts | The `prod` Environment has no reviewer / not approved. Approve under "Review deployments". |
| `Error acquiring the state lock` | A previous run is stuck → check DynamoDB lock; `terraform force-unlock <id>` if truly orphaned. |
| Plan/apply differ | Someone changed infra manually (drift) or merged another PR — re-run; consider scheduled drift detection. |
