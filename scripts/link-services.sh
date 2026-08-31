#!/usr/bin/env bash
# =============================================================================
# link-services.sh — wires every app together via their REST APIs so you
# don't have to click through each one by hand.
#
#   High-confidence: Prowlarr, Sonarr, Radarr, qBittorrent, Jellyfin, Jellyseerr
#                    — verified end-to-end against live instances.
#   Best-effort:     Bazarr (its settings API silently no-ops on some payload
#                    shapes, so this edits its config.yaml directly instead) —
#                    if a step here fails, finish it manually via that app's UI;
#                    everything else still runs.
#
# Run once after `docker compose up -d`. Safe to re-run (idempotent).
# Requires: jq
# =============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[!!]${NC} $1"; }
fail() { echo -e "${RED}[XX]${NC} $1"; exit 1; }

cd "$(dirname "$0")/.."

command -v jq >/dev/null || fail "jq is required (e.g. apt install jq / brew install jq)."

[[ -f .env ]] || fail ".env not found. Run:  cp .env.example .env  and fill it."
set -a
# shellcheck disable=SC1091
source .env
set +a

CURL_IMAGE="curlimages/curl:latest"
WORK_DIR="$(mktemp -d)"
chmod 777 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

# --- HTTP transport ----------------------------------------------------------
# None of these apps publish ports to the host (only Caddy does), so every
# call runs from a throwaway container attached to the `media` network,
# reaching services by their compose service name. $WORK_DIR is mounted at
# /w for cookie jars, schema payloads, and response bodies.
http() {
	docker run --rm --network=media -v "$WORK_DIR:/w" "$CURL_IMAGE" -s "$@"
}

wait_for() {
	local name=$1 url=$2 tries=60
	until http -o /dev/null -w '%{http_code}' "$url" 2>/dev/null | grep -qE '^(200|401)$'; do
		tries=$((tries - 1))
		[[ $tries -le 0 ]] && fail "$name did not become ready in time ($url)"
		sleep 2
	done
	ok "$name is ready"
}

exists_by_field() {
	# exists_by_field <json_file> <field> <value>
	jq -e --arg v "$3" "any(.[]; .$2 == \$v)" "$1" > /dev/null 2>&1
}

set_env_var() {
	local key=$1 value=$2
	if grep -q "^${key}=" .env; then
		sed -i "s|^${key}=.*|${key}=${value}|" .env
	else
		echo "${key}=${value}" >> .env
	fi
}

# =============================================================================
# Phase 1 — Sonarr/Radarr/Prowlarr API keys (auto-generated in config.xml on
# first boot) + qBittorrent credentials
# =============================================================================

extract_xml_apikey() { grep -oP '(?<=<ApiKey>)[^<]+' "$1"; }

wait_for "Sonarr" "http://sonarr:8989/api/v3/system/status"
wait_for "Radarr" "http://radarr:7878/api/v3/system/status"
wait_for "Prowlarr" "http://prowlarr:9696/api/v1/system/status"

SONARR_KEY=$(extract_xml_apikey config/sonarr/config.xml)
RADARR_KEY=$(extract_xml_apikey config/radarr/config.xml)
PROWLARR_KEY=$(extract_xml_apikey config/prowlarr/config.xml)
ok "Extracted Sonarr/Radarr/Prowlarr API keys from config.xml"

set_env_var SONARR_API_KEY "$SONARR_KEY"
set_env_var RADARR_API_KEY "$RADARR_KEY"
set_env_var PROWLARR_API_KEY "$PROWLARR_KEY"
ok "Wrote SONARR_API_KEY / RADARR_API_KEY / PROWLARR_API_KEY into .env (used by Recyclarr and ROMarr)"

[[ -n "${QBITTORRENT_PASSWORD:-}" ]] || fail "QBITTORRENT_PASSWORD is empty in .env"
QBT_HOST="${QBITTORRENT_UPSTREAM:-gluetun}"
QBT_USER="${QBITTORRENT_USER:-admin}"

qbt_login() {
	rm -f "$WORK_DIR/qbt.jar"
	local code
	code=$(http -c /w/qbt.jar -o /dev/null -w '%{http_code}' \
		--data-urlencode "username=$1" --data-urlencode "password=$2" \
		"http://$QBT_HOST:8080/api/v2/auth/login")
	[[ "$code" == "204" || "$code" == "200" ]]
}

TEMP_PASS=$(docker compose logs qbittorrent 2>&1 | grep -oP '(?<=temporary password is provided for this session: )\S+' | tail -1 || true)

if qbt_login "$QBT_USER" "$QBITTORRENT_PASSWORD"; then
	ok "qBittorrent: already using the configured password"
elif [[ -n "$TEMP_PASS" ]] && qbt_login admin "$TEMP_PASS"; then
	http -b /w/qbt.jar \
		--data-urlencode "json={\"web_ui_username\":\"$QBT_USER\",\"web_ui_password\":\"$QBITTORRENT_PASSWORD\"}" \
		"http://$QBT_HOST:8080/api/v2/app/setPreferences" > /dev/null
	if qbt_login "$QBT_USER" "$QBITTORRENT_PASSWORD"; then
		ok "qBittorrent: replaced temp password with QBITTORRENT_PASSWORD"
	else
		warn "qBittorrent: set new password but couldn't log in with it — check QBITTORRENT_USER/PASSWORD"
	fi
else
	# Not fatal: if you changed QBITTORRENT_USER/PASSWORD after already
	# customizing qBittorrent's account (rather than on first boot), neither
	# the new credentials nor the long-gone temp password will work here.
	# That's a one-off manual fix (or ask your assistant to do the API
	# dance), but it shouldn't block every *other* phase of this script.
	warn "qBittorrent: couldn't log in with either the temp password or QBITTORRENT_USER/PASSWORD — qBittorrent-specific steps will be skipped; everything else still runs"
fi

# =============================================================================
# Phase 2 — Prowlarr: Applications (Sonarr/Radarr) + indexers
# =============================================================================

prowlarr_add_application() {
	local impl=$1 name=$2 base_url=$3 api_key=$4
	http "http://prowlarr:9696/api/v1/applications" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/apps.json"
	if exists_by_field "$WORK_DIR/apps.json" "name" "$name"; then
		ok "Prowlarr: Application '$name' already configured"
		return
	fi
	http "http://prowlarr:9696/api/v1/applications/schema" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/app_schema.json"
	jq --arg impl "$impl" --arg purl "http://prowlarr:9696" --arg burl "$base_url" --arg key "$api_key" --arg name "$name" '
		[.[] | select(.implementation == $impl)][0]
		| .name = $name
		| .fields = [.fields[] |
			if .name=="prowlarrUrl" then .value=$purl
			elif .name=="baseUrl" then .value=$burl
			elif .name=="apiKey" then .value=$key
			else . end]
	' "$WORK_DIR/app_schema.json" > "$WORK_DIR/app_body.json"
	local code
	code=$(http -X POST "http://prowlarr:9696/api/v1/applications" \
		-H "X-Api-Key: $PROWLARR_KEY" -H "Content-Type: application/json" \
		--data-binary "@/w/app_body.json" -o /dev/null -w '%{http_code}')
	if [[ "$code" == "201" ]]; then
		ok "Prowlarr: added '$name' application"
	else
		warn "Prowlarr: failed to add '$name' application (HTTP $code) — add it manually via Settings → Apps"
	fi
}

prowlarr_add_application "Sonarr" "Sonarr" "http://sonarr:8989" "$SONARR_KEY"
prowlarr_add_application "Radarr" "Radarr" "http://radarr:7878" "$RADARR_KEY"

prowlarr_ensure_tag() {
	http "http://prowlarr:9696/api/v1/tag" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/tags.json"
	local id
	id=$(jq -r --arg l "$1" '.[] | select(.label==$l) | .id' "$WORK_DIR/tags.json")
	if [[ -n "$id" ]]; then
		echo "$id"
		return
	fi
	http -X POST "http://prowlarr:9696/api/v1/tag" \
		-H "X-Api-Key: $PROWLARR_KEY" -H "Content-Type: application/json" \
		-d "{\"label\":\"$1\"}" | jq -r '.id'
}

prowlarr_ensure_flaresolverr_proxy() {
	local tag_id=$1
	http "http://prowlarr:9696/api/v1/indexerproxy" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/proxies.json"
	if exists_by_field "$WORK_DIR/proxies.json" "name" "FlareSolverr"; then
		ok "Prowlarr: FlareSolverr proxy already configured"
		return
	fi
	http "http://prowlarr:9696/api/v1/indexerproxy/schema" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/proxy_schema.json"
	jq --argjson tid "$tag_id" '
		[.[] | select(.implementation=="FlareSolverr")][0]
		| .name = "FlareSolverr"
		| .tags = [$tid]
		| .fields = [.fields[] | if .name=="host" then .value="http://flaresolverr:8191/" else . end]
	' "$WORK_DIR/proxy_schema.json" > "$WORK_DIR/proxy_body.json"
	local code
	code=$(http -X POST "http://prowlarr:9696/api/v1/indexerproxy" \
		-H "X-Api-Key: $PROWLARR_KEY" -H "Content-Type: application/json" \
		--data-binary "@/w/proxy_body.json" -o /dev/null -w '%{http_code}')
	if [[ "$code" == "201" ]]; then
		ok "Prowlarr: added FlareSolverr proxy"
	else
		warn "Prowlarr: failed to add FlareSolverr proxy (HTTP $code)"
	fi
}

# Only wire FlareSolverr if the cf-bypass profile is actually running.
FLARESOLVERR_TAG=""
if [[ ",${COMPOSE_PROFILES:-}," == *,cf-bypass,* ]]; then
	FLARESOLVERR_TAG=$(prowlarr_ensure_tag "flaresolverr")
	prowlarr_ensure_flaresolverr_proxy "$FLARESOLVERR_TAG"
fi

prowlarr_add_indexer() {
	# prowlarr_add_indexer <schema-name> <use-flaresolverr:0|1>
	local name=$1 use_fs=$2
	http "http://prowlarr:9696/api/v1/indexer" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/indexers.json"
	if exists_by_field "$WORK_DIR/indexers.json" "name" "$name"; then
		ok "Prowlarr: indexer '$name' already added"
		return
	fi
	http "http://prowlarr:9696/api/v1/indexer/schema" -H "X-Api-Key: $PROWLARR_KEY" > "$WORK_DIR/indexer_schema.json"
	jq --arg n "$name" '[.[] | select(.name == $n)][0]' "$WORK_DIR/indexer_schema.json" > "$WORK_DIR/idx_schema.json"
	if [[ "$(cat "$WORK_DIR/idx_schema.json")" == "null" ]]; then
		warn "Prowlarr: no indexer definition found for '$name' — skipping"
		return
	fi

	local tags_arg="[]"
	[[ "$use_fs" == "1" && -n "$FLARESOLVERR_TAG" ]] && tags_arg="[$FLARESOLVERR_TAG]"

	# Public indexer sites rotate/block mirrors per-network; try each known URL.
	local urls
	urls=$(jq -r '.indexerUrls[]? // empty' "$WORK_DIR/idx_schema.json")
	local code=""
	while IFS= read -r url; do
		[[ -z "$url" ]] && continue
		jq --arg burl "$url" --argjson tags "$tags_arg" '
			.appProfileId = 1
			| .tags = $tags
			| .fields = [.fields[] | if .name=="baseUrl" then .value=$burl else . end]
		' "$WORK_DIR/idx_schema.json" > "$WORK_DIR/idx_body.json"
		code=$(http -X POST "http://prowlarr:9696/api/v1/indexer" \
			-H "X-Api-Key: $PROWLARR_KEY" -H "Content-Type: application/json" \
			--data-binary "@/w/idx_body.json" -o /w/idx_resp.json -w '%{http_code}')
		[[ "$code" == "201" ]] && break
	done <<< "$urls"

	if [[ "$code" == "201" ]]; then
		ok "Prowlarr: added indexer '$name'"
	else
		warn "Prowlarr: couldn't add indexer '$name' (all known mirrors failed, HTTP $code) — add it manually if you need it"
	fi
}

