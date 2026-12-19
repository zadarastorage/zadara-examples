output "harbor_url" {
  value = "https://${coalesce(local.fqdn, aws_instance.harbor.private_ip)}"
}

output "instance_id" {
  value = aws_instance.harbor.id
}

output "private_ip" {
  value = aws_instance.harbor.private_ip
}

output "public_ip" {
  value = try(aws_eip.harbor[0].public_ip, null)
}

output "data_volume_id" {
  value = try(aws_ebs_volume.data[0].id, null)
}
