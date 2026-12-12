variable "aws_region" {
  type        = string
  default     = "us-east-1"
  description = "AWS region for S3 state backend and remote state lookups"
}

variable "core_state_bucket" {
  type        = string
  default     = ""
  description = "Optional override for core S3 state bucket (defaults to aether-bootstrap-tofu-<account_id>)"
}

variable "core_state_key" {
  type        = string
  default     = "terraform.tfstate"
  description = "S3 key of the core OpenTofu state file"
}

variable "projects_root" {
  type        = string
  default     = ""
  description = "Parent directory containing sibling repos (daimyo, pop, turmeric); empty auto-detects from repo layout"
}
