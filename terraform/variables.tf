variable "aws_region" {
  description = "Region for the whole stack"
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Environment name, also used in resource names"
  type        = string
  default     = "staging"

  validation {
    condition     = contains(["staging", "prod"], var.environment)
    error_message = "environment must be staging or prod."
  }
}

variable "instance_type" {
  description = "EC2 size; t3.micro fits the free tier"
  type        = string
  default     = "t3.micro"
}

variable "app_port" {
  description = "Port the container listens on"
  type        = number
  default     = 8080
}

variable "app_version" {
  description = "Image tag deployed by user data"
  type        = string
  default     = "1.0.0"
}

variable "image" {
  description = "Full image reference, registry included"
  type        = string
  default     = "ghcr.io/sheakimran/devops-task:1.0.0"
}

variable "allowed_cidr" {
  description = "CIDR allowed to reach the app port; tighten this in prod"
  type        = string
  default     = "0.0.0.0/0"
}

variable "ssh_cidr" {
  description = "Operator CIDR for SSH; null disables the rule (SSM only)"
  type        = string
  default     = null
}

variable "key_name" {
  description = "Optional EC2 key pair for SSH"
  type        = string
  default     = null
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention"
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90], var.log_retention_days)
    error_message = "CloudWatch only accepts a fixed set of retention values."
  }
}

variable "root_volume_size" {
  description = "Root EBS size in GiB"
  type        = number
  default     = 8
}
