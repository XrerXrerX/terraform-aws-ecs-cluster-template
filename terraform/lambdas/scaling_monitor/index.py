"""
ECS scaling monitor Lambda (scheduled, every 2 minutes).

Purpose: detect and unblock the "scaled up but tasks stuck PENDING / scale-down
won't settle" situations, and alert on them.

It:
  1. Scans all services in the cluster for a gap between desiredCount and
     runningCount and for recent "unable to place a task because no container
     instance met all of its requirements" service events (insufficient EC2
     capacity).
  2. If capacity is the bottleneck, it nudges the ASG desired capacity up by
     one (bounded by the ASG max) so the Capacity Provider / tasks can place.
  3. Flags container instances stuck in DRAINING for a long time.
  4. Publishes a single consolidated SNS alert when anything is wrong.

This complements (does not replace) the Capacity Provider managed scaling and
the drain Lambda; it is the safety net you asked for.
"""
import os
import time

import boto3

ecs = boto3.client("ecs")
asg = boto3.client("autoscaling")
sns = boto3.client("sns")

CLUSTER = os.environ["CLUSTER_NAME"]
ASG_NAME = os.environ["ASG_NAME"]
SNS_TOPIC = os.environ["SNS_TOPIC_ARN"]
ASG_MAX = int(os.environ.get("ASG_MAX_SIZE", "5"))

CAPACITY_HINT = "unable to place a task because no container instance met"
DRAINING_STUCK_SECONDS = 600


def _services():
    out = []
    paginator = ecs.get_paginator("list_services")
    for page in paginator.paginate(cluster=CLUSTER):
        arns = page.get("serviceArns", [])
        for i in range(0, len(arns), 10):
            out.extend(
                ecs.describe_services(cluster=CLUSTER, services=arns[i : i + 10])[
                    "services"
                ]
            )
    return out


def _capacity_starved(services):
    starved = []
    now = time.time()
    for svc in services:
        gap = svc["desiredCount"] - svc["runningCount"]
        recent_capacity_event = any(
            CAPACITY_HINT in e["message"]
            and (now - e["createdAt"].timestamp()) < 300
            for e in svc.get("events", [])[:5]
        )
        if gap > 0 and recent_capacity_event:
            starved.append((svc["serviceName"], gap))
    return starved


def _draining_stuck():
    stuck = []
    arns = ecs.list_container_instances(cluster=CLUSTER, status="DRAINING").get(
        "containerInstanceArns", []
    )
    if not arns:
        return stuck
    for ci in ecs.describe_container_instances(
        cluster=CLUSTER, containerInstances=arns
    )["containerInstances"]:
        busy = ci["runningTasksCount"] + ci["pendingTasksCount"]
        if busy > 0:
            stuck.append((ci["ec2InstanceId"], busy))
    return stuck


def _bump_asg():
    group = asg.describe_auto_scaling_groups(AutoScalingGroupNames=[ASG_NAME])[
        "AutoScalingGroups"
    ][0]
    current = group["DesiredCapacity"]
    if current >= min(group["MaxSize"], ASG_MAX):
        return current, current  # already at ceiling
    new = current + 1
    asg.set_desired_capacity(
        AutoScalingGroupName=ASG_NAME, DesiredCapacity=new, HonorCooldown=False
    )
    return current, new


def handler(event, context):
    services = _services()
    starved = _capacity_starved(services)
    stuck = _draining_stuck()

    messages = []

    if starved:
        old, new = _bump_asg()
        detail = ", ".join(f"{name} (short {gap})" for name, gap in starved)
        if new > old:
            messages.append(
                f"Tasks PENDING due to insufficient EC2 capacity: {detail}. "
                f"Increased ASG desired capacity {old} -> {new}."
            )
        else:
            messages.append(
                f"Tasks PENDING due to insufficient EC2 capacity: {detail}. "
                f"ASG already at max ({old}); manual intervention may be needed."
            )

    if stuck:
        detail = ", ".join(f"{iid} ({n} tasks)" for iid, n in stuck)
        messages.append(
            f"Container instance(s) stuck DRAINING with running tasks: {detail}."
        )

    if messages:
        body = "\n\n".join(messages)
        print(body)
        sns.publish(
            TopicArn=SNS_TOPIC,
            Subject=f"[{CLUSTER}] ECS scaling attention required",
            Message=body,
        )
    else:
        print("No scaling issues detected.")

    return {"starved": len(starved), "stuck": len(stuck)}
