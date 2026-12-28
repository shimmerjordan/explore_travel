# Explore Journal

> A self-hosted, backendless travel & exploration app inspired by **Fog of World**.
> Light up the world's fog of war and keep it in two-way sync with Fog of World itself, relive
> trips on a 3D globe, a timeline and animated replays, keep a travel journal, talk to an AI
> companion, and share live routes with the people you travel with. Runs on phones and on
> Android car head units — all while owning every byte of your data.
>
> The **same Flutter codebase** also ships a read-only **web "memory" version** for
> reminiscing in the browser. An optional, tiny self-hosted service, **web-front**
> (Rust + Docker), adds a single admin login and keeps an encrypted copy of your *settings* —
> never your raw travel data.

![flutter](https://img.shields.io/badge/Flutter-3.32+-02569B?logo=flutter)
![platforms](https://img.shields.io/badge/platforms-Android%20%7C%20iOS%20%7C%20Linux%20%7C%20Web-success)
![backend](https://img.shields.io/badge/optional%20backend-Rust%20%2B%20Docker-orange?logo=rust)
![license](https://img.shields.io/badge/license-CC%20BY--NC--SA%204.0-lightgrey)

[中文 README](README.zh.md)

---

## Features

| Area | What you get |
|------|--------------|
| 🗺️ Maps | 高德 (default) / Google / OSM / your own Ovital instance × standard / satellite, switched from the top left of the map · GCJ-02 ↔ WGS-84 conversion · **offline-first base map** (cached tiles draw first and refresh in the background after 60 days; up to 100k tiles) · coarse tiles always lie underneath, so zooming out never shows an empty screen however slow the network is · reopens where you left off · opt-in rotation + compass · location dot grows a heading arrow when moving (>0.5 m/s) · **3D globe** (pinch past min zoom → textured day/night sphere with footprint heat-map) |
| 🌫️ Fog of war | Fog of World–compatible 64×64 bitmap tiles for storage / stats / sync · a walked road is a **one-cell line** in the data and a soft-edged corridor on screen, as wide as Fog of World draws it at every zoom · recorded here, re-imported from GPX, or round-tripped through Fog of World: **pixel-identical** · drawn as map tiles in a background isolate, so panning and pinching never re-rasterise · dark / light veil × normal / dense, or your own colour · five trail thickness steps · per-layer colour · GPS-dropout split |
| 👤 Profile & avatar | One sheet, opened from the map's profile card or the avatar on the menu page: avatar (256×256 / ≤30 KB), nickname (saved once, on 保存), level, peerId copy · avatar inlined into leaderboard entries + peer markers |
| 🏆 Leaderboard | **Decentralised and signed** · Ed25519 keypair per device · newest `statsAt` wins per peerId · TOFU on publicKey · area lit up and your share of the Earth · swapped automatically with the people in your group · optional server of your own ([API](docs/leaderboard-server-api.md)): opening the page syncs once and fetches only the top 100 and the avatars you don't have yet · always included in backups |
| 📍 Tracking | Android foreground service (`flutter_foreground_task`) — survives screen-off / Doze / process-kill and auto-resumes · 3 power modes: **High 1 s / 2 m · Balanced 10 s / 15 m · Saver 30 s / 40 m** · every fix is written to disk before it reaches the database, so a power cut loses nothing · a trip recorded by two devices counts once · **camera auto-follows while recording** (manual pan opts out; locate FAB re-arms) · GPS signal chip keyed to fix + accuracy, not staleness |
| 🚗 Car head units | Installs on Android head units (built for the 2024 Tank 400 Hi4-T, not yet tried in a real car) · starts recording when the car does and splits trips at ignition-off · layouts for wide landscape and split screen, sized for arm's length · uses satellite time, so a wrong head-unit clock does no harm · in-app updates · syncs with your phone, see the next row · [guide](docs/car.md) |
| 🔗 Device link | Phone ↔ car or phone ↔ phone: tracks, fog, journal, photos and settings (credentials included) go **straight from one device to the other**, encrypted, with no mobile data and no cloud · pair once with a 6-digit code, then they find each other and sync on their own · phone hotspot, car hotspot or the same Wi-Fi · exports both devices' logs as one zip, hands over a newer APK · **car**: reachable while it is only recording, with the app closed; start and stop its recording from the phone · **another phone**: open the page on both; if it is yours every setting syncs, if it is someone else's only servers, group, AI and map do, and footprints are merged only if you switch that on |
| 🗂️ Layers | Create, merge, hide, tag · per-layer colour and strength, uncoloured by default like Fog of World · import GPX / KML / KMZ / GeoJSON or light up roads from photos · export GPX / KML |
| 🧭 Footprint | Area lit up and share of the Earth · countries, provinces and cities you have been to, matched on the device by which boundary your fog falls into · visited cities light up as a whole on the map · distance, days out, longest trip, rhythm of the day, most visited places · yearly summary card |
| 🗓️ Timeline | Where you went each day, how long you stayed and how you got there · stays are detected automatically, unsure ones are asked about · places can be renamed, merged or removed |
| 🔥 Heat map | The more often you pass, the brighter it glows; tilt it and it becomes 3D ridges · all time / this year / last 30 days / custom dates · places scaled by days spent |
| ☁️ Sync & Backup (同步与备份) | Its own page under 更多: sync, nearby devices, Fog of World, the web console, import / export, and a folded 高级 · **one import button** that recognises a backup, a `Sync.zip`, loose tile files or GPX / KML / KMZ / GeoJSON, says what is inside and what will happen before touching anything · big archives are read piece by piece, so a 1 GB backup imports in about 200 MB of memory · everything included by default, modules can be unticked · **two-way cloud sync** (OneDrive / WebDAV): merge first, then upload only what changed; an interrupted run picks up where it stopped and an idle one costs a single request · adds, edits and deletes all propagate (row-level LWW, per-cell three-way fog merge, deletion records) · cross-device **layer remap by uuid** · secret fields stripped from exports |
| 🌫️ Fog of World interop | **Reads and writes Fog of World's own Sync folder** (OneDrive / WebDAV / a folder on this device): roads walked in either app show up in both, checked automatically when the app opens · only ever adds: never deletes on its side, and cells you erased here don't come back · manual import of `Sync.zip`, snapshots or loose tile files (optionally replacing a layer) · export as `Sync.zip` |
| 🖼️ Image host | Per-journal `public` / `private` level · GitHub direct (Contents API) + jsDelivr/Statically CDN · private repo read back with a token and cached on disk · photos shrunk to 2560 px and stripped of EXIF before upload · your own host (Lsky/兰空, EasyImage, Chevereto, Telegraph-Image), photo URL found in the reply automatically · upload queue that resumes after going offline · path hierarchy `self/yyyy/mm/continent/country/province/city/title-id/uuid.ext` |
| 🤖 AI | OpenAI-compatible (SiliconFlow / OpenAI / DeepSeek…) · companion that chats, looks at photos and takes voice calls · streaming trip planning you can stop, resume or leave running · 30-day plan history · route mini-map + energy estimates |
| 🎵 Songs | Search, play and favourite songs through one source, GD 音乐台 · listen together with your group |
| 🖋️ Journal | Quill rich text with inline images · one page to create, view and edit, with auto-saved drafts · import a batch of photos, one entry each, placed by EXIF or by where your track was at the time · full-text search · map pins, hidden one by one or all at once · full-screen gallery |
| 🌍 Place names | Looked up in layers: 0.01° grid cache → province / city boundaries on the device (China) → 高德 (if you have a key) → the system geocoder → bundled country boxes |
| 🎞️ Replay | One entry per recording (split on 10-minute gaps, at least 10 points) · a trip recorded into several layers or by several devices is listed once · play several together, or save them as one · standing still is skipped · 0.5–4× speed · teammates' trails and journal entries along the way · summary card and video export |
| 🛰️ Group | Two ways to connect: **same Wi-Fi or hotspot** (devices talk directly, no server) · **self-hosted relay** (`ej-backend`, works from anywhere) · live positions and trails · group + 1:1 chat that survives losing signal · push-to-talk · listen to the same song · **AES-256-GCM end-to-end** via PBKDF2-SHA256 (50k iters) · about 0.2 MB per person per hour |
| 🐞 Debug mode | Hidden — tap the version label on the About page 10× · log buffer (ring of 1000) with filter/share · how much fog each layer holds in the database · simulator panel in release builds |
| 💾 Portability | Everything in one SQLite + a `journal_media/` folder, every row with a UUID. Standard zip backups, GPX and KML. No vendor lock-in. |
| 🔒 Security | Credentials (PATs, tokens, WebDAV password, group passphrase) live in **flutter_secure_storage** → Android Keystore / iOS Keychain · both backup exports and cloud sync **strip secret fields** from the settings, and can carry them in a **separately encrypted member** (random salt + 600k PBKDF2 + AES-GCM) — a typed password for a backup, a set-once sync passphrase for unattended sync. Without it the credentials cannot be read · runtime HTTP guard refuses **cleartext to non-private hosts** (LAN HTTP still works) · no analytics, no remote logging, no telemetry, no third-party SDK ad/analytics call |
| 🌐 Web 回忆版 | Same codebase built for the browser as a **read-only** display/reminiscing app · drift `WasmDatabase` (IndexedDB) · import a backup zip → relive your map, fog, journal, globe · optional **login** via a self-hosted Rust+Docker service (`web-front`) that stores *only settings*, encrypted at rest (your data stays on your own WebDAV/OneDrive) · PWA-installable · debug-mode backdoor unlocks editing · [deploy guide](docs/web-display-deploy.md) |

---

## Features in depth

A few modules that don't fit in one table row:

### 🌫️ Fog engine & trail rendering
Fog is stored in **Fog of World's tile format** — a 512×512 global tile grid (zoom 9),
128×128 blocks per tile, each block a 64×64-bit bitmap (512 bytes, MSB-first), ≈9.55 m per
cell at the equator. A walked road is a **one-cell-wide line** in that grid, the same line
Fog of World draws when it imports a track; how thick it looks is decided only when drawing.

Two consecutive fixes are joined when they are at most 1900 m and 10 minutes apart and the
implied speed is plausible; fixes worse than 100 m accuracy are kept but never drawn. One
rule (`TrackLink`) serves recording, GPX / KML import and export, playback, the heat map and
teammates' trails, so no view invents a straight line another one doesn't have.

On screen the cells are straightened (each lit cell moves to the centroid of its lit
neighbours, twice) and stroked as anti-aliased discs: even edges, sharp street corners, no
pixel staircase at any zoom. The corridor is about 2 px wide on a province view, 22 px at
z16 and 44 px at z17 — measured from Fog of World's own screenshots and shared by every
view through `TrailWidth`. The picture depends on nothing but the cells, so the same trip
looks **pixel-identical** whether it was recorded here, re-imported from its GPX or sent
through Fog of World and back.

The fog is cut into the same tiles as the base map. A background isolate holds the bitmaps
and paints the tiles; the UI thread only pastes them. A new fix repaints just the tiles its
cells touch, a zoom change keeps showing the old tiles until the new ones are ready, and
anything not painted yet is covered with plain fog, so unexplored map never flashes through.

### 📍 Recording reliability
- **Disk first, database second.** A background isolate appends every fix to
  `pending_track.jsonl` before telling the UI. Screen-off, Doze or a killed UI lose nothing; on
  resume, cold start or the next recording the buffer is drained into the database.
- **Two paths, one result.** Fixes received live and fixes drained later go through the same
  judge (`Trail`: is it noise, does it join the previous point), and whatever the database has
  already decided stands. Recording with the app open or closed gives the same points and the
  same fog, cell for cell, and draining a batch twice adds nothing.
- **Auto-resume.** If the process was killed or the phone rebooted while recording, a cold
  start re-attaches the service and catches up.
- **Stopping is a break.** Starting again begins a new segment, even seconds later; the gap is
  never bridged by a straight line.
- **Noise.** Points at an impossible speed are kept but marked, neither drawn nor counted. If
  the real road disagrees with an earlier fix, two or three points are enough to switch sides,
  so one stray first fix cannot discard everything after it.
- **A trip counts once.** Recorded by phone and car together, or into two layers, it is one
  trip for distance, visits, the replay list and the heat map. The map still draws both.
- **Camera follow.** The camera centres on you while recording; a manual pan/rotate/zoom pauses
  it, and the locate button — or a fresh recording — re-arms it.
- **Signal chip.** It reflects only whether a fix exists and its accuracy, never how long since
  the last update.

### 🏆 Leaderboard trust model
Fully decentralised: each device holds an **Ed25519** keypair and signs every entry over
canonical JSON. Merges are **last-writer-wins** by `statsAt`, with **trust-on-first-use** per
peerId (a rotated key for the same id is rejected). It is the time that counts, not the size:
after a recount a smaller score still replaces the bigger old one. Entries travel two ways:
swapped with the people in your group, or through an optional server of your own
([API](docs/leaderboard-server-api.md)). Every copy is verified again on your phone.

### 🛰️ Travelling as a group
Two interchangeable ways to connect, one binary protocol on top. **Same Wi-Fi**: devices find
each other with a UDP broadcast (port 47829) and connect directly over TCP (47830 onwards); if
the router blocks broadcasts, add a teammate's address by hand. **Relay**: one outbound
WebSocket to your own `ej-backend`, so phone data, a car head unit or a home without a public
IP all work. Everything can be sealed with **AES-256-GCM**, with a key derived from the group
passphrase via PBKDF2-SHA256 (50 000 iterations); the relay only sees ciphertext.

Positions, profile and the current song are "latest wins"; chat and voice are delivered in
order, exactly once, and wait for you while you have no signal. Push-to-talk records a clip
(16 kHz AAC, up to 60 s) and sends it when you let go. The protocol and the weak-network
measurements (20 % loss each way, 300 ms round trip) are in
[backends/README.md](backends/README.md).

### ☁️ Sync & backup / Fog of World interop
「导出备份」 packs everything into one **chunked zip**: 15 modules (journal, layers, fog tiles,
favourite songs, track points, visits, merged trips, chat, AI plans, settings, image-host
records, looked-up place names, visited regions, leaderboard and deletion records — the last two
always included), plus the journal photos that never reached an image host. **Fog ships
as native Fog of World tile files** (`fow/<layerUuid>/<obfuscatedName>` — extract a backup
and drop them straight into a FoW Sync folder); tracks split per week, chat per peer.
Settings merge item by item, whichever device changed one last wins, and a freshly installed
device never pushes its factory defaults over yours. Import is a **compared, incremental
merge**: new rows insert; editable rows (journal, layers) merge by per-row
**last-writer-wins on `updatedAt`**, so edits genuinely propagate and an older cloud copy
never clobbers a newer local one; immutable rows (track points, chat) dedup by UUID; and
every row is **remapped to the uuid-matched layer** (autoincrement layer ids differ across
devices). Exports strip every secret field; give the export a password and they travel in a
separately encrypted member instead. **Either way the archive holds everywhere you have been, so
don't pass it around.**

**Two-way cloud sync** (OneDrive or any WebDAV server, via one `SyncStorage` interface)
splits those entries into small files: **fog travels as native FoW tile files, 1:1**
(`fow/<layerUuid>/`, never zipped) with erase records in `fogindex.zip`; tracks per week, chat
per peer, and one zip per remaining module. `.ej_index.json` holds a content fingerprint per
file, so an idle sync costs one request. Three rules:

- **Merge before upload.** Whatever changed in the cloud is merged locally first, then the
  result goes up with a conditional write; if another device got there first, it re-reads and
  re-merges instead of overwriting.
- **No deletion without evidence.** A cloud file is removed only if this device had merged it
  and its content was later deleted here. A fresh install, a partial module selection, a wiped
  device or a half-finished run never shrinks the cloud. A lost index is rebuilt from the files.
- **Resumable.** Progress is recorded per file. Four parallel transfers, timeouts scaled by
  size, backoff on drops and throttling, chunked uploads for large files.

**Deletes and erases propagate too**: every local deletion (erased track points, removed
journals / layers / favorites) records a tombstone that rides along in exports; imports apply
tombstones first and skip those uuids while merging. Fog is **merged cell by cell, three-way**:
walked cells are always united, and a cell missing on one side is only removed when an erase
record (`fog_erases`) says so — anything unexplained is put back. When the order can't be told
(one device erasing while another walks the same spot), a cell lights up again rather than a
walked road being lost.

**Fog of World** interop reads and writes the `Sync` folder Fog of World keeps in your cloud
drive (OneDrive / WebDAV / a folder on this device). Each tile remembers the cells both sides
have seen: new ones from Fog of World land in a layer of your choice, new ones from here go
over, and anything seen before is left alone. Unchanged tiles cost nothing; damaged files are
skipped and never rewritten. Setup is in
[docs/onedrive_setup.md](docs/onedrive_setup.md#与世界迷雾互通可选). Manual import (multi-select, reaches
**OneDrive** and other providers through the system picker) and export as `Sync.zip` are still
there, and the fog in backup archives is the same native tile set.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│  UI · 20+ screens · go_router · Material 3                  │
├─────────────────────────────────────────────────────────────┤
│  State management: Riverpod 2                               │
├──────────┬─────────────┬─────────────┬──────────────────────┤
│ Location │  Database   │    Group    │   External APIs      │
│ • bg svc │  • Drift    │  • LAN      │  • OpenAI-compat AI  │
│ • EXIF   │  • (Wasm    │  • Relay    │  • GD music API      │
│          │     on web) │  • AES-GCM  │  • Map tile servers  │
├──────────┴─────────────┴─────────────┴──────────────────────┤
│  Fog engine (custom): 64×64 bitmap tiles, RLE-friendly      │
├─────────────────────────────────────────────────────────────┤
│  SyncStorage (transport-agnostic): WebDAV · OneDrive         │
├─────────────────────────────────────────────────────────────┤
│  Persistence boundary: SQLite + files → backup .zip         │
└─────────────────────────────────────────────────────────────┘
        web build (read-only) ┄┄┄ optional ┄┄┄┐
┌─────────────────────────────────────────────────────────────┐
│  NAS backend (Rust + Docker, self-hosted, tiny)             │
│  • argon2 single-admin login  • stores ONLY an encrypted   │
│    config blob — never your travel data                    │
│  • SSRF-guarded WebDAV proxy   (never sees your raw data)    │
└─────────────────────────────────────────────────────────────┘
```

**Backendless by default.** On mobile/desktop the only "server" you talk to is the WebDAV
provider of your choice (Nextcloud, AList, Seafile, 坚果云, infinicloud, your own dav.sh, …).
The **NAS backend is optional** and exists only so the web version can sign you in and remember
*your settings* (sync URLs, keys), encrypted at rest — your actual travel data never lives on
it. See the [Web memory version](#web-memory-version-web-回忆版) below.

---

## Web memory version (web 回忆版)

The browser build is a **read-only "memory" face** of the same app — for reliving trips on a
big screen, not recording them. The Android phone stays the recording battlefield; the web is
import → display.

- **What works on web:** map · fog-of-war · heat map · 3D globe · journal · footprint ·
  timeline · replay. Recording, the Android foreground service, and group features are no-ops in
  the browser.
- **Storage:** drift runs on `WasmDatabase` (IndexedDB) — bundled `sqlite3.wasm` + `drift_worker.js`.
- **Getting data in:** import a backup `.zip` (same schema as mobile), or log in and let the
  app pull from your own sync target.
- **Read-only by design:** editing tools are hidden; turning on **debug mode** is the backdoor
  that re-enables them.
- **PWA:** installable to the home screen / desktop.

### Optional NAS backend (Rust + Docker)

Login is served by a tiny self-hosted service in [`web-front/`](web-front/)
(plain threads + argon2 + chacha20poly1305 + ureq — no async runtime, no database). Its job is to
remember your *settings* — sync URLs, provider keys — **encrypted at rest**, and to serve the web
build plus an operator console:

- **One admin account, no signup.** Argon2id verifies the password; the session is a table in
  the server's memory (a restart invalidates every session), not a JWT.
- The phone pushes up the subset of settings needed to reach *your own* cloud. The server keeps
  that **encrypted at rest** (ChaCha20-Poly1305, key derived from the admin password) and hands
  it to the web client after login. It **never stores your raw travel data** — that stays on your
  WebDAV/OneDrive.
- **The server can decrypt that config.** This is a deliberate change from the project's earlier
  zero-knowledge design: the confidentiality boundary is now the admin password, and what it buys
  is a page that needs nothing else to open; after login the browser is handed the settings.
  Forgetting the admin password means the stored config is unrecoverable — push a fresh one from
  the phone.
- It also serves the Flutter web build, an operator console at `/admin`, and a **read-only,
  SSRF-guarded WebDAV proxy** so the browser can reach a WebDAV host that lacks CORS. Write verbs
  are refused outright: one XSS must not be able to wipe your cloud backup. The proxy stays off
  until the default password is changed; otherwise anyone who can reach the port could read your
  cloud drive.
- A damaged credentials file stops the service from starting instead of quietly bringing the
  default password back. Repair or delete the file, then start it again.

```bash
cd web-front
docker compose up -d          # listens on :48080 — no required env vars
```

The default password is `admin`/`admin` and **must be changed immediately**; the console shows a
banner with an inline change-password form until it is.

### Deploying the web build

`scripts/build-site.sh` assembles one static site — promo landing at `/`, the Flutter app at
`/app/` — into `./dist`. The `site` job in
[`.github/workflows/build.yml`](.github/workflows/build.yml) builds it and publishes the output
to a `web-build` branch, which Vercel / Cloudflare Pages deploy directly (no Flutter SDK needed
on the host). That workflow is **manual only** — Actions → 构建与发布 → Run workflow — so a push
never silently redeploys the public site.

📖 **Full deploy & test walkthrough:** [docs/web-display-deploy.md](docs/web-display-deploy.md)

---

## Quick Start (5 minutes)

### Prerequisites

| Tool | Min version | Install |
|------|-------------|---------|
| Flutter SDK | 3.32 stable | https://docs.flutter.dev/get-started/install |
| Dart | 3.5 | (bundled with Flutter) |
| Android SDK (cmdline-tools only) | 35 | https://developer.android.com/tools |
| Xcode | 15 | App Store (iOS only) |
| Ubuntu/Linux build deps | — | `sudo apt install xz-utils clang libgtk-3-dev ninja-build cmake` |

You **do not** need Android Studio; `cmdline-tools` is enough.

### 1. Get the source

```bash
git clone <your-fork-url> explore_journal
cd explore_journal
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter doctor   # everything should be ✓ except possibly "Android Studio (not installed)"
```

### 2. Run on a device

```bash
# Connect Android phone via USB, USB debugging on:
flutter devices                       # confirms phone shows up
flutter run                           # hot-reload mode

# Or build an APK and sideload:
flutter build apk --debug
adb install build/app/outputs/flutter-apk/app-debug.apk
```

iOS (Mac only):

```bash
cd ios && pod install && cd ..
open ios/Runner.xcworkspace            # set signing team, then ⌘R
```

Web (read-only memory version — see [Web memory version](#web-memory-version-web-回忆版)):

```bash
# Plain app build (served at site root):
flutter build web --release --no-web-resources-cdn
node web-front/scripts/pack-web.mjs build/web /tmp/web   # smaller, no third-party hosts
cd /tmp/web && python3 -m http.server 8000

# Or the integrated site (promo landing at /, app at /app/) → ./dist :
bash scripts/build-site.sh
cd dist && python3 -m http.server 8080   # open the ROOT path, not /app/
```

Linux desktop:

```bash
flutter build linux --release
./build/linux/x64/release/bundle/explore_journal
```

### 3. First-run setup

All of it is optional; recording and the map work without any of it.

1. **同步与备份** (under 更多) — sign in to OneDrive, or pick WebDAV and fill in URL + user + password
   (「测试连接」 says whether it works), then 「立即同步」.
2. **AI 服务** (更多 → 设置) — paste your SiliconFlow / OpenAI API key & pick a model.
3. **记录模式** (更多 → 设置) — High / Balanced / Saver. Saver is fine for daily commutes.
4. **组队** (Group, in the bottom bar) — pick a 群组 ID and a 群组口令 with your friends, and everyone enters the same two; everything you send is encrypted with a key derived from the passphrase.
5. **Map source** — 高德 by default. Tap its name at the top left of the map to switch to Google, OSM or your own Ovital.

Then go to **地图** → tap **开始记录** → walk around → fog lights up.

---

## Build artefacts

| Target | Command | Output |
|--------|---------|--------|
| Android debug APK | `flutter build apk --debug` | `build/app/outputs/flutter-apk/app-debug.apk` (~120 MB) |
| Android release APK | `flutter build apk --release` | `app-release.apk` (~45 MB); add `--target-platform android-arm64` for ~20 MB |
| Android AAB (Play Store) | `flutter build appbundle --release` | `build/app/outputs/bundle/release/app-release.aab` |
| iOS IPA | `flutter build ipa --release` | `build/ios/ipa/explore_journal.ipa` |
| Linux | `flutter build linux --release` | `build/linux/x64/release/bundle/` |
| Web | `flutter build web --release --no-web-resources-cdn` | `build/web/`, then `web-front/scripts/pack-web.mjs` |

### Android signing

For your own phone there is nothing to set up: the repository carries a public key
(`android/keystore/explore-release.jks`), so every build from every machine is signed the same
way and installs over the previous one with the data intact.

To publish, or to use a key of your own, create one:

```bash
keytool -genkey -v -keystore ~/upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

and add `android/key.properties` (git-ignored). The build picks it up by itself:

```
storeFile=/absolute/path/to/upload.jks
storePassword=...
keyAlias=upload
keyPassword=...
```

A build signed with a new key will not install over one signed with the old key. Uninstalling
first **wipes everything recorded on that device**, so sync or export a backup before you do.

---

## Permissions

The app requests **only what's needed**:

| Permission | Why |
|------------|-----|
| `ACCESS_FINE_LOCATION` / `ACCESS_BACKGROUND_LOCATION` | Fog of war + journal GPS |
| `FOREGROUND_SERVICE_LOCATION` | Keeps GPS alive when screen is off |
| `POST_NOTIFICATIONS` | Persistent "正在记录" notification |
| `READ_MEDIA_IMAGES` / `READ_MEDIA_VISUAL_USER_SELECTED` / `ACCESS_MEDIA_LOCATION` | Picking photos (just a few of them if you like, on Android 14+) and reading where they were taken |
| `RECORD_AUDIO` | Calls with the AI companion, push-to-talk in a group |
| `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` / `RECEIVE_BOOT_COMPLETED` / `WAKE_LOCK` | Recording survives a locked screen and a reboot, and starts with the car on a head unit |
| `ACCESS_WIFI_STATE` / `CHANGE_WIFI_MULTICAST_STATE` | Finding teammates, the car or another phone on the same Wi-Fi |
| `REQUEST_INSTALL_PACKAGES` | In-app updates, used only when you tap install. Remove it for Google Play, see [docs/publishing.md](docs/publishing.md#三google-play) |
| `INTERNET` | Map tiles, AI / Music APIs, WebDAV |
| iOS `NSLocalNetworkUsageDescription` | Connecting to teammates on the same Wi-Fi |

Taking a photo opens the system camera, so no camera permission is needed.

---

## Data layout

```
<app support>/explore_journal.sqlite   # primary DB (Drift)
<app support>/pending_track.jsonl      # fixes not yet in the database
<app support>/recorder_log.txt         # recorder event log, no positions
<app documents>/journal_media/*        # journal photos
<app documents>/admin_regions/*        # boundaries of the regions you have been to
<app documents>/group_voice/*          # voice clips from your group
<app cache>/explore_map_tiles/*        # base-map cache, re-downloaded if deleted
Android Keystore / iOS Keychain        # all credentials (PATs, passwords, API keys)
```

Exported GPX / KML files, backups and videos are written to a temporary directory first; you
choose where to save or share them.

All of the above except the base-map cache and the Keystore is inside the auto-backup scope (`backup_rules.xml`), so
data survives in-place upgrades ("覆盖安装") and device transfers. Credentials cannot be moved by
the OS. Two ways to bring them over:

- **The old phone is at hand:** put both on the same Wi-Fi and open 「更多 → 同步与备份 → 和车机或手机同步」
  on both. On the new phone tap the old one, type the 6 digits it shows, choose 「也是我的」 and tap
  「现在同步」. Settings arrive with their credentials; switch footprints on as well if you want them.
- **It is gone:** sign in to your cloud again on the new phone, fill in 「密码口令」 and tap 「立即同步」,
  and the rest come back from the encrypted copy.

WebDAV mirror:

```
/explore_journal/Sync/                    # cloud sync
/explore_journal/explore_journal_backup_<date>.zip   # full backups left by older versions;
                                          # 同步与备份 → 高级 can still restore them
```

---

## Music API

Search and playback go through GD 音乐台, `https://music-api.gdstudio.xyz/api.php`, with two requests:

- search: `types=search&source=netease&name=...`
- stream address: `types=url&source=...&id=...&br=320`

The address is a constant in `musicServiceProvider` (`lib/app/providers.dart`). Any endpoint
speaking the same protocol works, so point it at your own when you build the app.

---

## ZeroTier setup (optional)

If you'd rather not run a server, a virtual LAN lets the "same Wi-Fi" mode work from anywhere:

1. Sign up at https://my.zerotier.com and create a network (you get a free tier).
2. Install ZeroTier on every device and join the same network ID; authorize them in the
   ZeroTier dashboard.
3. In the app, open **组队** and pick **同一个 Wi-Fi**. Everyone enters the same 群组 ID and
   群组口令, then taps 连接.
4. Teammates usually show up within seconds. If one doesn't, add their ZeroTier address by hand
   at the bottom of the page.

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `Some Android licenses not accepted` | `flutter doctor --android-licenses`, answer `y` |
| The map won't load, or is blank abroad | Switch the source at the top left of the map: 高德 inside China, Google or OSM elsewhere (高德 has no close-up map outside China) |
| 404 when signing in to the web console | The two server addresses are swapped. 「网页版地址」 takes the one that shows your footprint in a browser (`ej-front`); 组队 and the leaderboard take the other (`ej-backend`), which answers 404 in a browser |
| Trail stops when the screen is locked | Open 设置 → 权限与后台 and grant whatever isn't ticked, above all 始终允许 location and the battery exemption |
| Notification says 轨迹没有在记了 | Fix what it names: no location permission, location switched off in the system, or only an approximate location |
| WebDAV "530" or InRelease errors | Verify URL ends with the WebDAV root (e.g. `https://dav.jianguoyun.com/dav/`) |
| `Could not find package _macros` during `pub get` | Remove `custom_lint` / `riverpod_lint` if you added them back |
| iOS build fails on `pod install` | `cd ios && pod repo update && pod install` |
| Web build hangs on `tree-shake-icons` | Add `--no-tree-shake-icons` flag |

---

## Project structure

```
lib/
├── main.dart                    Entry + go_router
├── app/
│   ├── providers.dart              Riverpod global services
│   ├── recording_controller.dart   Recording pipeline
│   ├── device_controller.dart      Per-device settings (UI size, auto-record)
│   └── startup_maintenance.dart    Database housekeeping at startup
├── core/prefs.dart                 AppSettings + SharedPreferences
├── models/models.dart              DTOs
├── data/db/
│   ├── database.dart               Drift schema + helpers
│   └── database.g.dart             GENERATED
├── services/
│   ├── ai/            Companion, voice calls, trip planning (OpenAI-compatible)
│   ├── backup/        Chunked-zip export / import, encrypted credentials
│   ├── debug/         App log and error log
│   ├── device/        Head-unit detection, device info, in-app updates, borrowing audio focus
│   ├── export/        Track files and photos in, GPX / KML out
│   ├── fog/           Fog bitmaps + Fog of World interop
│   ├── geo/           Datum conversion, layered geocoding, region boundaries
│   ├── group/         Same-Wi-Fi and relay links · chat · push-to-talk · shared song
│   ├── heat/          Heat-map data, tiles and 3D ridges
│   ├── imghost/       GitHub / custom host + upload queue
│   ├── leaderboard/   Ed25519-signed, LWW-merged standings
│   ├── link/          Phone ↔ car, phone ↔ phone: finding, pairing, encryption, sync, logs
│   ├── location/      Foreground service, on-disk buffer, noise and joining rules
│   ├── map/           Tile sources, download queue and disk cache, coarse backdrop, fog tiles (painted in an isolate)
│   ├── media/         Journal photos: storing, shrinking, EXIF, drafts
│   ├── music/         GD 音乐台: search and playback
│   ├── playback/      Replay data, merged trips, video export
│   ├── security/      Secure storage + cleartext-HTTP guard
│   ├── stats/         Distance, area, recorded spans, counting a trip once, summary card
│   ├── storage/       What takes up space, and clearing it
│   ├── sync/          Cloud sync: OneDrive · WebDAV · local folder
│   ├── vault/         Web login + pushing settings to your own server
│   ├── visits/        Detecting stays and naming places
│   └── webdav/        WebDAV client
└── ui/                One folder per feature; common/ holds the shared theme,
                       layout rules and small widgets

web-front/          Optional Rust + Docker service (admin login + encrypted config
                    + console + static hosting + read-only WebDAV proxy)
backends/           Optional Node service (leaderboard + group relay)
```

Organised so a single feature lives in one folder.

---

## Roadmap

- [x] Map-tile fog-of-war engine
- [x] Layers, tags, colors, merge, edit
- [x] Two-way sync over OneDrive / WebDAV, single-file backups
- [x] AI trip planning + a companion that sees photos and takes calls
- [x] Live group sharing with end-to-end encryption
- [x] EXIF GPS auto-tagging
- [x] GPX / KML import and export
- [x] Two-way incremental sync with Fog of World
- [x] Android head units: auto-record, in-app updates
- [x] Direct phone ↔ car and phone ↔ phone link: two-way sync of tracks, photos and settings, logs exported together
- [x] Web target: `WasmDatabase` + bundled `sqlite3.wasm` + `drift_worker.js`
- [x] 3D globe overview with footprint heat-map
- [x] Decentralised, signed leaderboard (group / optional server)
- [x] GitHub / custom image host + private-image loader
- [x] Group over the same Wi-Fi or a self-hosted relay, built for lossy mobile networks
- [x] Offline map-tile cache
- [x] Quill inline image embed
- [x] Read-only web "memory" version (import → display, PWA)
- [x] Encrypted config store + optional Rust/Docker `web-front` (console / export / read-only WebDAV proxy)
- [x] CI: manual run → build web → `web-build` branch → Vercel / Cloudflare Pages
- [x] Mobile-side "push settings to NAS" UI (同步与备份 → 网页版服务器)
- [ ] Apple Watch / Wear OS companion
- [ ] Real-time peer cursors on shared map

---

## Going to production

Shipping a build to friends, putting it on a store, or running it under your own brand?
Everything under `docs/` — that's the whole list, there is no fourth place to look:

- **[docs/self-host.md](docs/self-host.md)** — the `ej-backend` service (community leaderboard +
  group relay, port 48081): Docker deploy from the GHCR image or from source, exposing it via
  open port / frpc / Cloudflare Tunnel, per-module switches, where the data lives — plus the
  client side of all three integrations (leaderboard sync, group relay, pushing config to
  `web-front`).
- **[docs/web-display-deploy.md](docs/web-display-deploy.md)** — deploying & testing the web
  memory version: the `web-front` service (port 48080) on a NAS, the GitHub Actions →
  `web-build` → Vercel/Cloudflare flow for the marketing site, reverse proxies, secure-context
  limits on a LAN, and a full troubleshooting section.
- **[docs/security-data-safety.md](docs/security-data-safety.md)** (Chinese) — where data lives,
  when it leaves the device and to whom, how backups and cloud sync protect passwords, and the
  privacy-policy clauses you'll want to copy when you publish.
- **[docs/publishing.md](docs/publishing.md)** (Chinese) — step-by-step for Google Play, Chinese Android
  stores (Xiaomi / OPPO / vivo / Huawei / 应用宝), Apple App Store + TestFlight, plus signing,
  version numbers, permission declarations and review rejections.
- **[docs/leaderboard-server-api.md](docs/leaderboard-server-api.md)** — the REST contract, if you
  want to write your own leaderboard server instead of running `ej-backend`.
- **[docs/onedrive_setup.md](docs/onedrive_setup.md)** — the Azure app registration (auth-code +
  PKCE, SPA redirect URIs) behind OneDrive sync, the cloud file layout, and Fog of World interop.
- **[docs/car.md](docs/car.md)** — running it on a car head unit (Tank 400 Hi4-T 2024): how to
  sideload, first-run setup, known limits, and what to send back when something is off.
- **[docs/PRODUCT.md](docs/PRODUCT.md)** / **[docs/DESIGN.md](docs/DESIGN.md)** — product and
  visual context (register, users, brand personality, the current theme's real values). The
  design skill reads these; keep the filenames.

Component-level notes live next to the code they describe: [web-front/README.md](web-front/README.md)
(endpoints, config keys, threat model) and [backends/README.md](backends/README.md) (module API).

---

## License

[**CC BY-NC-SA 4.0**](https://creativecommons.org/licenses/by-nc-sa/4.0/) — see `LICENSE`.

You may use, modify, and share this code **for non-commercial purposes only**, and any derivative work must be released under the same license (share-alike). Commercial use requires separate permission from the author.

---

## Acknowledgements

- [flutter_map](https://docs.fleaflet.dev/) — base map widget
- [Drift](https://drift.simonbinder.eu/) — SQLite ORM + reactive queries
- [flutter_foreground_task](https://pub.dev/packages/flutter_foreground_task) — Android persistent location
- [flutter_quill](https://pub.dev/packages/flutter_quill) — rich text editor
- [cryptography](https://pub.dev/packages/cryptography) — pure-Dart AES-GCM
- [GD 音乐台](https://music.gdstudio.xyz) — public music API
- Fog of World (com.ollix.fogofworld) — original inspiration
