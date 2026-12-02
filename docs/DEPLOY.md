# Deploying Itqan

One server, Docker Compose, automatic HTTPS. Good for a staging environment and for a first pilot; see
[What this does not cover](#what-this-does-not-cover) before relying on it for more.

```
 internet ──443──▶ Caddy ──▶ web   (Next.js, app.example.org)
                      └────▶ api   (Fastify,  api.example.org) ──▶ Postgres
                                                              └──▶ recordings on a private volume
```

Only Caddy listens on the internet. Postgres is not published at all, and recordings are never served directly: only the API can read them.

## Before you start

| You need | Why |
|---|---|
| A Linux server (2 vCPU, 4 GB RAM, 30 GB disk is plenty for a pilot) with Docker and the Compose plugin | runs everything |
| **Two DNS names** pointing at the server's address, e.g. `app.example.org` and `api.example.org` | HTTPS certificates are issued per name. Ports 80 and 443 must be open. |
| **HTTPS** (Caddy does it) | browsers allow the microphone and the offline mode only on HTTPS |
| A **SendGrid** API key | staff sign in by an emailed link. Without it the API refuses to send links, so no teacher or admin can sign in. |
| **360dialog (WhatsApp)** credentials and the **approved** message templates (`itqan_otp`, `itqan_absence_alert`, and `itqan_live_reminder` if you use scheduled live lessons) | students sign in with a code sent on WhatsApp, and guardians get absence alerts. Template approval by WhatsApp can take days: start early. |

Decide **where the server is**. Student data (names, phone numbers, recordings) is stored on it; choose a region that
satisfies your data-protection obligations (Egypt's PDPL, and your institution's own rules).

## Deploying from GitHub (no commands on the server)

The **Deploy** workflow (`.github/workflows/deploy.yml`) copies the current `main` to the server over SSH, writes `.env`,
builds, starts, loads the Quran text and checks the result. It is started by hand and is safe to run again; each run backs
up the database first (`/opt/itqan/backups`, last 7 kept).

1. **DNS:** point the website name, the API name and (for live lessons) a third name at the server, e.g. `etqanhub.org`,
   `api.etqanhub.org`, `live.etqanhub.org`.
2. **SSH key:** on your computer run `ssh-keygen -t ed25519 -f itqan_deploy -N ""`. Add the contents of `itqan_deploy.pub` to
   the server (your provider's "SSH keys" page, or `~/.ssh/authorized_keys`).
3. **Repository secrets** (GitHub: Settings > Secrets and variables > Actions > New repository secret):

   | Secret | Value |
   |---|---|
   | `VPS_HOST` | the server's IP address |
   | `VPS_SSH_KEY` | the whole contents of the private file `itqan_deploy` |
   | `ACME_EMAIL` | an address you read (HTTPS certificate notices) |
   | `SUPPORT_EMAIL` | the mailbox shown on the public pages |
   | `SENDGRID_API_KEY` | staff sign-in emails |
   | `WHATSAPP_API_URL`, `WHATSAPP_API_KEY`, `WHATSAPP_TEMPLATE_NAMESPACE` | student sign-in codes |
   | `VPS_USER` | only if the login is not `root` |

   The database password, the JWT secret and the media-server secret are generated on the server the first time and never
   leave it.
4. **Run it:** Actions > Deploy > Run workflow. On the first run fill in the admin's email and name (and optionally a teacher
   and a halaqa) to create the institution; the halaqa's join code is printed in the run's log. Leave those empty on later runs.
5. Open the firewall for 80, 443 (tcp and udp), and for live lessons 7881/tcp and 7882/udp, in your provider's dashboard.

**A server that already runs other sites.** If a Caddy container named `caddy-proxy` is running (one proxy shared by several
sites, holding ports 80 and 443), the deploy does not start Itqan's own Caddy. The web app, the API and the media server
join that proxy's Docker network as `itqan-web`, `itqan-api` and `itqan-livekit`, and Itqan's three sites are written into
the proxy's Caddyfile between `# >>> itqan` and `# <<< itqan`. The file is copied first, the new one is validated before the
proxy reloads, and the copy is put back if it is rejected; a name that some other block already serves stops the deploy
with nothing changed. A different container name: set `SHARED_PROXY_CONTAINER` on the server.

The manual steps below do the same thing by hand.

## First deployment

```bash
git clone https://github.com/waleedhewalla/Etqan.git && cd Etqan
cp .env.production.example .env
chmod 600 .env
```

1. **Fill in `.env`.** The file explains each value. Generate secrets with `openssl rand -hex 16` (database password)
   and `openssl rand -base64 36` (JWT secret). If a required value is missing, the next step stops and tells you which.
2. **Start it** (the first build takes several minutes):
   ```bash
   docker compose -f compose.prod.yml up -d --build
   docker compose -f compose.prod.yml ps        # everything "running"/"healthy"; migrate "exited (0)"
   ```
   Caddy fetches the certificates on first start. If it can't, check that both names resolve to this server and that
   ports 80/443 are open (`docker compose -f compose.prod.yml logs caddy`).
3. **Load the Quran text** (needs internet; the file is CC BY-SA 4.0: see the credits page and your licence decision):
   ```bash
   docker compose -f compose.prod.yml run --rm api node dist/quran-seed.mjs
   ```
4. **Create the first institution, its admin, a teacher and a halaqa** (production has no demo data):
   ```bash
   docker compose -f compose.prod.yml run --rm api node dist/bootstrap.mjs \
     --slug azhar-pilot --name "كلية الأزهر للبنات" --plan madrasa_pro \
     --admin-email admin@example.org --admin-name "د. فلانة" \
     --teacher-email teacher@example.org --teacher-name "أ. فلانة" \
     --halaqa "حلقة سورة البقرة"
   ```
   It prints the halaqa's **join code**, which students use to sign up. Safe to run again. `--plan` matters: AI checking is only
   included in `madrasa_pro` and `enterprise`.
5. **Check it works**, from your own computer:
   - `https://api.example.org/v1/health` shows `{"status":"ok"…}`
   - open `https://app.example.org/auth/login/faculty`, enter the admin's email, and use the link that arrives. You land on the admin console.
   - on a phone, sign up as a student with the join code (a WhatsApp code arrives).

## Audio storage

Recordings are private files on a Docker volume (`audio_data`) attached to the API. Nothing else to run, and browsers never reach
the files: the API checks who may listen and streams the audio itself. They are short-lived by design (24 hours after a teacher
reviews them, 30 days if nobody does), so the volume stays small.

The trade-off: files on one server's disk mean **one API server**. To run the API on several machines, or to keep recordings off this
server, use a managed S3-compatible service (AWS S3, Wasabi, Cloudflare R2, a provider in your region): set `STORAGE_DRIVER=s3`,
`MINIO_ENDPOINT`, `MINIO_REGION`, `MINIO_BUCKET` and the key pair in `.env`. The S3 driver has only been tested against a local S3
emulator, not against those services: try a recording end to end before relying on it.

(An earlier version of this stack ran MinIO. MinIO no longer publishes images and no longer maintains its community edition, so it
was removed rather than pinned to an image that cannot be pulled.)

## Live lessons (optional)

Live lessons need a media server (LiveKit) beside the app. Audio and video go between browsers and that server,
never through the API, and nothing leaves your server. Without it everything else works and the teacher's
«الدرس المباشر» tab says live lessons are not set up.

1. Point a **third DNS name** at the server, e.g. `live.example.org`.
2. In `.env` set `LIVE_DOMAIN`, `LIVEKIT_API_KEY` (any name, e.g. `itqan`) and `LIVEKIT_API_SECRET` (`openssl rand -hex 32`).
3. Open **7881/tcp** and **7882/udp** in the firewall, in addition to 80 and 443. Media uses UDP where it can and
   falls back to TCP on 7881.
4. Start the stack with both files, now and on every later command:

   ```bash
   docker compose -f compose.prod.yml -f compose.live.yml up -d
   ```

What to know:

- Teachers should hold lessons from a laptop: phone browsers cannot share the screen.
- Size the server for it: a lesson with one teacher sharing her screen to 30 listeners needs roughly 30–60 Mbit/s
  of upload from the server while it runs. Measure a real lesson before relying on this figure.
- **A student who cannot connect.** Signalling goes through Caddy on 443, so a student's page opens even when her network
  blocks the live media (UDP, and TCP to 7881). She then sees «تعذّر الاتصال ببثّ الدرس» with advice to try another network
  (mobile data), and the attempt is written to the audit log as «تعذّر دخول درس مباشر (مشكلة اتصال)» with the browser's reason.
  Count those entries in the admin console's audit tab during the pilot: a few are normal; many from the same network
  mean the relay below is worth setting up. Nothing is configured by default.
- **TURN relay (only if the audit log shows it is needed).** LiveKit has one built in; it carries the media over TLS so it
  passes networks that only allow HTTPS. What we found when trying it:
  - LiveKit tells browsers to use `turns:<domain>:443`, so the relay must be reachable on **port 443 of its own DNS name**.
    Caddy already holds 443 on this machine's address, so the relay needs a second public IP (bind it there: add
    `ports: ["<second-ip>:443:443/tcp"]` to the `livekit` service and set `tls_port: 443`), or an SNI-routing proxy in front
    of 443. It also needs a certificate for that name (`cert_file`, `key_file`); LiveKit reads it at start, so restart it after a renewal.
  - Use TLS only:
    ```yaml
    turn:
      enabled: true
      domain: turn.example.com
      tls_port: 443
      cert_file: /certs/turn.crt
      key_file: /certs/turn.key
    ```
    **Do not set `udp_port` under `turn` on LiveKit v1.10.0**: it advertises a malformed address (`turn:{IP }:3478`) and
    browsers then cannot join at all (seen in Chromium). UDP relaying would not help the networks that block UDP anyway.
  - Tested here with LiveKit v1.10.0: it starts with TLS-only TURN, advertises one valid `turns:` address, and lessons keep
    working. The relayed media path itself was **not** verified (it needs a real certificate and DNS name, and a network that
    blocks UDP); try it from such a network before relying on it.
