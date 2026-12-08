# RFC 0001 — An opt-in directory of HybridSocial servers

| | |
|---|---|
| **Status** | Proposal — needs a maintainer decision before any implementation |
| **Author** | SalehGNUTUX (operator of bassam.social) |
| **Scope** | Instance software (small) + a new, separately hosted directory (the main decision) |
| **Prerequisite** | Accurate instance stats (`fix/instance-stats-local-only`) |

## 1. Summary

Anyone can install HybridSocial and run their own server, but there is no way for a
newcomer to find the servers that exist and pick one to join. This RFC proposes a
**project directory of HybridSocial servers**: a searchable list (name, language, topic,
how to sign up) with a "Join" button that leads to the chosen server's sign-up page.

Listing is **off by default**. A server appears only after its admin turns it on, and the
directory verifies that consent on the server's own domain, so nobody can list someone
else's server. Turning it off removes the server.

The instance-side work is small. The real decision is **where the directory lives and who
runs it** — §5 lays out three options, including one that needs no server at all: a
dedicated GitHub repository whose Actions build the directory and GitHub Pages serve it.

## 2. Why

- **Growth of the network.** Every new HybridSocial server is an island until people find
  it. A directory is how Mastodon (joinmastodon.org/servers) and others onboard people.
- **The login page already promises it.** The auth card links "Explore servers →", but the
  link goes to `/explore` (the local post feed); there is nothing to explore servers with.
- **Better than third-party lists.** Generic fediverse crawlers already find HybridSocial
  servers (NodeInfo is public), but they list them without consent, show no sign-up
  details, and — until the stats fix — show wrong numbers.

## 3. Principles

1. **Opt-in only.** A new setting, off by default. No listing without an explicit admin
   action.
2. **Consent is verified at the source.** The directory lists a domain only if that
   domain's own NodeInfo says `listed: true`. It re-checks regularly; when the flag goes
   away, the listing goes away.
3. **Server data only, never user data.** Name, domain, short description, logo, languages,
   topics, registration mode, link to rules, and (optionally, rounded) size. No accounts,
   posts, or member lists.
4. **Withdrawal is immediate on our side, prompt on the directory's.** Turning listing off
   removes the flag at once; the directory drops the server on its next check (≤ 24 h).
5. **No new tracking.** The directory never receives anything about the people who browse
   it beyond what any static page receives.

Note on privacy: a server's *existence* is already public (NodeInfo is a federation
requirement). "Off by default" therefore means *not promoted in the project directory*,
not *hidden from the fediverse* — the admin setting's help text should say so plainly.

## 4. Instance side (HybridSocial changes)

| # | Change | Where |
|---|---|---|
| 1 | Settings, group *Discovery → Directory*: `directory_listing_enabled` (**false**), `directory_topics` (list), `directory_languages` (defaults to the instance languages), `directory_show_size` (none / rounded), `directory_url` (which directory to announce to). | `Config.Registry` → admin panel renders it automatically |
| 2 | Publish consent: move NodeInfo to **2.1** and add `metadata.directory = { listed, topics, languages }` only when enabled. | `Instance.nodeinfo/0`, `NodeinfoController` |
| 3 | `GET /api/v1/instance/directory` — the listing card (name, description, logo, languages, topics, registration mode, rules URL, size bucket); **404 when listing is off**. | `InstanceController` |
| 4 | `GET /api/v1/instance/directory/peers` — domains of other HybridSocial servers this server knows (`remote_instances.software == "hybridsocial"`). Domains only; lets a crawler discover servers that never registered. Empty when listing is off. | new, small |
| 5 | (Option A only) `DirectoryAnnounceWorker`: on enable, ping the directory and re-ping daily; on disable, ask for removal. A self-ticking GenServer like the existing workers. | `application.ex` |
| 6 | Admin UI: a preview — "this is exactly what will be published" — next to the toggle. | admin settings |
| 7 | `/servers` page (in the app and for signed-out visitors): search, filter by language / topic / open registrations, cards with **Join** → `https://<domain>/register`. Point "Explore servers" there. | frontend |

