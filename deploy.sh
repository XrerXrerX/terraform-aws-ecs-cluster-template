#!/usr/bin/env bash
# ===========================================================================
# infra-template deploy helper — run ONE step at a time so you learn the flow.
#
# Usage:  bash deploy.sh <command> [arg]
#
# RECOMMENDED ORDER (run each line yourself, in this order):
#   bash deploy.sh ecr                     # 1. create ONLY the ECR repos (cheap)
#   bash deploy.sh login                   # 2. docker login to ECR
#   bash deploy.sh build-push ai-interview # 3. build+push one service...
#   bash deploy.sh build-push all          #    ...or all of them at once
#   bash deploy.sh apply                   # 4. full terraform apply (RDS, ALB, ECS...)
#   bash deploy.sh secrets-interview       # 5a. auto-set the matched service secrets
#   bash deploy.sh secrets-list            # 5b. show the OTHER secrets you must set manually
#   bash deploy.sh db-init                 # 6. create non-default databases on RDS
#   bash deploy.sh rollout all             # 7. force services to pull + read new secrets
#   bash deploy.sh status                  # 8. check running vs desired
#   bash deploy.sh verify                  # 9. curl all public endpoints
#
# Override defaults via env, e.g.:  AWS_REGION=us-east-1 bash deploy.sh ecr
# Point at your service source tree: SERVICES_DIR=/path/to/repos bash deploy.sh build-push all
# ===========================================================================
set -euo pipefail
export MSYS_NO_PATHCONV=1   # stop Git Bash mangling /<project>/... paths

# ------------------------------- config ------------------------------------
AWS_REGION="${AWS_REGION:-ap-southeast-1}"
PROJECT="${PROJECT:-your-project-name}"
ENVIRONMENT="${ENVIRONMENT:-prod}"
ROOT_DOMAIN="${ROOT_DOMAIN:-YOUR-DOMAIN}"
IMAGE_CHANNEL="${IMAGE_CHANNEL:-production}"   # image tag channel -> "<channel>-latest"

CLUSTER="${PROJECT}-${ENVIRONMENT}-cluster"
SSM_PREFIX="/${PROJECT}-${ENVIRONMENT}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$ROOT_DIR/terraform"

# ECS service short-names (used by rollout/status; must match the terraform modules).
ALL_SERVICES="frontend backend backend-queue ai-grading ai-interview"

# ---- Service build map (EDIT THIS to match your repo) ---------------------
# Where the service *source* folders live. Defaults to the parent of this
# script (i.e. the repo root, one level above infra-template/).
SERVICES_DIR="${SERVICES_DIR:-$(cd "$ROOT_DIR/.." && pwd)}"

# Images to build for `build-push all`. Each name is also the ECR repo suffix:
#   <account>.dkr.ecr.<region>.amazonaws.com/<PROJECT>/<name>
BUILD_SERVICES=(frontend backend ai-grading ai-interview)

# ecr-name -> source subdir (relative to SERVICES_DIR)
declare -A SVC_DIR=(
  [frontend]="your-project-name-frontend"
  [backend]="your-project-name-backend"
  [ai-grading]="telephony-ai-grading"
  [ai-interview]="your-project-name-ai-interview"
)

# ecr-name -> Dockerfile (relative to the service dir)
declare -A SVC_DOCKERFILE=(
  [frontend]="Dockerfile.production"
  [backend]="Dockerfile.production"
  [ai-grading]="Dockerfile"
  [ai-interview]="Dockerfile"
)

# ecr-name -> extra docker build args (optional; space-separated). Domains are
# derived from ROOT_DOMAIN so changing the domain "just works".
declare -A SVC_BUILD_ARGS=(
  [frontend]="--build-arg VITE_API_URL=https://api.${ROOT_DOMAIN}"
  [backend]=""
  [ai-grading]=""
  [ai-interview]="--build-arg NEXT_PUBLIC_API_URL=https://api.interview.${ROOT_DOMAIN} --build-arg NEXT_PUBLIC_FRONTEND_URL=https://${ROOT_DOMAIN} --build-arg NEXT_PUBLIC_SOCKET_AUTH_TOKEN= --build-arg NEXT_PUBLIC_SENTRY_DSN="
)

