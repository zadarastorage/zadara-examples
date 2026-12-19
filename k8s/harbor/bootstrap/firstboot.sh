#!/usr/bin/env bash
# Runs once on first boot. Reads params supplied via cloud-init; generates random
# values for anything not supplied, then configures and starts Harbor.
# With HARBOR_DATA_VOLUME=true, Harbor data and config live on a separate volume
# mounted at /data; an existing volume (from a previous VM) is reused as-is.
set -euo pipefail

HARBOR_DIR=/opt/harbor
CONF=/etc/harbor/harbor.env
TLS_DIR=/etc/harbor/tls
DONE=/etc/harbor/.firstboot-done
DATA_DIR=/data
PERSIST=$DATA_DIR/harbor-config
# Generated passwords are kept next to the DB until first boot completes, so a retry
# after a failed first boot reuses the ones the DB was initialized with
SECRETS_DIR=$DATA_DIR/.harbor-firstboot

log() { echo "[harbor-firstboot] $*"; }

# random_password <name> <length>: generate once, then return the stored value
random_password() {
  local f="$SECRETS_DIR/$1"
  if [ ! -s "$f" ]; then
    mkdir -p -m 700 "$SECRETS_DIR"
    (umask 077; openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c "$2" > "$f")
    sync "$f"
  fi
  cat "$f"
}

# YAML single-quoted scalar: any characters, ' doubled
yaml_quote() { printf "'%s'" "${1//\'/\'\'}"; }

# First non-removable whole disk other than the root disk (skips cdrom and floppy)
find_data_disk() {
  local root_disk
  root_disk="$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")"
  lsblk -dnpo NAME,TYPE,RM | awk -v r="/dev/$root_disk" '$2=="disk" && $3=="0" && $1!=r {print $1; exit}'
}

setup_data_volume() {
  local dev="" i
  log "waiting for the data volume to be attached"
  for i in $(seq 120); do
    dev="$(find_data_disk)"
    [ -n "$dev" ] && break
    sleep 5
  done
  [ -n "$dev" ] || { log "ERROR: HARBOR_DATA_VOLUME=true but no data disk appeared"; exit 1; }
  udevadm settle
  if [ -z "$(blkid -o value -s TYPE "$dev")" ]; then
    log "formatting new data volume $dev"
    mkfs.ext4 -q -L harbor-data "$dev"
  else
    log "reusing existing filesystem on $dev"
  fi
  local uuid
  uuid="$(blkid -o value -s UUID "$dev")"
  mkdir -p "$DATA_DIR"
  grep -q "UUID=$uuid" /etc/fstab || echo "UUID=$uuid $DATA_DIR ext4 defaults,nofail 0 2" >> /etc/fstab
  mountpoint -q "$DATA_DIR" || mount "$DATA_DIR"
  # Never start Harbor on an empty /data if the volume is missing on a later boot
  mkdir -p /etc/systemd/system/harbor.service.d
  printf '[Unit]\nRequiresMountsFor=%s\n' "$DATA_DIR" > /etc/systemd/system/harbor.service.d/data-volume.conf
  systemctl daemon-reload
}

cert_matches() {
  if [[ "$HARBOR_FQDN" =~ ^[0-9.]+$ ]]; then
    openssl x509 -in "$TLS_DIR/harbor.crt" -noout -checkip "$HARBOR_FQDN" | grep -q "does match"
  else
    openssl x509 -in "$TLS_DIR/harbor.crt" -noout -checkhost "$HARBOR_FQDN" | grep -q "does match"
  fi
}

# True only for a cert the image generated itself (signed by the local CA)
issued_by_local_ca() {
  [ -s "$TLS_DIR/ca.key" ] && openssl verify -CAfile "$TLS_DIR/ca.crt" "$TLS_DIR/harbor.crt" >/dev/null 2>&1
}