Prerequisite already submitted: **accurate stats** — NodeInfo and `/api/v1/instance`
counted every remote account and post the server had seen as its own (bassam.social
reported 35,233 users with 36 active). Any directory would have shown those numbers.

## 5. Where the directory lives — the decision

### Option A — A directory service run by the project
A small web service (could be Phoenix) with a database, a verifier/crawler, a JSON API
(`GET /api/servers?q=&lang=&topic=&open=`) and a website.
- ✅ Instant updates, rich search, moderation tools.
- ❌ Needs a host, a domain, monitoring, backups and someone on call. Ongoing cost.

### Option B — Decentralised: every server lists its siblings
Each instance shows, on its own `/servers` page, the HybridSocial servers it knows that
have opted in (item 4 + a consent check).
- ✅ No central infrastructure at all.
- ❌ Each server sees only part of the network; no single canonical list.

### Option C — A dedicated GitHub repository (recommended to start)
A new repository, e.g. `qfiber/hybridsocial-directory`:

```
hybridsocial-directory/
├── seeds.txt                 # domains to start from (added via an issue form)
├── servers.json              # generated: the verified listing
├── site/                     # static search page (reads servers.json)
└── .github/
    ├── ISSUE_TEMPLATE/add-server.yml   # "Add my server" form: just the domain
    └── workflows/
        ├── crawl.yml         # cron (e.g. every 6 h)
        └── add-server.yml    # on new issue: verify, add to seeds, close
```

How it works:
1. **Discovery.** `crawl.yml` starts from `seeds.txt`, asks each listed server for
   `/api/v1/instance/directory/peers`, and follows new HybridSocial domains it learns.
2. **Consent.** For every candidate it reads `/.well-known/nodeinfo` and lists the server
   only if `software.name == "hybridsocial"` **and** `metadata.directory.listed == true`,
   over valid HTTPS.
3. **Card.** It fetches `/api/v1/instance/directory` for the details.
4. **Publish.** It commits `servers.json` and the site; **GitHub Pages** serves both. The
   JSON is the API every HybridSocial `/servers` page reads.
5. **Joining the list** needs no pull request: an admin opens the *Add my server* issue
   with their domain; a workflow checks the consent flag, appends the domain to
   `seeds.txt` and closes the issue. A server that turns listing off disappears on the
   next crawl.

- ✅ **No server to run, no hosting cost**, full history of every change in git, the
  moderation tools of GitHub (issues, blocklist file, branch protection), easy for anyone
  to audit.
- ✅ Can migrate to Option A later without touching instances: same NodeInfo flag, same
  card endpoint, only the JSON URL changes.
- ❌ Updates every few hours, not instantly; GitHub Pages limits (fine at this scale).

**Recommendation:** ship the instance side (§4, items 1–4, 6–7) and Option C first; keep
Option A for when the network outgrows it. Option B can be added later as a fallback that
works even if the central list is down.

## 6. Abuse and quality

- Listing criteria checked by the crawler: valid HTTPS, reachable, recent HybridSocial
  version, published rules, contact address.
- `blocklist.txt` in the directory repo (domains the project will not list), plus a
  *Report a server* issue form.
- Per-domain rate limits on the crawler; it identifies itself with a clear User-Agent.
- Size shown only as a bucket (e.g. "100+"), and only if the admin allows it.

## 7. What we need from the maintainer

- [ ] Agree with the feature and the opt-in principles (§3).
- [ ] Choose the hosting option (A / **C** / B) and, for C, create the repository
      (`qfiber/hybridsocial-directory` or another name).
- [ ] Decide who reviews reports and owns `blocklist.txt`.
- [ ] Decide the default `directory_url` shipped with the software.
- [ ] Agree on the listing fields (§4 item 3) and the topic list.

Once decided, the implementation can be split into small PRs: settings + NodeInfo flag →
card and peers endpoints → admin preview → `/servers` page → directory repository.

## 8. Rough effort

| Part | Estimate |
|---|---|
| Instance settings, NodeInfo 2.1 flag, card + peers endpoints, tests | 3–5 days |
| Admin preview + `/servers` page | 2–3 days |
| Option C repository (crawler workflow, issue workflow, static page) | 1–2 days |
| Option A service (if chosen instead) | 1–2 weeks + ongoing operations |
