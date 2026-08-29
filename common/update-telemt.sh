#!/usr/bin/env bash
# Auto-update telemt to the latest GitHub release for one instance.
#
#   update-telemt.sh <instance>        # e.g. update-telemt.sh chained
#
# Reads TELEMT_VERSION from instances/<instance>.env. If a newer release exists:
# bumps the version line, re-renders configs, rebuilds + recreates the telemt
# container, then health-checks it (running + not restart-looping). On any failure
# it rolls the version back and rebuilds. No-op when already up to date.
# Set TELEMT_HOLD=1 in the instance env to pin (skip auto-update).
#
# Driven by systemd (common/systemd/telemt-update.{service,timer}) or `make update`.
set -euo pipefail

HOST="${1:-${HOST:-}}"
[ -n "$HOST" ] || { echo "usage: update-telemt.sh <instance>  (or HOST=<instance>)" >&2; exit 1; }

SELF="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SELF/.." && pwd)"
DEPLOY="$ROOT/deploy"
ENV_FILE="$ROOT/instances/$HOST.env"
SERVICE="telemt"; CONTAINER="telemt"
GH_API="https://api.github.com/repos/telemt/telemt/releases/latest"
HEALTH_WAIT="${HEALTH_WAIT:-20}"
API_HEALTH_URL="http://127.0.0.1:9091/v1/health/ready"

log() { echo "[$(date -Is)] telemt-update($HOST): $*"; }

if [ ! -f "$ENV_FILE" ] || ! grep -q '^TELEMT_VERSION=' "$ENV_FILE"; then
  log "TELEMT_VERSION not found in $ENV_FILE; aborting."; exit 1
fi
CURRENT="$(grep '^TELEMT_VERSION=' "$ENV_FILE" | head -n1 | cut -d= -f2)"

# Hold: pin this instance at its current version (set when a release is known-broken).
if grep -qiE '^TELEMT_HOLD=(1|true|yes)$' "$ENV_FILE"; then
  log "TELEMT_HOLD set; holding at $CURRENT (auto-update skipped)."; exit 0
fi

LATEST="$(curl -fsSL "$GH_API" | jq -r '.tag_name')"
[ -n "$LATEST" ] && [ "$LATEST" != "null" ] || { log "Could not fetch latest tag; aborting."; exit 1; }

log "current=$CURRENT latest=$LATEST"
[ "$CURRENT" = "$LATEST" ] && { log "Already up to date."; exit 0; }
log "Updating $CURRENT -> $LATEST"

cd "$DEPLOY"
# render + run compose with the instance env exported (so ${HOST}/${*_VERSION} resolve)
apply() { "$DEPLOY/render.sh" "$HOST" >/dev/null; set -a; . "$ENV_FILE"; set +a; HOST="$HOST" docker compose "$@"; }

rollback() {
  log "Rolling back to $CURRENT"
  sed -i "s/^TELEMT_VERSION=.*/TELEMT_VERSION=$CURRENT/" "$ENV_FILE"
  apply build "$SERVICE" && apply up -d "$SERVICE" || log "WARNING: rollback rebuild failed — manual intervention needed!"
}

sed -i "s/^TELEMT_VERSION=.*/TELEMT_VERSION=$LATEST/" "$ENV_FILE"
apply build "$SERVICE"  || { log "Build failed.";    rollback; exit 1; }
apply up -d "$SERVICE"  || { log "Recreate failed."; rollback; exit 1; }

sleep "$HEALTH_WAIT"
RUNNING="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || echo false)"
RESTARTING="$(docker inspect -f '{{.State.Restarting}}' "$CONTAINER" 2>/dev/null || echo true)"
if [ "$RUNNING" != "true" ] || [ "$RESTARTING" = "true" ]; then
  log "Container unhealthy after update (running=$RUNNING restarting=$RESTARTING)."
  apply logs --tail=30 "$SERVICE" || true
  rollback; exit 1
fi

# The process may be running while its control plane or an egress route is
# broken. Probe telemt itself, then require every configured upstream to be
# healthy. On a chained host this covers both the direct mask route and the
# Shadowsocks DC route instead of accepting a partially healthy deployment.
if ! docker exec "$CONTAINER" telemt healthcheck /etc/telemt/telemt.toml --mode liveness; then
  log "Container liveness probe failed after update."
  apply logs --tail=30 "$SERVICE" || true
  rollback; exit 1
fi

HEALTH_JSON="$(curl -fsS --max-time 5 \
  -H "Authorization: Bearer $API_TOKEN" "$API_HEALTH_URL" 2>/dev/null || true)"
if ! jq -e '
  .data.ready == true and
  (.data.total_upstreams > 0) and
  (.data.healthy_upstreams == .data.total_upstreams)
' >/dev/null 2>&1 <<<"$HEALTH_JSON"; then
  HEALTH_SUMMARY="$(jq -r '
    if .data then
      "ready=\(.data.ready) upstreams=\(.data.healthy_upstreams)/\(.data.total_upstreams) reason=\(.data.reason)"
    else
      "unavailable"
    end
  ' <<<"$HEALTH_JSON" 2>/dev/null || echo unavailable)"
  log "Readiness probe failed after update ($HEALTH_SUMMARY)."
  apply logs --tail=30 "$SERVICE" || true
  rollback; exit 1
fi

HEALTH_SUMMARY="$(jq -r '"upstreams=\(.data.healthy_upstreams)/\(.data.total_upstreams)"' \
  <<<"$HEALTH_JSON")"
log "Update to $LATEST successful ($HEALTH_SUMMARY)."
