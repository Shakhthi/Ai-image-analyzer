# ======================================================================
# SERVERLESS AI IMAGE ANALYZER
# Flow: Browser -> S3 website -> API Gateway -> Lambda -> Rekognition/Bedrock
# Needs var.aws_region and var.project_name (declare them in variables.tf).
# ======================================================================

# Terraform settings: use the AWS provider, any 5.x version.
# The archive and random providers are also used; consider pinning them too.
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# Region where the AWS resources are created.
provider "aws" {
  region = var.aws_region
}


# ======================================================================
# 1. IAM: who Lambda is and what it may do
# Role + policies + attachments. AWS denies everything by default.
# ======================================================================

# Execution role. The trust policy lets only the Lambda service assume it.
resource "aws_iam_role" "lambda_exec_role" {
  name = "${var.project_name}-lambda-exec-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Action = "sts:AssumeRole",
      Effect = "Allow",
      Principal = {
        Service = "lambda.amazonaws.com"
      }
    }]
  })
}

# Permission to write logs to CloudWatch.
resource "aws_iam_policy" "lambda_logging_policy" {
  name        = "${var.project_name}-lambda-logging-policy"
  description = "IAM policy for Lambda logs"

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Action = [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ],
      Effect   = "Allow",
      Resource = "arn:aws:logs:*:*:*"
    }]
  })
}

# Permission to call Rekognition (label detection) and Bedrock (model calls).
# NOTE: the Bedrock Resource can be narrowed to the model you actually use.
resource "aws_iam_policy" "lambda_ai_services_policy" {
  name        = "${var.project_name}-ai-services-policy"
  description = "IAM policy for Rekognition + Bedrock"

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Action   = "rekognition:DetectLabels",
        Effect   = "Allow",
        Resource = "*"
      },
      {
        Action   = "bedrock:InvokeModel",
        Effect   = "Allow",
        Resource = "*"
      }
    ]
  })
}

# A policy does nothing until attached. These two link the policies to the role.
resource "aws_iam_role_policy_attachment" "lambda_logs_attach" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = aws_iam_policy.lambda_logging_policy.arn
}

resource "aws_iam_role_policy_attachment" "lambda_ai_services_attach" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = aws_iam_policy.lambda_ai_services_policy.arn
}


# ======================================================================
# 2. LAMBDA: the backend code
# ======================================================================

# Zips the ../lambda/ folder. The path is relative to where Terraform runs.
data "archive_file" "lambda_zip" {
  type        = "zip"
  source_dir  = "../lambda/"
  output_path = "${path.module}/image_analyzer.zip"
}

# The function. References to the zip and role make Terraform build those first.
# handler = file image_analyzer.py, function lambda_handler.
# source_code_hash redeploys the function when the code changes.
# NOTE: python3.9 is deprecated. Move to python3.12 or later after testing.
resource "aws_lambda_function" "image_analyzer_lambda" {
  filename         = data.archive_file.lambda_zip.output_path
  function_name    = "${var.project_name}-function"
  role             = aws_iam_role.lambda_exec_role.arn
  handler          = "image_analyzer.lambda_handler"
  runtime          = "python3.9"
  timeout          = 30
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
}


# ======================================================================
# 3. API GATEWAY: the public HTTPS entry point
# API -> /analyze resource -> method -> integration
# ======================================================================

# The REST API container.
resource "aws_api_gateway_rest_api" "api" {
  name        = "${var.project_name}-api"
  description = "API for Image Analyzer"
}

# Adds the /analyze path under the API root.
resource "aws_api_gateway_resource" "resource" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  parent_id   = aws_api_gateway_rest_api.api.root_resource_id
  path_part   = "analyze"
}

# Accepts POST /analyze.
# NOTE: no authentication or throttling here, so anyone with the URL can call it.
resource "aws_api_gateway_method" "method" {
  rest_api_id   = aws_api_gateway_rest_api.api.id
  resource_id   = aws_api_gateway_resource.resource.id
  http_method   = "POST"
  authorization = "NONE"
}

# Forwards POST requests to Lambda. AWS_PROXY passes the whole request through,
# so the code must return statusCode, headers and body itself, including
# Access-Control-Allow-Origin. Lambda is always invoked with POST.
resource "aws_api_gateway_integration" "integration" {
  rest_api_id             = aws_api_gateway_rest_api.api.id
  resource_id             = aws_api_gateway_resource.resource.id
  http_method             = aws_api_gateway_method.method.http_method
  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = aws_lambda_function.image_analyzer_lambda.invoke_arn
}


# ======================================================================
# 4. CORS PREFLIGHT: lets the browser call the API from another domain
# ======================================================================

# Accepts the OPTIONS preflight request.
resource "aws_api_gateway_method" "options_method" {
  rest_api_id   = aws_api_gateway_rest_api.api.id
  resource_id   = aws_api_gateway_resource.resource.id
  http_method   = "OPTIONS"
  authorization = "NONE"
}

