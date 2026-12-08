<p align="center">
  <img src="docs/assets/logo.svg" alt="HybridSocial logo" width="180">
</p>

<h1 align="center">HybridSocial</h1>

<p align="center">
  A self-hosted social platform that federates over <a href="https://www.w3.org/TR/activitypub/">ActivityPub</a>.
</p>

<p align="center">
  <img src="docs/assets/demo.png" alt="HybridSocial platform demo" width="800">
</p>

## Status

Version `2026.11.0` (CalVer, see [CHANGELOG.md](CHANGELOG.md)). In active development. The web
app is the only client; a mobile app is planned but not started.
Expect breaking changes between releases. AGPL v3.

## How it works

- **ActivityPub is a transport, not the data model.** Posts, groups, pages and DMs live in an
  internal schema built for the features; AP objects are generated from it on the way out and
  mapped into it on the way in. Actor URLs use UUIDs, so handle changes don't break federation.
- **The backend is authoritative.** All permission and visibility checks happen server-side. The
  frontend is a plain API client using a Mastodon-compatible REST API (it reports
  `2.7.2 (compatible; …)`), so some Mastodon clients work against it too.
- **Settings live in the database.** Limits, features and integrations are edited in the admin
  panel at runtime. Environment variables cover infrastructure only.
- **Events** go through NATS JetStream (durable) and Phoenix PubSub (real-time SSE/WebSocket).
  Periodic jobs are self-scheduling GenServers; there is no job queue library.

## Features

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

## Stack

| Part | Technology |
|------|------------|
| Backend | Elixir 1.18 / OTP 28, Phoenix (JSON API only) |
| Frontend | SvelteKit 2, Svelte 5 |
| Database | PostgreSQL 17 |
| Cache | Valkey 8 |
| Events | NATS JetStream |
| Search | PostgreSQL full-text by default; OpenSearch or Meilisearch optional |
| Media | Local disk or S3-compatible storage; libvips, ffmpeg |
| Edge | Caddy with Coraza WAF (OWASP CRS), CrowdSec |
| Email | SMTP or Resend |

## Development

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

## Deployment

CI publishes `ghcr.io/qfiber/hybridsocial-{backend,frontend,caddy}` images on every push to
`main`, tagged by commit SHA and `latest`. A server needs only `docker-compose-production.yml`,
the `caddy-conf/` and `crowdsec/` config, and a `.env`:

```bash
# .env: IMAGE_TAG=<commit sha>, plus the variables below
docker compose -f docker-compose-production.yml pull
docker compose -f docker-compose-production.yml run --rm backend-migrate   # migrations don't run at boot
docker compose -f docker-compose-production.yml up -d
```

Roll back by setting an older `IMAGE_TAG` and repeating. Multiple backend nodes can cluster via
`DNS_CLUSTER_QUERY`; media must then be on S3.

Main environment variables: `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`, `FRONTEND_URL`,
`VALKEY_URL`, `NATS_URL`, `DATA_ENCRYPTION_KEY` and `MESSAGE_ENCRYPTION_KEY` (back these up;
encrypted data is unrecoverable without them), `S3_*`, `SMTP_*` or `RESEND_API_KEY`,
`SEARCH_BACKEND`/`OPENSEARCH_URL`.

Caddy serves HTTP/3, which needs larger UDP buffers than Linux defaults. On the host:

```bash
printf 'net.core.rmem_max=7500000\nnet.core.wmem_max=7500000\n' | sudo tee /etc/sysctl.d/99-quic-buffers.conf
sudo sysctl --system
```

## Docs

- [docs/SPEC.md](docs/SPEC.md): product and architecture spec (partly aspirational; the code wins)
- [CLAUDE.md](CLAUDE.md): working notes on architecture and conventions
- [CHANGELOG.md](CHANGELOG.md)

## License

[AGPL v3](LICENSE). If you run a modified version as a network service, you must publish the
modified source.
