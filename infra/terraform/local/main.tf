terraform {
  required_version = ">= 1.11, < 2.0"
}

variable "environment" {
  type        = string
  description = "Workspace and input profile for the isolated, future k3d rehearsal."

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Use the dev or prod workspace and its matching profile."
  }
}

variable "k3s_image" {
  type        = string
  description = "Pinned K3s image. Review its support status before creating the lab."
  default     = "rancher/k3s:v1.32.13-k3s1"
}

locals {
  profiles = {
    dev  = { api_port = 19443, https_port = 19083 }
    prod = { api_port = 19445, https_port = 19085 }
  }
  profile = local.profiles[var.environment]
}

output "k3d_config" {
  description = "Configuration for a future manual k3d creation. This root has no provisioning resources."
  value = yamlencode({
    apiVersion = "k3d.io/v1alpha5"
    kind       = "Simple"
    metadata   = { name = "parcial3-ha-${var.environment}" }
    servers    = 3
    agents     = 0
    image      = var.k3s_image
    kubeAPI = {
      host     = "127.0.0.1"
      hostIP   = "127.0.0.1"
      hostPort = tostring(local.profile.api_port)
    }
    ports = [{
      port        = "127.0.0.1:${local.profile.https_port}:443"
      nodeFilters = ["loadbalancer"]
    }]
    options = {
      k3d = {
        wait    = true
        timeout = "180s"
      }
      kubeconfig = {
        updateDefaultKubeconfig = false
        switchCurrentContext    = false
      }
      runtime = { serversMemory = "4g" }
    }
  })

  precondition {
    condition     = terraform.workspace == var.environment
    error_message = "Select the workspace matching environment before generating the rehearsal config."
  }
}
