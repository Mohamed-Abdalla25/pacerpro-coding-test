###############################################################################
# main.tf  —  PacerPro Platform Engineer Coding Test
# Provisions: EC2 instance, Lambda function, SNS topic, IAM roles (least priv)
###############################################################################

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}

data "aws_ami" "amazon_linux_2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

###############################################################################
# SNS Topic
###############################################################################

resource "aws_sns_topic" "web_app_alerts" {
  name = "${var.project_name}-alerts"

  tags = local.common_tags
}

resource "aws_sns_topic_subscription" "email_alert" {
  count     = var.alert_email != "" ? 1 : 0
  topic_arn = aws_sns_topic.web_app_alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

###############################################################################
# Security Group for EC2
###############################################################################

resource "aws_security_group" "web_app" {
  name        = "${var.project_name}-web-sg"
  description = "Allow HTTP/HTTPS inbound; all outbound"
  vpc_id      = var.vpc_id

  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = local.common_tags
}

###############################################################################
# EC2 Instance
###############################################################################

resource "aws_instance" "web_app" {
  ami                    = data.aws_ami.amazon_linux_2023.id
  instance_type          = var.ec2_instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [aws_security_group.web_app.id]

  # SSM access instead of SSH — no key pair needed (least privilege)
  iam_instance_profile = aws_iam_instance_profile.ec2_ssm.name

  user_data = base64encode(<<-EOF
    #!/bin/bash
    yum update -y
    yum install -y python3 python3-pip
    pip3 install flask
    cat > /opt/app.py <<'PYEOF'
    from flask import Flask, jsonify
    import time, random
    app = Flask(__name__)

    @app.route('/api/data')
    def api_data():
        # Simulate occasional slow responses
        if random.random() < 0.1:
            time.sleep(4)
        return jsonify({"status": "ok", "data": "sample"})

    if __name__ == '__main__':
        app.run(host='0.0.0.0', port=80)
    PYEOF
    python3 /opt/app.py &
  EOF
  )

  tags = merge(local.common_tags, {
    Name = "${var.project_name}-web-app"
  })
}

###############################################################################
# IAM — EC2 instance profile (SSM only; least privilege)
###############################################################################

resource "aws_iam_role" "ec2_ssm" {
  name               = "${var.project_name}-ec2-ssm-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
  tags               = local.common_tags
}

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy_attachment" "ec2_ssm" {
  role       = aws_iam_role.ec2_ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2_ssm" {
  name = "${var.project_name}-ec2-ssm-profile"
  role = aws_iam_role.ec2_ssm.name
}

###############################################################################
# IAM — Lambda execution role (least privilege)
###############################################################################

resource "aws_iam_role" "lambda_exec" {
  name               = "${var.project_name}-lambda-exec-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
  tags               = local.common_tags
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# Minimal permissions: stop/start one specific EC2; publish to one SNS topic
resource "aws_iam_policy" "lambda_permissions" {
  name        = "${var.project_name}-lambda-policy"
  description = "Least-privilege policy for the remediation Lambda"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EC2RestartSpecificInstance"
        Effect = "Allow"
        Action = [
          "ec2:StopInstances",
          "ec2:StartInstances",
          "ec2:DescribeInstances",
        ]
        Resource = "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/${aws_instance.web_app.id}"
      },
      {
        Sid      = "EC2DescribeAll"
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstances"]
        Resource = "*"
      },
      {
        Sid    = "SNSPublishToAlertTopic"
        Effect = "Allow"
        Action = ["sns:Publish"]
        Resource = aws_sns_topic.web_app_alerts.arn
      },
      {
        Sid    = "CloudWatchLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
        ]
        Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.project_name}-remediation:*"
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_permissions" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = aws_iam_policy.lambda_permissions.arn
}

###############################################################################
# Lambda function
###############################################################################

data "archive_file" "lambda_zip" {
  type        = "zip"
  source_dir  = "${path.module}/../lambda_function"
  output_path = "${path.module}/lambda_function.zip"
}

resource "aws_cloudwatch_log_group" "lambda_logs" {
  name              = "/aws/lambda/${var.project_name}-remediation"
  retention_in_days = 14
  tags              = local.common_tags
}

resource "aws_lambda_function" "remediation" {
  function_name    = "${var.project_name}-remediation"
  filename         = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
  role             = aws_iam_role.lambda_exec.arn
  handler          = "lambda_function.lambda_handler"
  runtime          = "python3.12"
  timeout          = 300
  memory_size      = 128

  environment {
    variables = {
      EC2_INSTANCE_ID = aws_instance.web_app.id
      SNS_TOPIC_ARN   = aws_sns_topic.web_app_alerts.arn
      AWS_REGION      = var.aws_region
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda_logs,
    aws_iam_role_policy_attachment.lambda_permissions,
  ]

  tags = local.common_tags
}

# Allow SNS to invoke the Lambda
resource "aws_lambda_permission" "sns_invoke" {
  statement_id  = "AllowSNSInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.remediation.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.web_app_alerts.arn
}

# Wire Lambda as SNS subscriber so alerts auto-trigger remediation
resource "aws_sns_topic_subscription" "lambda_trigger" {
  topic_arn = aws_sns_topic.web_app_alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.remediation.arn
}

###############################################################################
# Local values
###############################################################################

locals {
  common_tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "Terraform"
  }
}