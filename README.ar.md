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
- الألعاب — ROMs وألعاب PC (اختياري)
- قائمة ما بعد التشغيل
- الأتمتة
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
| `quality` | Recyclarr | مزامنة معايير جودة TRaSH كـ config-as-code (يتطلب `SONARR_API_KEY`/`RADARR_API_KEY` في `.env`)؛ يوفّر بروفايل عام `WEB-1080p` وبروفايل مخصص للأنمي `[Anime] Remux-1080p` — اختر المناسب لكل مسلسل |
| `cf-bypass` | FlareSolverr | حل تحديات Cloudflare لبعض الفهارس (يُضاف في Prowlarr → Settings → Indexers) |
| `tailscale` | Tailscale sidecar | وصول خاص من خارج البيت — أدناه |
| `tunnel` | cloudflared | كشف عام انتقائي — أدناه |
| `games` | RomM | مكتبة ألعاب/روم + مشغّل داخل المتصفح — انظر §الألعاب |
| `pcgames` | Questarr | أتمتة بنمط *arr لألعاب PC — يعيد استخدام Prowlarr وqBittorrent |
| `gamerequest` | GGRequestz | "Jellyseerr للألعاب" — بوابة طلبات لمكتبة RomM |
| `romsauto` | ROMarr | **معطّل افتراضيًا** — أتمتة تنزيل الروم، اقرأ التحذير أدناه قبل تفعيله |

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

## الألعاب — ROMs وألعاب PC (اختياري)

نفس نمط الـ profiles الاختيارية أعلاه تمامًا. ثلاثة منها آمنة بقدر بقية المنظومة؛ والرابع مقيّد عمدًا — اقرأ فقرته قبل لمسه.

