module "network" {
  source              = "./modules/network"
  name                = local.name
  vpc_cidr            = var.vpc_cidr
  zones               = var.zones
  flow_log_bucket_arn = var.flow_log_bucket_arn
}

module "storage" {
  source     = "./modules/storage"
  size_gib   = var.root_volume_gib
  kms_key_id = var.root_volume_kms_key_id
}

module "k3s_nodes" {
  source          = "./modules/k3s-nodes"
  name            = local.name
  region          = var.region
  ami_id          = var.ami_id
  instance_type   = var.instance_type
  subnet_ids      = module.network.subnet_ids
  vpc_id          = module.network.vpc_id
  node_ips        = module.network.node_ips
  root_volume     = module.storage.root_volume
  k3s_version     = var.k3s_version
  token_parameter = var.token_parameter
}

locals {
  name = "parcial3-${terraform.workspace}"
}

output "server_instance_ids" {
  description = "Private K3s servers in bootstrap order. Connect through AWS Systems Manager."
  value       = module.k3s_nodes.instance_ids
}

output "bootstrap_private_ip" {
  value = module.network.node_ips[0]
}
