#!/usr/bin/env bash
set -euo pipefail

cd /var/www/delivery/delivery-deployment
ENV_FILE=".env.production"
COMPOSE="docker compose --env-file $ENV_FILE -f docker-compose.yml -f docker-compose.bluegreen.yml"
UPSTREAM_FILE="nginx/frontend-upstream.conf"

log() {
  echo "[BLUE-GREEN FRONTEND $(date '+%Y-%m-%d %H:%M:%S')] $*"
}

if grep -q "frontend-green" "$UPSTREAM_FILE" 2>/dev/null; then
  ACTIVE="green"
  NEXT="blue"
else
  ACTIVE="blue"
  NEXT="green"
fi

log "Active slot: $ACTIVE | Deploying inactive slot: $NEXT"

# One-time migration off legacy single delivery-frontend container if still holding :3000
if docker ps --format '{{.Names}}' | grep -qx "delivery-frontend"; then
  log "Migrating from legacy delivery-frontend container to Blue-Green proxy..."
  $COMPOSE build "frontend-$NEXT"
  $COMPOSE up -d --no-deps "frontend-$NEXT"
  for i in $(seq 1 45); do
    if docker exec "delivery-frontend-$NEXT" wget -q -O /dev/null --timeout=3 http://127.0.0.1:3000/ 2>/dev/null; then
      break
    fi
    sleep 2
  done
  cat > "$UPSTREAM_FILE" <<EOF
set \$frontend_upstream http://frontend-$NEXT:3000;
set \$frontend_slot "$NEXT";
EOF
  docker stop delivery-frontend && docker rm delivery-frontend
  $COMPOSE up -d --no-deps frontend-proxy
  log "Traffic now live on $NEXT via delivery-frontend-proxy."
  exit 0
fi

# Ensure proxy is running
$COMPOSE up -d --no-deps frontend-proxy

log "Building & starting frontend-$NEXT (traffic remains 100% on $ACTIVE)..."
$COMPOSE build "frontend-$NEXT"
$COMPOSE up -d --no-deps --force-recreate "frontend-$NEXT"

log "Running healthcheck on frontend-$NEXT..."
READY=0
for i in $(seq 1 45); do
  if docker exec "delivery-frontend-$NEXT" wget -q -O /dev/null --timeout=3 http://127.0.0.1:3000/ 2>/dev/null; then
    READY=1
    break
  fi
  sleep 2
done

if [ "$READY" -ne 1 ]; then
  log "ERROR: frontend-$NEXT failed healthcheck! Rolling back (traffic stays on $ACTIVE)."
  $COMPOSE stop "frontend-$NEXT" || true
  exit 1
fi

log "Healthcheck PASSED on frontend-$NEXT. Switching traffic -> $NEXT..."
cat > "$UPSTREAM_FILE" <<EOF
set \$frontend_upstream http://frontend-$NEXT:3000;
set \$frontend_slot "$NEXT";
EOF

docker exec delivery-frontend-proxy nginx -t
docker exec delivery-frontend-proxy nginx -s reload
log "Traffic is now 100% on $NEXT (X-Upstream-Slot: $NEXT)."

log "Draining $ACTIVE for 5s before stopping..."
sleep 5
if docker ps --format '{{.Names}}' | grep -qx "delivery-frontend-$ACTIVE"; then
  $COMPOSE stop "frontend-$ACTIVE"
fi

log "Blue-Green frontend deploy complete. Active slot: $NEXT"
docker ps --filter "name=delivery-frontend"