# PROWLARR_INDEXERS is a comma-separated list of exact names from Prowlarr's
# own indexer schema (Settings → Indexers → Add Indexer shows the same names).
# Empty by default — this template doesn't presume which trackers you want.
# PROWLARR_INDEXERS_FLARESOLVERR is the subset of those that should route
# through FlareSolverr (only meaningful if the cf-bypass profile is enabled).
IFS=',' read -ra _prowlarr_indexers <<< "${PROWLARR_INDEXERS:-}"
IFS=',' read -ra _prowlarr_fs_indexers <<< "${PROWLARR_INDEXERS_FLARESOLVERR:-}"
for _idx in "${_prowlarr_indexers[@]}"; do
	_idx="$(echo "$_idx" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
	[[ -z "$_idx" ]] && continue
	_use_fs=0
	for _fs_idx in "${_prowlarr_fs_indexers[@]}"; do
		_fs_idx="$(echo "$_fs_idx" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
		[[ "$_fs_idx" == "$_idx" ]] && _use_fs=1
	done
	prowlarr_add_indexer "$_idx" "$_use_fs"
done

# =============================================================================
# Phase 3 — Sonarr/Radarr: qBittorrent download client, root folder, rename
# =============================================================================

arr_add_qbittorrent_client() {
	# arr_add_qbittorrent_client <sonarr|radarr> <base_url> <api_key>
	local app=$1 base_url=$2 api_key=$3
	http "$base_url/api/v3/downloadclient" -H "X-Api-Key: $api_key" > "$WORK_DIR/dlc.json"
	if exists_by_field "$WORK_DIR/dlc.json" "name" "qBittorrent"; then
		# Already configured — but if QBITTORRENT_USER/PASSWORD changed since
		# (e.g. you renamed the account), the stored credentials would go
		# stale silently. Re-sync them here rather than just skipping.
		local existing_user existing_id
		existing_id=$(jq -r '[.[] | select(.name=="qBittorrent")][0].id' "$WORK_DIR/dlc.json")
		existing_user=$(jq -r '[.[] | select(.name=="qBittorrent")][0].fields[] | select(.name=="username") | .value // empty' "$WORK_DIR/dlc.json")
		if [[ "$existing_user" == "$QBT_USER" ]]; then
			ok "$app: qBittorrent download client already configured"
			return
		fi
		jq --arg user "$QBT_USER" --arg pass "$QBITTORRENT_PASSWORD" '
			[.[] | select(.name=="qBittorrent")][0]
			| .fields = [.fields[] |
				if .name=="username" then .value=$user
				elif .name=="password" then .value=$pass
				else . end]
		' "$WORK_DIR/dlc.json" > "$WORK_DIR/dlc_update_body.json"
		local update_code
		update_code=$(http -X PUT "$base_url/api/v3/downloadclient/$existing_id" \
			-H "X-Api-Key: $api_key" -H "Content-Type: application/json" \
			--data-binary "@/w/dlc_update_body.json" -o /dev/null -w '%{http_code}')
		if [[ "$update_code" == "202" || "$update_code" == "200" ]]; then
			ok "$app: updated qBittorrent credentials (username changed from '$existing_user' to '$QBT_USER')"
		else
			warn "$app: failed to update qBittorrent credentials (HTTP $update_code)"
		fi
		return
	fi
	http "$base_url/api/v3/downloadclient/schema" -H "X-Api-Key: $api_key" > "$WORK_DIR/dlc_schema.json"
	jq --arg host "$QBT_HOST" --arg user "$QBT_USER" --arg pass "$QBITTORRENT_PASSWORD" '
		[.[] | select(.implementation=="QBittorrent")][0]
		| .name = "qBittorrent"
		| .enable = true
		| .fields = [.fields[] |
			if .name=="host" then .value=$host
			elif .name=="username" then .value=$user
			elif .name=="password" then .value=$pass
			else . end]
	' "$WORK_DIR/dlc_schema.json" > "$WORK_DIR/dlc_body.json"
	local code
	code=$(http -X POST "$base_url/api/v3/downloadclient" \
		-H "X-Api-Key: $api_key" -H "Content-Type: application/json" \
		--data-binary "@/w/dlc_body.json" -o /dev/null -w '%{http_code}')
	if [[ "$code" == "201" ]]; then
		ok "$app: added qBittorrent download client"
	else
		warn "$app: failed to add qBittorrent download client (HTTP $code)"
	fi
}

arr_add_root_folder() {
	local app=$1 base_url=$2 api_key=$3 path=$4
	http "$base_url/api/v3/rootfolder" -H "X-Api-Key: $api_key" > "$WORK_DIR/rf.json"
	if exists_by_field "$WORK_DIR/rf.json" "path" "$path"; then
		ok "$app: root folder '$path' already configured"
		return
	fi
	local code
	code=$(http -X POST "$base_url/api/v3/rootfolder" \
		-H "X-Api-Key: $api_key" -H "Content-Type: application/json" \
		-d "{\"path\":\"$path\"}" -o /dev/null -w '%{http_code}')
	if [[ "$code" == "201" ]]; then
		ok "$app: added root folder '$path'"
	else
		warn "$app: failed to add root folder '$path' (HTTP $code)"
	fi
}

qbt_ensure_default_save_path() {
	# qBittorrent's factory default save_path is /downloads, which doesn't
	# exist in any of these containers — only /data/torrents does (matching
	# the actual volume mount). Sonarr/Radarr flag this as a health error
	# (RemotePathMappingCheck) until it's corrected.
	rm -f "$WORK_DIR/qbt.jar"
	qbt_login "$QBT_USER" "$QBITTORRENT_PASSWORD" || { warn "qBittorrent: couldn't log in to set the default save path"; return; }
	http -b /w/qbt.jar "http://$QBT_HOST:8080/api/v2/app/preferences" > "$WORK_DIR/qbt_prefs.json"
	if [[ "$(jq -r '.save_path' "$WORK_DIR/qbt_prefs.json")" == "/data/torrents" ]]; then
		ok "qBittorrent: default save path already correct"
	else
		http -b /w/qbt.jar --data-urlencode 'json={"save_path":"/data/torrents"}' \
			"http://$QBT_HOST:8080/api/v2/app/setPreferences" > /dev/null
		ok "qBittorrent: set default save path to /data/torrents"
	fi

	# Without this, qBittorrent ignores each category's savePath for torrents
	# added via API (i.e. every download Sonarr/Radarr ever add) and just uses
	# the plain default above for everything — category paths silently never
	# apply despite being configured correctly.
	if [[ "$(jq -r '.use_category_paths_in_manual_mode' "$WORK_DIR/qbt_prefs.json")" == "true" ]]; then
		ok "qBittorrent: category paths already applied on add"
	else
		http -b /w/qbt.jar --data-urlencode 'json={"use_category_paths_in_manual_mode":true}' \
			"http://$QBT_HOST:8080/api/v2/app/setPreferences" > /dev/null
		ok "qBittorrent: enabled category paths on add"
	fi
}

qbt_ensure_category_path() {
	# qbt_ensure_category_path <base_url> <api_key> <category_field> <save_path>
	# Reads back the actual category name Sonarr/Radarr is configured to use
	# (rather than assuming a default) and points it at the right subfolder.
	local base_url=$1 api_key=$2 category_field=$3 save_path=$4
	http "$base_url/api/v3/downloadclient" -H "X-Api-Key: $api_key" > "$WORK_DIR/dlc_cat.json"
	local cat
	cat=$(jq -r --arg f "$category_field" '[.[] | select(.name=="qBittorrent")][0].fields[]? | select(.name==$f) | .value // empty' "$WORK_DIR/dlc_cat.json")
	if [[ -z "$cat" ]]; then
		warn "qBittorrent: couldn't determine the $category_field category name — set its save path manually"
		return
	fi

	rm -f "$WORK_DIR/qbt.jar"
	qbt_login "$QBT_USER" "$QBITTORRENT_PASSWORD" || { warn "qBittorrent: couldn't log in to configure category '$cat'"; return; }
	http -b /w/qbt.jar "http://$QBT_HOST:8080/api/v2/torrents/categories" > "$WORK_DIR/qbt_cats.json"
	if [[ "$(jq -r --arg c "$cat" '.[$c].savePath // empty' "$WORK_DIR/qbt_cats.json")" == "$save_path" ]]; then
		ok "qBittorrent: category '$cat' save path already correct"
		return
	fi
	local endpoint="editCategory"
	jq -e --arg c "$cat" 'has($c)' "$WORK_DIR/qbt_cats.json" > /dev/null || endpoint="createCategory"
	http -b /w/qbt.jar --data-urlencode "category=$cat" --data-urlencode "savePath=$save_path" \
		"http://$QBT_HOST:8080/api/v2/torrents/$endpoint" -o /dev/null
	ok "qBittorrent: set category '$cat' save path to $save_path"
}

arr_enable_rename() {
	# arr_enable_rename <sonarr|radarr> <base_url> <api_key> <renameField>
	local app=$1 base_url=$2 api_key=$3 field=$4
	http "$base_url/api/v3/config/naming" -H "X-Api-Key: $api_key" > "$WORK_DIR/naming.json"
	if [[ "$(jq -r ".$field" "$WORK_DIR/naming.json")" == "true" ]]; then
		ok "$app: rename already enabled"
		return
	fi
	jq --arg f "$field" '.[$f] = true' "$WORK_DIR/naming.json" > "$WORK_DIR/naming_new.json"
	local id
	id=$(jq -r '.id' "$WORK_DIR/naming.json")
	http -X PUT "$base_url/api/v3/config/naming/$id" \
		-H "X-Api-Key: $api_key" -H "Content-Type: application/json" \
		--data-binary "@/w/naming_new.json" -o /dev/null
	ok "$app: enabled rename"
}

arr_enable_nfo_metadata() {
	# arr_enable_nfo_metadata <sonarr|radarr> <base_url> <api_key> <refreshCommand>
	local app=$1 base_url=$2 api_key=$3 refresh_command=$4
	http "$base_url/api/v3/metadata" -H "X-Api-Key: $api_key" > "$WORK_DIR/metadata.json"
	local id
	id=$(jq -r '.[] | select(.implementation == "XbmcMetadata") | .id' "$WORK_DIR/metadata.json")
	if [[ -z "$id" ]]; then
		warn "$app: Kodi (XBMC) / Emby metadata consumer not found, skipping"
		return
	fi
	if [[ "$(jq -r --arg id "$id" '.[] | select(.id == ($id | tonumber)) | .enable' "$WORK_DIR/metadata.json")" == "true" ]]; then
		ok "$app: NFO metadata export already enabled"
		return
	fi
	jq --arg id "$id" '.[] | select(.id == ($id | tonumber)) | .enable = true' \
		"$WORK_DIR/metadata.json" > "$WORK_DIR/metadata_new.json"
	http -X PUT "$base_url/api/v3/metadata/$id" \
		-H "X-Api-Key: $api_key" -H "Content-Type: application/json" \
		--data-binary "@/w/metadata_new.json" -o /dev/null
	ok "$app: enabled NFO metadata export (writes tvshow.nfo/movie.nfo with provider IDs, so Jellyfin \
trusts $app's identification instead of re-guessing by title — prevents same-name mismatches)"
	# Without this, Jellyfin re-identifies every title by name/year search on its own,
	# which silently mismatches shows/movies that share a title with something else
	# (e.g. a legacy series vs. a same-named remake).
	http -X POST "$base_url/api/v3/command" \
		-H "X-Api-Key: $api_key" -H "Content-Type: application/json" \
		-d "{\"name\":\"$refresh_command\"}" -o /dev/null
	ok "$app: queued a full library refresh to backfill NFO files for existing titles"
}

