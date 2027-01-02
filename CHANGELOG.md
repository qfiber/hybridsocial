# Changelog

HybridSocial uses calendar versioning: `YYYY.MM.N`, where `N` counts releases
within the month from 0. The running build's commit is shown alongside the
version (site footer, admin service panel, `/api/v1/instance/info`).

## Unreleased

### Before you upgrade
- Behind Cloudflare, add `CADDY_PROTOCOLS=h1` to `.env` and recreate the `caddy`
  container. Without it, a large video that a browser stops reading can hold up
  other requests: feeds keep loading, and a saved post looks like it failed.
- Accounts that were deleted more than 30 days ago are now erased for good, including
  those deleted before this version, within an hour of the upgrade. To look at them first,
  set `deleted_account_retention_days` to 0 (Settings, Data retention) **before** upgrading.

### Accounts
- "Delete account" keeps its promise: 30 days later the account's posts, files, email,
  sign-ins and profile are erased. Until now the account was only hidden. The text beside the
  button no longer says that signing in cancels it, which never worked.

### Web
- On the sign-in page, "Create a server" opens the hosting page on hybridsocial.dev and
  "Explore servers" its list of servers. Before, they led to sign-up and to a missing page.
- Sending a post or reply again after a connection error no longer publishes it twice.
- A large video from another server no longer holds up everything else on a slow
  connection: it is sent in pieces.
- Reloading Home right after posting or deleting shows the change, and Delete says so
  when it didn't work.
- Enter in an Arabic or Hebrew post, reply or message puts the cursor on the right of the
  new line, not on the left, and long text no longer touches the scrollbar.
- Dialogs opened from a post cover the page instead of just the post.
- The new HybridSocial logo and icons, where a server hasn't uploaded its own.
- Donations: Nano (XNO) addresses.

### Federation
- Posts no longer go to accounts that their server switched off, and other
  followers on that server no longer miss them because of it.
- Boosts from bird.makeup, which sends the whole post in the boost, are shown.
- A profile update from another server is accepted with a name over 50 characters.
- Deliveries from a server that doesn't answer us for a while are accepted with
  the key we last had from it, for up to a week.

## 2026.12.2

### Before you upgrade
- An account with a security key is now asked for it after its password. Tell
  people who have a single key to add a second one first, and to remove a key they
  no longer have. Staff can remove a lost key with "Disable 2FA" on the user's page
  in the admin panel (#421).
- The database is migrated on the way. Back it up first.

### Security
- Signing in with a password asks for the security key if the account has one.
  Before, the password was enough unless an authenticator app was on too (#421).
- The limit of 10 wrong two-factor codes in 15 minutes also covers unlocking the
  admin panel and turning two-factor on or off (#420).
- That limit, and the block on using a code twice, hold while Valkey is away
  (#419).

### Reliability
- Security keys work while Valkey is away, for signing in and for unlocking the
  admin panel (#421).

### Accounts
- Signing in with a security key takes a username as well as an email (#421).
- The security settings show a message instead of a raw code when a two-factor
  code is refused (#420).

## 2026.12.1

Upgrade as usual; there is no database migration.

### Reliability
- The server keeps running while NATS is away, and reconnects. Before, losing
  NATS stopped the whole backend (#417).
- A Valkey or OpenSearch that hangs without answering no longer makes every page
  or search wait for it.

### Accounts
- Several accounts stay signed in in one browser, and the account menu switches
  between them without a password. Logging out ends the current one only (#416).

### Stories
- Every tile has a dash for each story: in the server's colour until seen, then
  grey (#415, #416).
- Video stories show a preview image instead of a first frame that is often
  black, and your own tile says when you have a story up (#415).
- Deleting a story by hand deletes its file too. Before, whoever had the link
  could still open it (#415).

### Email
- A server whose logo is an SVG gets a PNG of it for its emails by itself.

## 2026.12.0

### Before you upgrade
- `docker compose pull && docker compose up -d` after `git pull`, as before; the
  database is migrated on the way. Back it up first.
- The `latest` images are now the newest release instead of the newest commit.
  `IMAGE_TAG` also takes a release, such as `v2026.12.0`.
- On Debian and Ubuntu, set `SSH_LOG=/var/log/auth.log` in `.env` (`/dev/null` if
  there is no such file), so that CrowdSec sees password guessing over SSH.
- `MAIL_FROM` now works. It is the sender while the admin panel names none.

### Installing
- `sudo ./install.sh` asks a few questions, starts everything and creates the
  owner's account (#414).
- New servers get their default settings by themselves, and the owner no longer
  has to be promoted by hand (#414).

### Notifications
- Push for phones: Google and UnifiedPush directly, and Apple through the new
  relay in `push-relay/`. Pushes are queued and retried, and no longer replace
  each other while a phone is offline. Direct messages are pushed, without their
  text (#396).
- `@everyone` and `@الكل` notify all of an account's local followers, once a day
  unless the server changes it (#411).
- A grouped notification center (#339), and an optional daily or weekly email of
  what is unread (#318).

### Features
- A "Shared" tab on Explore for posts that local members boosted (#342), and
  Boosts and Replies tabs on profiles.
- Voice messages show their waveform and have a player; direct messages can be
  marked unread (#299).
- Comments open in a sheet next to the post. Replies can be nested or flat
  (#316), and feeds compact (#315).
- Redesigned settings, saved as you change them, with search.
- Redesigned admin panel: search, changed settings, an editor for every setting,
  permissions per group.
- Much more of the site is translated to Arabic.

### Security
- Two rounds of fixes to sign-in, roles, suspensions, visibility, uploads,
  outgoing requests and federation. Every server should upgrade.

### Federation
- Incoming activities are queued, so a restart loses none.
- CrowdSec no longer bans other servers for refused deliveries, nor Mastodon apps
  for loading images.
- Boosts federate, and long activity ids are stored.

### Performance
- Faster timelines, profiles, Streams, busy hashtags and long threads, with
  matching database indexes.
- Pages load less: smaller fonts, dialogs and admin tools on demand, one live
  connection per tab.
- Uploads are handled from disk instead of memory (#404).

## 2026.11.0

First versioned release. Before this, every build reported the `mix new`
default, `0.1.0`.

### Federation
- Inbound deliveries from Mastodon servers running secure mode (authorized
  fetch), including mastodon.social, mastodon.online and kolektiva.social, are
  verified again: the key fetch is signed and cached, the instance actor
  (`/actor`) is routed and resolvable over WebFinger, including under former
  host names (#273, #274, #275, #276).
- Post object ids (`/posts/:id`, `/dm/:id`) are reachable by peers, so reply
  chains and quotes resolve (#271); browsers opening them are redirected to the
  post page (#280).
- RFC 9421 HTTP Message Signatures are verified on inbound requests (#281).
- Failed deliveries are retried on transient errors, never resurrecting
  deleted posts or undone actions (#279); no delivery rows are queued for peers
  whose circuit is open (#272).
- Image-only remote posts are kept (#269); remote ids and URLs longer than 255
  characters are stored (#268).

### Features
- Timed posts that delete themselves, tier-gated (#262).
- Trust levels: new accounts can't post links or DM strangers until established
  (#263). Group DMs respect blocks, DM preferences and an opt-in (#265).

### Media and privacy
- The media proxy shows an "Image not available" placeholder when the source
  refuses (#277) and serves media with its cache disabled (#270).
- Remote avatars, banners, link-card images and custom emoji load through the
  media proxy instead of straight from their origin, so viewers' IP addresses
  aren't exposed to third-party servers (#282).
