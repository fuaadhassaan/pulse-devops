variable "name" {
  description = "Name prefix for every resource, e.g. pulse-staging."
  type        = string
}

variable "environment" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "root_volume_size_gb" {
  type = number
}

variable "image_repository" {
  type = string
}

variable "image_tag" {
  type = string
}

variable "app_log_level" {
  type = string
}

variable "allowed_http_cidrs" {
  type = list(string)
}

variable "log_retention_days" {
  type = number
}