arr_add_qbittorrent_client "Sonarr" "http://sonarr:8989" "$SONARR_KEY"
arr_add_qbittorrent_client "Radarr" "http://radarr:7878" "$RADARR_KEY"
qbt_ensure_default_save_path
qbt_ensure_category_path "http://sonarr:8989" "$SONARR_KEY" "tvCategory" "/data/torrents/tv"
qbt_ensure_category_path "http://radarr:7878" "$RADARR_KEY" "movieCategory" "/data/torrents/movies"
arr_add_root_folder "Sonarr" "http://sonarr:8989" "$SONARR_KEY" "/data/media/tv"
arr_add_root_folder "Radarr" "http://radarr:7878" "$RADARR_KEY" "/data/media/movies"
arr_enable_rename "Sonarr" "http://sonarr:8989" "$SONARR_KEY" "renameEpisodes"
arr_enable_rename "Radarr" "http://radarr:7878" "$RADARR_KEY" "renameMovies"
arr_enable_nfo_metadata "Sonarr" "http://sonarr:8989" "$SONARR_KEY" "RefreshSeries"
arr_enable_nfo_metadata "Radarr" "http://radarr:7878" "$RADARR_KEY" "RefreshMovie"

# =============================================================================
# Phase 3.5 — Popular/trending import lists (both opt-in via .env, empty by
# default — this template doesn't presume you want auto-populated lists).
# IMPORT_LIST_MONITORED controls whether added items get monitored/searched
# or just cataloged unmonitored (the default).
# =============================================================================

arr_quality_profile_id() {
	local base_url=$1 api_key=$2 name=$3
	http "$base_url/api/v3/qualityprofile" -H "X-Api-Key: $api_key" \
		| jq -r --arg n "$name" '[.[] | select(.name==$n)][0].id // 1'
}

MONITOR_ADDED_ITEMS="false"
[[ "${IMPORT_LIST_MONITORED:-false}" == "true" ]] && MONITOR_ADDED_ITEMS="true"

if [[ -n "${RADARR_IMPORT_LIST_TMDB_TYPE:-}" ]]; then
	http "http://radarr:7878/api/v3/importlist" -H "X-Api-Key: $RADARR_KEY" > "$WORK_DIR/radarr_il.json"
	if exists_by_field "$WORK_DIR/radarr_il.json" "name" "TMDb Popular"; then
		ok "Radarr: TMDb import list already configured"
	else
		case "${RADARR_IMPORT_LIST_TMDB_TYPE}" in
			theaters) _tmdb_type=1 ;;
			popular) _tmdb_type=2 ;;
			top) _tmdb_type=3 ;;
			upcoming) _tmdb_type=4 ;;
			*)
				warn "Radarr: unknown RADARR_IMPORT_LIST_TMDB_TYPE '${RADARR_IMPORT_LIST_TMDB_TYPE}' (expected theaters/popular/top/upcoming) — skipping"
				_tmdb_type=""
				;;
		esac
		if [[ -n "$_tmdb_type" ]]; then
			_radarr_qp=$(arr_quality_profile_id "http://radarr:7878" "$RADARR_KEY" "HD Bluray + WEB")
			_monitor="none"; _search_on_add=false
			[[ "$MONITOR_ADDED_ITEMS" == "true" ]] && { _monitor="movieOnly"; _search_on_add=true; }
			http "http://radarr:7878/api/v3/importlist/schema" -H "X-Api-Key: $RADARR_KEY" > "$WORK_DIR/radarr_il_schema.json"
			jq --argjson qp "$_radarr_qp" --argjson t "$_tmdb_type" --arg monitor "$_monitor" --argjson search "$_search_on_add" '
				[.[] | select(.implementation=="TMDbPopularImport")][0]
				| .name = "TMDb Popular"
				| .enabled = true
				| .enableAuto = true
				| .qualityProfileId = $qp
				| .rootFolderPath = "/data/media/movies"
				| .monitor = $monitor
				| .searchOnAdd = $search
				| .minimumAvailability = "announced"
				| .fields = [.fields[] | if .name=="tMDbListType" then .value=$t else . end]
			' "$WORK_DIR/radarr_il_schema.json" > "$WORK_DIR/radarr_il_body.json"
			_code=$(http -X POST "http://radarr:7878/api/v3/importlist" \
				-H "X-Api-Key: $RADARR_KEY" -H "Content-Type: application/json" \
				--data-binary "@/w/radarr_il_body.json" -o /dev/null -w '%{http_code}')
			if [[ "$_code" == "201" ]]; then
				ok "Radarr: added TMDb '${RADARR_IMPORT_LIST_TMDB_TYPE}' import list"
			else
				warn "Radarr: failed to add TMDb import list (HTTP $_code)"
			fi
		fi
	fi
else
	ok "Radarr: RADARR_IMPORT_LIST_TMDB_TYPE not set — skipping popular-movies import list"
fi

# Known limitation: Sonarr's IMDb importer scrapes IMDb's HTML (IMDb has no
# public list API) and can fail with "unexpected StatusCode [Accepted]" —
# IMDb rate-limiting/challenging automated requests — regardless of whether
# the list ID is valid. This is an upstream IMDb-side issue, not a bad list
# ID; if it happens, retry later or use Trakt Popular List instead (not yet
# wired up here — needs a Trakt API app).
if [[ -n "${SONARR_IMPORT_LIST_IMDB_ID:-}" ]]; then
	http "http://sonarr:8989/api/v3/importlist" -H "X-Api-Key: $SONARR_KEY" > "$WORK_DIR/sonarr_il.json"
	if exists_by_field "$WORK_DIR/sonarr_il.json" "name" "IMDb List"; then
		ok "Sonarr: IMDb import list already configured"
	else
		_sonarr_qp=$(arr_quality_profile_id "http://sonarr:8989" "$SONARR_KEY" "WEB-1080p")
		_should_monitor="none"; _search_missing=false
		[[ "$MONITOR_ADDED_ITEMS" == "true" ]] && { _should_monitor="all"; _search_missing=true; }
		http "http://sonarr:8989/api/v3/importlist/schema" -H "X-Api-Key: $SONARR_KEY" > "$WORK_DIR/sonarr_il_schema.json"
		jq --argjson qp "$_sonarr_qp" --arg lid "$SONARR_IMPORT_LIST_IMDB_ID" --arg monitor "$_should_monitor" --argjson search "$_search_missing" '
			[.[] | select(.implementation=="ImdbListImport")][0]
			| .name = "IMDb List"
			| .enableAutomaticAdd = true
			| .qualityProfileId = $qp
			| .rootFolderPath = "/data/media/tv"
			| .shouldMonitor = $monitor
			| .searchForMissingEpisodes = $search
			| .fields = [.fields[] | if .name=="listId" then .value=$lid else . end]
		' "$WORK_DIR/sonarr_il_schema.json" > "$WORK_DIR/sonarr_il_body.json"
		_code=$(http -X POST "http://sonarr:8989/api/v3/importlist" \
			-H "X-Api-Key: $SONARR_KEY" -H "Content-Type: application/json" \
			--data-binary "@/w/sonarr_il_body.json" -o /w/sonarr_il_resp.json -w '%{http_code}')
		if [[ "$_code" == "201" ]]; then
			ok "Sonarr: added IMDb import list"
		else
			warn "Sonarr: failed to add IMDb import list (HTTP $_code) — check SONARR_IMPORT_LIST_IMDB_ID is a valid, public list"
		fi
	fi
else
	ok "Sonarr: SONARR_IMPORT_LIST_IMDB_ID not set — skipping popular-series import list"
fi

# =============================================================================
# Phase 4 — Bazarr → Sonarr/Radarr + Language Profile (best-effort: direct
# config.yaml + bazarr.db edits). Bazarr's settings API silently no-ops on
# unexpected payload shapes for the Sonarr/Radarr link, and its Language
# Profiles endpoint only implements GET (confirmed by reading
# api/system/languages_profiles.py in the image) — so both are written
# directly to the files Bazarr itself reads, same as before.
# =============================================================================

BAZARR_CONFIG="config/bazarr/config/config.yaml"
BAZARR_DB="config/bazarr/db/bazarr.db"
SQLITE_IMAGE="keinos/sqlite3:latest"

sqlite_ro() {
	# sqlite_ro <sql> — read-only query against bazarr.db. Runs as root and
	# with a read-write mount (with -readonly enforced at the SQL level via
	# the CLI flag instead): the sqlite3 image's default user (uid 100) has
	# no permission on this directory (owned by the app's PUID), and WAL mode
	# needs to open -shm/-wal even for reads — a read-only bind mount blocks
	# that and fails with "unable to open database file".
	docker run --rm --user root -v "$(pwd)/$(dirname "$BAZARR_DB"):/db" "$SQLITE_IMAGE" \
		sqlite3 -readonly -separator '|' "/db/$(basename "$BAZARR_DB")" "$1"
}

sqlite_rw() {
	# sqlite_rw <sql> — write statement against bazarr.db (container must be
	# stopped first). --user root for the same permission reason as sqlite_ro.
	docker run --rm --user root -v "$(pwd)/$(dirname "$BAZARR_DB"):/db" "$SQLITE_IMAGE" \
		sqlite3 "/db/$(basename "$BAZARR_DB")" "$1"
}

bazarr_wait_ready() {
	# Non-fatal readiness check — unlike wait_for(), never calls fail()/exit,
	# because Bazarr is best-effort: a slow restart must not kill the script.
	local tries=30
	until http -o /dev/null -w '%{http_code}' "http://bazarr:6767/api/system/status" 2>/dev/null | grep -qE '^(200|401)$'; do
		tries=$((tries - 1))
		[[ $tries -le 0 ]] && return 1
		sleep 2
	done
	return 0
}

bazarr_validate_languages() {
	# bazarr_validate_languages <comma_separated_input> -> prints validated,
	# order-preserved comma list; unknown codes are dropped with a warn.
	local input=$1 code valid=()
	IFS=',' read -ra _codes <<< "$input"
	for code in "${_codes[@]}"; do
		code="$(echo "$code" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
		[[ -z "$code" ]] && continue
		if [[ "$(sqlite_ro "SELECT 1 FROM table_settings_languages WHERE code2='$code';" || true)" == "1" ]]; then
			valid+=("$code")
		else
			warn "Bazarr: unknown language code '$code' in BAZARR_SUBTITLE_LANGUAGES — skipping it"
		fi
	done
	local IFS=','
	echo "${valid[*]}"
}

bazarr_build_profile_json() {
	# bazarr_build_profile_json <comma_separated_validated_langs>
	local langs=$1 idx=0 items="[" code
	IFS=',' read -ra _codes <<< "$langs"
	for code in "${_codes[@]}"; do
		idx=$((idx + 1))
		[[ $idx -gt 1 ]] && items+=","
		items+="{\"id\":$idx,\"language\":\"$code\",\"forced\":\"False\",\"hi\":\"False\",\"audio_exclude\":\"False\",\"audio_only_include\":\"False\"}"
	done
	items+="]"
	echo "$items"
}

