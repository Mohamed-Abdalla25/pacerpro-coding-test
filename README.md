# PacerPro Platform Engineer Coding Test — Solution

## Overview

This solution implements a **monitoring and automated remediation pipeline** for a web application experiencing intermittent performance issues on the `/api/data` endpoint.

---

## Repository Structure
```
.
├── sumo_logic_query.txt          # Part 1 — Sumo Logic query + alert config
├── lambda_function/
│   ├── lambda_function.py        # Part 2 — Python Lambda function
│   └── requirements.txt
├── terraform/
│   ├── main.tf                   # Part 3 — EC2, Lambda, SNS, IAM
│   ├── variables.tf
│   └── outputs.tf
└── README.md
```

## Part 1: Sumo Logic Query and Alert

### Query Logic
- Parses web/access logs to extract the `path` and `response_time` fields.
- Filters to entries where `path = "/api/data"` **and** `response_time > 3.0` seconds.
- Uses a `timeslice 10m` aggregation and only surfaces time buckets where the slow-request count exceeds 5.

### Alert Setup
- **Trigger condition:** `count > 5` within a 10-minute rolling window.
- **Severity:** High.
- **Notification:** SNS topic (same topic used by the Lambda).
- The Sumo Logic alert webhook is pointed at an SNS topic, which in turn invokes the Lambda automatically.

### Assumptions
- Log lines follow a standard combined access-log format **or** structured JSON with `path` and `response_time` keys; both variants are provided in the query file.
- `response_time` is recorded in **seconds** as a numeric value.

---

## Part 2: AWS Lambda Function

### What it does
1. **Parses** the incoming event — supports direct invocation, SNS trigger, and API Gateway/HTTP trigger shapes.
2. **Checks** the EC2 instance's current state.
3. **Stops** the instance (if running) and waits for it to fully stop using the AWS SDK waiter.
4. **Starts** the instance and waits for it to reach the `running` state.
5. **Logs** every step to CloudWatch Logs automatically via Python's `logging` module.
6. **Publishes** a success (or failure) notification to the configured SNS topic.

### Configuration (environment variables)
| Variable | Description | Default |
|---|---|---|
| `EC2_INSTANCE_ID` | Target instance to restart | `i-0123456789abcdef0` |
| `SNS_TOPIC_ARN` | SNS topic for notifications | see Terraform output |
| `AWS_REGION` | AWS region | `us-east-1` |

### Deployment (CLI)
```bash
cd lambda_function
zip -r ../lambda_function.zip .
aws lambda create-function \
  --function-name pacerpro-remediation \
  --zip-file fileb://../lambda_function.zip \
  --handler lambda_function.lambda_handler \
  --runtime python3.12 \
  --role <LAMBDA_ROLE_ARN> \
  --timeout 300 \
  --environment "Variables={EC2_INSTANCE_ID=i-xxx,SNS_TOPIC_ARN=arn:aws:sns:...}"
```

---

## Part 3: Terraform IaC

### Resources created
| Resource | Purpose |
|---|---|
| `aws_instance.web_app` | EC2 web app server (Amazon Linux 2023, Flask sample app) |
| `aws_security_group.web_app` | Allow HTTP/HTTPS in; all traffic out |
| `aws_iam_role.ec2_ssm` | EC2 instance role — SSM access only (no SSH needed) |
| `aws_sns_topic.web_app_alerts` | Alert and notification bus |
| `aws_lambda_function.remediation` | Remediation Lambda |
| `aws_cloudwatch_log_group.lambda_logs` | Log group with 14-day retention |

### Least-privilege IAM
The Lambda IAM policy is scoped to the minimum required actions on specific resources:
- `ec2:StopInstances`, `ec2:StartInstances` — only on the one EC2 instance ARN.
- `ec2:DescribeInstances` — requires `*` resource per AWS limitations.
- `sns:Publish` — only on the one alerts topic ARN.
- `logs:*` — only on the Lambda's specific log group ARN.

### Deploy
```bash
cd terraform
terraform init
terraform plan
terraform apply
```

---

## End-to-end Flow
```
Sumo Logic (query detects >5 slow /api/data requests in 10 min)
   │
   ▼
SNS Topic (web_app_alerts)
   │
   ▼
Lambda Function (pacerpro-remediation)
   ├── Stops EC2 instance
   ├── Starts EC2 instance
   ├── Logs all steps → CloudWatch Logs
   └── Publishes result → SNS Topic → Email/Ops team
```

---

## Assumptions & Deviations

- No live Sumo Logic environment — query written against standard Sumo Logic syntax.
- No live AWS account — Lambda and Terraform are written to be deploy-ready.
- Response time unit assumed to be seconds. If milliseconds, change threshold to `> 3000`.
- Stop/start chosen over reboot to guarantee a fresh instance state.
- EC2 instance uses SSM instead of SSH, following least privilege principles.