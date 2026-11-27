#!/usr/bin/env bash
# Render all per-host configs from a single instance file (instances/<host>.env)
# into deploy/.generated/<host>/ (gitignored). The generated files are what
# docker compose mounts. Re-run whenever the instance .env changes.
#
#   ./render.sh <instance-name>     # e.g. ./render.sh chained
#
# This is the whole point of the single-folder layout: every per-host value and
# secret lives in ONE ini-style file; telemt.toml / nginx.conf / panel.toml /
# .htpasswd / regru.ini are generated, never hand-edited.
set -euo pipefail

HOST="${1:?usage: render.sh <instance-name>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ENVF="$ROOT/instances/$HOST.env"
[ -f "$ENVF" ] || { echo "render: no such instance file: $ENVF" >&2; exit 1; }

# shellcheck disable=SC1090
set -a; . "$ENVF"; set +a

case "${API_RUNTIME_EDGE_ENABLED:-false}" in
  true|false) ;;
  *) echo "render: API_RUNTIME_EDGE_ENABLED must be true or false" >&2; exit 1 ;;
esac

# Optional numeric TCP MSS experiment; empty keeps the kernel default.
if [ -n "${CLIENT_MSS:-}" ]; then
  if [[ ! "$CLIENT_MSS" =~ ^[0-9]{2,4}$ ]] || (( 10#$CLIENT_MSS < 88 || 10#$CLIENT_MSS > 4096 )); then
    echo "render: CLIENT_MSS must be empty or an integer in 88..4096" >&2
    exit 1
  fi
fi

# required for every host
: "${DOMAIN:?set in instance env}" "${EGRESS:?direct|chained}" \
  "${USERS:?space-separated name:secret pairs}" "${API_TOKEN:?}" \
  "${PANEL_BASE_PATH:?}" "${PANEL_ADMIN_USER:?}" "${PANEL_ADMIN_PASS_HASH:?}" \
  "${PANEL_JWT_SECRET:?}" "${PANEL_BASIC_USER:?}" "${PANEL_BASIC_PASS_HASH:?}" \
  "${CERT_EMAIL:?}" "${REGRU_USER:?}" "${REGRU_PASS:?}" >/dev/null
case "$EGRESS" in
  direct) ;;
  chained) : "${SS_URL:?required when EGRESS=chained}" >/dev/null ;;
  *) echo "render: EGRESS must be 'direct' or 'chained', got '$EGRESS'" >&2; exit 1 ;;
esac

GEN="$HERE/.generated/$HOST"
mkdir -p "$GEN"

