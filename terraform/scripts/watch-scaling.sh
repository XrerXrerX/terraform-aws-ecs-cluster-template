#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Watch autoscaling react during a load test. Run this in a SEPARATE terminal
# (from anywhere with AWS creds — your laptop or CloudShell) while loadtest.sh
# runs. Refreshes every 15s.
#
# Usage: ./watch-scaling.sh [service-name] [cluster] [asg-name]
#   defaults target the backend service on the prod cluster.
# ---------------------------------------------------------------------------
set -euo pipefail

SERVICE="${1:-your-project-name-prod-backend}"
CLUSTER="${2:-your-project-name-prod-cluster}"
ASG="${3:-your-project-name-prod-ecs-asg}"

while true; do
  clear
  echo "==== $(date -u +%H:%M:%SZ)  service=$SERVICE ===="

  echo "-- ECS service (SERVICE-layer autoscaling: expect running 1 -> 2) --"
  aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount}' \
    --output table

  echo "-- Service CPU (target tracking fires at 60%) --"
  aws cloudwatch get-metric-statistics --namespace AWS/ECS --metric-name CPUUtilization \
    --dimensions Name=ClusterName,Value="$CLUSTER" Name=ServiceName,Value="$SERVICE" \
    --start-time "$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-5M +%Y-%m-%dT%H:%M:%SZ)" \
    --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --period 60 --statistics Average \
    --query 'sort_by(Datapoints,&Timestamp)[-3:].{t:Timestamp,cpu:Average}' --output table 2>/dev/null || true

  echo "-- Recent App Auto Scaling activity --"
  aws application-autoscaling describe-scaling-activities \
    --service-namespace ecs \
    --resource-id "service/$CLUSTER/$SERVICE" \
    --max-results 3 \
    --query 'ScalingActivities[].{when:StartTime,desc:Description,status:StatusCode}' \
    --output table 2>/dev/null || true

  echo "-- EC2 ASG (INSTANCE-layer: may grow if tasks need room) --"
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query 'AutoScalingGroups[0].{min:MinSize,desired:DesiredCapacity,max:MaxSize,instances:length(Instances)}' \
    --output table

  sleep 15
done
