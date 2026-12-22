<p align="center">
  <img src="docs/assets/logo.svg" alt="HybridSocial logo" width="180">
</p>

<h1 align="center">HybridSocial</h1>

<p align="center">
  <b>Your own social network, federated with the rest of the fediverse.</b><br>
  Self-hosted, speaks <a href="https://www.w3.org/TR/activitypub/">ActivityPub</a>, configured from an admin panel.
</p>

<p align="center">
  <a href="https://github.com/qfiber/hybridsocial/actions/workflows/ci.yml"><img src="https://github.com/qfiber/hybridsocial/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="License: AGPL v3"></a>
  <img src="https://img.shields.io/badge/Elixir-1.18-4B275F" alt="Elixir 1.18">
  <img src="https://img.shields.io/badge/SvelteKit-2-FF3E00" alt="SvelteKit 2">
</p>

<p align="center">
  <a href="#-install">Install</a> ·
  <a href="#-admin-command-line">Admin CLI</a> ·
  <a href="#-features">Features</a> ·
  <a href="#-how-it-works">How it works</a> ·
  <a href="#-development">Development</a>
</p>

<p align="center">
  <img src="docs/assets/demo.png" alt="HybridSocial platform demo" width="800">
</p>

> [!NOTE]
> Version `2026.11.0` (CalVer, see the [changelog](CHANGELOG.md)). In active development, so expect
> breaking changes between releases. The web app is the only client; a mobile app is planned.

## 🚀 Install

For a public instance on your own server. Everything runs in Docker from prebuilt images, so
you don't need Elixir or Node.

**You need**

- A Linux server on **x86-64** (no ARM images yet) with at least 4 GB of RAM and 20 GB of disk
- A domain with a DNS record pointing at the server. Choose it carefully: it is part of every
  account's federated address and can't be changed later
- Ports 80 and 443 (TCP) and 443 (UDP) open
- Docker with the Compose plugin, plus `git` and `openssl`

```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"   # then log out and back in
```

### 1. Configure

```bash
git clone https://github.com/qfiber/hybridsocial.git && cd hybridsocial
cp .env.production.example .env
nano .env
```

Set `DOMAIN`, and pick how TLS works with `CADDY_TLS` (no certbot needed):

