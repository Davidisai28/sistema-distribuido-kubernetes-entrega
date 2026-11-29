terraform {
  required_version = ">= 1.11, < 2.0"

  required_providers {
    flux = {
      source  = "fluxcd/flux"
      version = "~> 1.7"
    }
  }

  backend "s3" {
    encrypt      = true
    use_lockfile = true
  }
}

variable "kubeconfig_path" {
  type        = string
  description = "Path to a kubeconfig for a reachable K3s cluster."
}

variable "git_url" {
  type        = string
  description = "HTTPS GitOps repository URL."
  validation {
    condition     = contains(["dev", "prod"], terraform.workspace) && startswith(var.git_url, "https://")
    error_message = "Select the dev or prod workspace and supply an HTTPS Git repository URL."
  }
}

variable "git_branch" {
  type = string
}

variable "git_username" {
  type = string
}

variable "git_token" {
  type      = string
  sensitive = true
  ephemeral = true
}

provider "flux" {
  kubernetes = {
    config_path = pathexpand(var.kubeconfig_path)
  }
  git = {
    url    = var.git_url
    branch = var.git_branch
    http = {
      username = var.git_username
      password = var.git_token
    }
  }
}

module "flux_bootstrap" {
  source = "../modules/flux-bootstrap"
  path   = "clusters/${terraform.workspace}"
}
