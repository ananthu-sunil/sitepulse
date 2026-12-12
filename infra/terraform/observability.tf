# CloudWatch observability: container logs, alarms, notifications and a dashboard.
#
# Cost rules for this file: standard-resolution metrics only (EC2 and RDS publish them
# for free), no CloudWatch agent, no Synthetics canaries, no Lambda, no custom metrics,
# no metric filters, no Logs Insights queries, no KMS key. See the README for the costs.

locals {
  # One log group per container. These names are also used by compose.prod.yml, which
  # takes the prefix from CLOUDWATCH_LOG_GROUP_PREFIX (default /sitepulse/production).
  log_services     = toset(["server", "worker", "client", "migration"])
  log_group_prefix = "/${var.project_name}/${var.environment}"

  rds_free_storage_alarm_bytes = var.rds_free_storage_alarm_gib * 1024 * 1024 * 1024
}

# ---------------------------------------------------------------------------
# Container logs
# ---------------------------------------------------------------------------
# The groups are created here, not by Docker: the instance role may create log
# streams and write events but not create groups, and compose.prod.yml sets
# awslogs-create-group to false. A missing group makes a container fail to start.
resource "aws_cloudwatch_log_group" "app" {
  for_each = local.log_services

  name              = "${local.log_group_prefix}/${each.key}"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------------------
# Notifications
# ---------------------------------------------------------------------------
# No server-side encryption on purpose: a topic encrypted with the AWS managed key
# (alias/aws/sns) cannot receive CloudWatch alarm notifications. The topic carries
# alarm names and metric values only.
resource "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

# Explicit authorization for CloudWatch alarms. Only the CloudWatch service may publish, only
# for alarms in this account whose ARN starts with the project prefix. This replaces the
# topic's default policy, so no other principal is granted access by the topic itself.
# The alarm ARN is a prefix pattern (not a reference to the alarm resources) because the
# alarms depend on this policy and a reference would be a dependency cycle.
data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid       = "AllowCloudWatchAlarmsToPublish"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:cloudwatch:${var.aws_region}:${data.aws_caller_identity.current.account_id}:alarm:${local.name}-*"]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}
# Email subscriptions start as "pending confirmation". AWS emails the address and no
# alarm is delivered until the recipient clicks the confirmation link.
resource "aws_sns_topic_subscription" "alerts_email" {
  count = var.alert_email == "" ? 0 : 1

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

check "alert_email_is_set" {
  assert {
    condition     = var.alert_email != ""
    error_message = "alert_email is empty: the alarms will exist but nobody will be notified. Set alert_email in terraform.tfvars."
  }
}

# ---------------------------------------------------------------------------
# Alarms
# ---------------------------------------------------------------------------
# Quiet by design: every alarm needs several consecutive bad periods, and missing data
# does not count as a breach (a stopped instance or database stops emitting metrics).
# Each one notifies the topic when it fires and again when it recovers.

# EC2 uses basic monitoring (5-minute CPU data), so three periods = 15 minutes sustained.
resource "aws_cloudwatch_metric_alarm" "ec2_cpu_high" {
  alarm_name          = "${local.name}-ec2-cpu-high"
  alarm_description   = "EC2 CPU above ${var.alarm_cpu_threshold_percent}% for 15 minutes. The t3.small can burn its CPU credits; check the worker and the scans."
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = aws_instance.app.id }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = var.alarm_cpu_threshold_percent
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  # The topic must allow CloudWatch to publish before the alarm can use it.
  depends_on = [aws_sns_topic_policy.alerts]
}

# StatusCheckFailed is 1 when either the instance check or the system check fails. It is
# published every minute even with basic monitoring. Two minutes in a row avoids a blip.
resource "aws_cloudwatch_metric_alarm" "ec2_status_check_failed" {
  alarm_name          = "${local.name}-ec2-status-check-failed"
  alarm_description   = "EC2 instance or system status check failing for 2 minutes. The host may be unreachable; see the EC2 console status checks."
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  dimensions          = { InstanceId = aws_instance.app.id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  # The topic must allow CloudWatch to publish before the alarm can use it.
  depends_on = [aws_sns_topic_policy.alerts]
}

resource "aws_cloudwatch_metric_alarm" "rds_cpu_high" {
  alarm_name          = "${local.name}-rds-cpu-high"
  alarm_description   = "RDS CPU above ${var.alarm_cpu_threshold_percent}% for 15 minutes. The db.t4g.micro is burstable; look for slow queries."
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = var.alarm_cpu_threshold_percent
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  # The topic must allow CloudWatch to publish before the alarm can use it.
  depends_on = [aws_sns_topic_policy.alerts]
}

# Storage fills slowly, so two 5-minute periods are enough and a breach is real.
resource "aws_cloudwatch_metric_alarm" "rds_free_storage_low" {
  alarm_name          = "${local.name}-rds-free-storage-low"
  alarm_description   = "RDS free storage below ${var.rds_free_storage_alarm_gib} GiB. Increase db_allocated_storage_gb or clean up data before the database stops accepting writes."
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = local.rds_free_storage_alarm_bytes
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  # The topic must allow CloudWatch to publish before the alarm can use it.
  depends_on = [aws_sns_topic_policy.alerts]
}

# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------
# Three widgets per row on the 24-column grid: EC2 on the first row, RDS on the second.
# Everything is a standard metric (periods of 60 seconds or more).
resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = "${local.name}-overview"

  dashboard_body = jsonencode({
    widgets = [
      {
        type       = "text", x = 0, y = 0, width = 24, height = 1
        properties = { markdown = "## EC2 application host: `${aws_instance.app.id}`" }
      },
      {
        type = "metric", x = 0, y = 1, width = 8, height = 6
        properties = {
          title   = "EC2 CPU utilization (%)"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          stat    = "Average"
          period  = 300
          metrics = [["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.app.id]]
          yAxis   = { left = { min = 0, max = 100 } }
          annotations = {
            horizontal = [{ label = "Alarm threshold", value = var.alarm_cpu_threshold_percent }]
          }
        }
      },
      {
        type = "metric", x = 8, y = 1, width = 8, height = 6
        properties = {
          title   = "EC2 network traffic (bytes per 5 minutes)"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          stat    = "Sum"
          period  = 300
          metrics = [
            ["AWS/EC2", "NetworkIn", "InstanceId", aws_instance.app.id],
            ["AWS/EC2", "NetworkOut", "InstanceId", aws_instance.app.id],
          ]
        }
      },
      {
        type = "metric", x = 16, y = 1, width = 8, height = 6
        properties = {
          title   = "EC2 status checks (0 = passing)"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          stat    = "Maximum"
          period  = 60
          metrics = [
            ["AWS/EC2", "StatusCheckFailed", "InstanceId", aws_instance.app.id],
            ["AWS/EC2", "StatusCheckFailed_Instance", "InstanceId", aws_instance.app.id],
            ["AWS/EC2", "StatusCheckFailed_System", "InstanceId", aws_instance.app.id],
          ]
          yAxis = { left = { min = 0, max = 1 } }
        }
      },
      {
        type       = "text", x = 0, y = 7, width = 24, height = 1
        properties = { markdown = "## RDS PostgreSQL: `${aws_db_instance.main.identifier}`" }
      },
      {
        type = "metric", x = 0, y = 8, width = 8, height = 6
        properties = {
          title   = "RDS CPU utilization (%)"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          stat    = "Average"
          period  = 300
          metrics = [["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", aws_db_instance.main.identifier]]
          yAxis   = { left = { min = 0, max = 100 } }
          annotations = {
            horizontal = [{ label = "Alarm threshold", value = var.alarm_cpu_threshold_percent }]
          }
        }
      },
      {
        type = "metric", x = 8, y = 8, width = 8, height = 6
        properties = {
          title   = "RDS free storage (bytes)"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          stat    = "Average"
          period  = 300
          metrics = [["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", aws_db_instance.main.identifier]]
          annotations = {
            horizontal = [{ label = "Alarm threshold", value = local.rds_free_storage_alarm_bytes }]
          }
        }
      },
      {
        type = "metric", x = 16, y = 8, width = 8, height = 6
        properties = {
          title   = "RDS database connections"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          stat    = "Average"
          period  = 300
          metrics = [["AWS/RDS", "DatabaseConnections", "DBInstanceIdentifier", aws_db_instance.main.identifier]]
        }
      },
    ]
  })
}
