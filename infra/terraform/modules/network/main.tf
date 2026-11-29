variable "name" { type = string }
variable "vpc_cidr" { type = string }
variable "zones" { type = list(string) }
variable "flow_log_bucket_arn" { type = string }

resource "aws_vpc" "cluster" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = var.name }
}

resource "aws_internet_gateway" "cluster" {
  vpc_id = aws_vpc.cluster.id
}

resource "aws_subnet" "servers" {
  count             = length(var.zones)
  vpc_id            = aws_vpc.cluster.id
  availability_zone = var.zones[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index)
  tags              = { Name = "${var.name}-${count.index + 1}" }
}

resource "aws_default_security_group" "cluster" {
  vpc_id = aws_vpc.cluster.id
}

resource "aws_flow_log" "cluster" {
  vpc_id               = aws_vpc.cluster.id
  traffic_type         = "ALL"
  log_destination_type = "s3"
  log_destination      = var.flow_log_bucket_arn
}

resource "aws_subnet" "nat" {
  count             = length(var.zones)
  vpc_id            = aws_vpc.cluster.id
  availability_zone = var.zones[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index + 128)
  tags              = { Name = "${var.name}-nat-${count.index + 1}" }
}

resource "aws_route_table" "nat" {
  vpc_id = aws_vpc.cluster.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.cluster.id
  }
}

resource "aws_route_table_association" "nat" {
  count          = length(var.zones)
  subnet_id      = aws_subnet.nat[count.index].id
  route_table_id = aws_route_table.nat.id
}

resource "aws_eip" "nat" {
  count  = length(var.zones)
  domain = "vpc"
}

resource "aws_nat_gateway" "zone" {
  count         = length(var.zones)
  subnet_id     = aws_subnet.nat[count.index].id
  allocation_id = aws_eip.nat[count.index].id
  depends_on    = [aws_route_table_association.nat]
}

resource "aws_route_table" "servers" {
  count  = length(var.zones)
  vpc_id = aws_vpc.cluster.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.zone[count.index].id
  }
}

resource "aws_route_table_association" "servers" {
  count          = length(var.zones)
  subnet_id      = aws_subnet.servers[count.index].id
  route_table_id = aws_route_table.servers[count.index].id
}

output "subnet_ids" {
  value      = aws_subnet.servers[*].id
  depends_on = [aws_route_table_association.servers]
}

output "node_ips" {
  value = [for subnet in aws_subnet.servers : cidrhost(subnet.cidr_block, 10)]
}

output "vpc_id" {
  value = aws_vpc.cluster.id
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
