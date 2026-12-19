#!/usr/bin/env bash
# Start Harbor. nginx resolves the core container's IP only at its own start, and core
# gets a new IP if it restarts during startup (e.g. DB not ready yet), so restart nginx
# once core is healthy.
set -euo pipefail
cd /opt/harbor
docker compose up -d
for i in $(seq 120); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' harbor-core 2>/dev/null)" = healthy ] && break
  [ "$i" = 120 ] && { echo "harbor-core did not become healthy within 10 minutes" >&2; exit 1; }
  sleep 5
done
docker compose restart proxy