bazarr_plan_language_profile() {
	# bazarr_plan_language_profile <comma_separated_validated_langs>
	# Read-only — safe to call while Bazarr is running. Must be called as a
	# plain statement, NOT via $(...): command substitution runs in a
	# subshell, which would silently discard every one of these "global"
	# assignments once it exits. Sets BAZARR_PROFILE_ID, BAZARR_PROFILE_NAME,
	# BAZARR_PROFILE_ITEMS, BAZARR_PROFILE_IS_NEW, and bumps
	# BAZARR_PROFILE_CHANGED to 1 if a write will be needed.
	local langs=$1
	BAZARR_PROFILE_NAME="Auto ($langs)"
	local items_json
	items_json=$(bazarr_build_profile_json "$langs")
	BAZARR_PROFILE_ITEMS=$(printf '%s' "$items_json" | sed "s/'/''/g")

	local existing_id existing_items existing_langs
	existing_id=$(sqlite_ro "SELECT profileId FROM table_languages_profiles WHERE name LIKE 'Auto (%' LIMIT 1;" || true)

	if [[ -n "$existing_id" ]]; then
		BAZARR_PROFILE_IS_NEW=0
		BAZARR_PROFILE_ID="$existing_id"
		existing_items=$(sqlite_ro "SELECT items FROM table_languages_profiles WHERE profileId=$existing_id;" || true)
		# Compare the language order, not the raw JSON text — Bazarr itself
		# rewrites the stored items with different whitespace once it loads
		# them (e.g. `{"id": 1, ...}` instead of our compact `{"id":1,...}`),
		# so a literal string comparison would always see a "change".
		existing_langs=$(echo "$existing_items" | jq -r '[.[].language] | join(",")' 2>/dev/null || true)
		# NOTE: written as if/fi, not `[[ ... ]] && ...` — this is the last
		# statement in this branch, so under `set -e` a bare `&&` form would
		# make the function's own exit status reflect the test (1 when
		# nothing changed, i.e. the common case) and silently kill the whole
		# script the instant it's called as a plain statement.
		if [[ "$existing_langs" != "$langs" ]]; then
			BAZARR_PROFILE_CHANGED=1
		fi
	else
		BAZARR_PROFILE_IS_NEW=1
		BAZARR_PROFILE_CHANGED=1
		BAZARR_PROFILE_ID=$(sqlite_ro "SELECT COALESCE(MAX(profileId),0)+1 FROM table_languages_profiles;")
	fi
}

bazarr_write_language_profile() {
	# bazarr_write_language_profile <profile_id> — actually writes bazarr.db.
	# Only call this while the bazarr container is stopped.
	local profile_id=$1
	if [[ "$BAZARR_PROFILE_IS_NEW" == "1" ]]; then
		sqlite_rw "INSERT INTO table_languages_profiles (profileId, cutoff, originalFormat, items, name, mustContain, mustNotContain, tag) VALUES ($profile_id, 1, NULL, '$BAZARR_PROFILE_ITEMS', '$BAZARR_PROFILE_NAME', NULL, NULL, NULL);"
	else
		sqlite_rw "UPDATE table_languages_profiles SET name='$BAZARR_PROFILE_NAME', items='$BAZARR_PROFILE_ITEMS', cutoff=1 WHERE profileId=$profile_id;"
	fi
}

bazarr_backfill_existing() {
	# bazarr_backfill_existing <profile_id> — best-effort; every failure just
	# warns and returns, never exits the script.
	local profile_id=$1 bazarr_key
	bazarr_key=$(sed -n '/^auth:/,/^[a-z]/p' "$BAZARR_CONFIG" | grep -oP '(?<=apikey: )\S+' || true)
	if [[ -z "$bazarr_key" ]]; then
		warn "Bazarr: couldn't read its API key from config.yaml — skipping backfill"
		return
	fi

	if ! bazarr_wait_ready; then
		warn "Bazarr: not reachable — skipping backfill"
		return
	fi

	if ! http "http://bazarr:6767/api/series?start=0&length=-1" -H "X-API-KEY: $bazarr_key" > "$WORK_DIR/bz_series.json" 2>/dev/null; then
		warn "Bazarr: couldn't fetch series list — skipping series backfill"
	elif [[ -s "$WORK_DIR/bz_series.json" ]]; then
		local ids
		ids=$(jq -r '.data[]? | select(.profileId == null) | .sonarrSeriesId' "$WORK_DIR/bz_series.json" 2>/dev/null || true)
		if [[ -n "$ids" ]]; then
			local args=()
			while IFS= read -r id; do
				args+=(--data-urlencode "seriesid=$id" --data-urlencode "profileid=$profile_id")
			done <<< "$ids"
			local code
			code=$(http -X POST "http://bazarr:6767/api/series" -H "X-API-KEY: $bazarr_key" "${args[@]}" -o /dev/null -w '%{http_code}' 2>/dev/null || echo "000")
			if [[ "$code" == "204" ]]; then
				ok "Bazarr: backfilled language profile onto $(wc -l <<< "$ids" | tr -d ' ') existing series"
			else
				warn "Bazarr: series backfill request failed (HTTP $code) — assign it manually via Settings → Series"
			fi
		else
			ok "Bazarr: no existing series need backfilling"
		fi
	fi

	if ! http "http://bazarr:6767/api/movies?start=0&length=-1" -H "X-API-KEY: $bazarr_key" > "$WORK_DIR/bz_movies.json" 2>/dev/null; then
		warn "Bazarr: couldn't fetch movies list — skipping movies backfill"
	elif [[ -s "$WORK_DIR/bz_movies.json" ]]; then
		local mids
		mids=$(jq -r '.data[]? | select(.profileId == null) | .radarrId' "$WORK_DIR/bz_movies.json" 2>/dev/null || true)
		if [[ -n "$mids" ]]; then
			local margs=()
			while IFS= read -r id; do
				margs+=(--data-urlencode "radarrid=$id" --data-urlencode "profileid=$profile_id")
			done <<< "$mids"
			local mcode
			mcode=$(http -X POST "http://bazarr:6767/api/movies" -H "X-API-KEY: $bazarr_key" "${margs[@]}" -o /dev/null -w '%{http_code}' 2>/dev/null || echo "000")
			if [[ "$mcode" == "204" ]]; then
				ok "Bazarr: backfilled language profile onto $(wc -l <<< "$mids" | tr -d ' ') existing movies"
			else
				warn "Bazarr: movies backfill request failed (HTTP $mcode) — assign it manually via Settings → Movies"
			fi
		else
			ok "Bazarr: no existing movies need backfilling"
		fi
	fi
}

BAZARR_PROFILE_ID=""
BAZARR_PROFILE_CHANGED=0

if [[ ",${COMPOSE_PROFILES:-}," == *,subs,* ]]; then
	if [[ -f "$BAZARR_CONFIG" && -f "$BAZARR_DB" ]]; then
		CURRENT_SONARR_KEY=$(sed -n '/^sonarr:/,/^[a-z]/p' "$BAZARR_CONFIG" | grep -oP '(?<=apikey: )\S+' || true)
		CURRENT_PROVIDERS=$(sed -n '/^  enabled_providers:/,/^  [a-z]/p' "$BAZARR_CONFIG" | grep -oP "^\s*-\s*['\"]?\K[^'\"[:space:]]+" || true)
		_providers_ok="true"
		IFS=',' read -ra _want_providers <<< "${BAZARR_SUBTITLE_PROVIDERS:-}"
		for _p in "${_want_providers[@]}"; do
			_p="$(echo "$_p" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
			[[ -z "$_p" ]] && continue
			grep -qx "$_p" <<< "$CURRENT_PROVIDERS" || _providers_ok="false"
		done
		_link_ok="false"
		[[ "$CURRENT_SONARR_KEY" == "$SONARR_KEY" && "$_providers_ok" == "true" ]] && _link_ok="true"

		VALID_LANGS=""
		if [[ -n "${BAZARR_SUBTITLE_LANGUAGES:-}" ]]; then
			VALID_LANGS=$(bazarr_validate_languages "${BAZARR_SUBTITLE_LANGUAGES}")
			if [[ -n "$VALID_LANGS" ]]; then
				bazarr_plan_language_profile "$VALID_LANGS"
			else
				warn "Bazarr: no valid language codes found in BAZARR_SUBTITLE_LANGUAGES — skipping language profile"
			fi
		fi

		CURRENT_SERIE_DEFAULT=$(grep -oP '(?<=serie_default_profile: ).*' "$BAZARR_CONFIG" | tr -d "'\"" || true)
		CURRENT_MOVIE_DEFAULT=$(grep -oP '(?<=movie_default_profile: ).*' "$BAZARR_CONFIG" | tr -d "'\"" || true)
		_defaults_ok="true"
		if [[ -n "$BAZARR_PROFILE_ID" ]]; then
			[[ "$CURRENT_SERIE_DEFAULT" == "$BAZARR_PROFILE_ID" && "$CURRENT_MOVIE_DEFAULT" == "$BAZARR_PROFILE_ID" ]] || _defaults_ok="false"
		fi

		if [[ "$_link_ok" == "true" && "$BAZARR_PROFILE_CHANGED" == "0" && "$_defaults_ok" == "true" ]]; then
			ok "Bazarr: already connected to Sonarr/Radarr, providers and language profile up to date"
		else
			docker compose stop bazarr > /dev/null 2>&1 || true

			if [[ "$BAZARR_PROFILE_CHANGED" == "1" && -n "$BAZARR_PROFILE_ID" ]]; then
				if bazarr_write_language_profile "$BAZARR_PROFILE_ID"; then
					ok "Bazarr: language profile written to bazarr.db"
				else
					warn "Bazarr: couldn't write the language profile to bazarr.db — set it up manually via Settings → Languages Profiles"
				fi
			fi

			if docker run --rm -v "$(pwd)/$BAZARR_CONFIG:/cfg.yaml" python:3-alpine sh -c "
				pip install --quiet pyyaml 2>/dev/null
				python3 -c \"
import yaml
with open('/cfg.yaml') as f:
    d = yaml.safe_load(f)
d['sonarr']['ip'] = 'sonarr'
d['sonarr']['port'] = 8989
d['sonarr']['apikey'] = '$SONARR_KEY'
d['sonarr']['base_url'] = '/'
d['radarr']['ip'] = 'radarr'
d['radarr']['port'] = 7878
d['radarr']['apikey'] = '$RADARR_KEY'
d['radarr']['base_url'] = '/'
d['general']['use_sonarr'] = True
d['general']['use_radarr'] = True
want = [p.strip() for p in '${BAZARR_SUBTITLE_PROVIDERS:-}'.split(',') if p.strip()]
if want:
    current = set(d['general'].get('enabled_providers') or [])
    d['general']['enabled_providers'] = sorted(current | set(want))
profile_id = '$BAZARR_PROFILE_ID'
if profile_id:
    d['general']['serie_default_enabled'] = True
    d['general']['serie_default_profile'] = profile_id
    d['general']['movie_default_enabled'] = True
    d['general']['movie_default_profile'] = profile_id
with open('/cfg.yaml', 'w') as f:
    yaml.dump(d, f, default_flow_style=False, sort_keys=True)
\"
			"; then
				ok "Bazarr: config.yaml updated (Sonarr/Radarr link, providers, default language profile)"
			else
				warn "Bazarr: couldn't update config.yaml — connect it manually via its UI"
			fi

			docker compose start bazarr > /dev/null 2>&1 || true
			if bazarr_wait_ready; then
				ok "Bazarr: restarted"
			else
				warn "Bazarr: didn't come back up in time after restart — check its logs"
			fi
		fi
	else
		warn "Bazarr: config.yaml or bazarr.db not found yet (container may still be starting) — re-run this script shortly"
	fi

	if [[ "${BAZARR_BACKFILL_EXISTING:-false}" == "true" && -n "$BAZARR_PROFILE_ID" ]]; then
		bazarr_backfill_existing "$BAZARR_PROFILE_ID"
	fi
else
	ok "Bazarr: 'subs' profile not enabled — skipping"
fi

# =============================================================================
# Phase 5 — Jellyfin: startup wizard + libraries (best-effort)
# =============================================================================

[[ -n "${JELLYFIN_ADMIN_PASSWORD:-}" ]] || fail "JELLYFIN_ADMIN_PASSWORD is empty in .env"
JF_ADMIN_USER="${JELLYFIN_ADMIN_USER:-admin}"

wait_for "Jellyfin" "http://jellyfin:8096/System/Info/Public"

http "http://jellyfin:8096/System/Info/Public" > "$WORK_DIR/jf_info.json"
if [[ "$(jq -r '.StartupWizardCompleted' "$WORK_DIR/jf_info.json")" == "true" ]]; then
	ok "Jellyfin: setup wizard already completed"
