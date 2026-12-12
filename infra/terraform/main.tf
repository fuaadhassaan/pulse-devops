# Root module: one environment (staging or production) per state file.
#   terraform init -backend-config=environments/staging.s3.tfbackend
#   terraform plan -var-file=environments/staging.tfvars

module "app_host" {
  source = "./modules/app_host"

  name                = "pulse-${var.environment}"
  environment         = var.environment
  instance_type       = var.instance_type
  root_volume_size_gb = var.root_volume_size_gb
  image_repository    = var.image_repository
  image_tag           = var.image_tag
  app_log_level       = var.app_log_level
  allowed_http_cidrs  = var.allowed_http_cidrs
  log_retention_days  = var.log_retention_days
}

# ----------------------------------------------------- CI deploy role (OIDC)
# GitHub Actions assumes this role with its OIDC token. Trust is pinned to this
# repository *and* the matching GitHub Environment, so a workflow on a feature
# branch or a fork cannot deploy to production.
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "deploy_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:environment:${var.environment}"]
    }
  }
}

resource "aws_iam_role" "deploy" {
  name                 = "pulse-${var.environment}-github-deploy"
  description          = "Assumed by GitHub Actions (OIDC) to roll out releases via SSM"
  assume_role_policy   = data.aws_iam_policy_document.deploy_trust.json
  max_session_duration = 3600
}

data "aws_caller_identity" "current" {}

data "aws_iam_policy_document" "deploy" {
  # Run the deploy script, only on this environment's instance, only via the stock shell document.
  statement {
    sid     = "SendDeployCommand"
    effect  = "Allow"
    actions = ["ssm:SendCommand"]
    resources = [
      module.app_host.instance_arn,
      "arn:aws:ssm:${var.aws_region}::document/AWS-RunShellScript",
    ]
  }
  statement {
    sid    = "ReadCommandResults"
    effect = "Allow"
    actions = [
      "ssm:GetCommandInvocation",
      "ssm:ListCommandInvocations",
    ]
    resources = ["*"] # these actions do not support resource-level permissions
  }
  statement {
    sid       = "FindInstance"
    effect    = "Allow"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"] # Describe* does not support resource-level permissions
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "deploy-via-ssm"
  role   = aws_iam_role.deploy.id
  policy = data.aws_iam_policy_document.deploy.json
}
