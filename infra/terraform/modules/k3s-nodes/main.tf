variable "name" { type = string }
variable "region" { type = string }
variable "ami_id" { type = string }
variable "instance_type" { type = string }
variable "subnet_ids" { type = list(string) }
variable "vpc_id" { type = string }
variable "node_ips" { type = list(string) }
variable "k3s_version" { type = string }
variable "token_parameter" { type = string }
variable "root_volume" {
  type = object({
    volume_type = string
    volume_size = number
    kms_key_id  = string
  })
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "aws_iam_role" "nodes" {
  name = "${var.name}-k3s"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "token" {
  name = "read-k3s-token"
  role = aws_iam_role.nodes.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["ssm:GetParameter"]
      Resource = "arn:${data.aws_partition.current.partition}:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${var.token_parameter}"
    }]
  })
}

resource "aws_iam_instance_profile" "nodes" {
  name = "${var.name}-k3s"
  role = aws_iam_role.nodes.name
}

resource "aws_iam_role_policy_attachment" "session_manager" {
  role       = aws_iam_role.nodes.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_security_group" "servers" {
  name        = "${var.name}-servers"
  description = "K3s server peer traffic and package downloads"
  vpc_id      = var.vpc_id

  dynamic "ingress" {
    for_each = {
      api     = { protocol = "tcp", first = 6443, last = 6443 }
      etcd    = { protocol = "tcp", first = 2379, last = 2380 }
      kubelet = { protocol = "tcp", first = 10250, last = 10250 }
      flannel = { protocol = "udp", first = 8472, last = 8472 }
    }
    content {
      description = ingress.key
      protocol    = ingress.value.protocol
      from_port   = ingress.value.first
      to_port     = ingress.value.last
      self        = true
    }
  }

  egress {
    description = "Cluster peer traffic"
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    self        = true
  }

  egress {
    description = "APT package mirrors"
    protocol    = "tcp"
    from_port   = 80
    to_port     = 80
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "SSM, K3s installer and image registries"
    protocol    = "tcp"
    from_port   = 443
    to_port     = 443
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "server" {
  count                       = length(var.node_ips)
  ami                         = var.ami_id
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_ids[count.index]
  private_ip                  = var.node_ips[count.index]
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.servers.id]
  iam_instance_profile        = aws_iam_instance_profile.nodes.name
  monitoring                  = true
  ebs_optimized               = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    encrypted   = true
    volume_type = var.root_volume.volume_type
    volume_size = var.root_volume.volume_size
    kms_key_id  = var.root_volume.kms_key_id
  }

  user_data = templatefile("${path.module}/install.sh.tftpl", {
    region          = var.region
    token_parameter = var.token_parameter
    version         = var.k3s_version
    bootstrap       = count.index == 0
    first_ip        = var.node_ips[0]
    node_ip         = var.node_ips[count.index]
    node_name       = "${var.name}-${count.index + 1}"
  })

  tags       = { Name = "${var.name}-${count.index + 1}" }
  depends_on = [aws_iam_role_policy.token, aws_iam_role_policy_attachment.session_manager]
}

output "instance_ids" {
  value = aws_instance.server[*].id
}
terraform {
  required_version = ">= 1.11, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
  }
}