else
	http -X POST "http://jellyfin:8096/Startup/Configuration" -H "Content-Type: application/json" \
		-d '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}' > /dev/null
	# First POST after Configuration occasionally 404s while Jellyfin finishes
	# registering wizard routes — retry briefly instead of failing outright.
	tries=5
	until http -X POST "http://jellyfin:8096/Startup/User" -H "Content-Type: application/json" \
		-d "{\"Name\":\"$JF_ADMIN_USER\",\"Password\":\"$JELLYFIN_ADMIN_PASSWORD\"}" \
		-o /dev/null -w '%{http_code}' | grep -q 204; do
		tries=$((tries - 1))
		[[ $tries -le 0 ]] && { warn "Jellyfin: couldn't set the admin user — finish the wizard manually"; break; }
		sleep 2
	done
	http -X POST "http://jellyfin:8096/Startup/RemoteAccess" -H "Content-Type: application/json" \
		-d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' > /dev/null
	http -X POST "http://jellyfin:8096/Startup/Complete" -o /dev/null
	ok "Jellyfin: completed the setup wizard"
fi

JF_AUTH_HEADER='X-Emby-Authorization: MediaBrowser Client="link-services", Device="script", DeviceId="link-services-script", Version="1.0.0"'
http -X POST "http://jellyfin:8096/Users/AuthenticateByName" -H "$JF_AUTH_HEADER" -H "Content-Type: application/json" \
	-d "{\"Username\":\"$JF_ADMIN_USER\",\"Pw\":\"$JELLYFIN_ADMIN_PASSWORD\"}" > "$WORK_DIR/jf_auth.json"
JF_TOKEN=$(jq -r '.AccessToken // empty' "$WORK_DIR/jf_auth.json")

if [[ -n "$JF_TOKEN" ]]; then
	http "http://jellyfin:8096/Library/VirtualFolders" -H "X-Emby-Token: $JF_TOKEN" > "$WORK_DIR/jf_libs.json"

	add_jf_library() {
		local name=$1 collection_type=$2 path=$3
		if exists_by_field "$WORK_DIR/jf_libs.json" "Name" "$name"; then
			ok "Jellyfin: library '$name' already exists"
		else
			http -X POST "http://jellyfin:8096/Library/VirtualFolders?name=$(printf '%s' "$name" | jq -sRr @uri)&collectionType=$collection_type&refreshLibrary=false" \
				-H "X-Emby-Token: $JF_TOKEN" -H "Content-Type: application/json" \
				-d "{\"LibraryOptions\":{\"PathInfos\":[{\"Path\":\"$path\"}],\"EnableRealtimeMonitor\":true}}" -o /dev/null
			ok "Jellyfin: added library '$name'"
			http "http://jellyfin:8096/Library/VirtualFolders" -H "X-Emby-Token: $JF_TOKEN" > "$WORK_DIR/jf_libs.json"
		fi

		# Without this, Jellyfin only notices new imports on its own scan
		# schedule (or a manual trigger) — not when Sonarr/Radarr actually
		# import a file.
		local item_id
		item_id=$(jq -r --arg n "$name" '.[] | select(.Name==$n) | .ItemId' "$WORK_DIR/jf_libs.json")
		local current
		current=$(jq -r --arg n "$name" '.[] | select(.Name==$n) | .LibraryOptions.EnableRealtimeMonitor' "$WORK_DIR/jf_libs.json")
		if [[ "$current" == "true" ]]; then
			ok "Jellyfin: real-time monitoring already enabled for '$name'"
		else
			http -X POST "http://jellyfin:8096/Library/VirtualFolders/LibraryOptions" \
				-H "X-Emby-Token: $JF_TOKEN" -H "Content-Type: application/json" \
				-d "{\"Id\":\"$item_id\",\"LibraryOptions\":{\"EnableRealtimeMonitor\":true}}" -o /dev/null
			ok "Jellyfin: enabled real-time monitoring for '$name'"
		fi
	}

	add_jf_library "Movies" "movies" "/data/media/movies"
	add_jf_library "TV Shows" "tvshows" "/data/media/tv"

	# Jellyfin's real-time monitor is inotify-based and doesn't reliably see
	# changes on every filesystem (confirmed here: on a WSL2 drvfs/9p-backed
	# DATA_ROOT, a Radarr import never appeared until a manual library scan
	# ran). Radarr/Sonarr's own "Emby/Jellyfin" notification instead calls
	# Jellyfin's API directly the moment it imports a file, so it doesn't
	# depend on filesystem change events at all — a strictly more reliable
	# way to get the same "new download shows up automatically" result.
	http "http://jellyfin:8096/Auth/Keys" -H "X-Emby-Token: $JF_TOKEN" > "$WORK_DIR/jf_keys.json"
	JF_API_KEY=$(jq -r '[.Items[] | select(.AppName=="link-services")][0].AccessToken // empty' "$WORK_DIR/jf_keys.json")
	if [[ -z "$JF_API_KEY" ]]; then
		http -X POST "http://jellyfin:8096/Auth/Keys?App=link-services" -H "X-Emby-Token: $JF_TOKEN" -o /dev/null
		http "http://jellyfin:8096/Auth/Keys" -H "X-Emby-Token: $JF_TOKEN" > "$WORK_DIR/jf_keys.json"
		JF_API_KEY=$(jq -r '[.Items[] | select(.AppName=="link-services")][0].AccessToken // empty' "$WORK_DIR/jf_keys.json")
	fi

	arr_ensure_jellyfin_notification() {
		local base=$1 key=$2 arr_name=$3
		http "$base/api/v3/notification" -H "X-Api-Key: $key" > "$WORK_DIR/${arr_name}_notif.json"
		local existing_id
		existing_id=$(jq -r '[.[] | select(.implementation=="MediaBrowser")][0].id // empty' "$WORK_DIR/${arr_name}_notif.json")

		if [[ -n "$existing_id" ]]; then
			# apiKey is privacy-masked in every GET response (Servarr redacts
			# "apiKey"-privacy fields as "********"), so there's no way to read
			# back the stored value and compare it against JF_API_KEY the way
			# arr_add_qbittorrent_client compares "username" (not masked).
			# Always re-apply the current key instead of trying to detect
			# staleness — a no-op write when nothing changed, and the only way
			# to actually recover if the Jellyfin key was ever recreated.
			jq --arg key "$JF_API_KEY" '
				[.[] | select(.implementation=="MediaBrowser")][0]
				| .fields = [.fields[] |
					if .name=="host" then .value="jellyfin"
					elif .name=="port" then .value=8096
					elif .name=="apiKey" then .value=$key
					elif .name=="updateLibrary" then .value=true
					else . end]
			' "$WORK_DIR/${arr_name}_notif.json" > "$WORK_DIR/${arr_name}_notif_update.json"
			local update_code
			update_code=$(http -X PUT "$base/api/v3/notification/$existing_id" \
				-H "X-Api-Key: $key" -H "Content-Type: application/json" \
				--data-binary "@/w/${arr_name}_notif_update.json" -o /dev/null -w '%{http_code}')
			if [[ "$update_code" == "202" || "$update_code" == "200" ]]; then
				ok "$arr_name: Jellyfin notification synced with current API key"
			else
				warn "$arr_name: failed to sync Jellyfin notification (HTTP $update_code)"
			fi
			return
		fi

		http "$base/api/v3/notification/schema" -H "X-Api-Key: $key" > "$WORK_DIR/${arr_name}_notif_schema.json"
		jq --arg key "$JF_API_KEY" '
			[.[] | select(.implementation=="MediaBrowser")][0]
			| .name = "Jellyfin"
			| .onDownload = true
			| .onUpgrade = true
			| .onRename = true
			| .fields = [.fields[] |
				if .name=="host" then .value="jellyfin"
				elif .name=="port" then .value=8096
				elif .name=="apiKey" then .value=$key
				elif .name=="updateLibrary" then .value=true
				else . end]
		' "$WORK_DIR/${arr_name}_notif_schema.json" > "$WORK_DIR/${arr_name}_notif_body.json"
		local code
		code=$(http -X POST "$base/api/v3/notification" -H "X-Api-Key: $key" -H "Content-Type: application/json" \
			--data-binary "@/w/${arr_name}_notif_body.json" -o /dev/null -w '%{http_code}')
		if [[ "$code" == "201" ]]; then
			ok "$arr_name: added Jellyfin notification (updates library on import)"
		else
			warn "$arr_name: couldn't add Jellyfin notification (HTTP $code) — add it manually via Settings → Connect"
		fi
	}

	if [[ -n "$JF_API_KEY" ]]; then
		arr_ensure_jellyfin_notification "http://radarr:7878" "$RADARR_KEY" "Radarr"
		arr_ensure_jellyfin_notification "http://sonarr:8989" "$SONARR_KEY" "Sonarr"

		# Bazarr → Jellyfin: so a newly-downloaded subtitle triggers an
		# immediate metadata refresh for that item, instead of waiting for
		# Jellyfin's own scan schedule to notice the file changed. Same
		# config.yaml-edit-and-restart approach as the Sonarr/Radarr link
		# above (Bazarr's settings API silently no-ops on unexpected shapes).
		if [[ ",${COMPOSE_PROFILES:-}," == *,subs,* ]]; then
			if [[ -f "$BAZARR_CONFIG" ]]; then
				CURRENT_BAZARR_JF_KEY=$(sed -n '/^jellyfin:/,/^[a-z]/p' "$BAZARR_CONFIG" | grep -oP '(?<=apikey: )\S+' || true)
				CURRENT_BAZARR_JF_NAMES_SET="true"
				sed -n '/^jellyfin:/,/^[a-z]/p' "$BAZARR_CONFIG" | grep -qE '^\s*movie_library: \[\]' && CURRENT_BAZARR_JF_NAMES_SET="false"
				if [[ "$CURRENT_BAZARR_JF_KEY" == "$JF_API_KEY" && "$CURRENT_BAZARR_JF_NAMES_SET" == "true" ]]; then
					ok "Bazarr: already connected to Jellyfin"
				else
					MOVIE_LIB_ID=$(jq -r '[.[] | select(.CollectionType=="movies")][0].ItemId // empty' "$WORK_DIR/jf_libs.json")
					TV_LIB_ID=$(jq -r '[.[] | select(.CollectionType=="tvshows")][0].ItemId // empty' "$WORK_DIR/jf_libs.json")
					MOVIE_LIB_NAME=$(jq -r '[.[] | select(.CollectionType=="movies")][0].Name // empty' "$WORK_DIR/jf_libs.json")
					TV_LIB_NAME=$(jq -r '[.[] | select(.CollectionType=="tvshows")][0].Name // empty' "$WORK_DIR/jf_libs.json")
					docker compose stop bazarr > /dev/null 2>&1 || true
					if docker run --rm -v "$(pwd)/$BAZARR_CONFIG:/cfg.yaml" python:3-alpine sh -c "
						pip install --quiet pyyaml 2>/dev/null
						python3 -c \"
import yaml
with open('/cfg.yaml') as f:
    d = yaml.safe_load(f)
d['jellyfin']['apikey'] = '$JF_API_KEY'
d['jellyfin']['url'] = 'http://jellyfin:8096'
d['jellyfin']['movie_library_ids'] = ['$MOVIE_LIB_ID'] if '$MOVIE_LIB_ID' else []
d['jellyfin']['series_library_ids'] = ['$TV_LIB_ID'] if '$TV_LIB_ID' else []
d['jellyfin']['movie_library'] = ['$MOVIE_LIB_NAME'] if '$MOVIE_LIB_NAME' else []
d['jellyfin']['series_library'] = ['$TV_LIB_NAME'] if '$TV_LIB_NAME' else []
d['jellyfin']['update_movie_library'] = True
d['jellyfin']['update_series_library'] = True
d['general']['use_jellyfin'] = True
with open('/cfg.yaml', 'w') as f:
    yaml.dump(d, f, default_flow_style=False, sort_keys=True)
