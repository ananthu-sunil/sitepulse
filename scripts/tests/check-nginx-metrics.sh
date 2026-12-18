#!/usr/bin/env bash
# Regression check: the API server's Prometheus endpoint must not be reachable through the client's
# nginx (docker/client/nginx.conf), while /api/ routes and the frontend keep working.
#
# Runs the real images on a private Docker network: the server image (no database needed for
# /health and /metrics) under the hostname "server", and the client image built from nginx.conf.
# Nothing is published on the host.
#
#   bash scripts/tests/check-nginx-metrics.sh <server-image> <client-image>
#   bash scripts/tests/check-nginx-metrics.sh sitepulse-server:metrics sitepulse-client:metrics
set -euo pipefail

SERVER_IMAGE="${1:?usage: $0 <server-image> <client-image>}"
CLIENT_IMAGE="${2:?usage: $0 <server-image> <client-image>}"
cd "$(dirname "${BASH_SOURCE[0]}")"

suffix="$$-$RANDOM"
net="sitepulse-nginx-check-$suffix"
server="sitepulse-nginx-check-server-$suffix"
client="sitepulse-nginx-check-client-$suffix"

cleanup() {
  docker rm -f "$server" "$client" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== nginx -t (configuration syntax, with 'server' resolvable)"
docker run --rm --add-host server:127.0.0.1 "$CLIENT_IMAGE" nginx -t

docker network create "$net" >/dev/null

# Port 1 has nothing listening: the server starts (the pool connects lazily) and answers routes
# that need the database with its own errors. No credentials are involved.
docker run -d --name "$server" --network "$net" --network-alias server \
  -e NODE_ENV=production -e PORT=3000 \
  -e DATABASE_URL=postgresql://nginx_check:unused@127.0.0.1:1/none \
  "$SERVER_IMAGE" >/dev/null

docker run -d --name "$client" --network "$net" --network-alias client "$CLIENT_IMAGE" >/dev/null

echo "== waiting for both containers"
for _ in $(seq 1 60); do
  if docker run --rm --network "$net" "$SERVER_IMAGE" node -e \
    "Promise.all([fetch('http://server:3000/health'), fetch('http://client/')]).then(r => process.exit(r.every(x => x.ok) ? 0 : 1)).catch(() => process.exit(1))" \
    >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "== probing"
if ! docker run --rm -i --network "$net" "$SERVER_IMAGE" node --input-type=module - < nginx-metrics-probe.mjs; then
  echo "--- client logs"; docker logs "$client" 2>&1 | tail -20
  echo "--- server logs"; docker logs "$server" 2>&1 | tail -20
  exit 1
fi
