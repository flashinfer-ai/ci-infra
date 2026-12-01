# On-demand RTX PRO 6000 (g7e, SM120) runners in us-east-2.
#
# The multi-runner module only launches into var.aws_region, and us-west-2 has
# gone days without g7e capacity (one job waited 9 hours, the next was cancelled
# after 24 with ~1,400 failed launches). The webhook, event bus, queue and
# scale-up Lambda stay in var.aws_region; the Lambda launches into the
# us-east-2 substrate below, the same split the capacity-block runners use.
#
# Unlike the multi-runner pools, nothing scales these instances down. Each runs
# one ephemeral runner and powers itself off (the launch template terminates on
# shutdown) after its job, after an idle timeout, or at a lifetime cap; see
# templates/user-data-ephemeral-xregion.sh.
#
# Needs the us-east-2 "Running On-Demand G and VT instances" quota to cover
# max_instances of the largest type (4 x g7e.8xlarge = 128 vCPUs).

locals {
  g7e_config = {
    region      = "us-east-2"
    short_code  = "use2"
    vpc_cidr    = "10.5.0.0/16"
    pool_tag    = "gpu-g7e-ondemand" # RunnerPool tag; same value as the old us-west-2 pool
    description = "RTX PRO 6000 GPU (Blackwell SM120)"

    # Cheapest first. g7e.2xlarge is left out: 64 GiB host memory is below the
    # peak of the host-memory-heavy FlashInfer tests and limits JIT builds.
    instance_types = ["g7e.4xlarge", "g7e.8xlarge"]
    max_instances  = 4

    # The workflow targets [self-hosted, linux, x64, gpu, rtx-pro-6000, on-demand];
    # config.sh adds self-hosted/Linux/X64 itself.
    labels             = "self-hosted,linux,x64,gpu,nvidia,rtx-pro-6000,sm120,blackwell,on-demand"
    runner_name_prefix = "${local.environment}-g7e-"

    # A runner that has not started a job by then is idle; the PR Test lane
    # timeout is 480 min, so the cap leaves room for boot and image pulls.
    idle_minutes         = 30
    max_lifetime_minutes = 600
  }
}

module "g7e_region_use2" {
  source = "./modules/cb-region"

  providers = { aws = aws.use2 }

  environment      = local.environment
  ssm_region       = var.aws_region
  short_code       = local.g7e_config.short_code
  runner_key       = "gpu-g7e-ondemand"
  gpu_type         = "rtx-pro-6000"
  name             = "${local.environment}-g7e-runner-${local.g7e_config.short_code}"
  pool_description = "on-demand"
  vpc_cidr         = local.g7e_config.vpc_cidr
  azs              = null

  # Deep Learning Base AMI (Ubuntu 24.04): lists G7e as supported and ships the
  # open kernel modules Blackwell requires. Its root device is /dev/sda1.
  ami_name_pattern                     = "Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 24.04) *"
  root_device_name                     = "/dev/sda1"
  instance_initiated_shutdown_behavior = "terminate"

  user_data = base64encode(templatefile("${path.module}/templates/user-data-ephemeral-xregion.sh", {
    ssm_region           = var.aws_region
    environment          = local.environment
    github_app_id_param  = "/github-action-runners/${local.environment}/app/github_app_id"
    github_app_key_param = "/github-action-runners/${local.environment}/app/github_app_key_base64"
    org_name             = "flashinfer-ai"
    runner_group         = "Default"
    labels               = local.g7e_config.labels
    runner_name_prefix   = local.g7e_config.runner_name_prefix
    idle_minutes         = local.g7e_config.idle_minutes
    max_lifetime_minutes = local.g7e_config.max_lifetime_minutes
  }))
}

resource "aws_sqs_queue" "g7e_builds" {
  name                       = "${local.environment}-gpu-g7e-queued-builds"
  delay_seconds              = 30
  visibility_timeout_seconds = 120   # retry cadence while us-east-2 is out of capacity
  message_retention_seconds  = 86400 # GitHub cancels queued jobs after 24 hours

  tags = {
    Name        = "${local.environment}-gpu-g7e-queued-builds"
    Environment = local.environment
    Project     = "FlashInfer"
    ManagedBy   = "Terraform"
  }
}

resource "aws_cloudwatch_event_rule" "g7e_workflow_job" {
  name           = "${local.environment}-gpu-g7e-workflow-job"
  description    = "Route ${local.g7e_config.description} jobs to the g7e queue"
  event_bus_name = module.runners.webhook.eventbridge.event_bus.name

  event_pattern = jsonencode({
    source      = ["github"]
    detail-type = ["workflow_job"]
    detail = {
      action = ["queued"]
      workflow_job = {
        # Either label targets the pool; an array pattern matches any listed value.
        labels = ["rtx-pro-6000", "sm120"]
      }
    }
  })

  tags = {
    Environment = local.environment
    Project     = "FlashInfer"
    ManagedBy   = "Terraform"
  }
}

