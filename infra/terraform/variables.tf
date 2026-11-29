variable "region" {
  type        = string
  description = "AWS region."
  validation {
    condition     = contains(["dev", "prod"], terraform.workspace) && can(regex("^[a-z][a-z0-9-]+[0-9]$", var.region))
    error_message = "Select the dev or prod workspace and provide a valid AWS region."
  }
}

variable "vpc_cidr" {
  type        = string
  description = "IPv4 /16 VPC CIDR; must be distinct from K3s pod and service CIDRs."
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && endswith(var.vpc_cidr, "/16")
    error_message = "Use an IPv4 /16 CIDR."
  }
}

variable "zones" {
  type        = list(string)
  description = "Three availability zones in the configured AWS region."
  validation {
    condition     = length(distinct(var.zones)) == 3 && length(var.zones) == 3
    error_message = "Provide three distinct availability zones."
  }
}

variable "flow_log_bucket_arn" {
  type        = string
  description = "ARN of a preconfigured S3 bucket for VPC Flow Logs."
  validation {
    condition     = can(regex("^arn:[a-z-]+:s3:::[a-z0-9.-]+$", var.flow_log_bucket_arn))
    error_message = "Provide an S3 bucket ARN."
  }
}

variable "ami_id" {
  type        = string
  description = "Ubuntu 22.04 amd64 AMI ID for this region with cloud-init and SSM Agent."
}

variable "instance_type" {
  type    = string
  default = "t3.medium"
}

variable "k3s_version" {
  type        = string
  description = "Exact K3s release, including its +k3s revision."
  validation {
    condition     = can(regex("^v[0-9]+[.][0-9]+[.][0-9]+[+]k3s[0-9]+$", var.k3s_version))
    error_message = "Specify an exact version such as v1.34.1+k3s1."
  }
}

variable "token_parameter" {
  type        = string
  description = "Name of an existing SSM SecureString with the default SSM KMS key and a strong server token."
  validation {
    condition     = can(regex("^/[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$", var.token_parameter))
    error_message = "Use an absolute SSM parameter name."
  }
}

variable "root_volume_gib" {
  type    = number
  default = 40
  validation {
    condition     = var.root_volume_gib >= 30
    error_message = "Allocate at least 30 GiB per server."
  }
}

variable "root_volume_kms_key_id" {
  type    = string
  default = null
}
