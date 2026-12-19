# Harbor on zCompute (pre-baked VM image)

A single qcow2 image with Docker + Harbor baked in. At first boot it reads its
configuration from cloud-init and starts Harbor. You pass only what you want to
override; everything else is generated.

## What you pass (all optional)

| Parameter | Source | If omitted |
|-----------|--------|-----------|
| Admin password | `HARBOR_ADMIN_PASSWORD` in `/etc/harbor/harbor.env` | random (saved to `/etc/harbor/credentials.txt`, root only) |
| FQDN | `HARBOR_FQDN` in `/etc/harbor/harbor.env` | instance primary IP |
| Cert + key | `/etc/harbor/tls/harbor.crt` + `harbor.key` (via cloud-init) | self-signed cert for the FQDN/IP |

All three are supplied through cloud-init user-data. See
`cloud-init/user-data.example.yaml`. `harbor.env` is sourced by bash, so quote
values: `HARBOR_ADMIN_PASSWORD='p@ss word'` (write a `'` as `'\''`). Terraform
does this for you.

## Build the image

Built with Packer (QEMU builder). Requires `packer`, `qemu-system-x86`, and
`/dev/kvm` on the build host. Packer boots the Ubuntu cloud image, installs
Docker, bakes the Harbor offline installer and pre-loads its component images,
then generalizes the disk.

```bash
make build                      # defaults: Harbor v2.12.2, 8G disk (the minimum root volume)
HARBOR_VERSION=latest make build
ACCELERATOR=tcg make build      # hosts without /dev/kvm (slow)
```

Output: `packer/output/harbor-zcompute.qcow2`. The Harbor component images are
baked in, so the VM needs no internet access at boot.

## Deploy on zCompute

1. Import `harbor-zcompute.qcow2` as an image (MUI: Images > Import, or the
   EC2-compatible import flow).
2. Launch an instance from it. Give it a public IP / security group allowing
   443 (and 22 for SSH), and a root disk >= the image size.
3. Paste your filled-in `cloud-init/user-data.example.yaml` as the instance
   user-data. To accept all defaults, launch with no user-data.

First boot takes a minute or two (loading Harbor images + starting containers).
Then browse to `https://<FQDN>` and log in as `admin`.

## Deploy with Terraform (optional data volume)

`terraform/` launches the image through the zCompute EC2 API (AWS provider 3.33)
with OpenTofu (`tofu`) 1.9 or later; the committed lock file holds OpenTofu registry hashes.
TLS to the cluster API is verified; for a cluster with a private CA set
`AWS_CA_BUNDLE=/path/to/ca.pem`.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # set cluster_url, credentials_file, subnet_id, image_id
tofu init && tofu apply
```

It creates a security group (443 open; 22 only from `ssh_allowed_cidrs`, closed
by default), an elastic IP (used as the FQDN unless
`harbor_fqdn` is set) and the instance. Harbor parameters (`harbor_fqdn`,
`harbor_admin_password`, `tls_cert_file`, `tls_key_file`) are optional;
`tls_cert_file` and `tls_key_file` must be set together.

- The admin password and the TLS private key are passed in the instance
  user-data in plain text. Terraform marks them sensitive, so plans and output
  hide them, but anyone who can read the instance user-data (cluster API, or the
  metadata service from inside the VM) can read them. Change the admin password
  after the first login.
- User-data is read only on the first boot, so Terraform ignores changes to it
  (`ignore_changes = [user_data]`): changing a Harbor parameter later does not
  touch the running VM. To apply new parameters, replace the VM (below). Without
  a data volume that is a fresh install and all Harbor data is lost.

With `data_volume = true` a separate volume (`data_volume_size` GiB) holds all
Harbor data and config at `/data`:

- First boot formats the first extra disk if blank, mounts it via fstab, and
  Harbor will not start on a later boot if it is missing
  (`RequiresMountsFor=/data`). Only a volume created by this flow is supported;
  with any other disk (partitioned, or holding another filesystem or data) the
  behavior is undefined and its data may be lost, so attach no other volumes.
- Harbor config (`harbor.yml`, TLS files, credentials) is stored in
  `/data/harbor-config`. A new VM attached to an existing volume reuses it: same
  DB, admin password and CA. `HARBOR_ADMIN_PASSWORD` is ignored in that case.
- The volume is a standalone resource, so the VM can be replaced and the data
  kept: `tofu destroy -target=aws_instance.harbor` then `tofu apply`, or
  `tofu apply -replace=aws_instance.harbor`.
- Stop the VM before replacing it, so the volume is not detached from a running
  Harbor (AWS provider 3.33 has no `stop_instance_before_detaching`):
  `aws ec2 stop-instances --endpoint-url <cluster_url>/api/v2/aws/ec2 --instance-ids $(tofu output -raw instance_id)`,
  or stop it in the zCompute UI.
- Only replace the VM after the first boot has fully completed and Harbor is
  available (`/etc/harbor/.firstboot-done` exists). A volume from an interrupted
  or failed first boot holds partial data, and reusing it can make every boot of
  the new VM fail before first-boot completes.
- A cert+key passed via cloud-init is never replaced. Only a cert the image
  generated itself is reissued (from the stored CA) when the address changes.

## Retrieving a generated password

If you did not set `HARBOR_ADMIN_PASSWORD`, SSH in and read:

```bash
sudo cat /etc/harbor/credentials.txt
```

The password is never written to the journal or console.

## Pushing / pulling images (trusting the cert)

If you supplied a cert from a public CA, clients work out of the box. If you let
the image generate a self-signed cert, clients must trust the generated CA
(`/etc/harbor/tls/ca.crt` on the VM). Docker's token/auth client uses the host
system trust store, so the reliable way is to install the CA system-wide on the
client (putting it under `/etc/docker/certs.d/<host>/` alone is not enough):

```bash
scp <vm>:/etc/harbor/tls/ca.crt /usr/local/share/ca-certificates/harbor-ca.crt
sudo update-ca-certificates
sudo systemctl restart docker
docker login <FQDN> -u admin
docker push <FQDN>/library/<image>:<tag>
```

## Notes

- Harbor starts on every boot via the `harbor.service` systemd unit, which runs
  `docker compose up -d` (honoring `depends_on` so `harbor-log` comes up first).
  Relying on the containers' own `restart: always` is not enough across a reboot:
  they use the syslog logging driver and fail if they start before `harbor-log`.
- First-boot config runs once, guarded by `/etc/harbor/.firstboot-done`.
- To reconfigure from scratch: edit `/opt/harbor/harbor.yml`, then
  `cd /opt/harbor && ./install.sh`.