# Server cert for $HARBOR_FQDN signed by the local CA (created if missing)
issue_server_cert() {
  local san
  if [[ "$HARBOR_FQDN" =~ ^[0-9.]+$ ]]; then san="IP:$HARBOR_FQDN"; else san="DNS:$HARBOR_FQDN"; fi
  if [ ! -s "$TLS_DIR/ca.key" ]; then
    openssl req -x509 -newkey rsa:4096 -nodes -days 3650 \
      -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" -subj "/CN=Harbor-Root-CA ($HARBOR_FQDN)"
  fi
  openssl req -newkey rsa:4096 -nodes \
    -keyout "$TLS_DIR/harbor.key" -out "$TLS_DIR/harbor.csr" -subj "/CN=$HARBOR_FQDN"
  openssl x509 -req -in "$TLS_DIR/harbor.csr" -days 3650 \
    -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial \
    -out "$TLS_DIR/harbor.crt" \
    -extfile <(printf "subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth" "$san")
  rm -f "$TLS_DIR/harbor.csr" "$TLS_DIR/ca.srl"
  chmod 600 "$TLS_DIR/harbor.key" "$TLS_DIR/ca.key"
  log "clients must trust $TLS_DIR/ca.crt (copy to the client and system-trust it)"
}

mkdir -p "$TLS_DIR"

# Values must be shell-quoted (KEY='value'); a parse error fails the service instead of losing values
# shellcheck disable=SC1090
if [ -f "$CONF" ]; then . "$CONF"; fi

# A cert+key passed via cloud-init is never replaced
PROVIDED_TLS=false
[ -s "$TLS_DIR/harbor.crt" ] && [ -s "$TLS_DIR/harbor.key" ] && PROVIDED_TLS=true

[ "${HARBOR_DATA_VOLUME:-false}" = "true" ] && setup_data_volume

REUSE=false
if mountpoint -q "$DATA_DIR" && [ -e "$PERSIST/harbor.yml" ]; then
  [ -s "$PERSIST/harbor.yml" ] || { log "ERROR: $PERSIST/harbor.yml is empty, the volume holds an incomplete Harbor install"; exit 1; }
  REUSE=true
  log "existing Harbor data found on $DATA_DIR, reusing its configuration"
  # Restore stored TLS files without overwriting a cert+key passed via cloud-init
  cp --update=none "$PERSIST/tls/"* "$TLS_DIR/"
fi

# FQDN: default to the instance primary IP
if [ -z "${HARBOR_FQDN:-}" ]; then
  HARBOR_FQDN="$(hostname -I | awk '{print $1}')"
  log "HARBOR_FQDN not provided, using instance IP: $HARBOR_FQDN"
fi
[[ "$HARBOR_FQDN" =~ ^[A-Za-z0-9.-]+$ ]] || { log "ERROR: invalid HARBOR_FQDN: $HARBOR_FQDN"; exit 1; }

if [ ! -s "$TLS_DIR/harbor.crt" ] || [ ! -s "$TLS_DIR/harbor.key" ]; then
  log "cert/key not provided, generating self-signed CA + server cert for $HARBOR_FQDN"
  issue_server_cert
elif ! cert_matches; then
  if [ "$PROVIDED_TLS" = false ] && [ "$REUSE" = true ] && issued_by_local_ca; then
    log "address changed to $HARBOR_FQDN, reissuing the generated server cert from the existing CA"
    issue_server_cert
  else
    log "WARNING: the TLS certificate does not match $HARBOR_FQDN"
  fi
fi

GENERATED_PASS=false
# harbor.yml holds the admin and DB passwords: create it root-only before writing them
install -m 600 /dev/null "$HARBOR_DIR/harbor.yml"
if [ "$REUSE" = true ]; then
  # DB password and admin password belong to the existing database: keep them
  [ -n "${HARBOR_ADMIN_PASSWORD:-}" ] && log "existing data: HARBOR_ADMIN_PASSWORD ignored, admin password unchanged"
  cp "$PERSIST/harbor.yml" "$HARBOR_DIR/harbor.yml"
  sed -i "s|^hostname:.*|hostname: $HARBOR_FQDN|" "$HARBOR_DIR/harbor.yml"