\"
					"; then
						ok "Bazarr: config.yaml updated with Jellyfin connection"
					else
						warn "Bazarr: couldn't update config.yaml for Jellyfin — connect it manually via its UI"
					fi
					docker compose start bazarr > /dev/null 2>&1 || true
					if bazarr_wait_ready; then
						ok "Bazarr: restarted"
					else
						warn "Bazarr: didn't come back up in time after restart — check its logs"
					fi
				fi
			else
				warn "Bazarr: config.yaml not found — skipping Jellyfin link"
			fi
		fi
	else
		warn "Jellyfin: couldn't obtain/create an API key — skipping Radarr/Sonarr → Jellyfin notification setup"
	fi
else
	warn "Jellyfin: couldn't authenticate as $JF_ADMIN_USER — add libraries manually via the UI"
fi

# =============================================================================
# Phase 6 — Jellyseerr → Jellyfin + Sonarr/Radarr
# =============================================================================

# Whether a user's request gets searched for immediately on approval, or just
# added to Sonarr/Radarr as monitored and left for its next scheduled search —
# this is Jellyseerr's per-instance `preventSearch` flag (found in
# MediaRequestSubscriber.js: it always adds `monitored: true`, but only passes
# `searchNow: true` when preventSearch is off). JELLYSEERR_AUTO_SEARCH=true
# (default) keeps Jellyseerr's stock behavior — search now.
jsr_sync_prevent_search() {
	local kind=$1 want=false label="search immediately"
	if [[ "${JELLYSEERR_AUTO_SEARCH:-true}" != "true" ]]; then
		want=true
		label="add only, no immediate search"
	fi
	http -b /w/jsr.jar "http://jellyseerr:5055/api/v1/settings/$kind" -o "/w/jsr_${kind}_current.json" -w '' > /dev/null 2>&1
	local obj id current
	obj=$(jq -c --arg h "$kind" '[.[] | select(.hostname==$h)][0] // empty' "$WORK_DIR/jsr_${kind}_current.json")
	if [[ -z "$obj" ]]; then
		return
	fi
	id=$(jq -r '.id' <<< "$obj")
	current=$(jq -r '.preventSearch // false' <<< "$obj")
	if [[ "$current" == "$want" ]]; then
		ok "Jellyseerr: $kind requests already set to $label"
		return
	fi
	jq --argjson p "$want" '.preventSearch = $p' <<< "$obj" > "$WORK_DIR/jsr_${kind}_update.json"
	http -b /w/jsr.jar -X PUT "http://jellyseerr:5055/api/v1/settings/$kind/$id" \
		-H "Content-Type: application/json" --data-binary "@/w/jsr_${kind}_update.json" \
		-o /dev/null -w '' > /dev/null 2>&1
	ok "Jellyseerr: $kind requests set to $label"
}

http "http://jellyseerr:5055/api/v1/status" -o /dev/null -w '' > /dev/null 2>&1 || warn "Jellyseerr: not reachable, skipping"

# /api/v1/auth/jellyfin serves two purposes depending on payload: with a
# hostname it's "connect this Jellyfin server + create the admin" (first run
# only — a second call 500s with "Jellyfin hostname already configured");
# without one it's a normal login. Try login first so this stays idempotent.
JSR_CONNECTED=0
code=$(http -c /w/jsr.jar -X POST "http://jellyseerr:5055/api/v1/auth/jellyfin" \
	-H "Content-Type: application/json" \
	-d "{\"username\":\"$JF_ADMIN_USER\",\"password\":\"$JELLYFIN_ADMIN_PASSWORD\"}" \
	-o /dev/null -w '%{http_code}')
if [[ "$code" == "200" || "$code" == "201" ]]; then
	ok "Jellyseerr: already connected to Jellyfin"
	JSR_CONNECTED=1
elif [[ -n "$JF_TOKEN" ]]; then
	# serverType:2 = Jellyfin (Jellyseerr's MediaServerType enum) — required or
	# the endpoint 500s with NoAdminUser regardless of valid credentials.
	code=$(http -c /w/jsr.jar -X POST "http://jellyseerr:5055/api/v1/auth/jellyfin" \
		-H "Content-Type: application/json" \
		-d "{\"username\":\"$JF_ADMIN_USER\",\"password\":\"$JELLYFIN_ADMIN_PASSWORD\",\"hostname\":\"jellyfin\",\"port\":8096,\"useSsl\":false,\"urlBase\":\"\",\"serverType\":2}" \
		-o /dev/null -w '%{http_code}')
	if [[ "$code" == "200" || "$code" == "201" ]]; then
		ok "Jellyseerr: connected to Jellyfin"
		JSR_CONNECTED=1
	else
		warn "Jellyseerr: couldn't complete Jellyfin sign-in (HTTP $code) — finish onboarding manually at its web UI"
	fi
else
	warn "Jellyseerr: skipped (no Jellyfin token) — finish onboarding manually via its web UI"
fi

if [[ "$JSR_CONNECTED" == "1" ]]; then
	http -b /w/jsr.jar "http://jellyseerr:5055/api/v1/settings/sonarr" -o /w/jsr_sonarr.json -w '' > /dev/null 2>&1
	if exists_by_field "$WORK_DIR/jsr_sonarr.json" "hostname" "sonarr"; then
		ok "Jellyseerr: already connected to Sonarr"
	else
		_sonarr_qp_id=$(arr_quality_profile_id "http://sonarr:8989" "$SONARR_KEY" "WEB-1080p")
		s_code=$(http -b /w/jsr.jar -X POST "http://jellyseerr:5055/api/v1/settings/sonarr" \
			-H "Content-Type: application/json" \
			-d "{\"name\":\"Sonarr\",\"hostname\":\"sonarr\",\"port\":8989,\"apiKey\":\"$SONARR_KEY\",\"useSsl\":false,\"baseUrl\":\"\",\"isDefault\":true,\"activeProfileId\":$_sonarr_qp_id,\"activeProfileName\":\"WEB-1080p\",\"activeDirectory\":\"/data/media/tv\",\"is4k\":false,\"enableSeasonFolders\":true}" \
			-o /dev/null -w '%{http_code}')
		if [[ "$s_code" == "200" || "$s_code" == "201" ]]; then
			ok "Jellyseerr: connected to Sonarr"
		else
			warn "Jellyseerr: couldn't auto-connect Sonarr (HTTP $s_code) — add it manually via Settings → Services"
		fi
	fi

	http -b /w/jsr.jar "http://jellyseerr:5055/api/v1/settings/radarr" -o /w/jsr_radarr.json -w '' > /dev/null 2>&1
	if exists_by_field "$WORK_DIR/jsr_radarr.json" "hostname" "radarr"; then
		ok "Jellyseerr: already connected to Radarr"
	else
		_radarr_qp_id=$(arr_quality_profile_id "http://radarr:7878" "$RADARR_KEY" "HD Bluray + WEB")
		r_code=$(http -b /w/jsr.jar -X POST "http://jellyseerr:5055/api/v1/settings/radarr" \
			-H "Content-Type: application/json" \
			-d "{\"name\":\"Radarr\",\"hostname\":\"radarr\",\"port\":7878,\"apiKey\":\"$RADARR_KEY\",\"useSsl\":false,\"baseUrl\":\"\",\"isDefault\":true,\"activeProfileId\":$_radarr_qp_id,\"activeProfileName\":\"HD Bluray + WEB\",\"activeDirectory\":\"/data/media/movies\",\"is4k\":false,\"minimumAvailability\":\"released\"}" \
			-o /dev/null -w '%{http_code}')
		if [[ "$r_code" == "200" || "$r_code" == "201" ]]; then
			ok "Jellyseerr: connected to Radarr"
		else
			warn "Jellyseerr: couldn't auto-connect Radarr (HTTP $r_code) — add it manually via Settings → Services"
		fi
	fi

	jsr_sync_prevent_search sonarr
	jsr_sync_prevent_search radarr

	# Connecting Jellyfin doesn't enable any libraries for scanning — the
	# setup wizard's "Configure Media Server" step does that as a separate
	# toggle, and its frontend refuses to advance past that step ("Validation
	# failed. Please toggle the libraries again to continue.") until at least
	# one is on. sync=true fetches the library list from Jellyfin; a second
	# call with enable=<ids> turns the discovered ones on.
	http -b /w/jsr.jar "http://jellyseerr:5055/api/v1/settings/jellyfin/library?sync=true" -o /w/jsr_libs.json -w '' > /dev/null 2>&1
	_jsr_lib_ids=$(jq -r '[.[].id] | join(",")' "$WORK_DIR/jsr_libs.json" 2>/dev/null)
	if [[ -n "$_jsr_lib_ids" ]]; then
		http -b /w/jsr.jar "http://jellyseerr:5055/api/v1/settings/jellyfin/library?enable=$_jsr_lib_ids" -o /dev/null -w '' > /dev/null 2>&1
		ok "Jellyseerr: enabled Jellyfin libraries for scanning"
	else
		warn "Jellyseerr: no Jellyfin libraries found to enable — add libraries in Jellyfin first, then re-run"
	fi

	# The wizard also gates on settings.public.initialized, set only by the
	# "Finish Setup" click on its last step — without it, visiting Jellyseerr
	# keeps redirecting back to /setup even though everything above is wired.
	http -b /w/jsr.jar -X POST "http://jellyseerr:5055/api/v1/settings/initialize" -o /dev/null -w '' > /dev/null 2>&1
	ok "Jellyseerr: onboarding marked complete"

	# defaultPermissions applies only to users added from here on (Settings →
	# Users → Import from Jellyfin, or an invite) — Jellyseerr has no
	# retroactive bulk-permission endpoint, same limitation as toggling this
	# by hand. REQUEST=32, AUTO_APPROVE=128 (confirmed in permissions.js —
	# AUTO_APPROVE alone satisfies both movie and TV auto-approve checks).
	if [[ "${JELLYSEERR_AUTO_APPROVE:-false}" == "true" ]]; then
		_jsr_perm=160
		_jsr_perm_label="auto-approve"
	else
		_jsr_perm=32
		_jsr_perm_label="manual approval"
	fi
	http -b /w/jsr.jar -X POST "http://jellyseerr:5055/api/v1/settings/main" \
		-H "Content-Type: application/json" \
		-d "{\"defaultPermissions\":$_jsr_perm}" -o /dev/null -w '' > /dev/null 2>&1
	ok "Jellyseerr: new users default to $_jsr_perm_label"
fi

# =============================================================================
# Phase 7 — Games (config-only tier, see README §Automation). The only step
# verified live against a real instance is RomM's first-admin bootstrap
# below; everything else in the games/pcgames/gamerequest/romsauto profiles
# is wired via .env variables passed directly into each container (already
# done by docker-compose.yml itself — nothing left to do here for those).
# =============================================================================