| Setup | Value |
|---|---|
| Domain proxied through Cloudflare, SSL mode "Full" | `CADDY_TLS=internal` (default) |
| Server reachable directly | `CADDY_TLS=you@example.com` (Let's Encrypt, renewed automatically) |

Then generate the passwords and keys:

```bash
sh docker/generate-secrets.sh .env
```

> [!IMPORTANT]
> **Back up `.env` somewhere safe.** If you lose `DATA_ENCRYPTION_KEY` or
> `MESSAGE_ENCRYPTION_KEY`, the data encrypted with them is unrecoverable.

### 2. Start

```bash
docker compose pull
docker compose up -d              # also runs the database migrations
docker compose exec backend bin/hybridsocial eval "Hybridsocial.Release.setup()"   # default settings, once
docker compose restart backend    # so it reads them
docker compose ps
```

The first start takes a few minutes. `backend`, `frontend` and `caddy` should be `Up` and
`backend-migrate` should have exited with code 0. Then open `https://your-domain`.

### 3. Create the first admin

There is no default admin account. Register a normal account in the web UI (handles such as
`admin` and `owner` are reserved), then run this with your handle. It confirms your email, so
it works before email is set up:

```bash
docker compose exec backend bin/hybridsocial rpc '
  id = Hybridsocial.Repo.get_by!(Hybridsocial.Accounts.Identity, handle: "your_handle").id
  Hybridsocial.Accounts.admin_confirm_email(id) |> IO.inspect()
  Hybridsocial.Auth.RBAC.setup_owner(id) |> IO.inspect()
'
```

Both lines should print `{:ok, ...}`. Log in, **turn on two-factor authentication** in your
account settings (the admin panel refuses access without it), then open `/admin`.

### 4. Set up email

Do this before other people sign up: new accounts must confirm their email address. Fill in
either SMTP (STARTTLS, port 587) or a [Resend](https://resend.com) key in `.env`:

```bash
SMTP_HOST=smtp.example.com
SMTP_PORT=587
SMTP_USER=...
SMTP_PASSWORD=...
# or instead of SMTP:
RESEND_API_KEY=...
```

Run `docker compose up -d` to apply it. Then, in the admin panel, set both the **contact email**
(general settings; the sender of account email) and the **From address** on the Email page (the
sender of the test message) to an address your provider lets you send from, and send a test.

### If something doesn't work

```bash
docker compose ps                          # anything "Restarting"?
docker compose logs --tail=50 backend      # or caddy, frontend
```

- **502 from the site:** the backend is still starting or keeps restarting; check its logs.
- **Certificate warning:** `CADDY_TLS=internal` is self-signed. Use Cloudflare or set your email.
- **No confirmation email:** see step 4, or confirm the account from the admin panel.

### Upgrading

```bash
git pull
docker compose pull
docker compose up -d
```

To pin a version, set `IMAGE_TAG=<commit sha>` in `.env`; to roll back, set an older one and
repeat the last two commands.

### Optional

Uploads are stored on the server by default; set `S3_*` for object storage, which is required
when running several backend nodes (clustered through `DNS_CLUSTER_QUERY`).

Caddy serves HTTP/3, which needs larger UDP buffers than Linux defaults. On the host:

```bash
printf 'net.core.rmem_max=7500000\nnet.core.wmem_max=7500000\n' | sudo tee /etc/sysctl.d/99-quic-buffers.conf
sudo sysctl --system
```

## 🛠 Admin command line

Day-to-day administration lives in the admin panel. These are for when you can't get in, or
prefer a terminal. Load the helper once per shell session, from the install directory:

```bash
source scripts/hs.sh
```

`hs` runs one expression inside the running backend and prints the result (`:ok` or
`{:ok, ...}` means it worked). Replace `alice` with the account's handle, without the `@`.

### Passwords and sign-in

```bash
# Reset a password: prints a new random one and signs the user out everywhere
hs 'pw = Base.url_encode64(:crypto.strong_rand_bytes(18))
    {:ok, _} = Accounts.admin_force_password(find.("alice").id, pw)
    IO.puts("New password: " <> pw)'

# Or email them a reset link (needs email set up)
hs 'Accounts.admin_send_password_reset_email(find.("alice").id)'

# Sign out of every session and app (prints how many were ended, as {count, nil})
hs 'Accounts.admin_revoke_all_tokens(find.("alice").id)'
```

### Two-factor authentication

```bash
# Lost authenticator app: remove TOTP and recovery codes
hs 'Accounts.admin_disable_2fa(find.("alice").id)'

# Lost security key or passkey: remove all of them
hs 'id = find.("alice").id
    Enum.each(Webauthn.list_credentials(id), &Webauthn.delete_credential(&1.id, id))'
```

Staff must turn 2FA back on before the admin panel lets them in again.

### Accounts

```bash
# Create a confirmed account with a random password
hs 'pw = Base.url_encode64(:crypto.strong_rand_bytes(18))
    {:ok, _} = Accounts.admin_create_user(%{"handle" => "alice", "email" => "alice@example.com",
      "password" => pw, "password_confirmation" => pw, "auto_confirm" => true})
    IO.puts("Password: " <> pw)'

# Look an account up
hs 'Map.take(find.("alice"), [:id, :handle, :is_suspended, :is_silenced, :deleted_at])'

hs 'Accounts.admin_confirm_email(find.("alice").id)'                      # confirm email
hs 'Accounts.approve_account(find.("alice").id)'                          # approve a pending sign-up
hs 'Accounts.admin_change_email(find.("alice").id, "new@example.com")'    # change email
hs 'Accounts.suspend_identity(find.("alice"))'                            # suspend (and their bots, pages)
hs 'Accounts.unsuspend_identity(find.("alice"))'
hs 'Accounts.silence_identity(find.("alice"))'                            # hide from public timelines
hs 'Accounts.unsilence_identity(find.("alice"))'
```

### Admins and moderators

Roles: `owner`, `admin`, `moderator`, `community_manager`. To make a new admin, create the
account above and then give it a role.

```bash
hs 'RBAC.assign_role(find.("alice").id, "admin", find.("alice").id)'     # grant
hs 'RBAC.revoke_role(find.("alice").id, "admin", nil)'                   # revoke

# Who is staff?
hs 'Repo.all(from ir in IdentityRole,
      join: r in Role, on: r.id == ir.role_id,
      join: i in Accounts.Identity, on: i.id == ir.identity_id,
      select: {i.handle, r.name})'
```

### Instance settings

```bash
hs 'Config.get("registration_mode", "open")'
hs 'Config.set("registration_mode", "closed")'          # "open", "approval" or "closed"
hs 'Config.set("require_email_confirmation", false)'    # if you have no email yet
hs 'Hybridsocial.Mailer.send_test("you@example.com")'   # test outgoing mail
```

### Server and data

```bash
docker compose ps                          # status
docker compose logs -f --tail=100 backend  # follow logs
docker compose restart backend
docker compose exec backend bin/hybridsocial remote      # interactive console

# Back up the database and uploads (also keep a copy of .env)
docker compose exec -T postgresql sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > db.dump
docker compose cp backend:/app/uploads ./uploads-backup

# Restore the database (overwrites current data)
docker compose stop backend
docker compose exec -T postgresql sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists' < db.dump
docker compose start backend

# Someone (maybe you) is blocked by CrowdSec
docker compose exec crowdsec cscli decisions list
docker compose exec crowdsec cscli decisions delete --ip 203.0.113.7
```

## ✨ Features

**Posting.** Markdown (level depends on the account's tier), media, polls, content warnings,
quotes, boosts, edits, drafts, scheduled posts, self-deleting timed posts, stories, bookmarks,
pins, lists, hashtags, custom emoji. Seven reaction types (like, love, care, angry, sad, lol,
wow). Post translation through a configurable provider (LibreTranslate by default).

**Communities.** Groups (public, private, local-only; open, screening, approval or invite-only
joins; member/moderator/admin/owner roles). Pages are separate organization identities with
their own editor/moderator/admin roles and post under their own name.

**Messaging.** 1:1 DMs, federated as direct statuses. Group DMs exist but are off by default.

**Feeds.** Home in three orderings: chronological, algorithmic ("For You") and top. Local, global,
hashtag, list, group and page timelines. An Explore tab with precomputed trending posts, tags and
accounts. Streams, a vertical short-video feed. Keyset pagination throughout.

**Federation.** Inbox with origin/containment checks, HTTP Signatures (draft-cavage and RFC 9421),
signed fetch, works with Mastodon secure mode. WebFinger, NodeInfo, instance actor, relays,
account migration (`Move`), per-domain policies (silence, suspend, reject media, force NSFW) and
MRF-style rewrite filters. Outbound delivery has retries, dedup, dead letters and a per-domain
circuit breaker. Tested against Mastodon; other implementations less so.

**Accounts and security.** Passwords, TOTP 2FA with recovery codes, passkeys (WebAuthn),
OAuth2 + PKCE for apps, session management. Registration can require email confirmation,
proof-of-work, captcha (Turnstile or hCaptcha) and approval. New accounts start at a low trust
level that blocks links and DMs to strangers until established. Private keys, TOTP secrets and
emails are encrypted at rest (AES-256-GCM). Uploads are type-checked by magic bytes, stripped of
EXIF, and optionally scanned with ClamAV. Unlocked local profiles are viewable logged out (admin
can disable); search indexing follows the account's discoverable flag.

**Moderation and admin.** Reports, role-based access control with custom roles, IP and email
domain blocks, content filters, audit log. Staff removals of posts, groups and pages are recorded
as takedowns, with owner notification, a 60-day appeal window and restore-on-appeal. The admin
panel covers users, federation (known instances, delivery queue), settings, theme (light and
dark palettes), announcements, site pages, and encrypted database backups.

**Data.** Account export, follow/block/mute import, account deletion. Mix tasks import users,
posts and follows from a Pleroma database. Mastodon data import is not implemented.

**Monetization (optional, off unless configured).** Tiers that raise per-account limits,
verification badges, donations, and paid profile promotion, through Stripe, PayPal or BTCPay.
An ads module exists on the backend with no frontend UI.

**Interface.** Web push, installable PWA, dark mode, 14 locales with RTL support (English is
complete; the rest are partial and fall back to English).

## 🧩 How it works

- **ActivityPub is a transport, not the data model.** Posts, groups, pages and DMs live in an
  internal schema built for the features; AP objects are generated from it on the way out and
  mapped into it on the way in. Actor URLs use UUIDs, so handle changes don't break federation.
- **The backend is authoritative.** All permission and visibility checks happen server-side. The
  frontend is a plain API client using a Mastodon-compatible REST API (it reports
  `2.7.2 (compatible; …)`), so some Mastodon clients work against it too.
- **Settings live in the database.** Limits, features and integrations are edited in the admin
  panel at runtime. Environment variables cover infrastructure only.
- **Live events** go through Phoenix PubSub (SSE/WebSocket) and NATS between servers. Work that must
  survive a restart, such as federation deliveries, is queued in PostgreSQL.
  Periodic jobs are self-scheduling GenServers; there is no job queue library.

### Stack

| Part | Technology |
|------|------------|
| Backend | Elixir 1.18 / OTP 28, Phoenix (JSON API only) |
| Frontend | SvelteKit 2, Svelte 5 |
| Database | PostgreSQL 17 |
| Cache | Valkey 8 |
| Events | NATS |
| Search | PostgreSQL full-text by default; OpenSearch or Meilisearch optional |
| Media | Local disk or S3-compatible storage; libvips, ffmpeg |
| Edge | Caddy with Coraza WAF (OWASP CRS), CrowdSec |
| Email | SMTP or Resend |

## 💻 Development

Requires Elixir 1.18+, Node.js 22+ and Docker.

```bash
git clone https://github.com/qfiber/hybridsocial.git && cd hybridsocial
docker compose up -d                 # PostgreSQL, Valkey, NATS, OpenSearch

cd backend
mix deps.get && mix ecto.setup       # create, migrate, seed default settings
mix phx.server                       # http://localhost:4000

cd ../frontend
npm ci
VITE_API_URL=http://localhost:4000 npm run dev   # http://localhost:5173
```

Register in the UI, then make the account the instance owner:

```bash
cd backend
mix run -e '
  import Ecto.Query
  alias Hybridsocial.{Repo, Accounts.Identity, Auth.RBAC}
  id = Identity |> where(handle: "your_handle") |> Repo.one!()
  RBAC.assign_role(id.id, "owner", id.id)
'
```

Before opening a PR: `mix precommit` in `backend/` (compile with warnings as errors, format,
tests), and `npm run check` plus `node scripts/check-i18n.mjs` in `frontend/`. CI also runs
`credo --strict`, `sobelow` and `deps.audit`. The backend has about 2,200 tests; the frontend has
no unit tests, only type and a11y checks.

## 📚 Docs

- [docs/SPEC.md](docs/SPEC.md): product and architecture spec (partly aspirational; the code wins)
- [Push relay](push-relay/README.md): only for those who publish their own iPhone app
- [CLAUDE.md](CLAUDE.md): working notes on architecture and conventions
- [CHANGELOG.md](CHANGELOG.md)

## 📄 License

[AGPL v3](LICENSE). If you run a modified version as a network service, you must publish the
modified source.
