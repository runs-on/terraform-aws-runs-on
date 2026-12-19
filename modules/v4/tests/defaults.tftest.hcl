# Verify module defaults when only the required inputs + github org are passed.

mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c"] }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:t" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/r" }
  }
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/p" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/p" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-1:123456789012:function:f" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::b" }
  }
  mock_resource "aws_dynamodb_table" {
    defaults = { arn = "arn:aws:dynamodb:us-east-1:123456789012:table/t" }
  }
  mock_resource "aws_sqs_queue" {
    defaults = { arn = "arn:aws:sqs:us-east-1:123456789012:q" }
  }
  mock_resource "aws_cloudwatch_event_rule" {
    defaults = { arn = "arn:aws:events:us-east-1:123456789012:rule/r" }
  }
  mock_resource "aws_ecr_repository" {
    defaults = { arn = "arn:aws:ecr:us-east-1:123456789012:repository/r" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:g" }
  }
  mock_resource "aws_ecs_cluster" {
    defaults = { arn = "arn:aws:ecs:us-east-1:123456789012:cluster/c" }
  }
  mock_resource "aws_ecs_task_definition" {
    defaults = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/t:1" }
  }
  mock_resource "aws_vpc" {
    defaults = { ipv6_cidr_block = "2600:1f18:1234:5600::/56" }
  }
}

run "default_products_is_github_only" {
  command = plan
  variables {
    name             = "runs-on-default"
    controller_image = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
    github = {
      organization = "acme"
    }
  }
  assert {
    condition     = length(aws_lambda_function.sandbox_api) == 0 && length(aws_iam_role.isolated) == 0 && length(aws_security_group.isolated) == 0 && output.sandbox_api_url == null
    error_message = "Default products must be [\"github\"] only, omitting all sandbox resources."
  }
  assert {
    condition     = length(aws_secretsmanager_secret.app) == 1 && length(aws_lambda_function.webhooks) == 1
    error_message = "Default organization stack must create its GitHub App secret and webhook."
  }
  assert {
    condition     = length(aws_lambda_function_url.setup) == 1
    error_message = "The status page is on by default, so the setup function URL must exist."
  }
}

run "sandbox_only_has_status_page_url_by_default" {
  command = plan
  variables {
    name             = "runs-on-sandbox"
    controller_image = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
    products         = ["sandbox"]
  }
  assert {
    condition     = length(aws_lambda_function_url.setup) == 1 && length(aws_lambda_permission.setup_url) == 1 && length(aws_lambda_permission.setup_invoke) == 1
    error_message = "The status page is on by default: its function URL and permissions exist without make_app."
  }
}

run "sandbox_only_without_status_page_has_no_public_url" {
  command = plan
  variables {
    name             = "runs-on-sandbox"
    controller_image = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
    products         = ["sandbox"]
    controller = {
      status_page = false
    }
  }
  assert {
    condition     = length(aws_lambda_function_url.setup) == 0 && length(aws_lambda_permission.setup_url) == 0 && length(aws_lambda_permission.setup_invoke) == 0 && output.status_page_url == null
    error_message = "status_page = false without make_app must leave no public setup function URL."
  }
  assert {
    condition     = length(aws_lambda_function_url.webhooks) == 0 && length(aws_api_gateway_rest_api.webhooks) == 0
    error_message = "A stack without github must have no public webhook endpoint."
  }
}

run "make_app_keeps_setup_url_without_status_page" {
  command = plan
  variables {
    name             = "runs-on-app"
    controller_image = "public.ecr.aws/example/runs-on-v4@sha256:0000000000000000000000000000000000000000000000000000000000000000"
    github = {
      organization = "acme"
    }
    controller = {
      status_page = false
    }
  }
  assert {
    condition     = length(aws_lambda_function_url.setup) == 1 && output.status_page_url == null
    error_message = "A make_app stack keeps the setup function URL for the App setup pages, without a status page URL output."
  }
}
