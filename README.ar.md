**[English](README.md) | العربية**

<div align="center">

# Media Stack

**منظومة إدارة وسائط كاملة ذاتية الاستضافة** — Sonarr, Radarr, Prowlarr, qBittorrent (خلف VPN)، Jellyfin وJellyseerr، خلف **Caddy** كـ reverse proxy بشهادات **Wildcard تلقائية عبر Cloudflare DNS-01**. تعمل بالكامل **خلف NAT/CGNAT دون أي منفذ مفتوح**، مع مكوّنات اختيارية عبر Docker Compose Profiles.

[![CI](https://github.com/eng-mahdi-mohamed/media-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/eng-mahdi-mohamed/media-stack/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/github/license/eng-mahdi-mohamed/media-stack)](LICENSE)
[![Docker Compose](https://img.shields.io/badge/docker-compose-2496ED?logo=docker&logoColor=white)](docker-compose.yml)
[![Last Commit](https://img.shields.io/github/last-commit/eng-mahdi-mohamed/media-stack)](https://github.com/eng-mahdi-mohamed/media-stack/commits/main)
[![Stars](https://img.shields.io/github/stars/eng-mahdi-mohamed/media-stack?logo=github)](https://github.com/eng-mahdi-mohamed/media-stack/stargazers)
[![Sponsor](https://img.shields.io/badge/sponsor-GitHub%20Sponsors-EA4AAA?logo=githubsponsors&logoColor=white)](https://github.com/sponsors/eng-mahdi-mohamed)

</div>

> **إخلاء مسؤولية**: هذه بنية تحتية لأدوات مفتوحة المصدر مشروعة. أنت مسؤول عن قانونية المحتوى الذي تديره بها في بلدك.

---

## المحتويات

- المعمارية
- المتطلبات
- البدء السريع (5 خطوات)
- وضعا التشغيل
- التخزين — اقرأ هذا قبل أي شيء (Hardlinks)
- المكوّنات الاختيارية (Profiles)
- Tailscale — الوصول الخاص من أي مكان
- Cloudflare Tunnel — الكشف العام الانتقائي
- قائمة ما بعد التشغيل
- أوامر التشغيل اليومية
- استكشاف الأخطاء
- النسخ الاحتياطي
- بنية المستودع
- الدعم
- مراجع معيارية

---

## المعمارية

```
                            ┌──────────────────────── Docker network: media ────────────────────────┐
 المتصفح ──HTTPS──▶ Caddy ──┤                                                                        │
 (*.media.example.com)      │  Prowlarr ◀──sync──▶ Sonarr / Radarr / (Lidarr) ──API──▶ qBittorrent   │
        ▲                   │                          │                            (داخل Gluetun    │
        │ شهادة Wildcard    │                          ▼ import (hardlink)           = VPN kill-switch)│
   Cloudflare DNS-01        │   /data/torrents ─────▶ /data/media ◀──ro── Jellyfin ◀── Jellyseerr    │
   (اتصال صادر فقط)         └────────────────────────────────────────────────────────────────────────┘
```

**قرارات التصميم الجوهرية:**

| القرار | السبب |
|---|---|
| Caddy مبني مخصصًا (xcaddy + cloudflare) | الصورة الرسمية لا تتضمن وحدات DNS |
| شهادة Wildcard واحدة عبر DNS-01 | تعمل خلف NAT، لا تكشف أسماء الخدمات في سجلات CT |
| `services.caddy` ملف واحد مشترك | مصدر حقيقة وحيد للتوجيه في الوضعين |
| qBittorrent بـ `network_mode: service:gluetun` | Kill-switch بنيوي: سقوط الـ VPN = انقطاع التورنت |
| Mount موحّد `/data` لتطبيقات *arr | شرط عمل الـ **Hardlinks** (انظر §التخزين) |
| Jellyfin يقرأ `:ro` فقط | مبدأ أقل صلاحية |
| لا منافذ منشورة إلا Caddy | كل شيء خلف الـ proxy |

---

## المتطلبات

- Docker + Docker Compose v2
- نطاق (Domain) على **Cloudflare** (كـ DNS — لا يشترط أي شيء آخر)
- اشتراك VPN يدعمه [Gluetun](https://github.com/qdm12/gluetun-wiki) (يُفضل مزود بـ Port Forwarding مثل ProtonVPN)
- **لا حاجة لـ IP عام أو فتح منافذ** — كل شيء يعمل خلف NAT/CGNAT

---

## البدء السريع (5 خطوات)

### 1) Cloudflare — توكن مقيّد

`Dashboard → My Profile → API Tokens → Create Token`
صلاحية واحدة فقط: **Zone → DNS → Edit** على نطاقك.

### 2) Cloudflare — سجل DNS واحد

| النوع | الاسم | القيمة | Proxy |
|---|---|---|---|
| A | `*.media` | IP جهازك **الداخلي** (مثل `192.168.1.50`) | **DNS only (سحابة رمادية!)** |

> نعم، سجل عام يشير لـ IP خاص — مقصود: يُحلّ الاسم داخل شبكتك فقط، ولا معنى له خارجها. السحابة البرتقالية **ستكسر** الإعداد.

### 3) الإعداد

```bash
cp .env.example .env
nano .env        # املأ قسم [REQUIRED] وقسم [VPN]
./scripts/setup.sh
```

### 4) التشغيل

```bash
docker compose up -d --build
```

(أول مرة سيبني صورة Caddy — دقيقة أو اثنتان)

### 5) تحقق

```bash
docker compose logs caddy | grep -i certificate   # نجاح إصدار الشهادة
```

ثم افتح `https://sonarr.media.yourdomain.com` — قفل أخضر بلا تحذيرات.

---

## وضعا التشغيل

### `PROXY_MODE=standalone` (الافتراضي)

Caddy يملك 80/443 مباشرة ويدير HTTPS كاملًا. **استخدمه ما لم يكن لديك proxy خارجي قائم فعلًا.**

### `PROXY_MODE=upstream`

للتشغيل على خادم يستضيف أشياء أخرى خلف nginx (أو غيره) يملك 80/443:

```bash
# .env
PROXY_MODE=upstream
CADDY_HTTP_PORT=8080     # منفذ داخلي حر
```

Caddy يعمل HTTP فقط، والـ TLS ينتهي عند الـ proxy الخارجي. **قصاصة nginx جاهزة في** [`docs/nginx-upstream.conf`](docs/nginx-upstream.conf) — تشمل WebSockets وترويسات `X-Forwarded-*` (وCaddy مهيأ لقبولها من النطاقات الخاصة عبر `trusted_proxies`).

التبديل بين الوضعين: تغيير سطرين في `.env` ثم `docker compose up -d`.

---

## التخزين — اقرأ هذا قبل أي شيء (Hardlinks)

**القاعدة الذهبية**: `$DATA_ROOT/torrents` و`$DATA_ROOT/media` يجب أن يكونا على **نفس الـ filesystem**.

```
/data
├── torrents/{movies,tv,music}    ← qBittorrent يحمّل هنا (ويبذر)
└── media/{movies,tv,music}       ← *arr "تنقل" هنا بـ hardlink
```

عند الاستيراد، Sonarr/Radarr ينشئان **hardlink**: الملف موجود في المكانين **دون مضاعفة المساحة**، فيستمر البذر والمكتبة منظمة معًا. لو كانا على أنظمة ملفات مختلفة → نسخ كامل (ضعف المساحة) أو نقل (موت البذر).

`scripts/setup.sh` يفحص هذا آليًا. المرجع المعياري: [TRaSH Guides — Hardlinks](https://trash-guides.info/File-and-Folder-Structure/).

> **بعد التشغيل**: في إعدادات كل *arr → Media Management → فعّل **Use Hardlinks instead of Copy**.

---

## المكوّنات الاختيارية (Profiles)

فعّلها في `.env`:

```bash
COMPOSE_PROFILES=music,subs,quality,tailscale
```

| Profile | الخدمة | الوظيفة |
|---|---|---|
| `music` | Lidarr | إدارة الموسيقى (MusicBrainz) |
| `subs` | Bazarr | جلب الترجمات آليًا ومزامنتها |
| `quality` | Recyclarr | مزامنة معايير جودة TRaSH كـ config-as-code (يتطلب `SONARR_API_KEY`/`RADARR_API_KEY` في `.env`) |
| `cf-bypass` | FlareSolverr | حل تحديات Cloudflare لبعض الفهارس (يُضاف في Prowlarr → Settings → Indexers) |
| `tailscale` | Tailscale sidecar | وصول خاص من خارج البيت — أدناه |
| `tunnel` | cloudflared | كشف عام انتقائي — أدناه |

---

## Tailscale — الوصول الخاص من أي مكان (بلا منافذ مفتوحة)

**النمط المستخدم**: sidecar يشارك **network namespace الخاص بـ Caddy** — عقدة Tailscale الناتجة *هي* الـ proxy نفسه: أي جهاز على شبكتك الخاصة (tailnet) يصل لمنفذ 443 على IP العقدة يصل لكل الخدمات.

**الإعداد**: أنشئ Auth Key من [لوحة Tailscale](https://login.tailscale.com/admin/settings/keys) → ضعه في `TS_AUTHKEY` → فعّل profile `tailscale`.

**ربط الأسماء (اختر أحد نمطين):**

| النمط | كيف | متى يناسبك |
|---|---|---|
| **أ. سجل DNS ثانٍ** | أضف في Cloudflare سجل `*.media` ثانيًا يشير لـ IP العقدة (`100.x.y.z`). داخل البيت يُحلّ للـ IP المحلي، وخارجه للـ Tailscale IP | الأبسط — نفس الروابط تعمل في كل مكان |
| **ب. Subnet Router** | اجعل جهازًا في بيتك يعلن شبكتك المحلية للـ tailnet | إن أردت الوصول لكل أجهزة البيت لا المنظومة فقط |

**لماذا Tailscale للاستخدام الشخصي**: ترافيك الفيديو يمر مباشرة (P2P WireGuard) دون وسيط، خاص بالكامل، ويخترق CGNAT.

---

## Cloudflare Tunnel — الكشف العام الانتقائي

**حالة الاستخدام الصحيحة**: كشف **Jellyseerr** (صفحة الطلبات) لعائلتك/أصدقائك دون Tailscale على أجهزتهم ودون فتح منافذ.

1. `Zero Trust → Networks → Tunnels → Create tunnel` → انسخ الـ Token إلى `TUNNEL_TOKEN`
2. فعّل profile `tunnel`
3. في لوحة الـ Tunnel أضف Public Hostname:
   `requests.media.yourdomain.com` → Service: `http://jellyseerr:5055`
   (cloudflared على نفس شبكة docker — خاطب الخدمة مباشرة بالاسم)
4. **موصى بشدة**: أضف طبقة `Cloudflare Access` (Zero Trust → Applications) لتقييد الدخول ببريد إلكتروني/OTP.

> ⚠️ **تحذيران**: (1) لا تكشف لوحات الإدارة (*arr/qBittorrent) عامًا أبدًا. (2) **تجنب بث فيديو Jellyfin عبر الـ Tunnel** — ترافيك الفيديو الكثيف يخالف تاريخيًا شروط استخدام كلاود فلير للـ proxy المجاني؛ للبث عن بعد استخدم Tailscale.

**الخلاصة المعمارية**: Tailscale = بابك الخاص (كل شيء، لك)، Tunnel = نافذة عرض عامة (خدمة محددة، للآخرين).

---

## قائمة ما بعد التشغيل (Post-install Checklist)

الترتيب مهم — من الأسفل (التحميل) إلى الأعلى (العرض):

1. **qBittorrent** (`qbit.media...`): كلمة المرور المؤقتة في `docker compose logs qbittorrent`. غيّرها، ثم Settings → Downloads → Default Save Path: `/data/torrents`. أنشئ Categories: `movies` → `/data/torrents/movies`، `tv` → `/data/torrents/tv`.
2. **Prowlarr**: أضف فهارسك، ثم Settings → Apps → أضف Sonarr (`http://sonarr:8989` + API Key من إعدادات Sonarr) وRadarr (`http://radarr:7878`) — سيزامن الفهارس إليهما آليًا.
3. **Sonarr/Radarr**: Settings → Download Clients → أضف qBittorrent بعنوان **`gluetun`** ومنفذ `8080` (لأنه يعيش داخل namespace الـ VPN) مع الـ Category المناسب. ثم Media Management → Root Folder: `/data/media/tv` و`/data/media/movies` + فعّل Hardlinks + فعّل Rename.
4. **Recyclarr** (إن فعّلته): انسخ API Keys إلى `.env` ثم `docker compose up -d recyclarr`.
5. **Bazarr** (إن فعّلته): اربطه بـ Sonarr/Radarr وأضف مزودي الترجمة (OpenSubtitles...).
6. **Jellyfin** (`watch.media...`): المعالج الأولي → أضف مكتبات من `/data/media/movies` و`/data/media/tv`.
7. **Jellyseerr** (`requests.media...`): اربطه بـ Jellyfin ثم بـ Sonarr/Radarr (بأسماء الحاويات والـ API Keys) — اكتملت الدورة: طلب → بحث → تحميل → استيراد → عرض.

---

## أوامر التشغيل اليومية

```bash
docker compose up -d --build          # تشغيل/تحديث البنية
docker compose --profile music up -d  # تفعيل profile مؤقتًا دون .env
docker compose logs -f gluetun        # مراقبة الـ VPN
docker compose exec gluetun wget -qO- https://ipinfo.io/ip   # تحقق: IP الـ VPN لا بيتك
docker compose exec recyclarr recyclarr sync                 # مزامنة الجودة يدويًا
docker compose pull && docker compose up -d                  # تحديث الصور
```

---

## استكشاف الأخطاء

| العرض | السبب الأرجح | الحل |
|---|---|---|
| فشل إصدار الشهادة | توكن Cloudflare خاطئ/ناقص الصلاحية | تحقق من `docker compose logs caddy`، الصلاحية `Zone.DNS.Edit` |
| الاسم لا يُحلّ داخليًا | سجل DNS برتقالي (proxied) | حوّله لـ **DNS only** |
| بعض الراوترات تحجب الحل لـ IP خاص | حماية DNS Rebinding | استثنِ نطاقك في الراوتر، أو استخدم DNS محلي (AdGuard/Pi-hole) |
| qBittorrent WebUI يرفض (401/Unauthorized) | Host header validation | معالج أصلًا في Caddyfile؛ إن غيّرت الإعداد عطّل `Enable Host header validation` في qbt |
| الاستيراد ينسخ بدل hardlink | filesystems مختلفة أو mounts منفصلة | `./scripts/setup.sh` يكشفها؛ وحّد المسار كما في §التخزين |
| التحميل متوقف كليًا | Gluetun غير صحي | `docker compose logs gluetun` — غالبًا بيانات VPN خاطئة |
| سرعة بذر ضعيفة | غير قابل للاتصال (not connectable) | فعّل `VPN_PORT_FORWARDING=on` (بمزود يدعمه) |
| خدمة profile تعطي 502 | الـ profile غير مفعّل | أضفه لـ `COMPOSE_PROFILES` |

---

## النسخ الاحتياطي

المهم فقط (كل شيء آخر قابل لإعادة التوليد):

```bash
# .env + مجلد config (قواعد بيانات التطبيقات وإعداداتها)
tar czf media-stack-backup-$(date +%F).tar.gz .env config/
```

`/data` (الوسائط نفسها) شأن تخزيني منفصل حسب سياستك.

---

## بنية المستودع

```
media-stack/
├── docker-compose.yml                  # كل الخدمات + الـ profiles
├── docker-compose.override.example.yml # تخصيصات المضيف (GPU...)
├── .env.example                        # كل متغير موثّق
├── caddy/
│   ├── Dockerfile                      # caddy + وحدة cloudflare
│   ├── Caddyfile.standalone            # وضع 80/443 المباشر
│   ├── Caddyfile.upstream              # وضع خلف proxy خارجي
│   └── services.caddy                  # التوجيه — مصدر الحقيقة الوحيد
├── recyclarr/recyclarr.yml             # جودة TRaSH كـ code
├── scripts/setup.sh                    # تجهيز وفحوصات
├── docs/nginx-upstream.conf            # قصاصة nginx جاهزة
└── config/                             # حالة التشغيل (git-ignored)
```

**إضافة خدمة جديدة** = 3 خطوات: service في compose، متغير `SUB_X` في `.env`، matcher+handle في `services.caddy`.

## الدعم

إن أعجبك المشروع وأردت دعمه، يمكنك ذلك عبر [GitHub Sponsors](https://github.com/sponsors/eng-mahdi-mohamed).

---

## مراجع معيارية

- [TRaSH Guides](https://trash-guides.info/) — المسارات والجودة (المرجع الأول)
- [Servarr Wiki](https://wiki.servarr.com/) — التوثيق الرسمي لعائلة *arr
- [Gluetun Wiki](https://github.com/qdm12/gluetun-wiki) — كل مزودي الـ VPN وخياراتهم
- [Caddy Docs](https://caddyserver.com/docs/) — بنية Caddyfile والوحدات
