"""
ECS instance drain Lambda.

Triggered by EventBridge on an ASG "EC2_INSTANCE_TERMINATING" lifecycle event.
When the EC2 Auto Scaling Group wants to terminate an instance (scale-in), this
Lambda:

  1. Finds the matching ECS container instance.
  2. Sets it to DRAINING so ECS reschedules its tasks onto other instances.
  3. Waits (sending lifecycle heartbeats) until the instance has no running
     tasks, then completes the lifecycle action so the instance terminates
     cleanly.
  4. If draining takes longer than one Lambda run, it re-invokes itself
     asynchronously (heartbeat keeps the instance in Terminating:Wait).

This is what prevents scale-in from getting "stuck" while tasks are still
running, and prevents tasks getting orphaned/PENDING during scale-down.
"""
import json
import os
import time

import boto3

ecs = boto3.client("ecs")
asg = boto3.client("autoscaling")
sns = boto3.client("sns")
lambda_client = boto3.client("lambda")

CLUSTER = os.environ["CLUSTER_NAME"]
SNS_TOPIC = os.environ.get("SNS_TOPIC_ARN", "")
POLL_INTERVAL = 20


def _notify(subject, message):
    if SNS_TOPIC:
        try:
            sns.publish(TopicArn=SNS_TOPIC, Subject=subject[:100], Message=message)
        except Exception as exc:  # noqa: BLE001
            print(f"SNS publish failed: {exc}")


def _find_container_instance(ec2_instance_id):
    """Return the ECS container instance ARN for an EC2 instance id, or None."""
    paginator = ecs.get_paginator("list_container_instances")
    for page in paginator.paginate(cluster=CLUSTER):
        arns = page.get("containerInstanceArns", [])
        if not arns:
            continue
        described = ecs.describe_container_instances(
            cluster=CLUSTER, containerInstances=arns
        )["containerInstances"]
        for ci in described:
            if ci["ec2InstanceId"] == ec2_instance_id:
                return ci["containerInstanceArn"]
    return None


def _running_task_count(container_instance_arn):
    ci = ecs.describe_container_instances(
        cluster=CLUSTER, containerInstances=[container_instance_arn]
    )["containerInstances"]
    if not ci:
        return 0
    return ci[0]["runningTasksCount"] + ci[0]["pendingTasksCount"]


def _complete(asg_name, hook_name, instance_id, token, result="CONTINUE"):
    params = dict(
        AutoScalingGroupName=asg_name,
        LifecycleHookName=hook_name,
        LifecycleActionResult=result,
        InstanceId=instance_id,
    )
    if token:
        params["LifecycleActionToken"] = token
    asg.complete_lifecycle_action(**params)


def handler(event, context):
    print(json.dumps(event))
    detail = event.get("detail", {})

    instance_id = detail.get("EC2InstanceId")
    asg_name = detail.get("AutoScalingGroupName")
    hook_name = detail.get("LifecycleHookName")
    token = detail.get("LifecycleActionToken")

    if not (instance_id and asg_name and hook_name):
        print("Not a lifecycle event; ignoring.")
        return

    ci_arn = _find_container_instance(instance_id)
    if not ci_arn:
        # Instance never joined ECS (or already gone) -> let it terminate.
        print(f"No ECS container instance for {instance_id}; completing.")
        _complete(asg_name, hook_name, instance_id, token)
        return

    # Put the instance into DRAINING so ECS moves tasks off it.
    ecs.update_container_instances_state(
        cluster=CLUSTER, containerInstances=[ci_arn], status="DRAINING"
    )
    print(f"Draining {ci_arn} ({instance_id})")

    # Poll until drained or until we are near the Lambda timeout.
    while True:
        remaining_ms = context.get_remaining_time_in_millis()
        tasks = _running_task_count(ci_arn)
        print(f"{instance_id}: {tasks} task(s) still on instance")

        if tasks == 0:
            _complete(asg_name, hook_name, instance_id, token)
            print(f"{instance_id} drained; termination allowed.")
            return

        # Keep the lifecycle action alive.
        try:
            asg.record_lifecycle_action_heartbeat(
                AutoScalingGroupName=asg_name,
                LifecycleHookName=hook_name,
                InstanceId=instance_id,
                **({"LifecycleActionToken": token} if token else {}),
            )
        except Exception as exc:  # noqa: BLE001
            print(f"heartbeat failed: {exc}")

        # If we're about to time out, hand off to a fresh invocation.
        if remaining_ms < (POLL_INTERVAL + 10) * 1000:
            print("Approaching timeout; re-invoking to continue draining.")
            lambda_client.invoke(
                FunctionName=context.function_name,
                InvocationType="Event",
                Payload=json.dumps(event).encode(),
            )
            return

        time.sleep(POLL_INTERVAL)