- **Server-side recording** (LiveKit Egress, so a lesson is recorded even if the teacher's browser fails) is not built. It needs
  Redis and an Egress service next to LiveKit. The browser recording now survives a dropped connection of up to five minutes
  (`TESTING.md`); build the server-side one only if teachers' recordings keep failing in the pilot.
- **Scheduled lessons.** A teacher can set a lesson for later; students get a reminder the day before and 15 minutes before,
  in the app and over WhatsApp (only students who agreed to messages, and only when 360dialog is configured). Register a
  WhatsApp template named `itqan_live_reminder` (or set `WHATSAPP_TEMPLATE_LIVE`), language `ar`, category *utility*, with
  three body parameters, for example: «تذكير: درس «{{1}}» في {{3}}، {{2}}.» Without it the in-app reminders still work and
  WhatsApp ones are skipped. The server checks for due reminders every minute. Guardians of the halaqa's students get the same
  reminders (the template has no student name, so it reads the same for them).
- **Recording.** A teacher can record her lesson and share it with the halaqa. Her browser makes the recording
  (her voice and her screen only) and uploads it while the lesson runs, so it needs no extra service, but it needs
  disk: about 200 MB per hour of lesson. Recordings are kept for `LIVE_RECORDING_RETENTION_DAYS` (default 90) and a
  single one stops at `LIVE_RECORDING_MAX_MB` (default 600). Thirty one-hour lessons a month kept for 90 days is
  about 18 GB: check the audio volume (or bucket) has room, and that your backup covers it or deliberately does not.
  The teacher's own upload needs about 0.5 Mbit/s on top of the lesson.
- **Deletion requests.** Approved requests are carried out by an hourly job inside the API after `DATA_DELETION_GRACE_DAYS`
  (default 14). Recordings (lesson-recitation audio) are removed from storage first; if storage is unreachable the request
  stays scheduled with the reason and is retried. Take backups' retention into account when you tell people their data is gone.
- Keep the `livekit/livekit-server` image version in `compose.live.yml` in step with `livekit-client` in
  `apps/web/package.json`. A much older server accepts connections but cannot publish audio from a newer client.
- This overlay is **not exercised by CI**. Its Caddy and LiveKit configuration files were validated with the real
  binaries, and the feature was tested against LiveKit 1.10 in development, but the first deployment is the first
  time the whole stack runs together: test a lesson with two devices before inviting a halaqa.

## Settings you may change later

- `SUPPORT_EMAIL`, `SUPPORT_PHONE` — the contact details on the public pages. They are built into the web image, so
  rebuild it after changing them (`docker compose -f compose.prod.yml up -d --build web`). Data-deletion requests
  arrive at this mailbox; with the phone empty, no phone line is shown.

Edit `.env`, then `docker compose -f compose.prod.yml up -d` (the web app is rebuilt only if `API_DOMAIN` changed: add `--build`).

- `PLAN_ENFORCEMENT=block` to refuse new students and halaqat when an institution is full or its plan has expired.
- `ENABLE_ASR`, `ASR_*`: the automatic first check of recitations. **Read the open questions in TESTING.md first**: audio is sent to the service you name.
- `AUDIO_RETENTION_HOURS`, `AUDIO_UNREVIEWED_MAX_DAYS`: how long recordings are kept. The privacy page states 24 hours after review and 30 days if never reviewed; change the page too if you change these.

## Updating

```bash
git pull
docker compose -f compose.prod.yml up -d --build      # migrations run automatically before the API restarts
docker compose -f compose.prod.yml logs -f api
```

Migrations only move forward. Take a [backup](#backups) first.

## Backups

The database is the asset that matters (accounts, progress, scores, notes). Recordings are short-lived by design.

```bash
# back up (do this on a schedule: cron, and copy the file OFF the server)
docker compose -f compose.prod.yml exec -T postgres pg_dump -U itqan -Fc itqan > itqan-$(date +%F).dump

# restore into a running stack (this replaces what is there)
docker compose -f compose.prod.yml exec -T postgres pg_restore -U itqan -d itqan --clean --if-exists < itqan-2026-01-01.dump
```

**Try a restore before you need one**, on a spare machine. A backup you have never restored is a hope.
Optional recordings volume: `docker run --rm -v itqan_audio_data:/data -v "$PWD":/out alpine tar czf /out/audio-$(date +%F).tgz /data`.

## Day to day

```bash
docker compose -f compose.prod.yml logs -f api          # what the API is doing
docker compose -f compose.prod.yml restart api
docker compose -f compose.prod.yml ps
df -h && docker system df                                # disk
```

Changing `JWT_SECRET` signs everyone out. Changing `POSTGRES_PASSWORD` in `.env` does **not** change it inside an existing
database: change it with `ALTER USER` first.

## If something is wrong

| Symptom | Likely cause |
|---|---|
| The API container keeps restarting with **"Refusing to start in production"** | a secret is still a public development default (JWT secret, database password, or S3 keys) or `STORAGE_DRIVER=memory`. The message names which. |
| Browser shows CORS errors | `APP_DOMAIN` in `.env` doesn't match the address in the browser (including `https://` and no trailing slash) |
| Pages load but nothing works | the web app was built for a different `API_DOMAIN`. Fix `.env`, then `up -d --build`. |
| Nobody can sign in | missing SendGrid or WhatsApp credentials, or the WhatsApp templates are not approved yet (see the API log) |
| "Too many requests" for everyone at once | `TRUST_PROXY` is not on, so everyone shares the proxy's address (it is on in `compose.prod.yml`; check you did not change it) |
| Certificate errors | DNS not yet pointing at the server, or ports 80/443 blocked |

## What this does not cover

Be honest with yourself about these before a pilot with real students:

- **No monitoring or alerting.** Nobody is paged when it goes down. Add an uptime check on `/v1/health` at least.
- **No high availability.** One server: if it dies, the service is down until you restore from a backup.
- **Backups are manual.** The commands above are not scheduled and not copied off the server for you.
- **No log shipping**, no metrics, no automatic OS or Docker updates.
- **Not load-tested.** It has run with a handful of users, not a school-wide rollout.
- **Fawry / payments** are not built; plans are set directly on the institution (`bootstrap --plan`, or the database).
- The real recitation checker has not been proven on real audio (see TESTING.md).