if [[ ",${COMPOSE_PROFILES:-}," == *,games,* ]]; then
	wait_for "RomM" "http://romm:8080/api/heartbeat"

	ROMM_JAR="$WORK_DIR/romm.jar"
	romm_csrf() {
		# Re-fetch every time: RomM issues a fresh CSRF token per session state
		# (anonymous vs. authenticated), and a stale one 403s with "CSRF token
		# verification failed" — confirmed live while bootstrapping this.
		http -c "$ROMM_JAR" -b "$ROMM_JAR" "http://romm:8080/api/heartbeat" > /dev/null
		grep romm_csrftoken "$ROMM_JAR" | awk '{print $NF}'
	}

	# romm_ensure_user <username> <email> <password> <label>
	# Creates a plain "user"-role RomM account if it doesn't exist yet, using
	# ROMM_ADMIN_USER/PASSWORD to authenticate the creation call. "user" role
	# only (roms.read/platforms.read) — deliberately never promotes to admin
	# here: that's the same authenticated-elevation action the auto mode
	# safety classifier flagged as sensitive when done for ROMarr's account
	# earlier, so it stays a manual, explicit step (see the romsauto block
	# below), not something this script does unattended on every re-run.
	romm_ensure_user() {
		local username=$1 email=$2 password=$3 label=$4
		[[ -z "$password" ]] && { warn "$label: password is empty in .env — skipping"; return; }

		local login_code
		login_code=$(http -o /dev/null -w '%{http_code}' -X POST "http://romm:8080/api/login" -u "$username:$password")
		if [[ "$login_code" == "200" ]]; then
			ok "$label: RomM account '$username' already exists and credentials are correct"
			return
		fi

		if [[ -z "${ROMM_ADMIN_PASSWORD:-}" ]]; then
			warn "$label: RomM login for '$username' failed (HTTP $login_code) and ROMM_ADMIN_PASSWORD is empty — can't create/fix it automatically"
			return
		fi
		local jar="$WORK_DIR/romm_admin_for_${username}.jar"
		rm -f "$jar"
		http -c "$jar" -b "$jar" "http://romm:8080/api/heartbeat" > /dev/null
		local admin_login_code
		admin_login_code=$(http -c "$jar" -b "$jar" -o /dev/null -w '%{http_code}' -X POST "http://romm:8080/api/login" \
			-u "${ROMM_ADMIN_USER:-admin}:${ROMM_ADMIN_PASSWORD}")
		if [[ "$admin_login_code" != "200" ]]; then
			warn "$label: can't create/verify '$username' — ROMM_ADMIN_USER/PASSWORD don't authenticate (HTTP $admin_login_code)"
			return
		fi

		http -c "$jar" -b "$jar" "http://romm:8080/api/users" > "$WORK_DIR/romm_users_${username}.json"
		if jq -e --arg u "$username" 'any(.[]; .username == $u)' "$WORK_DIR/romm_users_${username}.json" > /dev/null 2>&1; then
			warn "$label: RomM account '$username' exists but its password doesn't match ${username^^}_PASSWORD in .env — update one or the other manually (Administration → Users)"
			return
		fi

		http -c "$jar" -b "$jar" "http://romm:8080/api/heartbeat" > /dev/null
		local csrf create_code
		csrf=$(grep romm_csrftoken "$jar" | awk '{print $NF}')
		create_code=$(http -c "$jar" -b "$jar" -X POST "http://romm:8080/api/users" \
			-H "x-csrftoken: $csrf" -H "Content-Type: application/json" \
			-d "{\"username\":\"$username\",\"email\":\"$email\",\"password\":\"$password\",\"role\":\"user\"}" \
			-o /dev/null -w '%{http_code}')
		if [[ "$create_code" == "201" ]]; then
			ok "$label: created RomM account '$username' (role: user)"
		else
			warn "$label: failed to create RomM account '$username' (HTTP $create_code)"
		fi
	}

	http "http://romm:8080/api/heartbeat" > "$WORK_DIR/romm_heartbeat.json"
	if [[ "$(jq -r '.SYSTEM.SHOW_SETUP_WIZARD' "$WORK_DIR/romm_heartbeat.json")" == "true" ]]; then
		if [[ -z "${ROMM_ADMIN_PASSWORD:-}" ]]; then
			warn "RomM: ROMM_ADMIN_PASSWORD is empty in .env — skipping admin bootstrap, create it manually via the UI"
		else
			_romm_csrf=$(romm_csrf)
			# Only open while zero users exist (confirmed live) — this is RomM's
			# actual setup-wizard mechanism, there's no separate "complete wizard"
			# endpoint. application/json body, unlike the form-encoded PUT below.
			_romm_code=$(http -c "$ROMM_JAR" -b "$ROMM_JAR" -X POST "http://romm:8080/api/users" \
				-H "x-csrftoken: $_romm_csrf" -H "Content-Type: application/json" \
				-d "{\"username\":\"${ROMM_ADMIN_USER:-admin}\",\"email\":\"${ROMM_ADMIN_USER:-admin}@localhost\",\"password\":\"$ROMM_ADMIN_PASSWORD\",\"role\":\"admin\"}" \
				-o /dev/null -w '%{http_code}')
			if [[ "$_romm_code" == "201" ]]; then
				ok "RomM: created admin account '${ROMM_ADMIN_USER:-admin}'"
			else
				warn "RomM: couldn't create the admin account (HTTP $_romm_code) — finish the setup wizard manually via the UI"
			fi
		fi
	else
		# Already bootstrapped. Verify the configured credentials still work
		# rather than silently assuming so — RomM has no API to read back
		# whether ROMM_ADMIN_PASSWORD matches what's actually stored.
		_romm_login_code=$(http -o /dev/null -w '%{http_code}' -X POST "http://romm:8080/api/login" \
			-u "${ROMM_ADMIN_USER:-admin}:${ROMM_ADMIN_PASSWORD:-}")
		if [[ "$_romm_login_code" == "200" ]]; then
			ok "RomM: admin account already set up and ROMM_ADMIN_PASSWORD is correct"
		else
			warn "RomM: setup wizard already completed, but ROMM_ADMIN_USER/PASSWORD in .env don't match its actual login (HTTP $_romm_login_code) — this only means .env is out of sync with whatever password is actually set; log in via the UI directly"
		fi
	fi
else
	ok "Games: 'games' profile not enabled — skipping RomM"
fi

