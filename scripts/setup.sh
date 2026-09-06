#!/usr/bin/env bash
# =============================================================================
# setup.sh — one-time preparation & sanity checks
#   1. Validates .env exists and required vars are set
#   2. Creates the unified /data tree (torrents + media)
#   3. Verifies everything sits on ONE filesystem (hardlinks requirement)
#   4. Creates local config directories with correct ownership
# =============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[!!]${NC} $1"; }
fail() { echo -e "${RED}[XX]${NC} $1"; exit 1; }

cd "$(dirname "$0")/.."

# --- 1. .env ------------------------------------------------------------------
[[ -f .env ]] || fail ".env not found. Run:  cp .env.example .env  and fill it."
set -a
# shellcheck disable=SC1091
source .env
set +a

for v in DOMAIN ACME_EMAIL CF_API_TOKEN DATA_ROOT; do
  [[ -n "${!v:-}" ]] || fail "Required variable '$v' is empty in .env"
done
ok ".env loaded (DOMAIN=$DOMAIN, DATA_ROOT=$DATA_ROOT)"

PUID="${PUID:-1000}"; PGID="${PGID:-1000}"
GAMES_ROOT="${GAMES_DATA_ROOT:-$DATA_ROOT/games}"

# --- 2. Data tree ---------------------------------------------------------------
sudo mkdir -p \
  "$DATA_ROOT"/torrents/{movies,tv,music} \
  "$DATA_ROOT"/media/{movies,tv,music}
sudo chown -R "$PUID:$PGID" "$DATA_ROOT"
ok "Data tree created under $DATA_ROOT"

# --- 2b. Games tree (only if a games profile is enabled) ------------------------
if [[ ",${COMPOSE_PROFILES:-}," == *,games,* || ",${COMPOSE_PROFILES:-}," == *,pcgames,* || ",${COMPOSE_PROFILES:-}," == *,romsauto,* ]]; then
  sudo mkdir -p \
    "$GAMES_ROOT"/torrents \
    "$GAMES_ROOT"/library/roms \
    "$GAMES_ROOT"/library/bios
  sudo chown -R "$PUID:$PGID" "$GAMES_ROOT"
  ok "Games data tree created under $GAMES_ROOT"
  if [[ "$(stat -c %d "$GAMES_ROOT/torrents")" != "$(stat -c %d "$GAMES_ROOT/library")" ]]; then
    warn "$GAMES_ROOT/torrents and $GAMES_ROOT/library are on DIFFERENT filesystems — ROMarr's import will copy instead of move."
  fi
  _games_avail_kb=$(df --output=avail "$GAMES_ROOT" | tail -1 | tr -d ' ')
  if [[ "${_games_avail_kb:-0}" -lt 5242880 ]]; then
    warn "$GAMES_ROOT has less than 5GB free — a real ROM/PC-game library will fill this fast. See GAMES_DATA_ROOT in .env."
  fi
fi

# --- 3. Hardlink check (same filesystem device) --------------------------------
dev_torrents=$(stat -c %d "$DATA_ROOT/torrents")
dev_media=$(stat -c %d "$DATA_ROOT/media")
if [[ "$dev_torrents" == "$dev_media" ]]; then
  ok "torrents/ and media/ share one filesystem → hardlinks will work"
else
  warn "torrents/ and media/ are on DIFFERENT filesystems!"
  warn "Imports will COPY instead of hardlink (double space, broken seeding)."
  warn "Fix the mounts before going further. See README §Storage."
fi

# --- 4. Config dirs -------------------------------------------------------------
mkdir -p config/{caddy/data,caddy/config,gluetun,qbittorrent,prowlarr,sonarr,radarr,lidarr,bazarr,jellyfin,jellyseerr,tailscale}
mkdir -p config/romm/{resources,redis-data,assets,config} config/romm-db config/questarr config/ggrequestz config/ggrequestz-db config/romarr
ok "Config directories ready"

echo
ok "Setup complete. Next:"
echo "   1) Cloudflare: add wildcard A record  *.$(echo "$DOMAIN" | cut -d. -f1)  → your LAN IP (DNS only / grey cloud)"
echo "   2) docker compose up -d --build"
echo "   3) Follow README §Post-install checklist"
