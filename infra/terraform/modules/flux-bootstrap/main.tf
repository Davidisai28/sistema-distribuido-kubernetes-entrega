terraform {
  required_version = ">= 1.11, < 2.0"

  required_providers {
    flux = {
      source  = "fluxcd/flux"
      version = ">= 1.7"
    }
  }
}

variable "path" {
  type = string

}

resource "flux_bootstrap_git" "cluster" {
  path               = var.path
  embedded_manifests = true
}
