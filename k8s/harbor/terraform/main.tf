terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 3.33.0"
    }
  }
}

provider "aws" {
  region                      = "us-east-1"
  shared_credentials_file     = var.credentials_file
  profile                     = var.credentials_profile
  skip_credentials_validation = true
  skip_region_validation      = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_get_ec2_platforms      = true

  endpoints {
    ec2 = "${var.cluster_url}/api/v2/aws/ec2"
  }
}

data "aws_subnet" "this" {
  id = var.subnet_id
}

resource "aws_security_group" "harbor" {
  name   = var.name
  vpc_id = data.aws_subnet.this.vpc_id

  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = var.https_allowed_cidrs
  }

  # SSH stays closed unless specific source CIDRs are given
  dynamic "ingress" {
    for_each = length(var.ssh_allowed_cidrs) > 0 ? [1] : []
    content {
      from_port   = 22
      to_port     = 22
      protocol    = "tcp"
      cidr_blocks = var.ssh_allowed_cidrs
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_eip" "harbor" {
  count = var.public_ip ? 1 : 0
  vpc   = true
}

locals {
  # With a public IP and no FQDN, use the EIP so the generated cert matches the address clients use
  fqdn = coalesce(var.harbor_fqdn, try(aws_eip.harbor[0].public_ip, null), "")

  # harbor.env is sourced by bash: single-quote values, writing ' as '\''
  env = join("", [
    local.fqdn != "" ? "HARBOR_FQDN='${local.fqdn}'\n" : "",
    var.harbor_admin_password != null ? "HARBOR_ADMIN_PASSWORD='${replace(var.harbor_admin_password, "'", "'\\''")}'\n" : "",
    var.data_volume ? "HARBOR_DATA_VOLUME=true\n" : "",
  ])

  write_files = concat(
    [{ path = "/etc/harbor/harbor.env", permissions = "0600", content = local.env }],
    var.tls_cert_file != null ? [{ path = "/etc/harbor/tls/harbor.crt", permissions = "0644", content = file(var.tls_cert_file) }] : [],
    var.tls_key_file != null ? [{ path = "/etc/harbor/tls/harbor.key", permissions = "0600", content = sensitive(file(var.tls_key_file)) }] : [],
  )

  user_data = "#cloud-config\n${yamlencode({ write_files = local.write_files })}"
}

resource "aws_instance" "harbor" {
  ami                    = var.image_id
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [aws_security_group.harbor.id]
  key_name               = var.key_name
  user_data              = local.user_data

  root_block_device {
    volume_size = var.root_volume_size
  }

  # zCompute copies the instance tags onto the root volume. user_data is read only on
  # first boot: changing it must not replace the instance (see README)
  lifecycle {
    ignore_changes = [root_block_device[0].tags, user_data]
  }

  tags = {
    Name = var.name
  }
}

# Standalone so Harbor data survives replacing the instance; the image mounts it at /data
resource "aws_ebs_volume" "data" {
  count             = var.data_volume ? 1 : 0
  availability_zone = data.aws_subnet.this.availability_zone
  size              = var.data_volume_size

  tags = {
    Name = "${var.name}-data"
  }
}

resource "aws_volume_attachment" "data" {
  count       = var.data_volume ? 1 : 0
  device_name = "/dev/sdb"
  volume_id   = aws_ebs_volume.data[0].id
  instance_id = aws_instance.harbor.id
}

resource "aws_eip_association" "harbor" {
  count         = var.public_ip ? 1 : 0
  instance_id   = aws_instance.harbor.id
  allocation_id = aws_eip.harbor[0].id
}
