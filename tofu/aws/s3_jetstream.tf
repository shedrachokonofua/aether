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

output "s3_jetstream_sqs_queue_url" {
  value       = aws_sqs_queue.s3_jetstream.url
  description = "SQS queue URL consumed by s3-jetstream for offsite-backup S3 events"
}

output "s3_jetstream_sqs_queue_arn" {
  value       = aws_sqs_queue.s3_jetstream.arn
  description = "SQS queue ARN consumed by s3-jetstream for offsite-backup S3 events"
}
