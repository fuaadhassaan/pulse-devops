# A single EC2 host running the app container, in the default VPC.
#
#   Internet --80/tcp--> [SG] --> EC2 (Docker) --awslogs--> CloudWatch Logs
#                                   ^
#   GitHub Actions --OIDC--> IAM role --SSM SendCommand--+   (no SSH, no port 22)

data "aws_region" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

# Latest Amazon Linux 2023 AMI, resolved from AWS's public SSM parameter
# instead of a hard-coded, region-specific AMI ID.
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# ---------------------------------------------------------------- logging
#trivy:ignore:AWS-0017 Default CloudWatch encryption is used; a CMK costs $1/month and adds nothing for this data.
resource "aws_cloudwatch_log_group" "app" {
  name              = "/pulse/${var.environment}/app"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------- network
resource "aws_security_group" "app" {
  name        = "${var.name}-app"
  description = "pulse ${var.environment}: HTTP in; HTTP/HTTPS out"
  vpc_id      = data.aws_vpc.default.id

  tags = {
    Name = "${var.name}-app"
  }
}

# Only port 80 is open. No 22: shell access goes through SSM Session Manager.
#trivy:ignore:AWS-0107 Public HTTP endpoint by design; restrict allowed_http_cidrs to narrow it.
resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each = toset(var.allowed_http_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "HTTP to the app container"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = each.value
}

# Egress limited to 443 (image registry, SSM, CloudWatch, package repos) and
# 80 (some package mirrors). DNS uses the VPC resolver, which SGs do not filter.
#trivy:ignore:AWS-0104 Outbound HTTPS to the internet is needed for GHCR, SSM and CloudWatch without NAT/VPC endpoints.
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS out"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

#trivy:ignore:AWS-0104 Package mirrors on plain HTTP; payloads are GPG-verified by dnf.
resource "aws_vpc_security_group_egress_rule" "http" {
  security_group_id = aws_security_group.app.id
  description       = "HTTP out (package mirrors)"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
}

# --------------------------------------------------------------- instance
resource "aws_instance" "app" {
  ami                    = nonsensitive(data.aws_ssm_parameter.al2023.value)
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name
  monitoring             = false # detailed monitoring is billed; Prometheus covers this
  ebs_optimized          = true

  # IMDSv2 only, and a hop limit of 1 so containers cannot reach the metadata
  # service and borrow the instance role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    environment      = var.environment
    aws_region       = data.aws_region.current.region
    log_group        = aws_cloudwatch_log_group.app.name
    image            = "${var.image_repository}:${var.image_tag}"
    app_log_level    = var.app_log_level
    deploy_script_gz = base64gzip(file("${path.module}/files/deploy.sh"))
    health_script_gz = base64gzip(file("${path.module}/../../../../scripts/system_health.sh"))
    health_service   = file("${path.module}/../../../../scripts/systemd/system-health.service")
    health_timer     = file("${path.module}/../../../../scripts/systemd/system-health.timer")
  })
  # A changed bootstrap script means a new instance, never a half-updated one.
  user_data_replace_on_change = true

  tags = {
    Name = var.name
    Role = "app"
  }

  lifecycle {
    # New AMIs are picked up deliberately (taint/replace), not on every plan.
    ignore_changes = [ami]
  }
}
