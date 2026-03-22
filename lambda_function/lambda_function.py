"""
lambda_function.py
------------------
AWS Lambda function triggered by a Sumo Logic alert (via SNS or webhook).

Responsibilities:
  1. Parse the incoming alert payload
  2. Restart the specified EC2 instance
  3. Log every action to CloudWatch (automatic via print/logging)
  4. Send a notification to an SNS topic confirming the remediation
"""

import json
import logging
import os
import boto3
from botocore.exceptions import ClientError
from datetime import datetime, timezone

# ── Logging ──────────────────────────────────────────────────────────────────
logger = logging.getLogger()
logger.setLevel(logging.INFO)

# ── Environment variables (set in Lambda console or Terraform) ────────────────
EC2_INSTANCE_ID = os.environ.get("EC2_INSTANCE_ID", "i-0123456789abcdef0")
SNS_TOPIC_ARN   = os.environ.get("SNS_TOPIC_ARN",   "arn:aws:sns:us-east-1:123456789012:web-app-alerts")
AWS_REGION      = os.environ.get("AWS_REGION",       "us-east-1")

# ── AWS clients ───────────────────────────────────────────────────────────────
ec2_client = boto3.client("ec2", region_name=AWS_REGION)
sns_client = boto3.client("sns", region_name=AWS_REGION)


# ─────────────────────────────────────────────────────────────────────────────
def get_instance_state(instance_id: str) -> str:
    """Return the current state of an EC2 instance."""
    response = ec2_client.describe_instances(InstanceIds=[instance_id])
    state = (
        response["Reservations"][0]["Instances"][0]["State"]["Name"]
    )
    return state


def restart_ec2_instance(instance_id: str) -> dict:
    """
    Stop (if running) then start the EC2 instance.
    Returns a summary dict with before/after states.
    """
    state_before = get_instance_state(instance_id)
    logger.info("Instance %s current state: %s", instance_id, state_before)

    if state_before == "running":
        logger.info("Stopping instance %s ...", instance_id)
        ec2_client.stop_instances(InstanceIds=[instance_id])

        # Wait until stopped
        waiter = ec2_client.get_waiter("instance_stopped")
        waiter.wait(InstanceIds=[instance_id])
        logger.info("Instance %s stopped.", instance_id)

    logger.info("Starting instance %s ...", instance_id)
    ec2_client.start_instances(InstanceIds=[instance_id])

    # Wait until running
    waiter = ec2_client.get_waiter("instance_running")
    waiter.wait(InstanceIds=[instance_id])

    state_after = get_instance_state(instance_id)
    logger.info("Instance %s is now: %s", instance_id, state_after)

    return {
        "instance_id":   instance_id,
        "state_before":  state_before,
        "state_after":   state_after,
        "restarted_at":  datetime.now(timezone.utc).isoformat(),
    }


def send_sns_notification(topic_arn: str, subject: str, message: str) -> None:
    """Publish a notification to the given SNS topic."""
    sns_client.publish(
        TopicArn=topic_arn,
        Subject=subject,
        Message=message,
    )
    logger.info("SNS notification sent to %s", topic_arn)


# ─────────────────────────────────────────────────────────────────────────────
def lambda_handler(event: dict, context) -> dict:
    """
    Lambda entry point.

    Supported trigger shapes:
      • Direct invocation  – { "instance_id": "i-xxx", "alert": {...} }
      • SNS trigger        – event["Records"][0]["Sns"]["Message"] (JSON string)
      • API Gateway / HTTP – event["body"] (JSON string)
    """
    logger.info("Received event: %s", json.dumps(event))

    # ── 1. Parse the payload ──────────────────────────────────────────────────
    payload = {}

    if "Records" in event:
        # SNS trigger
        try:
            payload = json.loads(event["Records"][0]["Sns"]["Message"])
        except (KeyError, json.JSONDecodeError) as exc:
            logger.warning("Could not parse SNS message body: %s", exc)

    elif "body" in event:
        # API Gateway / HTTP trigger
        try:
            payload = json.loads(event["body"]) if isinstance(event["body"], str) else event["body"]
        except (json.JSONDecodeError, TypeError) as exc:
            logger.warning("Could not parse HTTP body: %s", exc)

    else:
        payload = event  # direct invocation

    # Allow the payload to override the default instance ID
    instance_id = payload.get("instance_id", EC2_INSTANCE_ID)
    alert_info   = payload.get("alert", {})

    logger.info(
        "Processing alert for instance %s | alert_info=%s",
        instance_id, json.dumps(alert_info),
    )

    # ── 2. Restart the EC2 instance ───────────────────────────────────────────
    try:
        result = restart_ec2_instance(instance_id)
    except ClientError as exc:
        error_msg = f"Failed to restart instance {instance_id}: {exc}"
        logger.error(error_msg)

        send_sns_notification(
            topic_arn=SNS_TOPIC_ARN,
            subject="[ALERT] EC2 Restart FAILED",
            message=error_msg,
        )

        return {
            "statusCode": 500,
            "body": json.dumps({"error": error_msg}),
        }

    # ── 3. Send success notification ──────────────────────────────────────────
    notification_body = (
        f"Automated Remediation — EC2 Instance Restarted\n"
        f"------------------------------------------------\n"
        f"Instance ID  : {result['instance_id']}\n"
        f"State Before : {result['state_before']}\n"
        f"State After  : {result['state_after']}\n"
        f"Restarted At : {result['restarted_at']}\n\n"
        f"Trigger      : Sumo Logic alert — /api/data response time > 3s\n"
        f"Alert Info   : {json.dumps(alert_info, indent=2)}\n"
    )

    send_sns_notification(
        topic_arn=SNS_TOPIC_ARN,
        subject="[OK] EC2 Instance Restarted Successfully",
        message=notification_body,
    )

    # ── 4. Return success ─────────────────────────────────────────────────────
    return {
        "statusCode": 200,
        "body": json.dumps(result),
    }