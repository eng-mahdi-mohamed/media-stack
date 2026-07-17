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
- [Post-install Checklist](#post-install-checklist)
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
| `quality` | Recyclarr | Syncs TRaSH quality standards as config-as-code (requires `SONARR_API_KEY`/`RADARR_API_KEY` in `.env`) |
| `cf-bypass` | FlareSolverr | Solves Cloudflare challenges for some indexers (added in Prowlarr → Settings → Indexers) |
| `tailscale` | Tailscale sidecar | Private access from outside your home — below |
| `tunnel` | cloudflared | Selective public exposure — below |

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

## Post-install Checklist

Order matters — from the bottom (downloading) up to the top (viewing):

1. **qBittorrent** (`qbit.media...`): the temporary password is in `docker compose logs qbittorrent`. Change it, then Settings → Downloads → Default Save Path: `/data/torrents`. Create categories: `movies` → `/data/torrents/movies`, `tv` → `/data/torrents/tv`.
2. **Prowlarr**: add your indexers, then Settings → Apps → add Sonarr (`http://sonarr:8989` + API key from Sonarr's settings) and Radarr (`http://radarr:7878`) — it will sync indexers to both automatically.
3. **Sonarr/Radarr**: Settings → Download Clients → add qBittorrent at host **`gluetun`** and port `8080` (since it lives inside the VPN's namespace) with the right category. Then Media Management → Root Folder: `/data/media/tv` and `/data/media/movies` + enable Hardlinks + enable Rename.
4. **Recyclarr** (if enabled): copy the API keys into `.env` then `docker compose up -d recyclarr`.
5. **Bazarr** (if enabled): connect it to Sonarr/Radarr and add subtitle providers (OpenSubtitles...).
6. **Jellyfin** (`watch.media...`): the initial wizard → add libraries from `/data/media/movies` and `/data/media/tv`.
7. **Jellyseerr** (`requests.media...`): connect it to Jellyfin, then to Sonarr/Radarr (using container names and API keys) — the loop is complete: request → search → download → import → view.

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
| qBittorrent WebUI rejects requests (401/Unauthorized) | Host header validation | Already handled in the Caddyfile; if you changed the setup, disable `Enable Host header validation` in qBittorrent |
| Import copies instead of hardlinking | Different filesystems or separate mounts | `./scripts/setup.sh` detects this; unify the path per [Storage](#storage--read-this-before-anything-else-hardlinks) |
| Downloads completely stalled | Gluetun unhealthy | `docker compose logs gluetun` — usually wrong VPN credentials |
| Poor seeding speed | Not connectable | Enable `VPN_PORT_FORWARDING=on` (with a provider that supports it) |
| A profile service returns 502 | The profile isn't enabled | Add it to `COMPOSE_PROFILES` |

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