# ---------------- telemt.toml ----------------
{
  cat <<EOF
# GENERATED from instances/$HOST.env by render.sh — DO NOT EDIT (edit the .env).
[general]
use_middle_proxy = false
# Fail closed on misspelled or removed config keys instead of silently ignoring
# them after an upgrade.
config_strict = true
# RST instead of FIN for unauthenticated connections (scanners, DPI probes) —
# frees kernel sockets instantly; authenticated sessions close gracefully.
rst_on_close = "errors"

[general.modes]
classic = false
secure = false
tls = true

[general.links]
# Links contain user secrets. They are provisioned out of band, so do not copy
# them into persistent Docker logs at every startup.
show = []
public_host = "$DOMAIN"
public_port = 443

[server]
port = 443
client_mss = "${CLIENT_MSS:-}"

[server.api]
enabled = true
# Default whitelist is 127.0.0.0/8; the docker subnet lets the panel reach the API
# via host.docker.internal. The bearer token is the real gate.
whitelist = ["127.0.0.0/8", "172.16.0.0/12"]
auth_header = "Bearer $API_TOKEN"
# Optional connection, control-plane event, and TLS fingerprint diagnostics.
runtime_edge_enabled = ${API_RUNTIME_EDGE_ENABLED:-false}
runtime_edge_cache_ttl_ms = 1000
runtime_edge_top_n = 10
EOF

  # Per-IP SYN limiter (V2 two-tier). Chained hosts always need burst staggering;
  # direct hosts can opt in with SYNLIMIT=1 when RU clients hit TSPU throttling.
  # V2 adds a separate iOS bucket (TTL<65, pktlen=64) with higher burst to
  # accommodate iOS Telegram's aggressive reconnect pattern.
  if [ "$EGRESS" = chained ] || [ "${SYNLIMIT:-0}" = 1 ]; then
    cat <<EOF

[[server.listeners]]
ip = "0.0.0.0"
port = 443
synlimit = "nftables"
synlimit_seconds = ${SYNLIMIT_SECONDS:-60}
synlimit_hitcount = ${SYNLIMIT_HITCOUNT:-48}
synlimit_burst = ${SYNLIMIT_BURST:-1}
synlimit_ios_seconds = ${SYNLIMIT_IOS_SECONDS:-1}
synlimit_ios_hitcount = ${SYNLIMIT_IOS_HITCOUNT:-12}
synlimit_ios_burst = ${SYNLIMIT_IOS_BURST:-24}
EOF
  fi

  cat <<EOF

[censorship]
tls_domain = "$DOMAIN"
# Reject unknown SNI with TLS alert (like nginx ssl_reject_handshake) instead of
# silent drop — looks like a normal web server to DPI active probes.
unknown_sni_action = "reject_handshake"
mask_host = "127.0.0.1"
mask_port = 8443
EOF
  [ "$EGRESS" = chained ] && echo 'tls_fetch_scope = "mask"'
  cat <<EOF
# Raised so the admin panel (mask-relayed behind the storefront) keeps long-lived
# sessions/websockets alive. Affects only the mask path, not Telegram proxying.
mask_relay_timeout_ms = 1800000
mask_relay_idle_timeout_ms = 60000

[access.users]
EOF
  for u in $USERS; do printf '%s = "%s"\n' "${u%%:*}" "${u#*:}"; done

  # Egress routing — chained sends DC traffic through the Shadowsocks exit.
  if [ "$EGRESS" = chained ]; then
    cat <<EOF

[[upstreams]]
type = "direct"
scopes = "mask"

[[upstreams]]
type = "shadowsocks"
url = "$SS_URL"
EOF
  fi
} > "$GEN/telemt.toml"

# ---------------- panel.toml ----------------
# Only trust the dedicated Docker bridge used by nginx. Empty by default;
# per-host bridge CIDRs belong in the instance env, separated by spaces.
PANEL_TRUSTED_PROXIES_TOML=""
for proxy in ${PANEL_TRUSTED_PROXIES:-}; do
  case "$proxy" in
    *[!0-9a-fA-F:./]*) echo "render: invalid PANEL_TRUSTED_PROXIES entry" >&2; exit 1 ;;
  esac
  PANEL_TRUSTED_PROXIES_TOML="${PANEL_TRUSTED_PROXIES_TOML}\"$proxy\", "
done
cat > "$GEN/panel.toml" <<EOF
# GENERATED from instances/$HOST.env by render.sh — DO NOT EDIT (edit the .env).
listen = "0.0.0.0:8080"
base_path = "$PANEL_BASE_PATH"
trusted_proxies = [$PANEL_TRUSTED_PROXIES_TOML]

[telemt]
url = "http://host.docker.internal:9091"
auth_header = "Bearer $API_TOKEN"
container_name = "telemt"
config_path = "/etc/telemt/telemt.toml"

[auth]
username = "$PANEL_ADMIN_USER"
password_hash = "$PANEL_ADMIN_PASS_HASH"
jwt_secret = "$PANEL_JWT_SECRET"
session_ttl = "24h"
EOF

# ---------------- nginx.conf ----------------
sed -e "s#__DOMAIN__#$DOMAIN#g" -e "s#__PANEL_PATH__#$PANEL_BASE_PATH#g" \
  "$HERE/templates/nginx.conf.tmpl" > "$GEN/nginx.conf"

# ---------------- nginx .htpasswd ----------------
printf '%s:%s\n' "$PANEL_BASIC_USER" "$PANEL_BASIC_PASS_HASH" > "$GEN/.htpasswd"

# ---------------- certbot regru.ini ----------------
cat > "$GEN/regru.ini" <<EOF
dns_username = $REGRU_USER
dns_password = $REGRU_PASS
EOF
chmod 600 "$GEN/regru.ini"

echo "render: wrote $GEN/{telemt.toml,panel.toml,nginx.conf,.htpasswd,regru.ini}  (EGRESS=$EGRESS)"
