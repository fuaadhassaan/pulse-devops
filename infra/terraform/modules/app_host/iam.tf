# Instance role: the minimum the host needs.
#   - SSM agent (so CI can deploy and humans can get a shell without SSH)
#   - write its own log group in CloudWatch Logs
# Nothing else: images come from a public GHCR repository, so no registry
# permissions are needed. No access keys exist anywhere; the instance gets
# short-lived credentials from IMDSv2.

data "aws_iam_policy_document" "ec2_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "${var.name}-instance"
  description        = "pulse ${var.environment} EC2 instance role"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

# AWS-managed, scoped to what the SSM agent itself needs.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "logs" {
  statement {
    sid    = "WriteOwnLogGroup"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = [
      aws_cloudwatch_log_group.app.arn,
      "${aws_cloudwatch_log_group.app.arn}:log-stream:*",
    ]
  }
}

resource "aws_iam_role_policy" "logs" {
  name   = "cloudwatch-logs-write"
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.logs.json
}

resource "aws_iam_instance_profile" "app" {
  name = "${var.name}-instance"
  role = aws_iam_role.app.name
}