else
  [ -d "$SECRETS_DIR" ] && log "retrying first boot: reusing passwords generated by the previous attempt"
  if [ -z "${HARBOR_ADMIN_PASSWORD:-}" ]; then
    HARBOR_ADMIN_PASSWORD="$(random_password admin 20)"
    GENERATED_PASS=true
    log "HARBOR_ADMIN_PASSWORD not provided, using a random one"
  fi
  [ -n "${HARBOR_DB_PASSWORD:-}" ] || HARBOR_DB_PASSWORD="$(random_password db 24)"
  # Render harbor.yml from the shipped template (robust across Harbor versions)
  # Values go through ENVIRON, so no shell/sed/awk escaping applies to them.
  # The first 2-space-indented 'password:' belongs to the database section.
  ADMIN_PW_YAML="$(yaml_quote "$HARBOR_ADMIN_PASSWORD")" DB_PW_YAML="$(yaml_quote "$HARBOR_DB_PASSWORD")" \
  FQDN="$HARBOR_FQDN" CRT="$TLS_DIR/harbor.crt" KEY="$TLS_DIR/harbor.key" \
  awk '
    /^hostname:/               { print "hostname: " ENVIRON["FQDN"]; next }
    /^  certificate:/          { print "  certificate: " ENVIRON["CRT"]; next }
    /^  private_key:/          { print "  private_key: " ENVIRON["KEY"]; next }
    /^harbor_admin_password:/  { print "harbor_admin_password: " ENVIRON["ADMIN_PW_YAML"]; next }
    /^  password: / && !db     { print "  password: " ENVIRON["DB_PW_YAML"]; db = 1; next }
    { print }
  ' "$HARBOR_DIR/harbor.yml.tmpl" > "$HARBOR_DIR/harbor.yml"
fi

log "preparing Harbor config and starting containers (images are pre-loaded)"
cd "$HARBOR_DIR"
./prepare
# On reuse the admin password comes from the stored harbor.yml
[ "$REUSE" = true ] && HARBOR_ADMIN_PASSWORD="$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["harbor_admin_password"], end="")' harbor.yml)"
# docker compose expands $VARs in env files: pass the admin password double-quoted and escaped
e=${HARBOR_ADMIN_PASSWORD//\\/\\\\}; e=${e//\"/\\\"}; e=${e//\$/\\\$}
core_env="$(V="$e" awk '/^HARBOR_ADMIN_PASSWORD=/ { print "HARBOR_ADMIN_PASSWORD=\"" ENVIRON["V"] "\""; next } { print }' common/config/core/env)"
printf '%s\n' "$core_env" > common/config/core/env
/opt/harbor-bootstrap/harbor-start.sh

umask 077
if [ "$REUSE" = true ] && [ -f "$PERSIST/credentials.txt" ]; then
  sed "s|^Harbor URL:.*|Harbor URL:     https://$HARBOR_FQDN|" "$PERSIST/credentials.txt" > /etc/harbor/credentials.txt
else
  if [ "$REUSE" = true ]; then
    pw_line="Admin password: unchanged, set by the original install on this data volume"
  else
    pw_line="Initial admin password: $HARBOR_ADMIN_PASSWORD"
  fi
  cat > /etc/harbor/credentials.txt <<EOF
Harbor URL:     https://$HARBOR_FQDN
Admin user:     admin
$pw_line
$([ -s "$TLS_DIR/ca.crt" ] && echo "CA cert:        $TLS_DIR/ca.crt (clients must trust this)")
EOF
fi

if mountpoint -q "$DATA_DIR"; then
  mkdir -p "$PERSIST/tls"
  cp "$HARBOR_DIR/harbor.yml" /etc/harbor/credentials.txt "$PERSIST/"
  cp "$TLS_DIR/"* "$PERSIST/tls/"
  chmod -R go-rwx "$PERSIST"
fi

# The DB container keeps initializing after 'compose up' returns: wait until Harbor is healthy
log "waiting for Harbor to become healthy"
for i in $(seq 120); do
  curl -sfk --max-time 5 https://localhost/api/v2.0/health \
    | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)["status"] != "healthy")' 2>/dev/null && break
  [ "$i" = 120 ] && { log "ERROR: Harbor did not become healthy within 10 minutes"; exit 1; }
  sleep 5
done
# The passwords are now in harbor.yml and credentials.txt: drop the retry copies
rm -rf "${SECRETS_DIR:?}"
# Flush data and config: deleting the instance is a hard power-off and would tear recent writes
sync

[ "$GENERATED_PASS" = true ] && log "generated admin password saved to /etc/harbor/credentials.txt (root only)"

touch "$DONE"
log "done - Harbor is available at https://$HARBOR_FQDN"
