variable "cluster_url" {
  type        = string
  description = "zCompute cluster URL, e.g. https://zcompute.example.com"
}

variable "credentials_file" {
  type        = string
  description = "AWS-style credentials file with the zCompute access keys"
}

variable "credentials_profile" {
  type    = string
  default = "default"
}

variable "image_id" {
  type        = string
  description = "Harbor image to launch (ami-...)"
}

variable "name" {
  type    = string
  default = "harbor"
}

variable "instance_type" {
  type    = string
  default = "z8.large"
}

variable "subnet_id" {
  type = string
}

variable "key_name" {
  type    = string
  default = null
}

variable "root_volume_size" {
  type    = number
  default = 40
}

variable "data_volume" {
  type        = bool
  default     = false
  description = "Keep Harbor data (/data) on a separate volume"
}

variable "data_volume_size" {
  type    = number
  default = 250
}

variable "https_allowed_cidrs" {
  type    = list(string)
  default = ["0.0.0.0/0"]
}

variable "ssh_allowed_cidrs" {
  type        = list(string)
  default     = []
  description = "Source CIDRs allowed to SSH (port 22); empty keeps SSH closed"
}

variable "public_ip" {
  type    = bool
  default = true
}

# Harbor parameters: all optional, generated at first boot when null
variable "harbor_fqdn" {
  type    = string
  default = null
}

variable "harbor_admin_password" {
  type      = string
  default   = null
  sensitive = true
}

variable "tls_cert_file" {
  type    = string
  default = null
}

variable "tls_key_file" {
  type    = string
  default = null

  validation {
    condition     = (var.tls_key_file == null) == (var.tls_cert_file == null)
    error_message = "Set both tls_cert_file and tls_key_file, or neither."
  }
}