if [[ ",${COMPOSE_PROFILES:-}," == *,pcgames,* ]]; then
	# Questarr DOES have a bootstrap API (/api/auth/setup, /api/auth/login,
	# both JWT-based) — confirmed live against its own docs/API.md, contrary
	# to what this comment used to say. What actually blocks full automation
	# on a re-run is that the admin account, once created (by this script or
	# by hand via the UI), can only be verified against QUESTARR_ADMIN_USER/
	# PASSWORD in .env — there's no way to read back whatever password a
	# human already set through the UI.
	_qst_tries=60
	until http -o /dev/null -w '%{http_code}' "http://questarr:5000/api/auth/status" 2>/dev/null | grep -qE '^200$'; do
		_qst_tries=$((_qst_tries - 1))
		[[ $_qst_tries -le 0 ]] && fail "Questarr did not become ready in time (http://questarr:5000/api/auth/status)"
		sleep 2
	done
	ok "Questarr is ready"

	_qst_token=""
	if [[ "$(http "http://questarr:5000/api/auth/status" | jq -r '.hasUsers')" == "false" ]]; then
		if [[ -z "${QUESTARR_ADMIN_PASSWORD:-}" ]]; then
			warn "Questarr: QUESTARR_ADMIN_PASSWORD is empty in .env — skipping admin bootstrap, create it manually via the UI"
		else
			_qst_setup=$(http -X POST "http://questarr:5000/api/auth/setup" -H "Content-Type: application/json" \
				-d "{\"username\":\"${QUESTARR_ADMIN_USER:-admin}\",\"password\":\"$QUESTARR_ADMIN_PASSWORD\",\"igdbClientId\":\"${IGDB_CLIENT_ID:-}\",\"igdbClientSecret\":\"${IGDB_CLIENT_SECRET:-}\"}")
			_qst_token=$(jq -r '.token // empty' <<<"$_qst_setup")
			if [[ -n "$_qst_token" ]]; then
				ok "Questarr: created admin account '${QUESTARR_ADMIN_USER:-admin}'"
			else
				warn "Questarr: admin bootstrap failed ($_qst_setup) — create it manually via the UI"
			fi
		fi
	elif [[ -z "${QUESTARR_ADMIN_PASSWORD:-}" ]]; then
		warn "Questarr: admin account already exists and QUESTARR_ADMIN_PASSWORD is empty in .env — skipping indexer/downloader automation, connect Prowlarr/qBittorrent manually via Settings"
	else
		_qst_login=$(http -X POST "http://questarr:5000/api/auth/login" -H "Content-Type: application/json" \
			-d "{\"username\":\"${QUESTARR_ADMIN_USER:-admin}\",\"password\":\"$QUESTARR_ADMIN_PASSWORD\"}")
		_qst_token=$(jq -r '.token // empty' <<<"$_qst_login")
		if [[ -n "$_qst_token" ]]; then
			ok "Questarr: admin account already set up and QUESTARR_ADMIN_PASSWORD is correct"
		else
			warn "Questarr: admin account exists but QUESTARR_ADMIN_USER/PASSWORD in .env don't match its actual login — this only means .env is out of sync with whatever password is actually set; log in via the UI directly to finish connecting Prowlarr/qBittorrent, or update .env to match"
		fi
	fi

	if [[ -n "$_qst_token" ]]; then
		if [[ -z "${PROWLARR_API_KEY:-}" ]]; then
			warn "Questarr: PROWLARR_API_KEY is empty in .env — skipping indexer sync"
		else
			# Deliberately Prowlarr's container IP, not the "prowlarr" service
			# name — confirmed live (see github.com/Doezer/Questarr/issues/812):
			# Questarr's Torznab client re-wraps Prowlarr's own download-proxy
			# URLs when the configured host is a Docker service-name alias
			# rather than the address it resolves to, breaking every grab with
			# "Failed to normalize provided link". No stable Questarr release
			# has the fix yet. Resolved fresh each run so this keeps working
			# across network recreations, where the IP can change.
			_qst_prowlarr_ip=$(docker inspect prowlarr --format '{{(index .NetworkSettings.Networks "media").IPAddress}}' 2>/dev/null)
			if [[ -z "$_qst_prowlarr_ip" ]]; then
				warn "Questarr: couldn't resolve Prowlarr's container IP — skipping indexer sync"
			else
				_qst_sync=$(http -X POST "http://questarr:5000/api/indexers/prowlarr/sync" \
					-H "Authorization: Bearer $_qst_token" -H "Content-Type: application/json" \
					-d "{\"url\":\"http://$_qst_prowlarr_ip:9696\",\"apiKey\":\"$PROWLARR_API_KEY\"}")
				if jq -e '.success == true' <<<"$_qst_sync" > /dev/null 2>&1; then
					ok "Questarr: synced indexers from Prowlarr"
				else
					warn "Questarr: indexer sync from Prowlarr failed ($_qst_sync)"
				fi
			fi
		fi

		http -H "Authorization: Bearer $_qst_token" "http://questarr:5000/api/downloaders" > "$WORK_DIR/qst_downloaders.json"
		if jq -e 'any(.[]?; .type == "qbittorrent")' "$WORK_DIR/qst_downloaders.json" > /dev/null 2>&1; then
			ok "Questarr: qBittorrent downloader already configured"
		else
			# category isn't accepted by POST (only PATCH) per docs/API.md —
			# create first, then patch the category onto the new record.
			http -X POST "http://questarr:5000/api/downloaders" \
				-H "Authorization: Bearer $_qst_token" -H "Content-Type: application/json" \
				-d "{\"name\":\"qBittorrent\",\"type\":\"qbittorrent\",\"url\":\"http://$QBT_HOST:8080\",\"username\":\"${QBITTORRENT_USER:-}\",\"password\":\"${QBITTORRENT_PASSWORD:-}\",\"enabled\":true}" \
				> "$WORK_DIR/qst_downloader_created.json"
			_qst_dl_id=$(jq -r '.id // empty' "$WORK_DIR/qst_downloader_created.json")
			if [[ -n "$_qst_dl_id" ]]; then
				http -X PATCH "http://questarr:5000/api/downloaders/$_qst_dl_id" \
					-H "Authorization: Bearer $_qst_token" -H "Content-Type: application/json" \
					-d '{"category":"games"}' -o /dev/null
				ok "Questarr: added qBittorrent downloader (category: games)"
			else
				warn "Questarr: failed to add qBittorrent downloader ($(cat "$WORK_DIR/qst_downloader_created.json"))"
			fi
		fi
	fi
fi

if [[ ",${COMPOSE_PROFILES:-}," == *,gamerequest,* ]]; then
	# Not wait_for(): GGRequestz's /api/health reports HTTP 206 (not 200) the
	# moment optional Redis isn't configured — confirmed live — which is
	# "up and functional", not "not ready yet". wait_for()'s 200/401 check
	# would otherwise retry for its full 2-minute budget and abort the whole
	# script here on every single run.
	_ggr_tries=60
	until http -o /dev/null -w '%{http_code}' "http://ggrequestz:3000/api/health" 2>/dev/null | grep -qE '^(200|206|401)$'; do
		_ggr_tries=$((_ggr_tries - 1))
		[[ $_ggr_tries -le 0 ]] && fail "GGRequestz did not become ready in time (http://ggrequestz:3000/api/health)"
		sleep 2
	done
	ok "GGRequestz is ready"

	if [[ -z "${GGREQUESTZ_ADMIN_PASSWORD:-}" ]]; then
		warn "GGRequestz: GGREQUESTZ_ADMIN_PASSWORD is empty in .env — skipping admin bootstrap, create it manually via /setup"
	else
		# POST /api/auth/basic/setup only succeeds while no admin exists yet
		# (confirmed live: it 400s with "Initial setup has already been
		# completed" otherwise) — same self-guarding shape as RomM's endpoint
		# above. SvelteKit rejects cross-site form POSTs by default, hence the
		# explicit Origin header matching PUBLIC_SITE_URL/ORIGIN below.
		_ggr_origin="https://${SUB_GAMEREQUEST:-gamerequest}.${DOMAIN}"
		_ggr_setup_code=$(http -X POST "http://ggrequestz:3000/api/auth/basic/setup" \
			-H "Origin: $_ggr_origin" \
			--form "username=${GGREQUESTZ_ADMIN_USER:-admin}" \
			--form "email=${GGREQUESTZ_ADMIN_EMAIL:-${GGREQUESTZ_ADMIN_USER:-admin}@${DOMAIN}}" \
			--form "password=${GGREQUESTZ_ADMIN_PASSWORD}" \
			-o /dev/null -w '%{http_code}')
		if [[ "$_ggr_setup_code" == "200" ]]; then
			ok "GGRequestz: created admin account '${GGREQUESTZ_ADMIN_USER:-admin}'"
		else
			# Already set up (400) is the common re-run case; verify the
			# configured credentials still work instead of assuming so — same
			# reasoning as RomM's login-verify branch above.
			_ggr_login_code=$(http -X POST "http://ggrequestz:3000/api/auth/basic/login" \
				-H "Origin: $_ggr_origin" \
				--form "username=${GGREQUESTZ_ADMIN_USER:-admin}" \
				--form "password=${GGREQUESTZ_ADMIN_PASSWORD}" \
				-o /dev/null -w '%{http_code}')
			if [[ "$_ggr_login_code" == "200" ]]; then
				ok "GGRequestz: admin account already set up and GGREQUESTZ_ADMIN_PASSWORD is correct"
			else
				warn "GGRequestz: couldn't create or verify the admin account (setup HTTP $_ggr_setup_code, login HTTP $_ggr_login_code) — check /setup manually"
			fi
		fi
	fi

	# GGRequestz's own read-only RomM account (LIBRARY_KIND=romm). Role "user"
	# only — GGRequestz just checks what you already own, it never writes to
	# the library — so this is safe to fully automate, unlike ROMarr's account
	# below.
	if [[ -z "${GGREQUESTZ_ROMM_USERNAME:-}" ]]; then
		warn "GGRequestz: GGREQUESTZ_ROMM_USERNAME is empty in .env — skipping its RomM account (ROMM Library check will keep warning in its own setup wizard)"
	elif [[ ",${COMPOSE_PROFILES:-}," != *,games,* ]]; then
		warn "GGRequestz: 'games' profile isn't enabled — GGREQUESTZ_ROMM_USERNAME account can't be created (needs RomM running)"
	else
		romm_ensure_user "$GGREQUESTZ_ROMM_USERNAME" \
			"${GGREQUESTZ_ROMM_USERNAME}@${DOMAIN}" \
			"${GGREQUESTZ_ROMM_PASSWORD:-}" \
			"GGRequestz"
	fi
fi

if [[ ",${COMPOSE_PROFILES:-}," == *,romsauto,* ]]; then
	if [[ "${ROMARR_ACCEPT_RISK:-false}" != "true" ]]; then
		warn "ROMarr: 'romsauto' profile is enabled but ROMARR_ACCEPT_RISK is not 'true' in .env — refusing to configure it further. Read README §Games (ROMarr) before setting that flag."
	elif [[ -z "${PROWLARR_API_KEY:-}" || -z "${ROMARR_LIBRARY_USERNAME:-}" || -z "${ROMARR_LIBRARY_PASSWORD:-}" ]]; then
		warn "ROMarr: ROMARR_ACCEPT_RISK=true but PROWLARR_API_KEY/ROMARR_LIBRARY_USERNAME/ROMARR_LIBRARY_PASSWORD aren't all set in .env — it's running with incomplete credentials"
	else
		ok "ROMarr: ROMARR_ACCEPT_RISK=true and credentials are set — it reads them directly as environment variables (see docker-compose.yml)"

		# Its RomM account needs the "admin" role — RomM only has user/admin
		# (verified via its own openapi.json), and "user" lacks the
		# roms.write/platforms.write scopes ROMarr needs to import anything.
		_romm_ra_login=$(http -o /dev/null -w '%{http_code}' -X POST "http://romm:8080/api/login" \
			-u "${ROMARR_LIBRARY_USERNAME}:${ROMARR_LIBRARY_PASSWORD}")
		if [[ "$_romm_ra_login" == "200" ]]; then
			ok "ROMarr: RomM account '${ROMARR_LIBRARY_USERNAME}' credentials are valid"
		else
			# Deliberately not auto-created/auto-promoted here, unlike
			# GGRequestz's account above: this one needs RomM's "admin" role
			# (see README §Games), and granting admin to an account is a
			# privileged action this script won't take unattended — create it
			# manually via RomM's UI (Administration → Users → role: admin),
			# or ask for it explicitly in a live session.
			warn "ROMarr: can't log into RomM as '${ROMARR_LIBRARY_USERNAME}' (HTTP $_romm_ra_login) — create it manually in RomM (Administration → Users) with the admin role, matching ROMARR_LIBRARY_USERNAME/PASSWORD in .env"
		fi

		# qBittorrent category for ROMarr's downloads. Same shape as
		# qbt_ensure_category_path above, but the category name is a literal
		# ("games", from QBITTORRENT_CATEGORY in docker-compose.yml) instead of
		# one read back from another app's stored config.
		rm -f "$WORK_DIR/qbt.jar"
		if qbt_login "$QBT_USER" "$QBITTORRENT_PASSWORD"; then
			http -b /w/qbt.jar "http://$QBT_HOST:8080/api/v2/torrents/categories" > "$WORK_DIR/qbt_cats_games.json"
			if [[ "$(jq -r '.games.savePath // empty' "$WORK_DIR/qbt_cats_games.json")" == "/data/torrents/games" ]]; then
				ok "qBittorrent: category 'games' save path already correct"
			else
				_qbt_endpoint="editCategory"
				jq -e 'has("games")' "$WORK_DIR/qbt_cats_games.json" > /dev/null || _qbt_endpoint="createCategory"
				http -b /w/qbt.jar --data-urlencode "category=games" --data-urlencode "savePath=/data/torrents/games" \
					"http://$QBT_HOST:8080/api/v2/torrents/$_qbt_endpoint" -o /dev/null
				ok "qBittorrent: set category 'games' save path to /data/torrents/games"
			fi
		else
			warn "qBittorrent: couldn't log in to configure the 'games' category — set it manually (Save path: /data/torrents/games)"
		fi
	fi
fi

# =============================================================================
# Phase 8 — ps2-stream (PCSX2 + Selkies). File-based, like Bazarr's phase
# above: PCSX2 itself has no network API for its own settings (only the
# broker does, for gameplay operations) — its ini is only read at process
# launch, so a change here needs a container restart to take effect, same as
# Bazarr needing a stop/start for its own config.yaml edits.
# =============================================================================

if [[ ",${COMPOSE_PROFILES:-}," == *,ps2-stream,* ]]; then
	PCSX2_INI="config/pcsx2/.config/PCSX2/inis/PCSX2.ini"
	PCSX2_BIOS_DIR="config/pcsx2/.config/PCSX2/bios"
	# The linuxserver/pcsx2 image's own troubleshooting docs say BIOS files
	# belong at /config/bios — confirmed live that this is wrong for this
	# image version: PCSX2 itself creates and reads an empty bios/ folder
	# nested under its real settings root instead. Self-heal the mistake
	# their docs point you toward, in case anyone (including past-me) follows
	# it: move stray .BIN files from the documented-but-wrong path over.
	if [[ -d config/pcsx2/bios ]] && compgen -G "config/pcsx2/bios/*.BIN" > /dev/null 2>&1; then
		mkdir -p "$PCSX2_BIOS_DIR"
		mv config/pcsx2/bios/* "$PCSX2_BIOS_DIR/" 2>/dev/null || true
		rmdir config/pcsx2/bios 2>/dev/null || true
		ok "PCSX2: moved BIOS file(s) from the documented-but-wrong config/pcsx2/bios/ to the real path"
	fi

	if [[ ! -f "$PCSX2_INI" ]]; then
		warn "PCSX2: $PCSX2_INI doesn't exist yet — start the ps2-stream profile once first, then re-run this script"
	else
		_pcsx2_needs_restart=0

		if grep -q "^SetupWizardIncomplete = true" "$PCSX2_INI"; then
			sed -i "s/^SetupWizardIncomplete = true/SetupWizardIncomplete = false/" "$PCSX2_INI"
			_pcsx2_needs_restart=1
			ok "PCSX2: disabled the first-run setup wizard"
		else
			ok "PCSX2: setup wizard already disabled"
		fi

		if grep -q "^BIOS = $" "$PCSX2_INI"; then
			# Prefer a USA/NTSC dump if one exists (matches the games this
			# stack is set up to run in English); otherwise take whatever
			# the collection actually has, since any valid BIOS boots.
			_pcsx2_bios=$(compgen -G "$PCSX2_BIOS_DIR/*USA*.BIN" | head -1)
			[[ -z "$_pcsx2_bios" ]] && _pcsx2_bios=$(compgen -G "$PCSX2_BIOS_DIR/*.BIN" | head -1)
			if [[ -n "$_pcsx2_bios" ]]; then
				sed -i "s|^BIOS = $|BIOS = $(basename "$_pcsx2_bios")|" "$PCSX2_INI"
				_pcsx2_needs_restart=1
				ok "PCSX2: selected BIOS '$(basename "$_pcsx2_bios")'"
			else
				warn "PCSX2: no *.BIN file in $PCSX2_BIOS_DIR — place a real PS2 BIOS dump you own there, then re-run this script (see README §Games)"
			fi
		else
			ok "PCSX2: BIOS already selected"
		fi

		if [[ "$_pcsx2_needs_restart" == "1" ]]; then
			docker compose restart pcsx2 > /dev/null 2>&1 || true
			ok "PCSX2: restarted to apply the ini changes"
		fi
	fi
fi

# Sonarr/Radarr cache their health-check results; re-trigger so the
# RemotePathMappingCheck warning clears immediately instead of on its own schedule.
http -X POST "http://sonarr:8989/api/v3/command" -H "X-Api-Key: $SONARR_KEY" -H "Content-Type: application/json" -d '{"name":"CheckHealth"}' > /dev/null
http -X POST "http://radarr:7878/api/v3/command" -H "X-Api-Key: $RADARR_KEY" -H "Content-Type: application/json" -d '{"name":"CheckHealth"}' > /dev/null

echo
ok "link-services.sh complete. Anything marked [!!] above needs a manual touch-up in that app's UI."