# MOCK: API Gateway answers by itself, without running Lambda.
resource "aws_api_gateway_integration" "options_integration" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  resource_id = aws_api_gateway_resource.resource.id
  http_method = aws_api_gateway_method.options_method.http_method
  type        = "MOCK"

  request_templates = {
    "application/json" = "{\"statusCode\": 200}"
  }
}

# Declares which headers the OPTIONS response may return.
resource "aws_api_gateway_method_response" "options_response" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  resource_id = aws_api_gateway_resource.resource.id
  http_method = aws_api_gateway_method.options_method.http_method
  status_code = "200"

  response_parameters = {
    "method.response.header.Access-Control-Allow-Headers" = true,
    "method.response.header.Access-Control-Allow-Methods" = true,
    "method.response.header.Access-Control-Allow-Origin"  = true
  }
}

# Fills in the values of those headers (note the inner single quotes).
resource "aws_api_gateway_integration_response" "options_integration_response" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  resource_id = aws_api_gateway_resource.resource.id
  http_method = aws_api_gateway_method.options_method.http_method
  status_code = aws_api_gateway_method_response.options_response.status_code

  response_parameters = {
    "method.response.header.Access-Control-Allow-Headers" = "'Content-Type,X-Amz-Date,Authorization,X-Api-Key,X-Amz-Security-Token'"
    "method.response.header.Access-Control-Allow-Methods" = "'OPTIONS,POST'"
    "method.response.header.Access-Control-Allow-Origin"  = "'*'"
  }

  depends_on = [aws_api_gateway_integration.options_integration]
}

# ======================================================================
# 5. PERMISSION AND RELEASE
# ======================================================================

# Allows this API to invoke the Lambda function (any stage and method).
resource "aws_lambda_permission" "api_gateway_permission" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.image_analyzer_lambda.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"
}

# Snapshot of the API configuration. depends_on waits for every piece first.
# create_before_destroy builds the new snapshot before removing the old one.
# NOTE: triggers hash only IDs, so some changes may not cause a redeploy.
resource "aws_api_gateway_deployment" "deployment" {
  rest_api_id = aws_api_gateway_rest_api.api.id

  depends_on = [
    aws_api_gateway_method.method,
    aws_api_gateway_integration.integration,
    aws_api_gateway_method.options_method,
    aws_api_gateway_integration.options_integration,
    aws_api_gateway_method_response.options_response,
    aws_api_gateway_integration_response.options_integration_response
  ]

  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_method.method.id,
      aws_api_gateway_integration.integration.id,
      aws_api_gateway_method.options_method.id,
      aws_api_gateway_integration.options_integration.id
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Publishes the snapshot at .../v1 (call .../v1/analyze).
resource "aws_api_gateway_stage" "stage" {
  deployment_id = aws_api_gateway_deployment.deployment.id
  rest_api_id   = aws_api_gateway_rest_api.api.id
  stage_name    = "v1"
}


# ======================================================================
# 6. FRONTEND: static website on S3
# NOTE: index.html is not uploaded by this file.
# ======================================================================

# Random suffix, because bucket names must be globally unique.
resource "random_id" "bucket_suffix" {
  byte_length = 8
}

# Bucket for the site. force_destroy deletes its files on terraform destroy.
resource "aws_s3_bucket" "frontend_bucket" {
  bucket        = "${var.project_name}-frontend-${random_id.bucket_suffix.hex}"
  force_destroy = true
}

# Turns on website hosting (HTTP only). Errors also load index.html.
resource "aws_s3_bucket_website_configuration" "frontend_website" {
  bucket = aws_s3_bucket.frontend_bucket.id

  index_document { suffix = "index.html" }
  error_document { key = "index.html" }
}

# Relaxes the bucket-level block so a public policy is allowed.
resource "aws_s3_bucket_public_access_block" "frontend_public_access" {
  bucket                  = aws_s3_bucket.frontend_bucket.id
  block_public_acls       = false
  block_public_policy     = false
  ignore_public_acls      = false
  restrict_public_buckets = false
}

# Lets anyone read objects, so keep only public files here.
# NOTE: may fail on first apply unless it depends_on the public access block.
resource "aws_s3_bucket_policy" "frontend_policy" {
  bucket = aws_s3_bucket.frontend_bucket.id

  depends_on = [
    aws_s3_bucket_public_access_block.frontend_public_access
  ]

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect    = "Allow",
      Principal = "*",
      Action    = "s3:GetObject",
      Resource  = "${aws_s3_bucket.frontend_bucket.arn}/*"
    }]
  })
}


# ======================================================================
# OUTPUT
# ======================================================================

# Website address printed after apply. The API URL is not printed.
output "frontend_website_url" {
  value = aws_s3_bucket_website_configuration.frontend_website.website_endpoint
}