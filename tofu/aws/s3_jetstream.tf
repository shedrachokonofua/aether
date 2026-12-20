# =============================================================================
# AWS S3 -> SQS event queue for s3-jetstream
# =============================================================================
# AWS S3 cannot POST directly to arbitrary HTTP endpoints. Route object change
# events from `aws_s3_bucket.offsite_backup` into a dedicated encrypted SQS
# queue that `s3-jetstream` long-polls outbound from the cluster.

resource "aws_sqs_queue" "s3_jetstream_dlq" {
  name                      = "aether-s3-jetstream-dlq"
  message_retention_seconds = 1209600 # 14 days
  sqs_managed_sse_enabled   = true

  tags = {
    Name    = "aether-s3-jetstream-dlq"
    Project = "aether"
  }
}

resource "aws_sqs_queue" "s3_jetstream" {
  name                       = "aether-s3-jetstream"
  visibility_timeout_seconds = 60
  message_retention_seconds  = 604800 # 7 days
  receive_wait_time_seconds  = 20
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.s3_jetstream_dlq.arn
    maxReceiveCount     = 5
  })

  tags = {
    Name    = "aether-s3-jetstream"
    Project = "aether"
  }
}

resource "aws_sqs_queue_policy" "s3_jetstream" {
  queue_url = aws_sqs_queue.s3_jetstream.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowS3BucketNotifications"
        Effect    = "Allow"
        Principal = { Service = "s3.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.s3_jetstream.arn
        Condition = {
          ArnEquals = {
            "aws:SourceArn" = aws_s3_bucket.offsite_backup.arn
          }
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })
}

resource "aws_s3_bucket_notification" "offsite_backup_jetstream" {
  bucket = aws_s3_bucket.offsite_backup.id

  queue {
    id        = "s3-jetstream"
    queue_arn = aws_sqs_queue.s3_jetstream.arn
    events = [
      "s3:ObjectCreated:*",
      "s3:ObjectRemoved:*",
    ]
  }

  depends_on = [aws_sqs_queue_policy.s3_jetstream]
}

variable "keycloak_s3_jetstream_sub" {
  type        = string
  description = "Keycloak sub of the s3-jetstream federated-jwt client's service-account user"
}

resource "aws_iam_role" "s3_jetstream_sqs" {
  name        = "aether-s3-jetstream-sqs"
  path        = "/aether/"
  description = "Least-privilege SQS pull consumer role for events/s3-jetstream (Keycloak federated-jwt)"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Federated = aws_iam_openid_connect_provider.keycloak.arn
        }
        Action = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          "ForAnyValue:StringEquals" = {
            "auth.shdr.ch/realms/aether:aud" = "s3-jetstream"
          }
          StringEquals = {
            "auth.shdr.ch/realms/aether:sub" = var.keycloak_s3_jetstream_sub
          }
        }
      }
    ]
  })

  max_session_duration = 3600

  tags = {
    Name    = "aether-s3-jetstream-sqs"
    Project = "aether"
  }
}

resource "aws_iam_role_policy" "s3_jetstream_sqs" {
  name = "aether-s3-jetstream-sqs"
  role = aws_iam_role.s3_jetstream_sqs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ConsumeS3EventsQueue"
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes",
        ]
        Resource = [aws_sqs_queue.s3_jetstream.arn]
      }
    ]
  })
}

output "s3_jetstream_sqs_queue_url" {
  value       = aws_sqs_queue.s3_jetstream.url
  description = "SQS queue URL consumed by s3-jetstream for offsite-backup S3 events"
}

output "s3_jetstream_sqs_queue_arn" {
  value       = aws_sqs_queue.s3_jetstream.arn
  description = "SQS queue ARN consumed by s3-jetstream for offsite-backup S3 events"
}

output "s3_jetstream_sqs_role_arn" {
  value       = aws_iam_role.s3_jetstream_sqs.arn
  description = "IAM role ARN assumed by events/s3-jetstream via Keycloak federated-jwt"
}
