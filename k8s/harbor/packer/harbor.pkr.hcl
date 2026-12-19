packer {
  required_plugins {
    qemu = {
      source  = "github.com/hashicorp/qemu"
      version = "~> 1.1"
    }
  }
}

variable "harbor_version" {
  type    = string
  default = "v2.12.2" # or "latest"
}

variable "base_image_url" {
  type    = string
  default = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
}

variable "base_image_checksum" {
  type    = string
  default = "file:https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"
}

variable "disk_size" {
  type    = string
  default = "8G" # image content is ~6.4 GiB; grow at launch via the volume size
}

variable "output_name" {
  type    = string
  default = "harbor-zcompute.qcow2"
}

variable "ssh_private_key_file" {
  type        = string
  description = "Per-run build key; its public half (<file>.pub) is seeded via cloud-init"
}

variable "accelerator" {
  type    = string
  default = "kvm" # set to "tcg" on hosts without /dev/kvm (slow)
}

source "qemu" "harbor" {
  iso_url      = var.base_image_url
  iso_checksum = var.base_image_checksum
  disk_image   = true
  disk_size    = var.disk_size
  format       = "qcow2"
  accelerator  = var.accelerator
  headless     = true

  # Seed cloud-init (NoCloud) so Packer can SSH into the cloud image
  cd_content = {
    "user-data" = templatefile("${path.root}/cidata/user-data.pkrtpl", {
      ssh_public_key = trimspace(file("${var.ssh_private_key_file}.pub"))
    })
    "meta-data" = file("${path.root}/cidata/meta-data")
  }
  cd_label = "cidata"

  communicator = "ssh"
  ssh_username         = "packer"
  ssh_private_key_file = var.ssh_private_key_file
  ssh_timeout  = "15m"

  # Last step, as root: remove the build-only account and its sudo grant
  shutdown_command = "sudo sh -c 'rm -f /etc/sudoers.d/90-cloud-init-users; userdel -f -r packer; shutdown -P now'"

  cpus             = 2
  memory           = 4096
  vm_name          = var.output_name
  output_directory = "output"
}

build {
  sources = ["source.qemu.harbor"]

  provisioner "file" {
    source      = "${path.root}/../bootstrap/firstboot.sh"
    destination = "/tmp/firstboot.sh"
  }

  provisioner "file" {
    source      = "${path.root}/../bootstrap/harbor-start.sh"
    destination = "/tmp/harbor-start.sh"
  }

  provisioner "file" {
    source      = "${path.root}/../bootstrap/harbor-firstboot.service"
    destination = "/tmp/harbor-firstboot.service"
  }

  provisioner "file" {
    source      = "${path.root}/../bootstrap/harbor.service"
    destination = "/tmp/harbor.service"
  }

  provisioner "shell" {
    environment_vars = ["HARBOR_VERSION=${var.harbor_version}"]
    script           = "${path.root}/scripts/provision.sh"
  }
}