**التخزين**: مكتبات الألعاب أكبر حجمًا من الروم العادي، وألعاب PC قد تصل 10-100 جيجا للعبة الواحدة. لو فيلسستم `$DATA_ROOT` ما فيه مساحة، اضبط `GAMES_DATA_ROOT` في `.env` على نظام ملفات آخر. تنطبق نفس قاعدة [التخزين](#التخزين--اقرأ-هذا-قبل-أي-شيء-hardlinks) داخليًا: `$GAMES_DATA_ROOT/torrents` و`$GAMES_DATA_ROOT/library` يجب أن يكونا على نفس نظام الملفات.

```
$GAMES_DATA_ROOT
├── torrents/                    ← qBittorrent يحمّل هنا (category: games)
└── library/
    ├── roms/{platform}/         ← جذر مكتبة RomM (Structure A)
    └── bios/{platform}/         ← فيرموير اختياري، فقط للمنصات التي تحتاجه
```

### `games` — RomM

مكتبة + مشغّل داخل المتصفح لمجموعة الروم/الألعاب لديك، والمكافئ المباشر لـ Jellyfin في هذه المنظومة — فحص، إثراء بالميتاداتا، تصفح، وتشغيل مباشر من المتصفح (EmulatorJS مدمج). يشغّل MariaDB خاصة به (`romm-db`)؛ يحتاج `ROMM_DB_ROOT_PASSWORD`/`ROMM_DB_PASSWORD` و`ROMM_AUTH_SECRET_KEY` (أنشئه بـ `openssl rand -hex 32`) في `.env`. مصدر الميتاداتا الافتراضي IGDB (`IGDB_CLIENT_ID`/`IGDB_CLIENT_SECRET`، مجاني عبر [dev.twitch.tv/console](https://dev.twitch.tv/console)) — أما ScreenScraper وRetroAchievements وSteamGridDB وHasheous وLaunchBox فإضافات اختيارية، كلها إعدادات في `.env` وليست خدمات منفصلة. ضع ملفات الروم تحت `$GAMES_DATA_ROOT/library/roms/<platform-slug>/` (يجب أن تطابق أسماء المنصات [قائمة RomM المدعومة](https://docs.romm.app/latest/getting-started/folder-structure/)) ثم شغّل فحصًا من واجهته.

### `pcgames` — Questarr

أتمتة بنمط *arr لألعاب PC: اكتشاف، تتبّع حالة الامتلاك، وأتمتة التنزيل — نفس شكل Sonarr/Radarr لكن للألعاب. لا يجلب أي مدير فهارس أو عميل تحميل خاص به — بعد أول تشغيل، وجّه إعداداته إلى Prowlarr وqBittorrent الموجودين فعلًا في هذه المنظومة (مزامنة Prowlarr تسحب كل فهارسك دفعة واحدة) بدل تكرارهما. يحتاج `IGDB_CLIENT_ID`/`IGDB_CLIENT_SECRET` (مشتركة مع `games` أعلاه) لجلب الميتاداتا.

### `gamerequest` — GGRequestz

"Jellyseerr للألعاب": بوابة طلبات يستخدمها أهلك/أصدقاؤك، بنفس نمط كشف [Cloudflare Tunnel](#cloudflare-tunnel--الكشف-العام-الانتقائي) المستخدم لـ Jellyseerr. يتصل بـ RomM (`LIBRARY_KIND=romm`) ليعرف ما تملكه فعلًا مقابل ما هو طلب جديد حقيقي. أنشئ حسابًا مخصصًا غير إداري في RomM له أولاً (`GGREQUESTZ_ROMM_USERNAME`/`PASSWORD`) بدل استخدام حسابك الشخصي. `GGREQUESTZ_AUTH_METHOD=basic` (الافتراضي) لا يحتاج مزوّد هوية خارجي؛ بدّله لـ `oidc` فقط لو عندك واحد فعلًا.

### `romsauto` — ROMarr — اقرأ هذا قبل التفعيل

> [!WARNING]
> ROMarr يؤتمت **تنزيل** الروم: يبحث عبر فهارسك في Prowlarr، يسلّم الإصدار الفائز لـ qBittorrent، ويستورد الناتج إلى RomM — نفس شكل Sonarr/Radarr لكن للروم. أمران يجعلانه مختلفًا جوهريًا عن بقية هذه المنظومة:
>
> 1. **المخاطرة القانونية**: خلافًا للأفلام/المسلسلات، لا يوجد على تراكرات الروم العامة كمّ مماثل من محتوى مرخّص شرعيًا. أتمتة التنزيل هنا خطوة أكبر موضوعيًا من أتمتة تنزيل عبر Sonarr/Radarr، وأنت المسؤول عمّا يُنزَّل بها في بلدك — نفس إخلاء المسؤولية في مقدمة هذا الملف، أُعيد ذكره لأن المخاطرة هنا مختلفة فعليًا.
> 2. **نضج المشروع**: [ROMarr](https://github.com/BlizzHacker/romarr) مشروع فتيّ، غير رسمي، ويصونه شخص واحد. توقّع خشونة أكبر من Sonarr/Radarr/Prowlarr.
>
> إضافة `romsauto` إلى `COMPOSE_PROFILES` تشغّل الحاوية، لكن **`scripts/link-services.sh` يرفض إضافيًا ربطها** (Prowlarr، qBittorrent، بيانات RomM) إلا إذا كان `ROMARR_ACCEPT_RISK=true` مضبوطًا *أيضًا* في `.env`. كلاهما مطلوب، عن قصد.

لو فعّلتها فعلاً: تحتاج حسابها الخاص في RomM (`ROMARR_LIBRARY_USERNAME`/`PASSWORD`) وتعيد استخدام `PROWLARR_API_KEY` و`QBITTORRENT_USER`/`PASSWORD` تحت category مخصصة `games` (qBittorrent وROMarr يشتركان في mount واحد بنفس المسار الداخلي بالضبط لهذا الغرض — ROMarr يحدد موقع التنزيل المكتمل بنفس المسار الذي يبلغه qBittorrent عنه حرفيًا). خلافًا لحساب GGRequestz في RomM، هذا الحساب يحتاج حتمًا دور **admin** الكامل — RomM لا يملك سوى دورين فقط، `user` و`admin` (تحققتُ من هذا فعليًا عبر `openapi.json` الخاص به، لا يوجد دور وسيط)، ودور `user` لا يملك صلاحيتي `roms.write`/`platforms.write` اللازمتين لكي يستورد ROMarr أي شيء. يستحق رغم ذلك حسابًا منفصلاً عن حسابك الشخصي، للتدقيق والتدوير، حتى لو تساوت الصلاحية فعليًا.

---

## قائمة ما بعد التشغيل (Post-install Checklist)

تفضّل الأتمتة؟ انتقل مباشرة إلى [الأتمتة](#الأتمتة) — سكريبت `scripts/link-services.sh` ينفّذ كل ما يلي نيابة عنك. غير ذلك، الترتيب مهم — من الأسفل (التحميل) إلى الأعلى (العرض):

1. **qBittorrent** (`qbit.media...`): كلمة المرور المؤقتة في `docker compose logs qbittorrent`. غيّرها، ثم Settings → Downloads → Default Save Path: `/data/torrents`. أنشئ Categories: `movies` → `/data/torrents/movies`، `tv` → `/data/torrents/tv`.
2. **Prowlarr**: أضف فهارسك، ثم Settings → Apps → أضف Sonarr (`http://sonarr:8989` + API Key من إعدادات Sonarr) وRadarr (`http://radarr:7878`) — سيزامن الفهارس إليهما آليًا.
3. **Sonarr/Radarr**: Settings → Download Clients → أضف qBittorrent بعنوان **`gluetun`** ومنفذ `8080` (لأنه يعيش داخل namespace الـ VPN) مع الـ Category المناسب. ثم Media Management → Root Folder: `/data/media/tv` و`/data/media/movies` + فعّل Hardlinks + فعّل Rename.
4. **Recyclarr** (إن فعّلته): انسخ API Keys إلى `.env` ثم `docker compose up -d recyclarr`.
5. **Bazarr** (إن فعّلته): اربطه بـ Sonarr/Radarr وأضف مزودي الترجمة (OpenSubtitles...).
6. **Jellyfin** (`watch.media...`): المعالج الأولي → أضف مكتبات من `/data/media/movies` و`/data/media/tv`.
7. **Jellyseerr** (`requests.media...`): اربطه بـ Jellyfin ثم بـ Sonarr/Radarr (بأسماء الحاويات والـ API Keys) — اكتملت الدورة: طلب → بحث → تحميل → استيراد → عرض.

---

## الأتمتة

سكريبت `scripts/link-services.sh` يربط كل التطبيقات ببعضها عبر REST APIs الخاصة بها، فلا تحتاج للنقر في كل واحد يدويًا. شغّله مرة واحدة بعد `docker compose up -d` (يحتاج [`jq`](https://jqlang.org/))؛ آمن لإعادة التشغيل في أي وقت — كل خطوة تتحقق قبل أن تنشئ أي شيء.

| المستوى | التطبيقات | السبب |
|---|---|---|
| ثقة عالية | Prowlarr, Sonarr, Radarr, qBittorrent, Jellyfin, Jellyseerr | REST APIs مستقرة وموثّقة بإصدارات — تم التحقق منها فعليًا مع نسخ حقيقية تعمل |
| بأفضل جهد | Bazarr | الـ API الخاص بإعداداته لا يستجيب فعليًا مع بعض صيغ الطلبات عبر الإصدارات — إن فشلت خطوة، أكملها يدويًا من واجهة ذلك التطبيق؛ الباقي يستمر بالعمل |
| ثقة عالية (الألعاب) | RomM، GGRequestz (تأسيس حساب المدير فقط) | كلاهما يملك endpoint حقيقي لـ"إنشاء أول مدير طالما لا يوجد أحد بعد" — اكتُشف بقراءة `openapi.json`/الكود المصدري لكل منهما، وتحقّقتُ منه حيًا: يعمل مرة واحدة، ثم يحمي نفسه (400/403) في أي إعادة تشغيل، فيتحقق السكربت من تسجيل الدخول بدلاً من ذلك. كل ما عدا ذلك في هذين التطبيقين (فحص المكتبة، الطلبات) لا يزال يدويًا. |
| إعداد فقط (بدون ربط API إضافي) | Questarr، ROMarr | تتصل بـ Prowlarr/qBittorrent/RomM عبر متغيرات `.env` تُمرَّر مباشرة لحاوياتها (انظر §الألعاب) — لا يوجد ربط REST هنا لأن واجهات إعدادها، خلافًا لـ Sonarr/Radarr، ليست موثّقة/مستقرة بما يكفي بعد لأتمتتها بثقة. ربط Questarr بـ Prowlarr/qBittorrent خطوة يدوية لمرة واحدة من واجهته الخاصة. |

ما الذي يفعله:

- يستخرج مفاتيح API الخاصة بـ Sonarr/Radarr/Prowlarr مباشرة من `config.xml` (يُنشأ آليًا عند أول تشغيل) ويكتب `SONARR_API_KEY`/`RADARR_API_KEY`/`PROWLARR_API_KEY` في `.env` — يلتقطها Recyclarr (مفتاحي Sonarr/Radarr) وROMarr (مفتاح Prowlarr، إن كان مفعّلاً) تلقائيًا بعدها.
- يستبدل كلمة مرور qBittorrent العشوائية المؤقتة (من `docker compose logs qbittorrent`) بـ `QBITTORRENT_USER`/`QBITTORRENT_PASSWORD` من `.env`.
- Prowlarr: يضيف Sonarr وRadarr كـ Applications، ويضيف أي فهارس تحددها في `PROWLARR_INDEXERS` (مفصولة بفواصل، بالأسماء الحرفية من Settings → Indexers → Add Indexer — فارغة افتراضيًا، لأن هذا القالب لا يفترض أي فهارس تريدها). أي اسم مذكور في `PROWLARR_INDEXERS_FLARESOLVERR` يُوجَّه عبر FlareSolverr تلقائيًا إن كان profile الـ `cf-bypass` مفعّلاً. الفهارس العامة تُبدّل مراياها، فكل فهرس يجرّب كل الروابط المعروفة له حتى ينجح أحدها.
- Sonarr/Radarr: يضيف qBittorrent كـ download client، ويضبط Root Folders، ويفعّل Hardlinks + Rename. كما يصحّح مسار الحفظ الافتراضي لـ qBittorrent ومسارات كل تصنيف (category) — لأن المسار الافتراضي من المصنع `/downloads` غير موجود في أي من الحاويات، وإلا سيظهر تحذير الصحة `RemotePathMappingCheck` في Sonarr/Radarr. يفعّل أيضًا مُصدِّر البيانات الوصفية "Kodi (XBMC) / Emby" ويطلب تحديثًا شاملاً لمرة واحدة للمكتبة، بحيث يحصل كل عمل على ملف `.nfo` يحمل معرّف Sonarr/Radarr الخاص به — فيعتمد Jellyfin على هذا المعرّف بدل إعادة التخمين بالاسم/السنة، مما يمنع الالتباس بين أعمال تتشارك نفس الاسم (كنسخة قديمة ونسخة أحدث بنفس العنوان).
- Bazarr: يربطه بـ Sonarr/Radarr ويفعّل أي مزوّدين تحددهم في `BAZARR_SUBTITLE_PROVIDERS` (إن كان profile الـ `subs` مفعّلاً) — مثلاً `subf2m` لا يحتاج حسابًا وتغطيته للعربية قوية. كذلك ينشئ Language Profile من `BAZARR_SUBTITLE_LANGUAGES` (لغات مفصولة بفواصل بترتيب الأولوية — مثلاً `ar,en` يجرب العربية أولاً ثم الإنجليزية كبديل) ويجعله الافتراضي للمسلسلات والأفلام. بما إن Language Profiles في Bazarr ليس لها أي endpoint لإنشاء/تعديل في الـ API (تأكدت عبر `OPTIONS` — فقط `GET` مسموح)، يُكتب مباشرة على `bazarr.db` (نفس الملف الذي يقرأه Bazarr) أثناء إيقاف الحاوية لحظياً. اختياري تماماً (`BAZARR_BACKFILL_EXISTING=true`، معطّل افتراضياً): يربط نفس البروفايل بأي مسلسلات/أفلام أُضيفت *قبل* إنشائه، عبر `POST /api/series`/`/api/movies` الرسمي في Bazarr نفسه (نفس ما يستخدمه زر "mass edit" في واجهته) — بأفضل جهد بالكامل: أي فشل هنا يُسجَّل تحذيراً فقط وباقي السكربت يكمل عمله. كذلك يربط Bazarr بـ Jellyfin (بإعادة استخدام نفس مفتاح API المُنشأ لإشعارات Sonarr/Radarr ← Jellyfin أدناه) حتى يُحدَّث الميتاداتا فورًا لما Bazarr يجيب ترجمة جديدة، بدل انتظار جدولة فحص Jellyfin الخاصة.
- Jellyfin: يكمل معالج الإعداد الأولي (`JELLYFIN_ADMIN_USER`/`JELLYFIN_ADMIN_PASSWORD` من `.env`)، وينشئ مكتبتي Movies/TV، ويفعّل المراقبة اللحظية (real-time monitoring) على كلتيهما. كما يسجّل Sonarr/Radarr كإشعارات Jellyfin ("Connect")، بحيث يستدعي كل استيراد واجهة Jellyfin مباشرة بدل الاعتماد فقط على أحداث نظام الملفات — المراقبة اللحظية تعتمد على inotify، وبعض أنظمة الملفات (مثل mounts من نوع drvfs في WSL2 تحت `/mnt/*`) لا تُصدر هذه الأحداث بشكل موثوق، فمسار الإشعارات هذا هو ما يضمن فعليًا ظهور الملفات الجديدة دون فحص يدوي. إعادة التشغيل تعيد تطبيق مفتاح Jellyfin API الحالي دائمًا على هذا الاتصال بدل تخطيه بعد أول إعداد — Sonarr/Radarr يُخفيان قيمة حقل `apiKey` في أي استجابة API، فلا توجد طريقة لقراءة القيمة المخزّنة والتأكد إن كانت قديمة (مثلاً بعد إعادة إنشاء مفتاح Jellyfin)؛ إعادة التطبيق دائمًا لا تُغيّر شيئًا لو كل شيء سليم، وهي الطريقة الوحيدة الفعلية للتعافي غير ذلك.
- Jellyseerr: يحاول ربطه بـ Jellyfin وSonarr/Radarr، ويفعّل مكتبات Jellyfin المكتشفة للفحص، ويعلّم معالج الإعداد كمكتمل. `JELLYSEERR_AUTO_APPROVE` (`false` افتراضيًا) يتحكم هل طلبات المستخدمين المضافين لاحقًا تحتاج موافقتك اليدوية أو تذهب مباشرة للتحميل — يؤثر فقط على المستخدمين الجدد، لا يغيّر صلاحيات من أُضيف مسبقًا. `JELLYSEERR_AUTO_SEARCH` (`true` افتراضيًا) يتحكم بما يحدث بعد *الموافقة* على الطلب: `true` يبحث ويحمّل فورًا (سلوك Jellyseerr الافتراضي)؛ `false` يضيفه لـ Sonarr/Radarr فقط ويتركه لفحصه المجدول التالي. لاحظ أن هذا يتحكم فقط بـ*توقيت* البحث — Jellyseerr يضيف كل طلب مُوافَق عليه كمُراقَب (monitored) دائمًا، هذا ثابت في كوده ولا يوجد إعداد يغيّره.
- RomM (إن كان `games` مفعّلاً): ينشئ أول حساب مدير (`ROMM_ADMIN_USER`/`PASSWORD`) عبر endpoint معالج الإعداد الخاص بـ RomM — يعمل مرة واحدة فقط طالما لا يوجد مستخدمون؛ إعادة التشغيل بدلاً من ذلك تتحقق أن هذه البيانات لا تزال تعمل للدخول وتحذّر لو لم تعد مطابقة لما هو مخزَّن فعليًا.
- GGRequestz (إن كان `gamerequest` مفعّلاً): نفس منطق RomM أعلاه — ينشئ أول حساب مدير له (`GGREQUESTZ_ADMIN_USER`/`EMAIL`/`PASSWORD`) عبر endpoint إعداده الخاص لمرة واحدة، أو يتحقق منه في إعادة التشغيل.
- الألعاب (إن كان `romsauto` مفعّلاً): يرفض لمس ROMarr إطلاقًا إلا إذا كان `ROMARR_ACCEPT_RISK=true` مضبوطًا أيضًا في `.env` — يطبع تحذيرًا ويتخطاه عن قصد (انظر §الألعاب). عند القبول، يتحقق أن حساب RomM (`ROMARR_LIBRARY_USERNAME`/`PASSWORD`) يعمل للدخول، وينشئ/يصحح مسار حفظ فئة `games` في qBittorrent. `PROWLARR_API_KEY` (المُستخرج أعلاه) و`QBITTORRENT_USER`/`PASSWORD` مُمرَّرة أصلاً لحاوية ROMarr كمتغيرات بيئة مباشرة، وهذه هي الطريقة التي يقرأها بها.
- قوائم شائعة/رائجة (اختيارية، فارغة افتراضيًا): `RADARR_IMPORT_LIST_TMDB_TYPE` (`popular`/`top`/`upcoming`/`theaters` — فئة TMDB حية وخوارزمية، بدون أي تسجيل) و`SONARR_IMPORT_LIST_IMDB_ID` (ID قائمة IMDb تحدده أنت — لقطة ثابتة منسّقة يدويًا، لأن TMDB ما عندها مكافئ للمسلسلات وIMDb ما عندها فئة "شائع" ديناميكية قابلة للاستيراد بهذي الطريقة) تملأ المكتبة تلقائيًا. `IMPORT_LIST_MONITORED` يتحكم إن كانت العناصر المُضافة تُدرج فقط (افتراضي) أو تُراقب ويُبحث عنها فورًا. **قيد معروف**: مستورد IMDb في Sonarr يعتمد على استخراج HTML من IMDb (لا توجد API عامة لقوائم IMDb) وقد يفشل برسالة `unexpected StatusCode [Accepted]` إن قيّدت/تحدّت IMDb الطلب — هذا خارجي وغير مرتبط بأي قائمة تختارها. إن صار، أعد المحاولة لاحقًا، أو استخدم Trakt Popular List بدلاً منها (يتطلب Trakt API app خاص بك؛ غير مربوط بهذا السكريبت).

املأ قسم `[AUTOMATION]` في `.env` أولاً (بيانات مدير qBittorrent وJellyfin)، ثم:

```bash
./scripts/link-services.sh
```

أي سطر يظهر بعلامة `[!!]` يحتاج لمسة يدوية سريعة من واجهة ذلك التطبيق — كل ما عداه أصبح مربوطًا فعليًا.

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
| صفحة تسجيل دخول qBittorrent تظهر بلا تنسيق، وملفات CSS/JS/الصور تُرفض بـ401 | تعارض فحص CSRF/Referer مع إعادة كتابة Host header | معالج أصلًا في `services.caddy` (يمرَّر Host كما هو دون تعديل — قائمة النطاقات المسموحة في qBittorrent هي `*` افتراضيًا، فلا حاجة لإعادة الكتابة) |
| الاستيراد ينسخ بدل hardlink | filesystems مختلفة أو mounts منفصلة | `./scripts/setup.sh` يكشفها؛ وحّد المسار كما في §التخزين |
| التحميل متوقف كليًا | Gluetun غير صحي | `docker compose logs gluetun` — غالبًا بيانات VPN خاطئة |
| سرعة بذر ضعيفة | غير قابل للاتصال (not connectable) | فعّل `VPN_PORT_FORWARDING=on` (بمزود يدعمه) |
| خدمة profile تعطي 502 | الـ profile غير مفعّل | أضفه لـ `COMPOSE_PROFILES` |
| Sonarr/Radarr استورد ملفًا لكنه لا يظهر في Jellyfin | المراقبة اللحظية تعتمد على inotify ولا تعمل بشكل موثوق على كل أنظمة الملفات (مؤكد أنها لا تعمل على mounts من نوع drvfs في WSL2 تحت `/mnt/*`) | `link-services.sh` يسجّل أيضًا Sonarr/Radarr كإشعارات لـ Jellyfin (Settings → Connect)، فتُحدَّث المكتبة مباشرة عند الاستيراد بغض النظر عن نظام الملفات — هذا هو ما يحل المشكلة فعليًا. لو ما زال الملف غائبًا، شغّل فحص مكتبة يدوي (Dashboard → Scheduled Tasks → افحص مكتبة الوسائط)؛ لو السيزون لسه ما ظهر (قد تكون بيانات المزوّد الوصفية له غير مخزّنة بعد)، أعد الفحص مرة أخرى أو أجبر تحديث بيانات المسلسل الوصفية |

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
├── scripts/link-services.sh            # يربط كل التطبيقات ببعضها عبر APIs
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
