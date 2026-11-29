variable "size_gib" { type = number }
variable "kms_key_id" { type = string }

output "root_volume" {
  value = {
    volume_type = "gp3"
    volume_size = var.size_gib
    kms_key_id  = var.kms_key_id
  }
}
terraform {
  required_version = ">= 1.11, < 2.0"
}