# DB bootstrap config (databases RDS does NOT create automatically)
DB_USER="${DB_USER:-rhadmin}"
DEFAULT_DB="${DEFAULT_DB:-your-project-name}"
CREATE_DBS="${CREATE_DBS:-ai_grading ai_interview}"

# ------------------------------- helpers -----------------------------------
banner() { echo; echo "==================================================================="; echo ">> $*"; echo "==================================================================="; }
acct()   { aws sts get-caller-identity --query Account --output text; }
reg()    { echo "$(acct).dkr.ecr.${AWS_REGION}.amazonaws.com"; }
sha()    { ( cd "$1" && git rev-parse --short HEAD 2>/dev/null ) || echo "manual"; }

ecr_login() {
  banner "ECR login  (region=$AWS_REGION)"
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$(reg)"
}

# build_push <ecr-name> — looks up SVC_DIR / SVC_DOCKERFILE / SVC_BUILD_ARGS.
build_push() {
  local name="$1"
  local sub="${SVC_DIR[$name]:-}"
  [ -n "$sub" ] || { echo "unknown service '$name'. known: ${!SVC_DIR[*]}"; exit 1; }

  local dir="$SERVICES_DIR/$sub"
  local dockerfile="${SVC_DOCKERFILE[$name]:-Dockerfile}"
  [ -d "$dir" ] || { echo "ERROR: service source not found: $dir  (set SERVICES_DIR or fix SVC_DIR[$name])"; exit 1; }

  local extra=()
  read -ra extra <<< "${SVC_BUILD_ARGS[$name]:-}" || true

  local REG TAG
  REG="$(reg)"; TAG="$(sha "$dir")"
  banner "Build & push: $name   (tags: ${IMAGE_CHANNEL}-latest, $TAG)   src: $dir/$dockerfile"
  # cd into the dir + context '.' so docker.exe gets a valid path even under
  # MSYS_NO_PATHCONV (which would otherwise pass an unusable /c/... path).
  ( cd "$dir" && docker build --platform linux/amd64 -f "$dockerfile" "${extra[@]}" \
      -t "$REG/$PROJECT/$name:${IMAGE_CHANNEL}-latest" \
      -t "$REG/$PROJECT/$name:$TAG" . )
  docker push "$REG/$PROJECT/$name:${IMAGE_CHANNEL}-latest"
  docker push "$REG/$PROJECT/$name:$TAG"
}

# --------------------------- terraform steps -------------------------------
# Use (cd ... && terraform) instead of -chdir so it works under MSYS_NO_PATHCONV
# (native terraform.exe doesn't understand /c/... MSYS-style paths).
tf_ecr() {
  banner "Terraform: create ONLY the ECR repos"
  ( cd "$TF_DIR" && terraform init -input=false && terraform apply -target='aws_ecr_repository.this' -target='aws_ecr_lifecycle_policy.this' )
}
tf_apply() {
  banner "Terraform: FULL apply (VPC, RDS, ALB, ECS, Lambdas, alarms...)"
  ( cd "$TF_DIR" && terraform init -input=false && terraform apply )
}

# ------------------------------- secrets -----------------------------------
secrets_interview() {
  banner "Set the 3 interview secrets (auto-generated, matching pair)"
  local KEY SECRET
  KEY="$(openssl rand -hex 24)"
  SECRET="$(openssl rand -hex 32)"
  aws ssm put-parameter --overwrite --type SecureString --region "$AWS_REGION" \
    --name "$SSM_PREFIX/INTERVIEW_SESSION_CREATE_API_KEY" --value "$KEY"
  aws ssm put-parameter --overwrite --type SecureString --region "$AWS_REGION" \
    --name "$SSM_PREFIX/AI_INTERVIEW_API_KEY" --value "$KEY"          # backend side (must match)
  aws ssm put-parameter --overwrite --type SecureString --region "$AWS_REGION" \
    --name "$SSM_PREFIX/AI_INTERVIEW_INTERNAL_SECRET" --value "$SECRET"
  echo "OK: INTERVIEW_SESSION_CREATE_API_KEY == AI_INTERVIEW_API_KEY, and AI_INTERVIEW_INTERNAL_SECRET set."
}

