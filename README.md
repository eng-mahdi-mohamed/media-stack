**English | [العربية](README.ar.md)**

<div align="center">

# Media Stack

**A complete, self-hosted *arr ecosystem** — Sonarr, Radarr, Prowlarr, qBittorrent (behind a VPN), Jellyfin, and Jellyseerr, fronted by **Caddy** with automatic wildcard HTTPS via Cloudflare DNS-01. Runs entirely **behind NAT/CGNAT with zero open ports**, with optional components via Docker Compose Profiles.

[![CI](https://github.com/eng-mahdi-mohamed/media-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/eng-mahdi-mohamed/media-stack/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/github/license/eng-mahdi-mohamed/media-stack)](LICENSE)
[![Docker Compose](https://img.shields.io/badge/docker-compose-2496ED?logo=docker&logoColor=white)](docker-compose.yml)
[![Last Commit](https://img.shields.io/github/last-commit/eng-mahdi-mohamed/media-stack)](https://github.com/eng-mahdi-mohamed/media-stack/commits/main)
[![Stars](https://img.shields.io/github/stars/eng-mahdi-mohamed/media-stack?logo=github)](https://github.com/eng-mahdi-mohamed/media-stack/stargazers)
[![Sponsor](https://img.shields.io/badge/sponsor-GitHub%20Sponsors-EA4AAA?logo=githubsponsors&logoColor=white)](https://github.com/sponsors/eng-mahdi-mohamed)

</div>

> **Disclaimer**: this is infrastructure for legitimate open-source tools. You are responsible for the legality of the content you manage with it in your jurisdiction.

---

## Table of Contents

- [Architecture](#architecture)
- [Requirements](#requirements)
- [Quick Start (5 steps)](#quick-start-5-steps)
- [Operating Modes](#operating-modes)
- [Storage — Read This Before Anything Else (Hardlinks)](#storage--read-this-before-anything-else-hardlinks)
- [Optional Components (Profiles)](#optional-components-profiles)
- [Tailscale — Private Access From Anywhere](#tailscale--private-access-from-anywhere-zero-open-ports)
- [Cloudflare Tunnel — Selective Public Exposure](#cloudflare-tunnel--selective-public-exposure)
- [Games — ROMs & PC Games (Optional)](#games--roms--pc-games-optional)
- [Post-install Checklist](#post-install-checklist)
- [Automation](#automation)
- [Day-to-Day Commands](#day-to-day-commands)
- [Troubleshooting](#troubleshooting)
- [Backup](#backup)
- [Repository Structure](#repository-structure)
- [Support](#support)
- [References](#references)

---

## Architecture

```
                            ┌──────────────────────── Docker network: media ────────────────────────┐
 Browser ──HTTPS──▶ Caddy ──┤                                                                        │
 (*.media.example.com)      │  Prowlarr ◀──sync──▶ Sonarr / Radarr / (Lidarr) ──API──▶ qBittorrent   │
        ▲                   │                          │                            (inside Gluetun  │
        │ Wildcard cert     │                          ▼ import (hardlink)           = VPN kill-switch)│
   Cloudflare DNS-01        │   /data/torrents ─────▶ /data/media ◀──ro── Jellyfin ◀── Jellyseerr    │
   (outbound only)          └────────────────────────────────────────────────────────────────────────┘
```

**Core design decisions:**

| Decision | Reason |
|---|---|
| Custom-built Caddy (xcaddy + cloudflare) | The official image doesn't ship DNS provider plugins |
| One wildcard cert via DNS-01 | Works behind NAT, doesn't leak service names in CT logs |
| Single shared `services.caddy` | One source of truth for routing in both modes |
| qBittorrent via `network_mode: service:gluetun` | Structural kill-switch: VPN drops → torrent traffic drops |
| Unified `/data` mount for *arr apps | Required for **hardlinks** to work (see [Storage](#storage--read-this-before-anything-else-hardlinks)) |
| Jellyfin mounts media `:ro` | Least-privilege principle |
| No ports published except Caddy | Everything sits behind the proxy |

---

## Requirements

- Docker + Docker Compose v2
- A domain on **Cloudflare** (as DNS — nothing else required)
- A VPN subscription supported by [Gluetun](https://github.com/qdm12/gluetun-wiki) (a provider with port forwarding, e.g. ProtonVPN, is recommended)
- **No public IP or open ports needed** — everything works behind NAT/CGNAT

---

## Quick Start (5 steps)

### 1) Cloudflare — scoped token

`Dashboard → My Profile → API Tokens → Create Token`
One permission only: **Zone → DNS → Edit** on your zone.

### 2) Cloudflare — one DNS record

| Type | Name | Value | Proxy |
|---|---|---|---|
| A | `*.media` | your device's **internal** IP (e.g. `192.168.1.50`) | **DNS only (grey cloud!)** |

> Yes, a public record pointing at a private IP — that's intentional: the name only resolves inside your network and means nothing outside it. The orange cloud **will break** this setup.

### 3) Setup

```bash
cp .env.example .env
nano .env        # fill in the [REQUIRED] and [VPN] sections
./scripts/setup.sh
```

### 4) Launch

```bash
docker compose up -d --build
```

(first run builds the Caddy image — a minute or two)

### 5) Verify

```bash
docker compose logs caddy | grep -i certificate   # certificate issued successfully
```

Then open `https://sonarr.media.yourdomain.com` — a green padlock, no warnings.

---

## Operating Modes

### `PROXY_MODE=standalone` (default)

Caddy owns 80/443 directly and manages HTTPS end-to-end. **Use this unless you already have an external proxy in place.**

### `PROXY_MODE=upstream`

For running on a host that serves other things behind nginx (or similar) which already owns 80/443:

```bash
# .env
PROXY_MODE=upstream
CADDY_HTTP_PORT=8080     # any free internal port
```

Caddy serves plain HTTP only, and TLS terminates at the external proxy. **A ready-made nginx snippet is in** [`docs/nginx-upstream.conf`](docs/nginx-upstream.conf) — it covers WebSockets and `X-Forwarded-*` headers (and Caddy is configured to trust them from private ranges via `trusted_proxies`).

Switching between modes: change two lines in `.env`, then `docker compose up -d`.

---

## Storage — Read This Before Anything Else (Hardlinks)

**The golden rule**: `$DATA_ROOT/torrents` and `$DATA_ROOT/media` must be on the **same filesystem**.

```
/data
├── torrents/{movies,tv,music}    ← qBittorrent downloads (and seeds) here
└── media/{movies,tv,music}       ← *arr "moves" files here via hardlink
```

On import, Sonarr/Radarr create a **hardlink**: the file exists in both places **without doubling disk usage**, so seeding continues while the library stays organized. If the two are on different filesystems → a full copy (double the space) or a move (kills seeding).

`scripts/setup.sh` checks this automatically. Canonical reference: [TRaSH Guides — Hardlinks](https://trash-guides.info/File-and-Folder-Structure/).

> **After launch**: in each *arr app's settings → Media Management → enable **Use Hardlinks instead of Copy**.

---

## Optional Components (Profiles)

Enable in `.env`:

```bash
COMPOSE_PROFILES=music,subs,quality,tailscale
```

| Profile | Service | Purpose |
|---|---|---|
| `music` | Lidarr | Music management (MusicBrainz) |
| `subs` | Bazarr | Automatic subtitle fetching and syncing |
| `quality` | Recyclarr | Syncs TRaSH quality standards as config-as-code (requires `SONARR_API_KEY`/`RADARR_API_KEY` in `.env`); ships both a general `WEB-1080p` profile and an `[Anime] Remux-1080p` one — assign whichever fits each series |
| `cf-bypass` | FlareSolverr | Solves Cloudflare challenges for some indexers (added in Prowlarr → Settings → Indexers) |
| `tailscale` | Tailscale sidecar | Private access from outside your home — below |
| `tunnel` | cloudflared | Selective public exposure — below |
| `games` | RomM | ROM/game library + browser player — see [Games](#games--roms--pc-games-optional) |
| `pcgames` | Questarr | *arr-style tracker for PC games — reuses Prowlarr + qBittorrent |
| `gamerequest` | GGRequestz | "Jellyseerr for games" — request portal for RomM |
| `romsauto` | ROMarr | **Disabled by default** — automated ROM acquisition, read the warning below before touching it |

---

## Tailscale — Private Access From Anywhere (Zero Open Ports)

**Pattern used**: a sidecar sharing Caddy's **network namespace** — the resulting Tailscale node *is* the proxy itself: any device on your private network (tailnet) hitting port 443 on the node's IP reaches every service.

**Setup**: create an Auth Key from the [Tailscale admin console](https://login.tailscale.com/admin/settings/keys) → put it in `TS_AUTHKEY` → enable the `tailscale` profile.

**Name resolution (pick one pattern):**

| Pattern | How | When it fits |
|---|---|---|
| **A. Second DNS record** | Add a second `*.media` record in Cloudflare pointing to the node's IP (`100.x.y.z`). Inside your home it resolves to the local IP, outside to the Tailscale IP | Simplest — the same links work everywhere |
| **B. Subnet Router** | Have a device on your home network advertise your LAN to the tailnet | If you want access to every device at home, not just the stack |

**Why Tailscale for personal use**: video traffic goes directly (P2P WireGuard) with no intermediary, fully private, and traverses CGNAT.

---

## Cloudflare Tunnel — Selective Public Exposure

**The right use case**: exposing **Jellyseerr** (the requests page) to family/friends without Tailscale on their devices and without opening any ports.

1. `Zero Trust → Networks → Tunnels → Create tunnel` → copy the Token into `TUNNEL_TOKEN`
2. Enable the `tunnel` profile
3. In the Tunnel dashboard add a Public Hostname:
   `requests.media.yourdomain.com` → Service: `http://jellyseerr:5055`
   (cloudflared is on the same docker network — it addresses the service directly by name)
4. **Strongly recommended**: add a `Cloudflare Access` layer (Zero Trust → Applications) to restrict entry by email/OTP.

> ⚠️ **Two warnings**: (1) never expose admin panels (*arr/qBittorrent) publicly. (2) **avoid streaming Jellyfin video through the Tunnel** — heavy video traffic has historically violated Cloudflare's free-proxy terms of service; use Tailscale for remote streaming instead.

**The architectural takeaway**: Tailscale = your private door (everything, for you), Tunnel = a public display window (one specific service, for others).

---

## Games — ROMs & PC Games (Optional)

Same opt-in profile model as everything above. Three of these are as safe as the rest of the stack; the fourth is gated on purpose — read that part before touching it.

**Storage**: game libraries run bigger than a typical ROM and PC games can be 10-100GB each. If `$DATA_ROOT`'s filesystem doesn't have room, set `GAMES_DATA_ROOT` in `.env` to a different filesystem. Same internal rule as [Storage](#storage--read-this-before-anything-else-hardlinks) applies: `$GAMES_DATA_ROOT/torrents` and `$GAMES_DATA_ROOT/library` must share ONE filesystem.

```
$GAMES_DATA_ROOT
├── torrents/                    ← qBittorrent downloads here (category: games)
└── library/
    ├── roms/{platform}/         ← RomM's library root (Structure A)
    └── bios/{platform}/         ← optional firmware, only if a platform needs it
```

### `games` — RomM

A library + browser player for your ROM/game collection, and the direct analog of Jellyfin in this stack — scan, enrich with metadata, browse, and play in-browser (EmulatorJS is bundled in). Runs its own MariaDB (`romm-db`); needs `ROMM_DB_ROOT_PASSWORD`/`ROMM_DB_PASSWORD` and `ROMM_AUTH_SECRET_KEY` (generate with `openssl rand -hex 32`) in `.env`. Metadata is IGDB by default (`IGDB_CLIENT_ID`/`IGDB_CLIENT_SECRET`, free at [dev.twitch.tv/console](https://dev.twitch.tv/console)) — ScreenScraper, RetroAchievements, SteamGridDB, Hasheous, and LaunchBox are optional extras, all configurable via `.env`, none of them separate services. Drop ROMs under `$GAMES_DATA_ROOT/library/roms/<platform-slug>/` (platform slugs must match [RomM's supported list](https://docs.romm.app/latest/getting-started/folder-structure/)) and run a scan from its UI.

### `pcgames` — Questarr

An *arr-style tracker for PC games: discover, track ownership status, and automate downloads — same shape as Sonarr/Radarr, but for games. It brings **no indexer manager or download client of its own** — after first boot, point its Settings at the Prowlarr and qBittorrent already running in this stack (Prowlarr sync pulls in all your indexers at once) instead of standing up a second copy of either. Needs `IGDB_CLIENT_ID`/`IGDB_CLIENT_SECRET` (shared with `games`, above) for metadata.

### `gamerequest` — GGRequestz

"Jellyseerr for games": a request portal your family/friends can use, same [Cloudflare Tunnel](#cloudflare-tunnel--selective-public-exposure) exposure pattern as Jellyseerr. Connects to RomM (`LIBRARY_KIND=romm`) so it knows what you already own vs. what's a genuinely new request. Create a dedicated non-admin RomM account for it first (`GGREQUESTZ_ROMM_USERNAME`/`PASSWORD`) rather than reusing your own login. `GGREQUESTZ_AUTH_METHOD=basic` (default) needs no external identity provider; switch to `oidc` only if you already run one.

### `romsauto` — ROMarr — read this before enabling

> [!WARNING]
> ROMarr automates ROM **acquisition**: it searches your indexers via Prowlarr, sends the winning release to qBittorrent, and imports the result into RomM — the same shape as Sonarr/Radarr, but for ROMs. Two things make it meaningfully different from the rest of this stack:
>
> 1. **Legal exposure**: unlike movies/TV, there is no comparable body of legitimately-licensed content on public ROM trackers. Automating acquisition here is a materially bigger step than automating a Sonarr/Radarr download, and you are responsible for what this downloads in your jurisdiction — the disclaimer at the top of this README, restated because the risk profile here is genuinely different.
> 2. **Project maturity**: [ROMarr](https://github.com/BlizzHacker/romarr) is young, unofficial, and maintained by a single person. Expect rougher edges than Sonarr/Radarr/Prowlarr.
>
> Adding `romsauto` to `COMPOSE_PROFILES` starts the container, but **`scripts/link-services.sh` additionally refuses to wire it up** (Prowlarr, qBittorrent, RomM credentials) unless `ROMARR_ACCEPT_RISK=true` is *also* set in `.env`. Both are required, on purpose.

If you do enable it: it needs its own RomM account (`ROMARR_LIBRARY_USERNAME`/`PASSWORD`) and reuses `PROWLARR_API_KEY` + `QBITTORRENT_USER`/`PASSWORD` under a dedicated `games` category (qBittorrent and ROMarr share one bind mount at an identical internal path for this — ROMarr locates a finished download by the exact path qBittorrent reports for it). Unlike GGRequestz's RomM account, this one unavoidably needs RomM's **admin** role — RomM only has two roles, `user` and `admin` (verified against its own `openapi.json`, no intermediate one), and `user` lacks the `roms.write`/`platforms.write` scopes ROMarr needs to import anything. Still worth a separate account from your own login, for audit/rotation, even though the privilege ends up equal.

---

## Post-install Checklist

Prefer automation? Skip straight to [Automation](#automation) — `scripts/link-services.sh` does everything below for you. Otherwise, order matters — from the bottom (downloading) up to the top (viewing):

1. **qBittorrent** (`qbit.media...`): the temporary password is in `docker compose logs qbittorrent`. Change it, then Settings → Downloads → Default Save Path: `/data/torrents`. Create categories: `movies` → `/data/torrents/movies`, `tv` → `/data/torrents/tv`.
2. **Prowlarr**: add your indexers, then Settings → Apps → add Sonarr (`http://sonarr:8989` + API key from Sonarr's settings) and Radarr (`http://radarr:7878`) — it will sync indexers to both automatically.
3. **Sonarr/Radarr**: Settings → Download Clients → add qBittorrent at host **`gluetun`** and port `8080` (since it lives inside the VPN's namespace) with the right category. Then Media Management → Root Folder: `/data/media/tv` and `/data/media/movies` + enable Hardlinks + enable Rename.
4. **Recyclarr** (if enabled): copy the API keys into `.env` then `docker compose up -d recyclarr`.
5. **Bazarr** (if enabled): connect it to Sonarr/Radarr and add subtitle providers (OpenSubtitles...).
6. **Jellyfin** (`watch.media...`): the initial wizard → add libraries from `/data/media/movies` and `/data/media/tv`.
7. **Jellyseerr** (`requests.media...`): connect it to Jellyfin, then to Sonarr/Radarr (using container names and API keys) — the loop is complete: request → search → download → import → view.

---

## Automation

`scripts/link-services.sh` wires every app together via their REST APIs, so you don't have to click through each one by hand. Run it once after `docker compose up -d` (needs [`jq`](https://jqlang.org/)); safe to re-run any time — every step checks before it creates anything.

| Tier | Apps | Why |
|---|---|---|
| High-confidence | Prowlarr, Sonarr, Radarr, qBittorrent, Jellyfin, Jellyseerr | Stable, versioned REST APIs — verified end-to-end against live instances |
| Best-effort | Bazarr | Its settings API silently no-ops on some payload shapes across versions — if a step fails, finish it manually in that app's UI; everything else still runs |
| High-confidence (games) | RomM, GGRequestz (admin bootstrap only) | Each exposes a real "create the first admin while none exists yet" endpoint — found by reading their own `openapi.json`/source respectively, then verified live: it works once, then self-guards (400/403) on every re-run, so the script checks a login instead. Everything else these two apps do (library scans, requests) is still manual. |
| Config-only (no further API wiring) | Questarr, ROMarr | These connect to Prowlarr/qBittorrent/RomM via `.env` variables passed straight into their containers (see [Games](#games--roms--pc-games-optional)) — there's no REST-based cross-wiring here because, unlike Sonarr/Radarr, their setup APIs aren't documented/stable enough yet to script against with confidence. Questarr's Prowlarr/qBittorrent connection is a one-time manual step via its own Settings UI. |

What it does:

- Extracts Sonarr/Radarr/Prowlarr's API keys straight from `config.xml` (auto-generated on first boot) and writes `SONARR_API_KEY`/`RADARR_API_KEY`/`PROWLARR_API_KEY` into `.env` — which Recyclarr (Sonarr/Radarr keys) and ROMarr (Prowlarr key, if enabled) then pick up automatically.
- Replaces qBittorrent's one-time random password (from `docker compose logs qbittorrent`) with `QBITTORRENT_USER`/`QBITTORRENT_PASSWORD` from `.env`.
- Prowlarr: adds Sonarr and Radarr as Applications, and adds whichever indexers you list in `PROWLARR_INDEXERS` (comma-separated, exact names from Settings → Indexers → Add Indexer — empty by default, since this template doesn't presume which trackers you want). Any name listed in `PROWLARR_INDEXERS_FLARESOLVERR` routes through FlareSolverr automatically if the `cf-bypass` profile is enabled. Public trackers rotate mirrors, so each indexer tries every known URL until one resolves.
- Sonarr/Radarr: adds qBittorrent as the download client, sets root folders, enables hardlinks + rename. Also corrects qBittorrent's default save path and per-category paths (its factory default is `/downloads`, which doesn't exist in any of these containers and otherwise trips Sonarr/Radarr's `RemotePathMappingCheck` health warning). Enables the "Kodi (XBMC) / Emby" metadata exporter and queues a one-time library refresh, so every title gets a `.nfo` file carrying Sonarr/Radarr's own provider ID — Jellyfin reads that ID instead of re-guessing by title/year, which prevents mismatches between same-named titles (e.g. a legacy series vs. a same-named remake).
- Bazarr: connects it to Sonarr/Radarr and enables whichever providers you list in `BAZARR_SUBTITLE_PROVIDERS` (if the `subs` profile is enabled) — e.g. `subf2m` needs no account and has strong Arabic coverage. Also creates a Language Profile from `BAZARR_SUBTITLE_LANGUAGES` (comma-separated, priority order — e.g. `ar,en` tries Arabic first, falls back to English) and sets it as the default for Series and Movies. Bazarr's Language Profiles have no create/update endpoint in its API (confirmed via `OPTIONS` — only `GET` is allowed), so this is written directly to `bazarr.db`, the same file Bazarr itself reads, while the container is briefly stopped. Optional, opt-in (`BAZARR_BACKFILL_EXISTING=true`, default off): also assigns that profile to any series/movies added *before* it existed, via Bazarr's own `POST /api/series`/`/api/movies` (the same calls its "mass edit" UI button makes) — fully best-effort, any failure here just warns and the rest of the script still runs. Also connects Bazarr to Jellyfin (reusing the same API key created for the Sonarr/Radarr → Jellyfin notifications below) so a newly-downloaded subtitle triggers an immediate metadata refresh for that item, instead of waiting on Jellyfin's own scan schedule.
- Jellyfin: completes the setup wizard (`JELLYFIN_ADMIN_USER`/`JELLYFIN_ADMIN_PASSWORD` from `.env`), creates the Movies/TV libraries, and enables real-time monitoring on both. It also registers Sonarr/Radarr as Jellyfin "Connect" notifications, so every import calls Jellyfin's API directly instead of relying only on filesystem change events — real-time monitoring is inotify-based and some filesystems (e.g. WSL2's `/mnt/*` drvfs mounts) don't reliably emit those events, so this notification path is the one that actually guarantees new imports show up without a manual scan. Re-running always re-applies the current Jellyfin API key to this connection rather than skipping it once configured — Sonarr/Radarr mask `apiKey` fields in every API response, so there's no way to read back the stored value and detect if it's gone stale (e.g. after recreating the Jellyfin key); always re-applying is a no-op when nothing changed and the only way to actually recover otherwise.
- Jellyseerr: attempts to connect it to Jellyfin and Sonarr/Radarr, enables the discovered Jellyfin libraries for scanning, and marks its setup wizard complete. `JELLYSEERR_AUTO_APPROVE` (`false` by default) controls whether requests from users added afterwards need your manual approval or go straight to download — it only affects new users, not ones already added. `JELLYSEERR_AUTO_SEARCH` (`true` by default) controls what happens once a request *is* approved: `true` searches for and downloads it immediately (Jellyseerr's stock behavior); `false` just adds it to Sonarr/Radarr and leaves it for the next scheduled search instead. Note this only affects *when* it searches — Jellyseerr always adds approved requests as monitored (hardcoded in its own logic; no setting changes that part).
- RomM (if `games` is enabled): creates the first admin account (`ROMM_ADMIN_USER`/`PASSWORD`) via RomM's own setup-wizard endpoint — only works once, while no users exist yet; a re-run instead verifies those credentials still log in and warns if they don't match what's actually stored.
- GGRequestz (if `gamerequest` is enabled): same shape as RomM above — creates its first admin account (`GGREQUESTZ_ADMIN_USER`/`EMAIL`/`PASSWORD`) via its own one-time setup endpoint, or verifies it on a re-run.
- Games (if `romsauto` is enabled): refuses to touch ROMarr at all unless `ROMARR_ACCEPT_RISK=true` is also set in `.env` — printing a warning and skipping instead, on purpose (see README §Games). When accepted, verifies the `ROMARR_LIBRARY_USERNAME`/`PASSWORD` RomM account logs in, and creates/corrects qBittorrent's `games` category save path. `PROWLARR_API_KEY` (extracted above) and `QBITTORRENT_USER`/`PASSWORD` are already passed into ROMarr's container directly as environment variables, which is how it reads them.
- Popular/trending import lists (opt-in, empty by default): `RADARR_IMPORT_LIST_TMDB_TYPE` (`popular`/`top`/`upcoming`/`theaters` — a live, algorithmic TMDB category, no signup needed) and `SONARR_IMPORT_LIST_IMDB_ID` (an IMDb list ID you provide — a static, user-curated snapshot, since TMDB has no TV equivalent and IMDb has no dynamic "popular" category importable this way) auto-populate the library. `IMPORT_LIST_MONITORED` controls whether added items just get cataloged (default) or are monitored and searched for immediately. **Known limitation**: Sonarr's IMDb importer scrapes IMDb's HTML (no public list API exists) and can fail with `unexpected StatusCode [Accepted]` if IMDb rate-limits/challenges the request — this is upstream and unrelated to which list ID you use. If it happens, retry later, or use a Trakt Popular List instead (requires your own Trakt API app; not wired up by this script).

Fill in the `[AUTOMATION]` section of `.env` first (qBittorrent and Jellyfin admin credentials), then:

```bash
./scripts/link-services.sh
```

Anything the script prints as `[!!]` needs a quick manual touch-up in that app's UI — everything else has already been wired up.

---

## Day-to-Day Commands

```bash
docker compose up -d --build          # start/update the stack
docker compose --profile music up -d  # temporarily enable a profile without touching .env
docker compose logs -f gluetun        # watch the VPN
docker compose exec gluetun wget -qO- https://ipinfo.io/ip   # verify: VPN IP, not your home IP
docker compose exec recyclarr recyclarr sync                 # sync quality manually
docker compose pull && docker compose up -d                  # update images
```

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Certificate issuance fails | Wrong/under-scoped Cloudflare token | Check `docker compose logs caddy`, need `Zone.DNS.Edit` |
| Name doesn't resolve internally | DNS record is proxied (orange cloud) | Switch it to **DNS only** |
| Some routers block resolution to a private IP | DNS rebinding protection | Whitelist your domain on the router, or use local DNS (AdGuard/Pi-hole) |
| qBittorrent WebUI's login page loads unstyled, static assets 401 | CSRF/Referer check conflicts with a rewritten Host header | Already handled in `services.caddy` (Host passes through unmodified — qBittorrent's Host allowlist is `*` by default, so no rewrite is needed) |
| Import copies instead of hardlinking | Different filesystems or separate mounts | `./scripts/setup.sh` detects this; unify the path per [Storage](#storage--read-this-before-anything-else-hardlinks) |
| Downloads completely stalled | Gluetun unhealthy | `docker compose logs gluetun` — usually wrong VPN credentials |
| Poor seeding speed | Not connectable | Enable `VPN_PORT_FORWARDING=on` (with a provider that supports it) |
| A profile service returns 502 | The profile isn't enabled | Add it to `COMPOSE_PROFILES` |
| Sonarr/Radarr imported a file but it's not in Jellyfin | Real-time monitoring is inotify-based and doesn't fire reliably on every filesystem (confirmed broken on WSL2 `/mnt/*` drvfs mounts) | `link-services.sh` also registers Sonarr/Radarr as Jellyfin notifications (Settings → Connect), which update the library directly on import regardless of the filesystem — this is what actually fixes it. If it's still missing, trigger a manual library scan (Dashboard → Scheduled Tasks → Scan Media Library); if the season still doesn't show up (provider metadata for it may not be cached yet), re-run the scan once more or force a metadata refresh on the series |

---

## Backup

Only what matters (everything else is regenerable):

```bash
# .env + config directory (app databases and settings)
tar czf media-stack-backup-$(date +%F).tar.gz .env config/
```

`/data` (the media itself) is a separate storage concern based on your own policy.

---

## Repository Structure

```
media-stack/
├── docker-compose.yml                  # all services + profiles
├── docker-compose.override.example.yml # host-specific tweaks (GPU...)
├── .env.example                        # every variable documented
├── caddy/
│   ├── Dockerfile                      # caddy + cloudflare module
│   ├── Caddyfile.standalone            # direct 80/443 mode
│   ├── Caddyfile.upstream              # behind an external proxy mode
│   └── services.caddy                  # routing — single source of truth
├── recyclarr/recyclarr.yml             # TRaSH quality as code
├── scripts/setup.sh                    # preparation and sanity checks
├── scripts/link-services.sh            # wires every app together via their APIs
├── docs/nginx-upstream.conf            # ready-made nginx snippet
└── config/                             # runtime state (git-ignored)
```

**Adding a new service** = 3 steps: a service block in compose, a `SUB_X` variable in `.env`, a matcher+handle in `services.caddy`.

## Support

If you find this project useful and want to support it, you can do so via [GitHub Sponsors](https://github.com/sponsors/eng-mahdi-mohamed).

---

## References

- [TRaSH Guides](https://trash-guides.info/) — paths and quality (the primary reference)
- [Servarr Wiki](https://wiki.servarr.com/) — official docs for the *arr family
- [Gluetun Wiki](https://github.com/qdm12/gluetun-wiki) — every VPN provider and their options
- [Caddy Docs](https://caddyserver.com/docs/) — Caddyfile structure and modules
