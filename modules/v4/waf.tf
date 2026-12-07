# enable_waf (v3's EnableWAF): GitHub posts to a regional API Gateway REST
# API instead of the function URL (which takes no WAF, and which the module
# then doesn't make), with v3's web ACL: GitHub's webhook addresses (runs-ond
# keeps the IP sets at them) allowed, the rest blocked.

locals {
  waf         = local.github_webhook && var.enable_waf
  webhook_url = !local.github_webhook ? "" : local.waf ? aws_api_gateway_stage.webhooks[0].invoke_url : aws_lambda_function_url.webhooks[0].function_url
}

resource "terraform_data" "waf_check" {
  lifecycle {
    precondition {
      condition     = !var.enable_waf || var.github_url == "https://github.com"
      error_message = "enable_waf admits github.com's webhook addresses, which do not cover GHE.com or GitHub Enterprise Server."
    }
  }
}

resource "aws_api_gateway_rest_api" "webhooks" {
  count = local.waf ? 1 : 0
  name  = "${local.name}-webhooks"
  endpoint_configuration {
    types = ["REGIONAL"]
  }
  tags = local.tags
}

resource "aws_api_gateway_method" "webhooks" {
  # checkov:skip=CKV_AWS_59:GitHub webhooks cannot send AWS auth; runs-ond verifies X-Hub-Signature-256.
  count         = local.waf ? 1 : 0
  rest_api_id   = aws_api_gateway_rest_api.webhooks[0].id
  resource_id   = aws_api_gateway_rest_api.webhooks[0].root_resource_id
  http_method   = "POST"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "webhooks" {
  count                   = local.waf ? 1 : 0
  rest_api_id             = aws_api_gateway_rest_api.webhooks[0].id
  resource_id             = aws_api_gateway_rest_api.webhooks[0].root_resource_id
  http_method             = aws_api_gateway_method.webhooks[0].http_method
  type                    = "AWS_PROXY"
  integration_http_method = "POST"
  uri                     = aws_lambda_function.webhooks[0].invoke_arn
}

resource "aws_api_gateway_deployment" "webhooks" {
  count       = local.waf ? 1 : 0
  rest_api_id = aws_api_gateway_rest_api.webhooks[0].id
  # The integration ID survives a URI change (a replaced webhook function):
  # redeploy on the URI too, or the stage keeps invoking the old function.
  triggers = {
    integration = aws_api_gateway_integration.webhooks[0].id
    uri         = aws_api_gateway_integration.webhooks[0].uri
  }
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_stage" "webhooks" {
  count         = local.waf ? 1 : 0
  rest_api_id   = aws_api_gateway_rest_api.webhooks[0].id
  deployment_id = aws_api_gateway_deployment.webhooks[0].id
  stage_name    = "webhooks"
  tags          = local.tags
}

resource "aws_lambda_permission" "webhooks_api" {
  count         = local.waf ? 1 : 0
  function_name = aws_lambda_function.webhooks[0].function_name
  action        = "lambda:InvokeFunction"
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.webhooks[0].execution_arn}/webhooks/POST/"
}

resource "aws_wafv2_ip_set" "webhooks" {
  for_each           = local.waf ? toset(["IPV4", "IPV6"]) : toset([])
  name               = "${local.name}-webhooks-${lower(each.key)}"
  description        = "GitHub webhook addresses from api.github.com/meta hooks, kept by runs-ond"
  scope              = "REGIONAL"
  ip_address_version = each.key
  addresses          = []
  tags               = local.tags
  lifecycle {
    ignore_changes = [addresses]
  }
}

resource "aws_wafv2_web_acl" "webhooks" {
  count       = local.waf ? 1 : 0
  name        = "${local.name}-webhooks"
  description = "RunsOn webhooks: GitHub only"
  scope       = "REGIONAL"
  default_action {
    block {}
  }
  dynamic "rule" {
    for_each = ["IPV4", "IPV6"]
    content {
      name     = "github-hooks-${lower(rule.value)}"
      priority = rule.key
      action {
        allow {}
      }
      statement {
        ip_set_reference_statement {
          arn = aws_wafv2_ip_set.webhooks[rule.value].arn
        }
      }
      visibility_config {
        sampled_requests_enabled   = true
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.name}-webhooks-${lower(rule.value)}"
      }
    }
  }
  visibility_config {
    sampled_requests_enabled   = true
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name}-webhooks"
  }
  tags = local.tags
}

resource "aws_wafv2_web_acl_association" "webhooks" {
  count        = local.waf ? 1 : 0
  resource_arn = aws_api_gateway_stage.webhooks[0].arn
  web_acl_arn  = aws_wafv2_web_acl.webhooks[0].arn
}
