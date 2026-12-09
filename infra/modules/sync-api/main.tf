# Sync API: HTTP API -> one Lambda -> one DynamoDB table.

data "aws_region" "current" {}

data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

# Must mirror TABLE_SPEC in backend/src/mwp/repo.py (checked by backend/tests/test_infra_parity.py).
# bySeq is a LOCAL index on purpose: the change feed reads it with ConsistentRead (see repo.py).
resource "aws_dynamodb_table" "sync" {
  name                        = "mwp-sync"
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "pk"
  range_key                   = "sk"
  deletion_protection_enabled = true

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  attribute {
    name = "seq"
    type = "N"
  }

  local_secondary_index {
    name            = "bySeq"
    range_key       = "seq"
    projection_type = "ALL"
  }

  # Lazy cleanup of pairing codes and rate-limit counters; expiry is enforced in conditions.
  ttl {
    attribute_name = "ttl"
    enabled        = true
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled = true
  }
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/mwp-sync"
  retention_in_days = var.log_retention_days
}

resource "aws_cloudwatch_log_group" "api" {
  name              = "/aws/apigateway/mwp-sync"
  retention_in_days = var.log_retention_days
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "lambda" {
  statement {
    sid = "Table"
    # TransactWriteItems is authorized through the per-item Put/Update/ConditionCheck actions.
    actions = [
      "dynamodb:ConditionCheckItem",
      "dynamodb:DeleteItem",
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:Query",
      "dynamodb:UpdateItem",
    ]
    resources = [aws_dynamodb_table.sync.arn, "${aws_dynamodb_table.sync.arn}/index/*"]
  }

  statement {
    sid       = "AudioKey"
    actions   = ["ssm:GetParameter"]
    resources = [var.audio_key_param_arn]
  }

  statement {
    sid       = "AudioKeyDecrypt"
    actions   = ["kms:Decrypt"]
    resources = [data.aws_kms_alias.ssm.target_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${data.aws_region.current.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.lambda.arn}:*"]
  }
}

resource "aws_iam_role" "lambda" {
  name               = "mwp-sync"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy" "lambda" {
  name   = "mwp-sync"
  role   = aws_iam_role.lambda.id
  policy = data.aws_iam_policy_document.lambda.json
}

# Built by `make backend-package`: backend/src/mwp plus runtime deps for arm64.
data "archive_file" "lambda" {
  type        = "zip"
  source_dir  = var.package_dir
  output_path = "${var.package_dir}.zip"
}

resource "aws_lambda_function" "sync" {
  function_name    = "mwp-sync"
  role             = aws_iam_role.lambda.arn
  handler          = "mwp.handler.handler"
  runtime          = "python3.13"
  architectures    = ["arm64"]
  timeout          = 25 # under API Gateway's 30 s integration limit
  memory_size      = 512
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  # Serialized writers keep the change feed gap-safe (see repo.py). Do not raise.
  reserved_concurrent_executions = 1

  environment {
    variables = {
      TABLE_NAME      = aws_dynamodb_table.sync.name
      AUDIO_KEY_PARAM = var.audio_key_param_name
      CDN_BASE        = var.cdn_base
    }
  }

  depends_on = [aws_cloudwatch_log_group.lambda, aws_iam_role_policy.lambda]
}

resource "aws_apigatewayv2_api" "sync" {
  name          = "mwp-sync"
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_integration" "sync" {
  api_id                 = aws_apigatewayv2_api.sync.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.sync.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "sync" {
  for_each = toset(["POST /pair/redeem", "POST /pair/codes", "POST /sync"])

  api_id    = aws_apigatewayv2_api.sync.id
  route_key = each.value
  target    = "integrations/${aws_apigatewayv2_integration.sync.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.sync.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_burst_limit = 20
    throttling_rate_limit  = 10
  }

  # No headers are logged, so bearer tokens never reach the logs.
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    format = jsonencode({
      requestId = "$context.requestId"
      ip        = "$context.identity.sourceIp"
      routeKey  = "$context.routeKey"
      status    = "$context.status"
      latency   = "$context.responseLatency"
    })
  }
}

resource "aws_lambda_permission" "api" {
  statement_id  = "AllowApiGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.sync.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.sync.execution_arn}/$default/POST/*"
}
