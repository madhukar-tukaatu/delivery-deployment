#!/usr/bin/env bash
set -euo pipefail

cd /var/www/delivery/delivery-deployment
ENV_FILE=".env.production"
COMPOSE="docker compose --env-file $ENV_FILE -f docker-compose.yml -f docker-compose.bluegreen.yml"
UPSTREAM_FILE="nginx/backend-upstream.conf"

log() {
  echo "[BLUE-GREEN BACKEND $(date '+%Y-%m-%d %H:%M:%S')] $*"
}

if grep -q "backend-app-green" "$UPSTREAM_FILE" 2>/dev/null; then
  ACTIVE="green"
  NEXT="blue"
else
  ACTIVE="blue"
  NEXT="green"
fi

log "Active slot: $ACTIVE | Deploying inactive slot: $NEXT"

log "Building & starting backend-app-$NEXT (traffic remains on current upstream)..."
$COMPOSE build "backend-app-$NEXT" backend-queue backend-scheduler backend-reverb
$COMPOSE up -d --no-deps --force-recreate "backend-app-$NEXT"

log "Waiting for PHP-FPM on backend-app-$NEXT:9000..."
READY=0
for i in $(seq 1 60); do
  if docker exec "delivery-backend-app-$NEXT" php -r 'exit(@fsockopen("127.0.0.1", 9000) ? 0 : 1);' >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 2
done

if [ "$READY" -ne 1 ]; then
  log "ERROR: backend-app-$NEXT failed PHP-FPM healthcheck! Rolling back."
  $COMPOSE stop "backend-app-$NEXT" || true
  exit 1
fi

log "Running migrations & warming caches on backend-app-$NEXT..."
docker exec "delivery-backend-app-$NEXT" php artisan migrate --force
docker exec "delivery-backend-app-$NEXT" php artisan storage:link || true
docker exec "delivery-backend-app-$NEXT" php artisan optimize:clear
docker exec "delivery-backend-app-$NEXT" php artisan config:cache
docker exec "delivery-backend-app-$NEXT" php artisan view:cache
docker exec "delivery-backend-app-$NEXT" php artisan route:cache || docker exec "delivery-backend-app-$NEXT" php artisan route:clear

log "Switching backend-nginx upstream -> backend-app-$NEXT:9000..."
cat > "$UPSTREAM_FILE" <<EOF
set \$php_upstream backend-app-$NEXT:9000;
set \$backend_slot "$NEXT";
EOF

$COMPOSE up -d --no-deps backend-nginx
docker exec delivery-backend-nginx nginx -t
docker exec delivery-backend-nginx nginx -s reload
log "Traffic is now 100% on backend-app-$NEXT (X-Upstream-Slot: $NEXT)."

log "Updating queue, scheduler & reverb workers..."
$COMPOSE up -d --no-deps --force-recreate backend-queue backend-scheduler backend-reverb

log "Draining previous backend slot ($ACTIVE) for 5s..."
sleep 5
if docker ps --format '{{.Names}}' | grep -qx "delivery-backend-app-$ACTIVE"; then
  $COMPOSE stop "backend-app-$ACTIVE"
fi
if docker ps --format '{{.Names}}' | grep -qx "delivery-backend-app"; then
  docker stop delivery-backend-app || true
fi

log "Blue-Green backend deploy complete. Active slot: $NEXT"
docker ps --filter "name=delivery-backend"
