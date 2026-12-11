# Giftamizer Production Deployment Guide

A generic, repeatable guide for deploying the Giftamizer backend
([Giftamizer-Supabase](https://github.com/ExplodedCode/Giftamizer-Supabase))
and frontend ([Giftamizer](https://github.com/ExplodedCode/Giftamizer)) to a
server via Docker Compose. Replace the placeholders below
(`<SERVER_USER>`, `<SERVER_IP>`, `<FRONTEND_DOMAIN>`, `<API_DOMAIN>`,
`<DOCKERHUB_NAMESPACE>`) with your own values.

## Topology

- **Frontend domain** (`<FRONTEND_DOMAIN>`, e.g. `app.example.com`) →
  forwarded by a reverse proxy to the frontend container's published port
  (`8081` in this guide).
- **Backend/API domain** (`<API_DOMAIN>`, e.g. `api.example.com`) →
  forwarded by the same reverse proxy to Kong's published port (`8000`).
- This guide assumes the server itself only serves plain HTTP, and TLS
  termination + public DNS are handled by a reverse proxy in front of it
  (could be on the same box or elsewhere — nginx, Caddy, Cloudflare Tunnel,
  etc.). Point that proxy's upstreams at the two ports above once DNS/proxy
  config is ready. If you don't have an external proxy and want this box to
  terminate TLS itself, add one (e.g. Caddy) in front of these two ports
  instead of exposing them directly.

## Directory layout

```
/giftamizer/
├── backend/    # git clone of ExplodedCode/Giftamizer-Supabase (Supabase stack)
│   ├── .env    # generated secrets + prod config, chmod 600, NOT in git
│   └── ...
└── frontend/
    └── docker-compose.yml   # runs the pre-built frontend image
```

`/giftamizer` is just a convention used here — pick any path, just stay
consistent between this doc and your actual install.

## Prerequisites

- Docker + Docker Compose v2 on the target server
- Docker Hub (or another registry) login on both your dev machine (to build
  and push the frontend image) and the server (to pull it), if you're
  building the frontend image elsewhere and shipping it as a prebuilt image
- A user with passwordless (or at least scriptable) `sudo` on the server,
  for creating `/giftamizer` and setting ownership

## Backend install

```bash
ssh <SERVER_USER>@<SERVER_IP>
sudo mkdir -p /giftamizer && sudo chown -R <SERVER_USER>:<SERVER_USER> /giftamizer
cd /giftamizer
git clone https://github.com/ExplodedCode/Giftamizer-Supabase.git backend
cd backend
cp .env.example .env
chmod 600 .env
```

Edit `.env`. At minimum, generate fresh secrets — **never ship a production
instance with the demo values from `.env.example`**:

| Variable | How to generate |
|---|---|
| `POSTGRES_PASSWORD` | `openssl rand -hex 24` (hex only — this value gets embedded in `postgres://` connection strings elsewhere in the compose file, so avoid `/`, `+`, `@` etc. that base64 could produce) |
| `JWT_SECRET` | `openssl rand -hex 32` |
| `ANON_KEY` / `SERVICE_ROLE_KEY` | derived from `JWT_SECRET` — run `./utils/generate-keys.sh` (or `.\utils\generate-keys.ps1`) and paste its output in |
| `DASHBOARD_USERNAME` / `DASHBOARD_PASSWORD` | pick a username; `openssl rand -hex 16` for the password |
| `SECRET_KEY_BASE` | `openssl rand -hex 64` |
| `VAULT_ENC_KEY` | `openssl rand -hex 16` (32+ chars required) |
| `PG_META_CRYPTO_KEY` | `openssl rand -hex 16` (32+ chars required) |
| `POOLER_TENANT_ID` | `openssl rand -hex 8` (just needs to be unique, not secret) |
| `RESTIC_PASSWORD` | `openssl rand -base64 32` — only needed if you're enabling offsite backup (see below), but cheap to generate now regardless |

Then set the app-facing config:

```
SITE_URL=https://<FRONTEND_DOMAIN>
ADDITIONAL_REDIRECT_URLS=https://<FRONTEND_DOMAIN>/**,com.giftamizer.giftamizer://auth/callback
API_EXTERNAL_URL=https://<API_DOMAIN>
SUPABASE_PUBLIC_URL=https://<API_DOMAIN>
COMPOSE_PROFILES=backup
```

(The second redirect address is the mobile app's custom scheme. Without it, signing in
from the app returns to the website instead.)

(`COMPOSE_PROFILES=backup` turns on local pg_dump backups — see "Backups"
below for what else you can add here.)

**Watch out for:** the `db-backup` service's image tag
(`prodrigestivill/postgres-backup-local:<major>`) must match the major
version of the `db` service's Postgres image (currently 17). If a future
upstream bump moves `db` to Postgres 18 without also bumping `db-backup`'s
tag, `pg_dump` will refuse to run against a newer server and every backup
will silently fail — check `docker compose logs db-backup` after any
Postgres version bump to make sure backups are actually succeeding, not
just that the container is running.

Leave everything else (GitHub token, SMTP, S3, OAuth, etc.) at the
`.env.example` defaults unless you're using those features — see "Optional
extras" below.

### Starting the stack

```bash
cd /giftamizer/backend
chmod +x run.sh reset.sh utils/*.sh scripts/*.sh
./run.sh prod up                    # core stack + whatever's in COMPOSE_PROFILES
```

### Verifying

```bash
docker compose ps
# all services should show "healthy": studio, kong, auth, rest, realtime,
# storage, imgproxy, meta, functions, db, supavisor, plus db-backup/urlmetadata
# if you enabled them

curl -H "apikey: $(grep '^ANON_KEY=' .env | cut -d= -f2-)" http://localhost:8000/auth/v1/health
curl -H "apikey: $(grep '^ANON_KEY=' .env | cut -d= -f2-)" http://localhost:8000/rest/v1/
```

Studio dashboard: `http://<SERVER_IP>:8000/` (basic auth: `DASHBOARD_USERNAME`
/ `DASHBOARD_PASSWORD` from `.env`).

### Ports exposed on the host

| Port | Service | Notes |
|---|---|---|
| 8000 | Kong (API gateway / Studio) | forward `<API_DOMAIN>` here |
| 8443 | Kong (HTTPS) | only relevant if Kong itself terminates TLS |
| 5432 | Postgres (via Supavisor) | direct DB access |
| 6543 | Supavisor pooler (transaction mode) | |
| 5500 | urlmetadata | internal use by the app, if enabled |

5432/6543 are bound to all interfaces by default — nothing in the stock
compose file restricts them to localhost. If they're reachable from
somewhere they shouldn't be (e.g. the whole LAN, or the public internet),
firewall them (`ufw`, security group, etc.) to just the hosts that actually
need direct Postgres access; nothing in the stack itself needs them exposed
beyond the Docker network.

## Backups

### Local (`db-backup`)

- `prodrigestivill/postgres-backup-local:17` (match this to your `db`
  image's major version — see the callout above), enabled via the `backup`
  Compose profile
- Schedule: `BACKUP_SCHEDULE` (default `@daily`; also runs once on
  container start)
- Retention: `BACKUP_KEEP_DAYS` / `_WEEKS` / `_MONTHS` (defaults 7/4/6)
- Writes to `<install-dir>/backend/backups/{daily,weekly,monthly,last}`

Note: a raw host reboot (power loss, kernel panic, etc.) restarts containers
via Docker's own restart policy, not `docker compose up`, so `depends_on`
health-ordering isn't honored — `db-backup` may log one failed connection
attempt against `db` right after a crash/reboot before succeeding on its
next scheduled run. Harmless, but worth knowing so it doesn't look like a
real failure the first time you see it.

### Offsite (restic + rclone) — optional, recommended for production

1. Generate the rclone remote config:
   ```bash
   docker run --rm -it --entrypoint rclone \
     -v /giftamizer/backend/volumes/rclone:/root/.config/rclone \
     mazzolino/restic:1.8.2 config
   ```
   (`--entrypoint rclone` is required — without it the image tries to
   initialise a restic repository instead of running rclone. Or install
   `rclone` on the host directly and run `rclone config`.)
2. In `.env`:
   ```
   RESTIC_PASSWORD=<generated above>
   RCLONE_REMOTE=<remote-name>:<bucket>/giftamizer
   ```
   **Do not lose `RESTIC_PASSWORD`** — it's the only way to decrypt any
   restic snapshot, local or offsite.
3. `COMPOSE_PROFILES=backup,restic-backup` (needs `backup` too, so there's
   something in `./backups` for restic to pick up)
4. `cd /giftamizer/backend && docker compose up -d restic-backup restic-prune`

Schedule defaults: nightly backup at 3:30am, prune at 4am, in whatever `TZ`
is set to (defaults to UTC if `TZ` isn't set in `.env`).

Restore procedure is documented in the backend repo's
[README.md](README.md#offsite-backup-optional-recommended-for-production)
under "Offsite backup" / "Restoring". For status checks, listing backups,
manual backups and restores, see [backup.md](backup.md).

## Maintenance

### Container logs and the `urlmetadata` leak

- **Log rotation.** Every service in `docker-compose.yml` uses the shared
  `x-logging` block (`json-file`, 10 MB x 3 files). Docker's default never
  rotates, and unrotated logs reached hundreds of MB on the pooler alone.
- **`urlmetadata` scratch space.** The image launches a headless Chrome per
  scrape. Older images never removed its profile directory under `/tmp`; on
  production this reached 16 GB inside the container's writable layer (on
  the host disk) over four months. The image pinned since November 2026
  closes the browser after every request, which deletes that directory, and
  `init: true` in the compose file reaps the Chrome processes that `npm start`
  (PID 1 in the container) would otherwise leave as zombies. `/tmp` stays a
  2 GB tmpfs as a safety net, and it's emptied whenever the container
  restarts. The weekly restart cron entry is no longer required, but it's
  harmless to keep (`crontab -e` as a user in the `docker` group):

  ```
  0 4 * * 0 /usr/bin/docker restart giftamizer-urlmetadata >/dev/null 2>&1
  ```

- **`urlmetadata` error snapshots.** When a scrape fails, the service saves
  a page snapshot and screenshot to `/root/errors` in the container (listed
  at `http://<SERVER_IP>:5500/errors`). Snapshots older than
  `URLMETADATA_ERRORS_RETENTION_DAYS` (default 14) are deleted automatically.

**Applying this to an existing server** (the settings only take effect when
containers are recreated):

```bash
cd /giftamizer/backend
git pull
docker compose up -d        # recreates every service once: expect ~1 minute of downtime
docker ps -s --format 'table {{.Names}}\t{{.Size}}'   # urlmetadata should now show a tiny writable layer
df -h /                     # the old ~16 GB layer and old logs are freed
```

`docker compose up -d` also fixes `urlmetadata` being left behind by
`down`/`up`: it used to sit behind the `giftamizer-extras` profile, which
`.env` doesn't enable on production, so it only kept running because it had
been started earlier. If `git pull` complains about local changes, they are
file-mode-only changes on a few scripts (`git config core.fileMode false`).

## Optional extras

### GitHub issue tracker (Support page)

1. Create a GitHub PAT (fine-grained or classic) with Issues read/write on
   the target repo.
2. Set `GITHUB_TOKEN`, `GITHUB_OWNER`, `GITHUB_REPO` in `.env`.
3. `docker compose up -d functions` (recreates just the edge-functions
   container to pick up the new env vars).

Leave `GITHUB_TOKEN` blank to disable — the frontend hides the Support nav
item automatically when it's unset.

Images attached to a new issue are saved in the public `support-images`
storage bucket (`0029-support-images.sql`) and linked from the issue by their
`SUPABASE_PUBLIC_URL` address, so that address must be reachable from the
internet for the images to show on GitHub. Anything in the bucket is readable
by anyone with the link, so don't reuse it for other files.

### Email (Brevo SMTP)

Auth emails (signup confirmation, password reset) and the `invite` edge
function (group and Secret Santa invites) both send through the `SMTP_*`
settings in `.env`:

```bash
SMTP_ADMIN_EMAIL=no-reply@giftamizer.com
SMTP_HOST=smtp-relay.brevo.com
SMTP_PORT=587
SMTP_USER=<Brevo SMTP login>
SMTP_PASS=<Brevo SMTP key>
SMTP_SENDER_NAME=Giftamizer
```

`SMTP_ADMIN_EMAIL` is the From address: it (or its domain) must be verified as
a sender in Brevo, with Brevo's DKIM/DMARC records in DNS. Apply with:

```bash
docker compose up -d auth functions
```

Invite emails are rate limited over a rolling 24 hours:
`INVITE_EMAIL_SENDER_LIMIT` (per user, default 50),
`INVITE_EMAIL_RECIPIENT_LIMIT` (per address, default 5) and
`INVITE_EMAIL_TOTAL_LIMIT` (everyone together, default 200). Keep the total
below your Brevo plan's daily quota: auth emails share that quota but not these
limits. This needs `0018-invite-email-limits.sql`; without it no invite emails
are sent.

The emails share one layout, `volumes/functions/invite/layout.js`. Edit the
invites in `volumes/functions/invite/emails.js` and the auth emails in
`scripts/build-emails.mjs`, then run `node scripts/build-emails.mjs`. Their
images are part of the frontend (`public/images/email`), so deploy the frontend
first. The auth service keeps a loaded template for 10 minutes; restart `auth`
to pick up a change sooner. The first time these templates are deployed, apply
the new settings with:

```bash
docker compose up -d kong auth
```

If you don't configure real SMTP at all,
`ENABLE_EMAIL_AUTOCONFIRM=true` (the `.env.example` default) means sign-up
still works without a confirmation click. Password-reset and invite emails
will simply fail to send until real SMTP credentials are in place.

**Upgrading from the old smtp2graph relay:** set the values above, delete the
`SMTP2GRAPH_*` lines and remove `giftamizer-extras` from `COMPOSE_PROFILES` in
`.env`, then remove the leftover container with
`docker rm -f giftamizer-smtp2graph`.

## Frontend

### How the Dockerfile works

The frontend `Dockerfile` is a multi-stage build: a `node:20-alpine` stage
runs `npm ci && npm run build`, with `REACT_APP_SUPABASE_URL` /
`REACT_APP_SUPABASE_ANON_KEY` passed in via `--build-arg` and baked into the
JS bundle at build time (CRA inlines `REACT_APP_*` vars when it builds —
they can't be changed later at container-run time without rebuilding). The
final stage is `nginx:1.27-alpine`, serving the static build with an
SPA-fallback `nginx.conf` (`try_files $uri /index.html`, so client-side
routes don't 404 on refresh) and a `.dockerignore` that excludes
`node_modules`/`build`/`.git` from the build context. If your checkout of
the frontend repo doesn't have `Dockerfile` / `nginx.conf` / `.dockerignore`
set up this way, fix that before building — this doc assumes it's already
in place.

`REACT_APP_SUPABASE_ANON_KEY` here is Supabase's public **anon** key — it's
meant to be client-visible by design (protected by RLS on the backend, not
a secret), and ends up in the built JS bundle regardless of how it's passed
in.

### Build & push

From your dev machine (or CI), logged into your registry:

```bash
docker build \
  --build-arg REACT_APP_SUPABASE_URL=https://<API_DOMAIN> \
  --build-arg REACT_APP_SUPABASE_ANON_KEY=<ANON_KEY from backend/.env> \
  -t <DOCKERHUB_NAMESPACE>/giftamizer-frontend:latest .
docker push <DOCKERHUB_NAMESPACE>/giftamizer-frontend:latest
```

### Deploy on the server

`/giftamizer/frontend/docker-compose.yml`:

```yaml
services:
  frontend:
    image: <DOCKERHUB_NAMESPACE>/giftamizer-frontend:latest
    container_name: giftamizer-frontend
    restart: unless-stopped
    logging: # same rotation as the backend stack; Docker's default never rotates
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    ports:
      - "8081:80"
```

```bash
cd /giftamizer/frontend
docker compose pull
docker compose up -d
```

## Updating

**Backend** (non-schema changes — new image versions, compose config, etc.):
```bash
cd /giftamizer/backend
git pull
docker compose pull
docker compose up -d
```
Schema changes ship as new `volumes/db/giftamizer/00NN-*.sql` files upstream
and must be applied to the running prod DB by hand (via Studio's SQL editor
or `psql`) — see the backend repo's README "Updating production" section.

**Item multi-image migration (`0014`/`0015` + `scripts/migrate-item-images.mjs`)
is a multi-step exception to the usual "just apply the SQL" flow** — it also
moves files in Storage, so the order matters. **Plan a short maintenance
window** — from step 1 until step 3 finishes, the *old* frontend can't save
item images (its flat-path uploads are rejected by the new storage policies,
after the item row itself was already saved) and any image it did manage to
save would only set `image_token`, so it would be missed by the migration.
Stop (or put up a maintenance page in front of) the old frontend container
before step 1, and only start the new one in step 3:

1. Apply `0014-item-multi-images.sql` (adds `item_images`, switches the
   `items` bucket's RLS to the new `{itemId}/{imageId}` path shape, and
   backfills one `item_images` row per item that currently has an image).
2. Run `scripts/migrate-item-images.mjs` (needs `SUPABASE_URL` +
   `SERVICE_ROLE_KEY` env vars, no npm install required — see the script's
   header comment) to physically move each existing item image object to
   its new nested path. It is re-runnable, checks what actually exists in
   storage, and reports `missing` for backfilled rows that never had a file
   (pass `--prune-missing` to delete those rows). Only continue once it ends
   with `failed=0`. **Do not skip this or reorder it after step 3** —
   after step 1, nothing serves the old flat path anymore, so any item
   images not yet moved will 404 until this finishes.
3. Deploy the new frontend.
4. Once 1-3 are confirmed working, apply `0015-item-images-cleanup.sql`
   (drops the now-unused `items.image_token` column and its trigger).

**Item order (`0019-item-order.sql`)**: apply it *before* deploying the
frontend that adds item drag-and-drop, favorite items and the group
preview. That frontend calls the new `save_item_order` RPC; the older
frontend keeps working on the new schema, so there's no maintenance window.

**Group visibility fixes (`0020-group-visibility-fixes.sql`)**: a security
fix. Apply it as soon as possible. It only replaces RLS policies and the
claim-check functions, needs no frontend change and no maintenance window,
and is safe to re-run. It doesn't depend on `0019`, so apply them in either
order. After applying, people only see items, lists, item images and claim
status from groups they have *joined* (not just been invited to), and only
for lists actually shared there. Items of users with lists turned off are no
longer visible to every signed-in user, only to people in a group with them.
Before or after applying, check for item-to-list links made against someone
else's item. The new policies ignore them, but they are worth a look (any
rows here are bad data or deliberate tampering):
```sql
SELECT il.*, i.user_id AS item_owner
FROM items_lists il JOIN items i ON i.id = il.item_id
WHERE i.user_id <> il.user_id;
```

**List and group order (`0021-list-group-order.sql`)**: apply it *before*
deploying the frontend that adds drag-and-drop for lists and groups. That
frontend calls the new `save_list_order` / `save_group_order` RPCs; the older
frontend keeps working on the new schema. It backfills each user's current
order (default list first, then by name; groups by name), and makes new lists
and group memberships pinned to the sidebar by default. Existing pins are left
as they are. Like `0019`, run it as `supabase_admin` on production.

**Data exports (`0022-data-exports.sql`)**: apply it *before* deploying the
frontend that adds Settings > Privacy > "Request my data". Run it as
`supabase_admin`. It adds the `data_exports` table, the private `exports`
bucket and its policies, and a daily `pg_cron` job (04:00 UTC) that calls the
new `export` edge function's `/export/cleanup` route to delete exports older
than 14 days. Then restart the functions container so it picks up the new
`export` function and the per-function limits in `main/index.ts`:
```bash
docker compose restart functions
```
Check the job is scheduled, and after its first run that it succeeded:
```sql
SELECT jobid, jobname, schedule FROM cron.job WHERE jobname = 'cleanup-data-exports';
SELECT status, return_message, start_time FROM cron.job_run_details ORDER BY start_time DESC LIMIT 5;
SELECT status_code, content, created FROM net._http_response ORDER BY created DESC LIMIT 5;
```
To run the cleanup by hand:
```bash
curl -X POST "$SUPABASE_PUBLIC_URL/functions/v1/export/cleanup" -H "Authorization: Bearer $SERVICE_ROLE_KEY"
```
Large exports are split into ZIP parts of at most 45 MB, so storage's 50 MB
`FILE_SIZE_LIMIT` doesn't need to change.

**Feed notifications (`0027-feed-notifications.sql`)**: apply it *before*
deploying the frontend that adds the "Notify me" switch to the Feed's filter
menu. Run it as `supabase_admin`. It adds `profiles.feed_notify` (off for
everyone) and `activity.notified_at`, moves the Feed's visibility rules into
`feed_events_for(viewer)` (the `feed_events` view now reads from it), and
schedules a `pg_cron` job every minute that sends one notification per
opted-in person for what's new in their feed. The rows go through the
existing push trigger (`0023`), which now also passes a picture (the item,
person or group the Feed shows). The `push` edge function signs that picture,
so restart the functions container after applying:
```bash
docker compose restart functions
```
Notifications arrive **2-3 minutes after the last change**, on purpose: the job
waits for two quiet minutes (never more than 15), and each event must be at
least a minute old. That gives a new item time to be put on its lists (until
then nobody can see it), turns a burst of changes into one notification, and
skips anything archived or deleted right away. The full reasoning is in the
header of `0027-feed-notifications.sql`. When testing, wait a few minutes
before deciding a notification didn't come.
Check the feed still uses its index (look for `activity_created_idx` and a
`Limit` near the top, not a sort of the whole table):
```sql
SET request.jwt.claim.sub = '<some user id>';
EXPLAIN SELECT * FROM public.feed_events ORDER BY created_at DESC, id DESC LIMIT 30;
RESET request.jwt.claim.sub;
```
Check the job is scheduled and running:
```sql
SELECT jobid, jobname, schedule FROM cron.job WHERE jobname = 'send-feed-notifications';
SELECT status, return_message, start_time FROM cron.job_run_details
WHERE jobid = (SELECT jobid FROM cron.job WHERE jobname = 'send-feed-notifications')
ORDER BY start_time DESC LIMIT 5;
```

**Content safety (`0028-ugc-safety.sql`)**: App Store guideline 1.2 (blocking,
reporting, a word filter, zero-tolerance Terms). Apply it *before* deploying
the frontend that adds Block / Report and the Terms prompt. Run it as
`supabase_admin`. It needs no maintenance window and is safe to re-run. The
older frontend keeps working, with three changes it will notice:
- Saving a name, bio, item, list or group name that contains a word from
  `blocked_terms` now fails with `objectionable_content` (code `P0001`; the
  details say which column). The old frontend shows that as a generic save error.
  Sign-up with such a name fails as "Database error saving new user".
- `profiles` are no longer readable without signing in. The invite-link
  preview is unaffected: it goes through the `invite` edge function with the
  service role key. The dev-only account switcher lists profiles with the anon
  client, so it only works once you're signed in.
- Owners can't invite someone who has blocked them, and people who blocked
  you don't show up in user search.

It adds `user_blocks`, `content_reports`, the `open_reports` view (Studio
only), `blocked_terms` (seeded; add rows in Studio at any time),
`report_content()`, `profiles.terms_version` / `terms_accepted_at`, and hides
blocked users' and reported items and lists from the person who blocked or
reported them (lists, items, item photos and the Feed). Reports are reviewed
by hand; see `docs/moderation.md` and check `open_reports` at least daily.
The word filter only applies to new saves. To find existing rows it would now
refuse:
```sql
SELECT 'profile' AS kind, user_id::text AS id, first_name || ' ' || last_name || ' ' || bio AS text
FROM profiles WHERE contains_blocked_term(first_name || ' ' || last_name || ' ' || bio)
UNION ALL
SELECT 'item', id::text, name || ' ' || coalesce(description, '') FROM items
WHERE contains_blocked_term(name || ' ' || coalesce(description, '') || ' ' || coalesce(custom_fields::text, ''))
UNION ALL
SELECT 'list', id || ' / ' || user_id, name || ' ' || coalesce(bio, '') FROM lists
WHERE contains_blocked_term(name || ' ' || coalesce(bio, ''))
UNION ALL
SELECT 'group', id::text, name FROM groups
WHERE contains_blocked_term(name || ' ' || coalesce(secret_santa->>'name', ''));
```
Check the Feed still inlines and uses its index after applying, with the same
`EXPLAIN` as for `0027` above.

**Support images (`0029-support-images.sql`)**: adds the public
`support-images` bucket the `github` function saves issue images to. Apply it
*before* deploying the frontend that sends images as base64 (an older frontend
uploads to imgbb and is unaffected). It needs no maintenance window and is
safe to re-run. Anyone can read the images; only signed-in users can add them
(as `<YYYY-MM>/<uuid>.<png|jpg|gif|webp>`), and there's no UPDATE or DELETE
policy, so nobody can change or remove one through the API. On a brand-new
install, re-run it after first boot (see `0022`), or the bucket stays private
and the images won't show on GitHub. To check:
```sql
SELECT id, public, allowed_mime_types, file_size_limit FROM storage.buckets WHERE id = 'support-images';
```

**Frontend:** rebuild the image (see "Build & push" above) whenever the
frontend repo changes or the backend's public URL/keys change, push, then
on the server:
```bash
cd /giftamizer/frontend
docker compose pull
docker compose up -d
```

## Migrating data from another Giftamizer-Supabase instance

If you're standing up a new server to replace an existing one (version
upgrade, hardware move, etc.), here's the general approach for bringing
users/data/files over. Treat the old instance as **read-only** throughout —
everything below only ever reads from it.

### Diff the schemas first

Before copying anything, compare the old and new instances' schemas —
don't assume they match just because it's "the same app":

```bash
psql "postgresql://postgres:<password>@<OLD_HOST>:5432/postgres" -At -c "
select table_schema||'.'||table_name||'.'||column_name||':'||data_type||(case when is_nullable='NO' then ' NOT NULL' else '' end)
from information_schema.columns
where table_schema in ('public','auth','storage')
order by table_schema, table_name, ordinal_position;" > old_schema.txt

# same query against the new instance, then:
diff old_schema.txt new_schema.txt
```

In practice, the `public` (Giftamizer app) schema tends to be stable across
versions — the differences show up in `auth`/`storage`, which evolve with
the GoTrue/storage-api versions pinned in `docker-compose.yml`. Known
examples seen between older and current versions of this stack:

- `auth.identities`: older schemas have a `text` PK column named `id` (the
  provider's own identifier); newer ones rename that to `provider_id` and
  add a new surrogate `id uuid default gen_random_uuid()`. Map columns
  explicitly during import (`old.id` → `new.provider_id`) and let the new
  `id` auto-generate.
- `auth.users` gains columns over time (e.g. `is_anonymous`) — as long as
  they have defaults, a data-only copy that omits them is fine.
- `storage.buckets` gained `owner_id`/`type`, and older installs may have
  had buckets set `public=true` where a newer install's init scripts
  correctly default them to `public=false` (private, RLS-gated) — **don't
  overwrite the new instance's bucket rows** with the old ones; only import
  `storage.objects` (file metadata), and leave `storage.buckets` as the new
  install's init scripts created it.
- `storage.objects` may drop columns between versions (e.g. `level`) —
  exclude anything that doesn't exist in the target from your column list.
- Watch for buckets on the old instance that aren't part of the current
  app's bucket set (e.g. a leftover bucket used for static email-template
  assets) — these usually aren't user data and can be excluded.

### Copying the data

The general pattern: `COPY (SELECT ... explicit columns ...) TO stdout`
against the old instance (read-only), piped into `COPY <table> (...) FROM
stdin` against the new one, all wrapped in a single transaction with
`SET session_replication_role = replica`. This matters because the
`handle_new_user` trigger on `auth.users` auto-creates a profile + default
list on every insert — without disabling triggers, importing `auth.users`
would create duplicate profiles/lists alongside the real ones you're about
to import right after.

```sql
BEGIN;
SET session_replication_role = replica;
COPY auth.users (...) FROM stdin;
...
\.
COPY auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at) FROM stdin;
...
\.
COPY public.profiles FROM stdin;
...
\.
-- (repeat for groups, group_members, lists, lists_groups, items, items_lists,
--  items_status, notifications, external_invites, link_domains, system, user_roles)
COPY storage.objects (...) FROM stdin;
...
\.
SET session_replication_role = default;
COMMIT;
```

Run it against the new instance inside a single `psql` session (e.g.
`docker exec -i <db-container> psql -U postgres -v ON_ERROR_STOP=1 <
restore.sql`) so a bad statement rolls back the whole thing instead of
leaving a half-imported database — fix and re-run rather than trying to
patch a partial import.

After importing, verify: row counts match the source exactly, and there
are no orphaned foreign keys (`profiles`→`auth.users`, `group_members`→
`groups`, `items`→`profiles`, `storage.objects`→`storage.buckets`, etc.).

### Copying the storage files

Stream files directly between hosts rather than staging them locally:

```bash
ssh <OLD_HOST> "tar --xattrs --xattrs-include='*' -cf - -C <old-storage-path> avatars groups items lists" | \
ssh <NEW_HOST> "tar --xattrs --xattrs-include='*' -xf - -C <new-storage-path>"
```

**Critical:** always use `--xattrs --xattrs-include='*'` on both the
archive and extract side. Plain `tar` extracts the files fine but silently
drops the extended file attributes storage-api relies on — files copied
without `--xattrs` will 500 with `"The extended attribute does not exist"`
when fetched through the Storage API, even though they look present and
correct on disk. This applies to any file-level copy of the storage volume
(migrations, restic restores to a different host, etc.), not just this one
scenario.

Also confirm `GLOBAL_S3_BUCKET` and `STORAGE_TENANT_ID` in `.env` match
between old and new instances (or adjust the target path if they don't) —
the on-disk layout is `<storage-root>/<GLOBAL_S3_BUCKET>/<STORAGE_TENANT_ID>/<bucket>/<object name>/<version>`,
and changing either value without moving the files to match will break
every existing file reference.

After copying, spot-check a random sample of `storage.objects` rows through
the actual Storage API (not just checking the files exist on disk) — the
real object path includes the `version` column
(`<bucket>/<object name>` maps internally to
`<bucket>/<object name>/<version>` on disk), so a naive path check without
`version` will report false negatives.

### Known caveat: legacy password hash formats

If the old instance ever ran a third-party auth-migration middleware (e.g.
a Firebase-to-Supabase migration proxy), some `encrypted_password` values
may be in that middleware's custom format rather than standard bcrypt.
Those rows will copy over fine, but GoTrue's standard bcrypt verification
won't recognize them — affected users won't be able to log in with their
existing password and will need to use "forgot password" once real SMTP is
configured. Users who signed up normally (bcrypt hashes) are unaffected.
Worth checking for before assuming a 100% successful login rate post-migration.

## Post-deployment checklist

- [ ] Point your reverse proxy at the server's frontend/backend ports for
      `<FRONTEND_DOMAIN>` / `<API_DOMAIN>`, with TLS terminated there (or on
      this box, if you added a local reverse proxy).
- [ ] If replacing an existing production instance, cut over DNS only once
      you've verified the new instance end-to-end.
- [ ] Set up offsite backup (`rclone config` + `restic-backup` profile) if
      you haven't already.
- [ ] Add a `GITHUB_TOKEN` if you want the Support page's issue tracker.
- [ ] Add real SMTP (see "Email (Brevo SMTP)") before relying on
      password-reset/invite emails, or before migrated users with legacy
      password hashes need to recover access.
- [ ] Consider firewalling ports 5432/6543 (direct Postgres) to just the
      hosts that actually need them.

## Updating environment variables after deployment

General procedure for changing anything in `backend/.env` once the stack is
already running:

1. Edit `/giftamizer/backend/.env`.
2. `cd /giftamizer/backend && docker compose up -d` — Compose diffs each
   service's resolved config against what's running and recreates any
   container whose environment actually changed; services with no relevant
   change are left alone (no unnecessary restarts).
3. To force a specific service to pick up a change you're not sure Compose
   noticed, add `--force-recreate`: `docker compose up -d --force-recreate <service>`.
4. Verify with `docker compose ps` and `docker compose logs <service>`.

A few variables need more than a routine restart:

- **`JWT_SECRET` / `ANON_KEY` / `SERVICE_ROLE_KEY`** — changing these
  invalidates every existing user session immediately (all previously
  issued JWTs stop validating). The frontend also has `ANON_KEY` baked into
  its build (see below), so rotating these requires rebuilding, pushing,
  and redeploying the frontend too, not just restarting the backend.
- **`REACT_APP_*` frontend variables** (`REACT_APP_SUPABASE_URL`,
  `REACT_APP_SUPABASE_ANON_KEY`) — these are **not** read from
  `backend/.env` at all; they're compiled into the frontend's JS bundle at
  Docker build time (see "How the Dockerfile works" above). Editing
  `backend/.env` has zero effect on the frontend. To change them, rebuild
  the frontend image with new `--build-arg` values, push, and redeploy
  (`docker compose pull && docker compose up -d` in `/giftamizer/frontend`).
- **`COMPOSE_PROFILES`** — adding a profile doesn't retroactively touch
  services outside it, and *removing* a profile from this variable doesn't
  stop the now-out-of-scope container either; `docker compose up -d` only
  reconciles what's currently in scope. To actually stop a service you just
  removed from `COMPOSE_PROFILES`, stop it explicitly:
  `docker compose stop <service>`.
- **`KONG_HTTP_PORT` / `KONG_HTTPS_PORT`** (or any other host-port
  variable) — `docker compose up -d` will recreate the container with the
  new port binding, but you'll also need to update any reverse proxy
  pointing at the old port, and this causes a brief outage for that service
  while it recreates.
- **`GLOBAL_S3_BUCKET` / `STORAGE_TENANT_ID`** — these determine the
  on-disk path under `volumes/storage` for every stored file (see the
  migration section above). Changing either after the instance already has
  uploaded files will make storage-api look in the wrong place for
  everything that was already uploaded; don't change these post-install
  without also relocating the files to match the new path.
- **`POSTGRES_PASSWORD`** — changing this in `.env` alone does *not* change
  the actual Postgres role's password inside the running database; you'd
  need to change it in both places (`ALTER ROLE postgres WITH PASSWORD
  '...'` in Postgres, and the new value in `.env`) and recreate every
  service that connects to the database, or you'll get authentication
  failures.

After any secret rotation, double-check `chmod 600 .env` is still in effect
— some editors/tools reset file permissions on save.