secrets_list() {
  banner "Secrets you must set MANUALLY (real values) — placeholders are 'CHANGEME'"
  cat <<EOF
Set each with:
  aws ssm put-parameter --overwrite --type SecureString --region $AWS_REGION \\
    --name $SSM_PREFIX/<NAME> --value '<REAL_VALUE>'

Backend (Laravel):
  APP_KEY                 (php artisan key:generate --show  -> base64:...)
  JWT_SECRET
  STRIPE_SECRET_KEY, STRIPE_WEBHOOK_SECRET
  PAYPAL_CLIENT_ID, PAYPAL_CLIENT_SECRET, PAYPAL_WEBHOOK_ID   (PAYPAL_MODE=live set via terraform)
  CRON_SECRET
  (Email uses MAIL_MAILER=ses via task role -> NO MAIL_USERNAME/MAIL_PASSWORD needed)
ai-grading:
  OPENAI_API_KEY

Auto-generated already (no action): DB_PASSWORD, AI_GRADING_DATABASE_URL, AI_INTERVIEW_DATABASE_URL
Auto-set via 'secrets-interview': INTERVIEW_SESSION_CREATE_API_KEY, AI_INTERVIEW_API_KEY, AI_INTERVIEW_INTERNAL_SECRET

Check what is still a placeholder:
  for p in \$(aws ssm get-parameters-by-path --path $SSM_PREFIX --region $AWS_REGION --query 'Parameters[].Name' --output text); do
    v=\$(aws ssm get-parameter --name "\$p" --with-decryption --region $AWS_REGION --query Parameter.Value --output text)
    [ "\$v" = "CHANGEME" ] && echo "STILL PLACEHOLDER: \$p"
  done
EOF
}

# ------------------------------- db init -----------------------------------
# Fully automatic: creates the non-default databases on RDS by running psql
# (via Docker) on an ECS instance INSIDE the VPC, driven by SSM Send-Command.
# Idempotent — safe to re-run. Requires: terraform applied, ASG instance up.
db_init() {
  banner "Create databases ($CREATE_DBS) on RDS — automatic via SSM"

  local RDS DB_PW IID
  RDS="$(cd "$TF_DIR" && terraform output -raw rds_endpoint 2>/dev/null || true)"
  [ -z "$RDS" ] && { echo "ERROR: no rds_endpoint output. Run 'apply' first."; exit 1; }

  DB_PW="$(aws ssm get-parameter --name "$SSM_PREFIX/DB_PASSWORD" --with-decryption \
            --region "$AWS_REGION" --query Parameter.Value --output text)"

  IID="$(aws ec2 describe-instances --region "$AWS_REGION" \
          --filters "Name=tag:Name,Values=${PROJECT}-${ENVIRONMENT}-ecs-instance" \
                    "Name=instance-state-name,Values=running" \
          --query 'Reservations[0].Instances[0].InstanceId' --output text)"
  [ -z "$IID" ] || [ "$IID" = "None" ] && { echo "ERROR: no running ECS instance found (apply + wait for ASG)."; exit 1; }
  echo "instance=$IID  rds=$RDS  dbs='$CREATE_DBS'"

  # Remote script: $DB_PW/$RDS/... expand locally now; \$db expands on the host.
  local remote
  remote=$(cat <<EOF
set -e
for db in $CREATE_DBS; do
  if docker run --rm -e PGPASSWORD='$DB_PW' postgres:16-alpine \
       psql -tAc "SELECT 1 FROM pg_database WHERE datname='\$db'" \
       "host=$RDS user=$DB_USER dbname=$DEFAULT_DB" | grep -q 1; then
    echo "exists: \$db"
  else
    docker run --rm -e PGPASSWORD='$DB_PW' postgres:16-alpine \
       psql -c "CREATE DATABASE \$db" \
       "host=$RDS user=$DB_USER dbname=$DEFAULT_DB"
    echo "created: \$db"
  fi
done
EOF
)

  # base64 the script so the SSM parameter JSON needs zero escaping.
  local b64 params cid
  b64="$(printf '%s' "$remote" | base64 | tr -d '\n')"
  params='{"commands":["echo '"$b64"' | base64 -d | bash"]}'

  cid="$(aws ssm send-command --region "$AWS_REGION" \
          --document-name AWS-RunShellScript \
          --comment "${PROJECT} db bootstrap" \
          --instance-ids "$IID" \
          --parameters "$params" \
          --query 'Command.CommandId' --output text)"
  echo "SSM command: $cid — waiting..."
  aws ssm wait command-executed --command-id "$cid" --instance-id "$IID" --region "$AWS_REGION" || true

  echo "--- status ---"
  aws ssm get-command-invocation --command-id "$cid" --instance-id "$IID" --region "$AWS_REGION" --query 'Status' --output text
  echo "--- stdout ---"
  aws ssm get-command-invocation --command-id "$cid" --instance-id "$IID" --region "$AWS_REGION" --query 'StandardOutputContent' --output text
  echo "--- stderr ---"
  aws ssm get-command-invocation --command-id "$cid" --instance-id "$IID" --region "$AWS_REGION" --query 'StandardErrorContent' --output text
}

