###############################################################################
# outputs.tf
###############################################################################

output "ec2_instance_id" {
  description = "ID of the web app EC2 instance"
  value       = aws_instance.web_app.id
}

output "ec2_public_ip" {
  description = "Public IP of the web app EC2 instance"
  value       = aws_instance.web_app.public_ip
}

output "sns_topic_arn" {
  description = "ARN of the alerts SNS topic"
  value       = aws_sns_topic.web_app_alerts.arn
}

output "lambda_function_name" {
  description = "Name of the remediation Lambda function"
  value       = aws_lambda_function.remediation.function_name
}

output "lambda_function_arn" {
  description = "ARN of the remediation Lambda function"
  value       = aws_lambda_function.remediation.arn
}