resource "aws_cloudwatch_event_target" "g7e_sqs" {
  rule           = aws_cloudwatch_event_rule.g7e_workflow_job.name
  event_bus_name = module.runners.webhook.eventbridge.event_bus.name
  target_id      = "gpu-g7e-sqs"
  arn            = aws_sqs_queue.g7e_builds.arn

  input_transformer {
    input_paths = {
      # The webhook publishes the raw GitHub workflow_job payload as the detail.
      id              = "$.detail.workflow_job.id"
      repositoryName  = "$.detail.repository.name"
      repositoryOwner = "$.detail.repository.owner.login"
      installationId  = "$.detail.installation.id"
    }
    input_template = <<EOF
{
  "id": <id>,
  "repositoryName": <repositoryName>,
  "repositoryOwner": <repositoryOwner>,
  "eventType": "workflow_job",
  "installationId": <installationId>
}
EOF
  }
}

resource "aws_sqs_queue_policy" "g7e_builds" {
  queue_url = aws_sqs_queue.g7e_builds.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.g7e_builds.arn
        Condition = {
          ArnEquals = {
            "aws:SourceArn" = aws_cloudwatch_event_rule.g7e_workflow_job.arn
          }
        }
      }
    ]
  })
}

data "archive_file" "g7e_scale_up" {
  type        = "zip"
  source_file = "${path.module}/lambdas/g7e-scale-up/index.py"
  output_path = "${path.module}/lambdas/g7e-scale-up/lambda.zip"
}

resource "aws_lambda_function" "g7e_scale_up" {
  filename         = data.archive_file.g7e_scale_up.output_path
  source_code_hash = data.archive_file.g7e_scale_up.output_base64sha256
  function_name    = "${local.environment}-gpu-g7e-scale-up"
  role             = aws_iam_role.g7e_scale_up.arn
  handler          = "index.handler"
  runtime          = "python3.11"
  timeout          = 60
  memory_size      = 256

  # One invocation at a time, so the Lambda's count-then-launch cap check
  # cannot race with itself.
  reserved_concurrent_executions = 1

  environment {
    variables = {
      TARGET_REGION        = module.g7e_region_use2.region
      ENVIRONMENT          = local.environment
      LAUNCH_TEMPLATE_NAME = module.g7e_region_use2.launch_template_name
      SUBNET_IDS           = join(",", module.g7e_region_use2.public_subnet_ids)
      INSTANCE_TYPES       = join(",", local.g7e_config.instance_types)
      MAX_INSTANCES        = tostring(local.g7e_config.max_instances)
      POOL_TAG             = local.g7e_config.pool_tag
      RUNNER_NAME_PREFIX   = local.g7e_config.runner_name_prefix
    }
  }

  tags = {
    Name        = "${local.environment}-gpu-g7e-scale-up"
    Environment = local.environment
    Project     = "FlashInfer"
    ManagedBy   = "Terraform"
  }
}

resource "aws_lambda_event_source_mapping" "g7e_scale_up" {
  event_source_arn                   = aws_sqs_queue.g7e_builds.arn
  function_name                      = aws_lambda_function.g7e_scale_up.arn
  batch_size                         = 1
  function_response_types            = ["ReportBatchItemFailures"]
  maximum_batching_window_in_seconds = 0
}

resource "aws_iam_role" "g7e_scale_up" {
  name = "${local.environment}-g7e-scale-up-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action    = "sts:AssumeRole"
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
      }
    ]
  })

  tags = {
    Environment = local.environment
    Project     = "FlashInfer"
    ManagedBy   = "Terraform"
  }
}

resource "aws_iam_role_policy" "g7e_scale_up" {
  name = "${local.environment}-g7e-scale-up-policy"
  role = aws_iam_role.g7e_scale_up.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:*:*:*"
      },
      {
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes"
        ]
        Resource = aws_sqs_queue.g7e_builds.arn
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:DescribeInstances",
          "ec2:RunInstances",
          "ec2:CreateTags"
        ]
        Resource = "*"
        Condition = {
          StringEquals = { "aws:RequestedRegion" = module.g7e_region_use2.region }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = module.g7e_region_use2.runner_role_arn
      }
    ]
  })
}

output "g7e_runners" {
  description = "On-demand RTX PRO 6000 pool: queue, scale-up Lambda and launch region"
  value = {
    region          = module.g7e_region_use2.region
    queue_url       = aws_sqs_queue.g7e_builds.url
    lambda          = aws_lambda_function.g7e_scale_up.function_name
    launch_template = module.g7e_region_use2.launch_template_name
  }
}
