# Giftamizer Supabase Backend

This repo is the self-hosted [Supabase](https://supabase.com) backend for
[Giftamizer](https://giftamizer.com) — Postgres, Auth, Storage, Realtime,
Edge Functions, and a handful of Giftamizer-specific services, all run via
Docker Compose. It's based on the official
[Supabase self-hosting Docker guide](https://supabase.com/docs/guides/self-hosting/docker).

## Prerequisites

- Docker and Docker Compose v2 (on Windows: Docker Desktop with the WSL2 backend)
- Git

Every script in this repo ships as both a `.sh` (macOS/Linux/Git Bash) and a
`.ps1` (native Windows PowerShell) file — pick whichever matches your shell.
No WSL or Git Bash is required on Windows. If PowerShell blocks the scripts
with an execution-policy error, run once per shell session:
`Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass`.

## Local development quick start

```sh
cp .env.example .env
./run.sh dev up
# equivalent to: docker compose -f docker-compose.yml -f ./dev/docker-compose.dev.yml up -d
```

On Windows PowerShell:

```powershell
Copy-Item .env.example .env
.\run.ps1 dev up
```

`run.sh`/`run.ps1` is a thin wrapper — `dev {up|down|restart|logs [service]|ps}` and
`prod {up|down|restart|logs [service]|ps}` — so you don't have to
remember the multi-file flags. Everything it does works exactly the same as
calling `docker compose` directly if you'd rather do that.

If you want your own JWT secret/keys instead of the shared demo ones in
`.env.example` (recommended for anything beyond a throwaway local instance),
run `./utils/generate-keys.sh` (or `.\utils\generate-keys.ps1` on Windows) and
paste the output into your `.env`.

**Upgrading an existing install:** this repo tracks upstream
[supabase/supabase](https://github.com/supabase/supabase)'s `docker-compose.yml`.
Postgres 17 is now the default `db` image — an *existing* Postgres 15 data
volume won't start on it as-is; run `sudo bash utils/upgrade-pg17.sh` first
(see the script's header for details), or pin `docker-compose.pg15.yml` to
keep running 15 for now. New installs need nothing extra. Either way, add
`PG_META_CRYPTO_KEY` to your `.env` (Studio/postgres-meta now require it) —
see `.env.example` for the format.

This starts the full Supabase stack plus dev conveniences:

- **Studio / API gateway** — http://localhost:8000 (basic auth: `DASHBOARD_USERNAME` / `DASHBOARD_PASSWORD` from `.env`). Every route other than Studio's own catch-all (`/auth/v1`, `/rest/v1`, `/storage/v1`, etc.) is proxied through Kong here — this repo doesn't serve the Giftamizer app itself.
- **Inbucket (fake mail server)** — http://localhost:9000, catches all auth and invite emails so you don't need real SMTP locally
- **Postgres Meta** — exposed on `localhost:5555` for direct DB introspection tools

The Giftamizer frontend is a separate repo/process — see its
[local-setup docs](https://github.com/ExplodedCode/Giftamizer/blob/main/docs/local-setup.md)
for running it (CRA dev server on http://localhost:3001, talking to this
backend's port 8000 over CORS).

The Giftamizer schema (`profiles`, `groups`, `items`, `lists`, RLS policies,
storage buckets, etc.) is created automatically from
`volumes/db/giftamizer/*.sql` the first time the `db` container initializes
an empty data directory. Sign up through the app (or Studio's Auth panel) to
create a user — the `handle_new_user` trigger sets up their profile and
default list automatically.

### Seeding test data

Once the dev stack is up, `dev/seed-test-data.js` populates it with 5 users,
2 groups, and 47 items (all through the real Auth/REST/Storage APIs, so RLS
and triggers behave exactly as they would for a real signup) — useful for
exercising the app without clicking through signup forms by hand:

```sh
node dev/seed-test-data.js
```

The people, lists, and items are defined in `dev/seed-data.js` — real products
with store links, descriptions, and custom fields like size and color — and
their photos are checked in under `dev/seed-images` (see the README there for
sources), so seeding needs no internet access.

3 of the 5 users have `enable_lists` on: Alice has one extra list, Ben has two,
and Carla has three, including child lists (`child_list: true`) for her kids
Jack and Lily — all on top of everyone's auto-created default list. Every
non-default list is published to both groups via `lists_groups`, so the child
lists show up as their own people within a group. Every user, group, and child
list has a photo; a few items and one list have none, to exercise the
placeholders. All seeded users share the password `Password123!`. Requires
Node 18+ and a fresh database — re-running against already-seeded data will
fail on duplicate emails; reset first (`./reset.sh` / `.\reset.ps1`) if you
need to start over.

The script also seeds the Feed. The feed is filled by database triggers
(`0016-activity-feed.sql`), so rather than inserting activity rows the script
performs real actions as different users — editing items, claiming then
archiving one, leaving and rejoining a group, promoting a co-owner, renaming a
group, drawing Secret Santa, changing a bio and avatar — and then back-dates
the rows the triggers logged so the feed reads like two weeks of history (about
70 events, enough for a second page). It also sets each user's `feed_seen_at`
so some users have unread badges. A user never sees their own events, so log in
as a few different seeded users to see it. Claims are private: only Alice
(who claimed Ben's item) sees it flagged "You claimed this", and only Carla
sees that Diego removed the item she claimed.

Stop the stack with:

```sh
docker compose -f docker-compose.yml -f ./dev/docker-compose.dev.yml down
```

To wipe everything (containers, volumes, and your local `.env`) and start
completely fresh:

```sh
./reset.sh
# or on Windows: .\reset.ps1
```

### GitHub issue tracker (optional)

The Support page's issue tracker is powered by the `github` edge function.
Set `GITHUB_TOKEN`, `GITHUB_OWNER`, and `GITHUB_REPO` in `.env` to enable it —
leave `GITHUB_TOKEN` blank to disable; the frontend hides the Support nav
item when it isn't configured. Images attached to new issues are saved in the
public `support-images` storage bucket from `0029-support-images.sql`: anyone
can read them, only signed-in users can add them, and nobody can change them
through the API.

### S3-backed storage (optional)

To test with S3-compatible storage (MinIO) instead of the local filesystem:

```sh
docker compose -f docker-compose.yml -f docker-compose.s3.yml up -d
```

### Logs / Analytics dashboard (optional)

Studio's Logs page needs Logflare + Vector, which aren't started by default
(matches upstream). To enable:

```sh
echo "LOGFLARE_PUBLIC_ACCESS_TOKEN=$(openssl rand -base64 24)" >> .env
echo "LOGFLARE_PRIVATE_ACCESS_TOKEN=$(openssl rand -base64 24)" >> .env
docker compose -f docker-compose.yml -f docker-compose.logs.yml up -d
```

### Automated backups (optional, always-on in production)

A `db-backup` service (`prodrigestivill/postgres-backup-local`) takes scheduled
`pg_dump` backups with daily/weekly/monthly rotation into `./backups/`
(gitignored). It's opt-in via the `backup` Compose profile:

```sh
echo "COMPOSE_PROFILES=backup" >> .env
```

On Windows PowerShell: `Add-Content .env "COMPOSE_PROFILES=backup"`.

Tune the schedule/retention via `BACKUP_SCHEDULE`, `BACKUP_KEEP_DAYS`,
`BACKUP_KEEP_WEEKS`, `BACKUP_KEEP_MONTHS` in `.env` (see `.env.example`).

### Offsite backup (optional, recommended for production)

`db-backup` above only protects against DB-level mistakes/corruption - the
dumps still live on the same disk as everything else, and nothing backs up
the Storage files in `./volumes/storage` at all. Two `mazzolino/restic`-based
services close both gaps, using a two-stage approach: **restic** first takes
encrypted, deduplicated snapshots of `./backups` (the pg_dumps) and
`./volumes/storage` (uploaded files) into a local repository
(`./volumes/restic-repo`), then **rclone** mirrors that local repository to
whichever remote you've configured - Backblaze B2, Cloudflare R2, AWS S3,
SFTP, Google Drive, or any of the ~70 other backends rclone supports. Nothing
about the remote is hardcoded; you define it yourself via `rclone config`.

- `restic-backup` — runs the restic backup + forget on `RESTIC_BACKUP_CRON`, then syncs to the remote on success.
- `restic-prune` — runs `restic prune` on `RESTIC_PRUNE_CRON` to actually reclaim space forget only marked as removable, then syncs again (so deleted snapshots disappear remotely too, not just locally).

Both are opt-in via the `restic-backup` Compose profile, and only useful
alongside `backup` (so there's something in `./backups` for restic to pick up):

```sh
echo "COMPOSE_PROFILES=backup,restic-backup" >> .env
```

On Windows PowerShell: `Add-Content .env "COMPOSE_PROFILES=backup,restic-backup"`.

Before starting them:

1. Create `./volumes/rclone/rclone.conf` by running `rclone config` and following the prompts for whichever backend you're using. If you don't have `rclone` installed locally, run it via the same image instead:
   ```sh
   docker run --rm -it --entrypoint rclone -v "$(pwd)/volumes/rclone:/root/.config/rclone" mazzolino/restic:1.8.2 config
   ```
   (`--entrypoint rclone` is required: the image's own entrypoint tries to initialise a restic repository and ignores any command you pass. Same for every `rclone` command below; `restic` commands run with the default entrypoint and take only the restic arguments, e.g. `restore ...`, not `restic restore ...`.)
2. In `.env` (see `.env.example` for the full list):
   - `RESTIC_PASSWORD` — encrypts the local repository. Generate with `openssl rand -base64 32` and **do not lose it** — without it, the backups (local or offsite) are unrecoverable.
   - `RCLONE_REMOTE` — the remote name/path from step 1, e.g. `b2:my-bucket-name/giftamizer` or `r2:my-bucket-name/giftamizer`.

Schedule/retention (`RESTIC_BACKUP_CRON`, `RESTIC_PRUNE_CRON`,
`RESTIC_KEEP_DAYS/WEEKS/MONTHS`) default to a nightly backup at 3:30am and
prune at 4am, keeping 7 daily/4 weekly/6 monthly snapshots - tune in `.env`
if needed.

**Restoring:** if the host and `./volumes/restic-repo` are still intact, restore directly from the local repo:

```sh
docker run --rm -it \
  -e RESTIC_REPOSITORY=/data/restic-repo -e RESTIC_PASSWORD=<your-password> \
  -v "$(pwd)/volumes/restic-repo:/data/restic-repo" \
  -v "$(pwd)/restore:/restore" \
  mazzolino/restic:1.8.2 restore latest --target /restore
```

If the host itself was lost, pull the repository back down from the remote first:

```sh
docker run --rm -it --entrypoint rclone \
  -v "$(pwd)/volumes/rclone:/root/.config/rclone" \
  -v "$(pwd)/volumes/restic-repo:/data/restic-repo" \
  mazzolino/restic:1.8.2 sync "<RCLONE_REMOTE value>" /data/restic-repo
```

then run the `restic restore` command above. Either way this pulls the
latest snapshot's `./backups` and `./volumes/storage` contents into
`./restore/data/...` on the host - from there, restore the Postgres dump
with `psql`/`pg_restore` and copy the storage files back into
`./volumes/storage` (stop the `storage`/`imgproxy` containers first).
`restic snapshots` lists available snapshots if you need an earlier point
in time instead of `latest`.

## Repo layout

- `docker-compose.yml` — the full stack; this is also what production runs
- `dev/docker-compose.dev.yml` — local dev overrides (fake mail server, fresh DB volume, exposed meta port)
- `docker-compose.pg15.yml` / `docker-compose.pg17.yml` — pin the `db` image to Postgres 15 (existing un-upgraded installs) or 17 (explicit default) instead of whatever `docker-compose.yml` currently ships
- `docker-compose.logs.yml` — optional Logflare + Vector override, powers Studio's Logs page
- `docker-compose.s3.yml` — optional MinIO-backed storage override
- `run.sh` / `run.ps1` — convenience wrapper for the common `docker compose` invocations above
- `reset.sh` / `reset.ps1` — wipes containers/volumes/`.env` and starts over
- `utils/generate-keys.sh` / `utils/generate-keys.ps1` — generates a fresh `JWT_SECRET`/`ANON_KEY`/`SERVICE_ROLE_KEY` set
- `utils/upgrade-pg17.sh` — in-place Postgres 15 → 17 data upgrade for existing installs (bash-only; see its header)
- `scripts/check-schema-drift.sh` / `scripts/check-schema-drift.ps1` — diffs a fresh local install's schema against a live database (see below)
- `volumes/db/` — Postgres init scripts, run once against an empty database:
  - `roles.sql`, `jwt.sql`, `webhooks.sql`, `logs.sql`, `pooler.sql`, `realtime.sql`, `_supabase.sql` — stock Supabase setup
  - `giftamizer/00NN-*.sql` — Giftamizer's application schema, run in numeric order (see below)
- `volumes/api/kong.yml` — API gateway routing
- `volumes/auth/templates/` — auth emails (sign-up, password reset, email change), served to the auth service by Kong (`volumes/api/email-templates.conf`)
- `scripts/build-emails.mjs` — rebuilds the auth emails and the copies of the invite emails from the layout in `volumes/functions/invite/layout.js`
- `email-previews/` — every email with sample data, open `index.html`; rebuilt by `scripts/build-email-previews.mjs` (needs the frontend checkout next to this one)
- `volumes/api/kong-entrypoint.sh` — Kong's custom entrypoint (env substitution + opaque-key Lua expressions)
- `volumes/functions/` — Edge Functions (Deno)
  - `push/` — sends a phone push (FCM HTTP v1) for each new in-app notification; called by the `on_notification_push` trigger through pg_net
  - `app-update/` — tells the mobile apps whether a newer web build is available (over-the-air updates); public, listed in `PUBLIC_FUNCTIONS` in `main/index.ts`
  - `apple-link/` — keeps the Sign in with Apple token so `delete` can revoke it when an account is deleted (see Mobile apps below)
  - `delete/` — deletes the signed-in user's account; revokes their Apple token first and answers ok if the user is already gone
- `volumes/logs/vector.yml` — Vector log-routing config, used by `docker-compose.logs.yml`
- `dev/data.sql` — optional local dev seed data (empty by default)
- `dev/seed-test-data.js` — populates a running dev stack with sample users/groups/items via the real Auth/REST/Storage APIs (see above)
- `backups/` — gitignored; where the optional `db-backup` service writes to

## Mobile apps

The iOS and Android apps (the frontend repo's `docs/mobile.md`) rely on a few
backend pieces:

- **Push notifications.** `0023-device-tokens.sql` adds the `device_tokens`
  table, the `register_device_token` RPC and the `on_notification_push`
  trigger. The trigger calls the `push` function, which sends through Firebase
  Cloud Messaging for both Android and iOS. Set `FCM_SERVICE_ACCOUNT` in `.env`
  to the Firebase service-account JSON on one line; leave it blank to turn push
  off (in-app notifications keep working). For iOS, the APNs auth key is
  uploaded in the Firebase console, not here.
- **Over-the-air updates.** `0024-app-bundles.sql` adds the private
  `app-bundles` storage bucket. The `app-update` function reads
  `manifest.json` from it and hands the app a signed URL for the current web
  build. Publish a build from the frontend repo with `npm run ota:publish`
  (needs `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`); `--min-native` limits
  it to newer apps and `--pause` stops offering updates. An app still on the
  web code from its store build is only offered an update made from newer
  code: the app sends its commit time as `defaultChannel`
  (`builtin-<unix seconds>`) and the manifest carries the update's
  `commit_time`.
- **Sign in.** Sign in with Apple and Google use `APPLE_*` and `GOOGLE_*` in
  `.env`, and the app's `com.giftamizer.giftamizer://auth/callback` must be in
  `ADDITIONAL_REDIRECT_URLS`. See `.env.example`. Signing up needs no name:
  Sign in with Apple sends none, and `0026-signup-without-name.sql` makes
  `handle_new_user()` store an empty first and last name instead of failing
  (the app fills the name in right after sign-in when Apple provides it).
- **Revoking the Apple token on account deletion.** Apple requires an app that
  offers Sign in with Apple to revoke the person's Apple token when they delete
  their account. After an Apple sign-in the app sends Apple's one-time
  authorization code to `apple-link` (`action: 'link'`), which exchanges it for
  a refresh token and stores it in `apple_tokens` (`0025-apple-tokens.sql`;
  service role only, removed with the user). `delete` calls `apple-link`
  (`action: 'revoke'`) before deleting the user; if Apple is unreachable it logs
  and deletes anyway. It needs `APPLE_TEAM_ID`, `APPLE_KEY_ID` and
  `APPLE_PRIVATE_KEY` (the `.p8` on one line, each line break written as `\n`)
  in `.env`; leave them blank to skip. The key must be created with **Sign in
  with Apple** enabled and the app's App ID (`com.giftamizer.giftamizer`) as its
  primary App ID (Apple Developer > Keys). The APNs push key does not work: Apple
  answers the code exchange with `invalid_client`. A client secret is minted from
  the key on every call, so nothing here expires.
- **`APPLE_SECRET` expires.** It is a client-secret JWT Apple caps at 6 months.
  The native iOS sign-in does not use it (auth only checks the ID token's
  audience, and just needs a non-empty value to start the provider), so an
  expired one does not break the app. Regenerate it from the `.p8` if the website
  or any browser-based Apple sign-in is ever added.

To ship these to production, apply `0023` to `0026` by hand as described
below (all are safe to re-run), set `FCM_SERVICE_ACCOUNT` and the `APPLE_*`
values, and redeploy the functions (`docker compose up -d --force-recreate
--no-deps functions`; no need to restart auth or Kong).

## Updating production

`docker-entrypoint-initdb.d` scripts (everything under `volumes/db/`) only
run once, against a brand-new empty Postgres data directory — they will
**not** apply to the already-running production database. To ship a schema
change to production:

1. Write a new file, `volumes/db/giftamizer/00NN-description.sql`, describing the change.
2. Mount it in `docker-compose.yml`: add a line under the `db` service's "Giftamizer specific scripts" volumes, after the last numbered one, following the same `zzzz-00NN-...` pattern. Postgres only runs the scripts that are mounted, so a file that's in the folder but not mounted is silently skipped on fresh installs.
3. Test it locally: reset your local stack (`./reset.sh` / `.\reset.ps1`) and confirm the full script set applies cleanly, including your new file.
4. Apply the same SQL by hand to production (via the Studio SQL editor or `psql`).
5. Commit the new file and the compose change. This keeps fresh installs (local dev, disaster recovery) in sync with what's actually live, since the numbered scripts are both the historical record and the fresh-install source of truth.
6. Periodically (or after any change you're unsure got fully captured), run
   `./scripts/check-schema-drift.sh "postgres://...prod-connection-string..."`
   (or `.\scripts\check-schema-drift.ps1 "postgres://..."` on Windows)
   to diff prod's actual schema against what a fresh local install produces —
   this is exactly the kind of drift that prompted this doc.

For non-schema changes (new image versions, compose config, etc.), edit
`docker-compose.yml` directly, test locally, then on the server run
`docker compose pull` followed by `docker compose up -d` for the affected
service(s).