# ------------------------------ rollout/status -----------------------------
rollout() {
  local target="${1:-all}" services
  [ "$target" = all ] && services="$ALL_SERVICES" || services="$target"
  for s in $services; do
    banner "Rollout: ${PROJECT}-${ENVIRONMENT}-${s}"
    aws ecs update-service --cluster "$CLUSTER" --region "$AWS_REGION" \
      --service "${PROJECT}-${ENVIRONMENT}-${s}" --force-new-deployment >/dev/null
    echo "triggered."
  done
}

status() {
  banner "ECS service status"
  local names=""
  for s in $ALL_SERVICES; do names="$names ${PROJECT}-${ENVIRONMENT}-${s}"; done
  aws ecs describe-services --cluster "$CLUSTER" --region "$AWS_REGION" --services $names \
    --query 'services[].{name:serviceName,desired:desiredCount,running:runningCount,status:status}' \
    --output table
}

verify() {
  banner "Endpoint smoke test"
  for u in "https://${ROOT_DOMAIN}" "https://api.${ROOT_DOMAIN}/up" \
           "https://grading.${ROOT_DOMAIN}/health" "https://api.interview.${ROOT_DOMAIN}/health" \
           "https://interview.${ROOT_DOMAIN}"; do
    printf "%-45s -> " "$u"
    curl -s -o /dev/null -w "%{http_code}\n" --max-time 10 "$u" || echo "unreachable"
  done
}

usage() {
  # print the leading comment block (after the shebang) until the first non-comment line.
  # Check /^#/ on the ORIGINAL line, then strip "# " from a copy — otherwise the
  # stripped $0 would trip the "non-comment" exit test on the very first line.
  awk 'NR==1{next} /^#/{s=$0; sub(/^# ?/,"",s); print s; next} {exit}' "${BASH_SOURCE[0]}"
}

# ------------------------------- dispatch ----------------------------------
cmd="${1:-help}"; shift || true
case "$cmd" in
  ecr)                tf_ecr ;;
  login)              ecr_login ;;
  build-push)
    ecr_login
    target="${1:-all}"
    if [ "$target" = all ]; then
      for s in "${BUILD_SERVICES[@]}"; do build_push "$s"; done
    else
      build_push "$target"
    fi ;;
  apply)              tf_apply ;;
  secrets-interview)  secrets_interview ;;
  secrets-list)       secrets_list ;;
  db-init)            db_init ;;
  rollout)            rollout "${1:-all}" ;;
  status)             status ;;
  verify)             verify ;;
  help|*)             usage ;;
esac
