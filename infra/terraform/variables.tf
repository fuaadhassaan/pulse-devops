variable "environment" {
  description = "Deployment environment. Drives naming, sizing and the GitHub environment the deploy role trusts."
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be \"staging\" or \"production\"."
  }
}

variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "ap-southeast-1"
}

variable "instance_type" {
  description = "EC2 instance type. t3.micro is free-tier eligible."
  type        = string
  default     = "t3.micro"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size (gp3, encrypted)."
  type        = number
  default     = 20
}

variable "image_repository" {
  description = "Container image repository the host pulls from."
  type        = string
  default     = "ghcr.io/fuaadhassaan/pulse"
}

variable "image_tag" {
  description = "Image tag started on first boot. Later releases are rolled out by CI through SSM, not by Terraform."
  type        = string
  default     = "1.0.0"
}

variable "app_log_level" {
  description = "LOG_LEVEL passed to the container."
  type        = string
  default     = "info"
}

variable "allowed_http_cidrs" {
  description = "CIDR blocks allowed to reach the app on port 80."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for the container logs."
  type        = number
  default     = 14
  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1827, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs accepts (1, 3, 5, 7, 14, 30, 60, 90, ...)."
  }
}

variable "github_repository" {
  description = "owner/repo allowed to assume the deploy role through GitHub OIDC."
  type        = string
  default     = "fuaadhassaan/pulse-devops"
}
