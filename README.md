# mesh-router-template-root

Template docker-compose configuration for PCS (Private Cloud Server) instances.

## Purpose

The template every nsl.sh box runs (a managed Yundera PCS runs it too, installed by
`Yundera/template-root`), and its installer `install.sh`.

## Install

On a fresh Debian 13 server, as root, at a terminal:

```bash
curl -fsSL https://nsl.sh/manage/install.sh | bash
# staging mesh (inojob.com): the backend is named, the script defaults to nsl.sh
curl -fsSL https://inojob.com/manage/main/install.sh | bash -s -- --backend https://inojob.com
```

There is no account. An **owner key** proves the domain is yours: the first install
makes one on the server, in a throwaway container (`ghcr.io/nsl-sh/nsl-cli`), and shows it
once as 24 words and a QR code, or takes the one you already have (its words, or the
key from the old nsl.sh dashboard). The key is never stored, on the server or the box.
Then come the name (checked live), the login and the email, a summary and one
confirmation; after it the name is claimed with a signature from the key
(`POST /owner/v1/claim`), the box's `PROVIDER_STR` is the claim's answer, and the rest
runs unattended. With an existing key that already owns the name (reinstall, new
server), nothing is claimed: the key signs a `PROVIDER_STR` for it. Docker is installed
first when missing (the key tool runs in it).

Keep the words: they are the only way to rotate the key (if the box is compromised:
the old `PROVIDER_STR` stops working), release or move the domain:
`docker run --rm -it ghcr.io/nsl-sh/nsl-cli help`.

Without a terminal (CI, an operator's provisioning), make the claim where the key is
held and pass its result:

```bash
docker run --rm -it ghcr.io/nsl-sh/nsl-cli keygen
echo "<24 words>" | docker run --rm -i ghcr.io/nsl-sh/nsl-cli claim alice --backend https://nsl.sh
curl -fsSL https://nsl.sh/manage/install.sh | bash -s -- --provider "<printed>" --domain alice.nsl.sh --yes
```

A re-run updates the box and asks nothing about keys (see [Manual update](#manual-update-installsh-with-no-arguments)).

## Stacks

The template deploys four compose stacks. Each has a README next to its compose file
that covers what the services do, how their config is rendered, what is state and
what is cache, and the known traps. The self-check copies each README into the
stack's folder on the box, next to the running compose file.

| Stack | Services | Source | On the box |
|---|---|---|---|
| `mesh` | mesh-router-tunnel, -agent, -caddy, smtp, mesh-console | `docker-compose.yml`, `Caddyfile` | `/DATA/AppData/mesh` — [README](stacks/mesh/README.md) |
| `auth` | dex, authelia, auth-registrar, auth-console | `stacks/auth/` | `/DATA/AppData/auth` — [README](stacks/auth/README.md) |
| `maison` | maison (gate), maison-app | `stacks/maison/` | `/DATA/AppData/maison` — [README](stacks/maison/README.md) |

Every stack joins the shared `pcs` bridge network as `external: true`. The self-check
creates that network (`ensure_pcs_network` in `scripts/library/common.sh`) before the
first stack comes up, so no stack owns it and the stacks can start in any order.
Requests reach the box through `mesh-router-tunnel` or `mesh-router-agent`, which hand
them to `mesh-router-caddy`. Caddy routes each hostname to a container using
the `caddy_*` labels on that container.

## Claiming the login

A newly-installed server seeds its owner account **unclaimed** — the account exists
but is disabled, and has **no Local Account connector** until it is claimed. With no
other connector either, Dex cannot start, so it is simply not running: every app's
sign-in page says sign-in is unavailable.
That is deliberate: there is no default password to guess, and nothing advertises a
login that cannot work.

`install.sh` normally claims it for you — it asks for a username and password before
it starts (a blank password mints one), or takes `--claim-user` / `--claim-password`,
or mints one with `--generate`. A minted password is printed once at the end; on an
interactive run it goes to the terminal only, never into the install log. A box that
was updated rather than installed (the nightly self-check, `--yes` with no
credentials) stays unclaimed until you claim it over SSH:

```bash
# choose your own password
printf '%s' 'your-password' | \
  sudo /DATA/AppData/mesh/scripts/tools/authelia-user-manager.sh claim <username>

# or have one minted and printed once
sudo /DATA/AppData/mesh/scripts/tools/authelia-user-manager.sh claim --generate <username>
```

The username you pick becomes the OIDC `preferred_username` every app keys its
per-user account on, so it is free to choose now and expensive to change later —
`claim` refuses to run twice without `--force`, and there is no rename verb. The same
script also does `list`, `add`, `delete`, `set-password` and `set-email`.

This password is yours alone. The box has no app-wide password any more: the old
`DEFAULT_PWD` / `$APP_DEFAULT_PASSWORD` is retired, and each app generates its own
secrets (see "Retired: `DEFAULT_PWD`" below).

## Usage

Variables are replaced by mesh-dashboard when generating user configurations:

```javascript
const userConfig = template
  .replace('%PROVIDER_STR%', `${backendUrl},${userId},${signature}`)
  .replace('%PUBLIC_IP%', userPublicIp)
  .replace('%REF_DOMAIN%', `${username}.${serverDomain}`)
  .replace('%DATA_ROOT%', '/data')
  .replace('%EMAIL%', userEmail);
```

## Update channels

Installs follow an **update channel** — a branch of this repo:

| Channel | Branch | Who | How to select |
|---------|--------|-----|----------------|
| `stable` (default) | `stable` | end users | nothing — it's the default |
| `main` (dev) | `main` | developers/testing | `install.sh --channel main` (or `-Channel main` on Windows) |

The channel is a convenience: it is resolved to a full URL at install time and persisted
to `.env` as **`UPDATE_URL`**, which the nightly self-check reads back — so a box keeps
updating from the source it was installed with instead of drifting onto another branch.
Point it anywhere with `install.sh --update-url <tarball>` (forks, tags, mirrors), or edit
`UPDATE_URL` directly afterwards.

Re-running `install.sh` reads `UPDATE_URL` back too, so **omit `--channel` on a re-run**
unless you actually want to switch channels — passing it is what moves a box between
branches. The resolution order is `--update-url` → `--channel` (only when passed) →
`UPDATE_URL`/`MESH_TEMPLATE_URL` in the environment → `UPDATE_URL`/`MESH_TEMPLATE_URL` in
`.env` → the default channel. Environment variables outrank `.env` so that
`UPDATE_URL=file:///... sudo -E bash install.sh` still works for testing a local template
tree on a real box.

`UPDATE_URL` is the same key name and shape `Yundera/template-root` uses, and the one
`settings-center-app`'s update-channel panel reads and writes — that alignment is the point
(see [doc/alignment-with-template-root.md](doc/alignment-with-template-root.md)). One
difference remains: this template ships `.tar.gz`, `template-root` ships `.zip`. A `.zip`
URL is rejected with an explicit message rather than failing inside `tar`.

`MESH_UPDATE_CHANNEL` and `MESH_TEMPLATE_URL` are the pre-rename keys. They are still read
as fallbacks for one release, and `scripts/migrations/2026-08-02-02-rename-update-url.sh`
converts them in place.

Promote dev → users by merging `main` into `stable`.

## Publishing updates

The public install command is a short link on the zone's apex:

```bash
curl -fsSL https://nsl.sh/manage/install.sh | bash          # stable (default)
curl -fsSL https://nsl.sh/manage/stable/install.sh | bash   # same, channel spelled out
curl -fsSL https://nsl.sh/manage/main/install.sh | bash     # dev channel
```

`/manage/[stable/|main/]{install.sh,install.ps1,uninstall.sh}` is a 302, served by the landing-page
nginx (`mesh-router-inojob/landing-page` on staging = `inojob.com/manage/...`), to
`https://raw.githubusercontent.com/nsl-sh/mesh-router-template-root/<channel>/<file>` (`curl -L` and
`irm` follow it). Other channels or files are a 404. The old `nsl.sh/dashboard/{install.sh,install.ps1,uninstall.sh}`
paths, served by the retired mesh-dashboard, redirect to `stable` the same way. GitHub raw caches for
about 5 minutes, so the short links need no purge.

`install.sh` no longer fetches individual files from the CDN. It downloads the whole repo as a channel tarball from GitHub, lays down `docker-compose.yml` + `scripts/`, then runs the self-check. The nightly self-check (`ensure-template-sync.sh`) re-syncs from the **same** GitHub tarball for the box's channel:

```
https://github.com/nsl-sh/mesh-router-template-root/archive/refs/heads/stable.tar.gz   # or main
```

GitHub serves that archive near-realtime (no 12-hour CDN cache), so pushes to a channel branch reach existing installs on it — compose **and** scripts — within minutes, no purge required.

Direct jsDelivr URLs (`cdn.jsdelivr.net/gh/nsl-sh/mesh-router-template-root@<channel>/install.sh`, used by older docs and boxes) still work, but they sit behind jsDelivr's floating cache (up to 12h). After changing the installers, purge the channel(s) you publish:

```bash
# stable (the default user path) — purge after merging into stable
curl "https://purge.jsdelivr.net/gh/nsl-sh/mesh-router-template-root@stable/install.sh"
curl "https://purge.jsdelivr.net/gh/nsl-sh/mesh-router-template-root@stable/install.ps1"
# main (dev channel)
curl "https://purge.jsdelivr.net/gh/nsl-sh/mesh-router-template-root@main/install.sh"
```

Notes:
- Purge only works once commits are actually pushed to the branch. It re-resolves `@stable`/`@main` against GitHub, so nothing to fetch = nothing changes.
- Pinned refs (`@1.2.3`, `@<sha>`) are immutable and don't need purging.
- Purge is rate-limited; don't script it in a loop.

## Self-check & auto-update (Linux only)

`install.sh` is thin: it lays down the template (`docker-compose.yml` + `scripts/`) and a
minimal `.env`, then runs `self-check.sh --display`. The self-check is an ordered registry of
idempotent `ensure-*.sh` scripts that install Docker, backfill `.env`, sync the template, pull
images, bring the stack up, and verify routing — shown live during install as a per-step
checklist. The same self-check then runs nightly via cron. Windows (`--windows`) installs skip
it entirely — the stack works but stays manual-update.

A first install then waits for `https://${DOMAIN}` and a dot name (`https://maison.${DOMAIN}`) to
serve a browser-trusted certificate through **every** gateway the backend names (`gatewayIps`)
before it prints the URL: DNS answers a new box's names with all of them, and a new domain's dot
names are covered once each gateway holds the user's fallback `*.${DOMAIN}` (ordered when the
domain was assigned, backend 2.0.72: usually a minute or two). Up to `MESH_INSTALL_HTTPS_WAIT`
seconds (environment, default 1200; `0` checks once); an update checks once, and an
operator-managed box (`MESH_UPDATES_MANAGED_BY`) or `--local` install skips it.

### Manual update (`install.sh` with no arguments)

Auto-update is optional (`MESH_AUTO_UPDATE=false`), and on Windows there is no self-check at
all. On those boxes re-running the installer is the only thing that ever lands a new template
— so both installers are designed to be run with **no arguments**:

```bash
# Linux — as root; the installer does not call sudo itself
bash /DATA/AppData/mesh/template/install.sh
# or, to also pick up a newer installer itself:
curl -fsSL https://nsl.sh/manage/install.sh | bash
```

```powershell
# Windows / PowerShell
irm https://nsl.sh/manage/install.ps1 | iex
```

### Fire and forget

At a terminal, `install.sh` asks **everything first**: on a first install the owner key
(new or existing) and the name, then the owner's login (skipped once the box is
claimed), the account email (skipped when your account already has one on file —
the self-check syncs that one in — or `.env` has one) and, on a first install,
usage reporting. Each answer is checked as it is typed, and a bad one is asked again.
Then one summary and one confirmation — and from there the run asks nothing more:

- **SIGHUP is ignored**, by the installer and everything it starts, so a dropped SSH
  session does not stop it; the self-check and the claim still finish.
- **The output is copied to `/DATA/AppData/mesh/log/install-<date>.log`** (mode 600), so a
  new session can follow it with `sudo tail -f`.
- **The password stays in memory**: never written to disk, never exported to the
  self-check, handed to `claim` over stdin after the self-check and unset.

Without a terminal (`--yes`, or an operator's own self-check piping the installer) nothing
is asked: flags and `.env` decide, as before, and no install log is kept.

Everything the installer needs is already in `.env`, so nothing has to be re-typed: the
provider string, domain, data root and update source are read back from disk, printed as a
summary (the provider signature redacted), and applied after one confirmation.

```
Found an existing installation at /DATA/AppData/mesh

  Domain:       alice.nsl.sh
  Provider:     https://nsl.sh/router/api,alice-uid,4kQ7…(hidden)
  Data root:    /DATA
  Update from:  https://github.com/nsl-sh/mesh-router-template-root/archive/refs/heads/stable.tar.gz
  Auto-update:  disabled
  Login:        already claimed (alice)
  Usage report: on

Update this installation? [Y/n]
```

The update is not a special mode — it is the same script following its normal precedence
ladder, `explicit flag > value already in .env > prompt > default`. Consequences worth
knowing:

- **`.env` is preserved key by key.** Nothing in it is regenerated. The auth stack's
  own secrets (`AUTHELIA_DEX_SECRET`, `DEX_SESSION_KEY`, `AUTH_CONSOLE_ASSERTION_SECRET`)
  are in `/DATA/AppData/auth/.stack.env`, which the installer does not touch. There is deliberately no "reinstall from scratch"
  option in the prompt — to genuinely start over, run `uninstall.sh` first.
- **An already-claimed box is not asked about its owner account**, so the whole update is
  one keypress.
- **Pass `--domain` / `--provider` to change identity.** The summary shows the old value
  next to the new one before you confirm.
- **An update does not take the box offline.** The Linux installer stops the mesh stack
  only when the identity changes (`--domain` / `--provider` naming a different value) or
  with `--clean-restart`; a plain update lets the self-check recreate just the services
  whose definition changed, the way the nightly sync does. This is also how an operator
  adopts an existing box onto this template without an outage.
- **Non-interactive runs proceed without asking** (`--yes` / `-Yes`, or no usable terminal —
  cron, CI, a `curl | bash` under systemd). The configuration came off the box's own disk,
  so there is nothing to confirm against.
- **`--windows` is sticky.** It is recorded as `MESH_WINDOWS_MODE` in `.env`, so an
  argument-less re-run of `install.sh` on WSL keeps taking the Windows path instead of
  falling through to the Linux one and trying to set up cron, logrotate and apt.
- A first install needs `--provider` and `--domain` (`-Provider` / `-Domain` on
  Windows). At a terminal the Linux installer asks for a missing one; without a terminal,
  with neither those flags nor an existing `.env`, it says so instead of reporting a
  missing flag.
- **`install.ps1` behaves the same way** — same ladder, same confirmation, same redaction.
  Its one difference: it downloads from a jsDelivr channel base rather than a tarball URL,
  so if `.env` holds an `UPDATE_URL` that names no branch (a fork, tag or mirror) it warns,
  fetches from `stable`, and leaves the recorded URL untouched rather than repointing the
  box.

### Layout

```
/DATA/AppData/mesh/               # everything for this stack, one directory
├── docker-compose.yml            # template-owned: overwritten by auto-update
├── .env                          # user-owned: never touched by auto-update
├── Caddyfile                     # template-owned: base caddy config, bind-mounted read-only
├── template/                     # pristine synced copy of this repo
├── scripts/                      # live scripts (self-check.sh, library/, self-check/, tools/, migrations/)
├── migration-markers/            # one marker per applied migration
├── log/mesh.log                  # self-check log (logrotate: daily, 7 days)
└── data/                         # runtime state: certs/ (mesh cert + key), ca/ (the mesh CA alone), caddy/

/DATA/AppData/auth/               # the auth stack, one directory
├── docker-compose.yml, .env      # generated by deploy-stack.sh on every self-check
├── .stack.env                    # the stack's own secrets (DEX_SESSION_KEY, AUTHELIA_DEX_SECRET,
│                                 #   AUTH_CONSOLE_ASSERTION_SECRET); 0600, never regenerated
├── authelia/                     # users_database.yml, db.sqlite, configuration.yml, secrets/, oidc/
├── dex/                          # dex.db, config.yaml, connectors.d/, frontend/ (rendered login theme)
└── auth-console/gate-data/       # the console gate's sessions
/DATA/AppData/maison/            # the other auxiliary stack
```

### What runs (in order, from `scripts/self-check/scripts-config.txt`)

1. **Self-maintenance** — scripts executable, nightly cron entry, logrotate config
2. **Prerequisites** — Docker installed, `.env` valid (backfills missing optional keys)
3. **Template sync** — downloads the tarball at `UPDATE_URL` (default: the `stable`
   branch), runs any pending **migrations** from the downloaded tree, atomically
   swaps `template/`, copies `docker-compose.yml`, `Caddyfile` and `scripts/` to their live
   locations (auto-update)
4. **Stack** — re-detect public IP (updates `.env` if changed), provision Authelia
   (`ensure-authelia.sh`: secrets, JWKS key, config, owner-account seed, Local Account
   connector), provision Dex SSO (`ensure-dex.sh`: session key, render config, append connectors,
   provision the login theme), `docker compose pull`, `up -d` of the mesh stack (which also
   creates the shared `pcs` network), then the auth stack (`ensure-auth-stack.sh`), then the
   auxiliary stacks (Maison, Terminal)
5. **Verification** (check-only) — routes registered with the backend, own domain reachable
   end-to-end (`curl -H 'X-Mesh-Trace: 1' https://$DOMAIN/`)

Exit code 0 only if every script succeeded; failures never abort the run early.

The list is read into memory before the loop starts, so the sync in step 3 cannot change what
runs mid-pass. It then re-reads `scripts-config.txt`, and if the sync changed the list, **runs
the whole new list again in its configured order** — so a release that adds, removes or
reorders an ensure-script converges in the same cycle, with its ordering rules already in
force. The second pass is the verdict that is reported. A script the first list named but the
update removed is skipped, not failed.

### Migrations

`scripts/migrations/` holds one-shot scripts that adapt an already-installed box to a new
template version — renaming an `.env` key, dropping a retired service, minting a secret a new
service needs. `ensure-template-sync.sh` runs them from the **downloaded** tree, before it is
swapped in and before any file is copied to its live location, so they can prepare state for a
version that is not on disk yet. A failure aborts the sync with nothing propagated: the box
stays on its current version.

Markers live in `${DATA_ROOT}/AppData/mesh/migration-markers/`. See
`scripts/migrations/README.md` for the naming convention and the rules.

### Configuration (`.env` keys)

| Key | Default | Purpose |
|-----|---------|---------|
| `PROVIDER_STR` | _(required)_ | Provider connection string, `<backend_url>,<userid>,<signature>`. Written by `install.sh --provider` |
| `DOMAIN` | _(required)_ | This box's domain, e.g. `alice.nsl.sh` |
| `LOCAL_ADMIN_USER` | _(set at claim)_ | The owner's chosen username. Written by `authelia-user-manager.sh claim`; `ensure-authelia.sh` reads it to keep the right account's email in step with `EMAIL` |
| `MESH_CONSOLE_ASSERTION_SECRET` | _(generated)_ | Shared by the mesh-console gate (signs the identity assertion) and app (verifies it). Deleting it re-mints it on the next self-check |
| `MESH_AUTO_UPDATE` | `true` (`false` for `--local` installs) | Set `false` to opt out of template sync — the stack stays pinned, the rest of the self-check still runs. Update such a box by re-running `install.sh` with no arguments (see [Manual update](#manual-update-installsh-with-no-arguments)) |
| `UPDATE_URL` | stable branch tarball | **Full** URL the nightly sync pulls from. Set at install via `--channel` / `--update-url`. Must be `.tar.gz` |
| `MESH_REPO_URL` | `https://github.com/nsl-sh/mesh-router-template-root` | GitHub repo a **channel name** expands to (`--channel`, Mesh Console's channel picker, `set-update-channel.sh`); also read from the environment by `install.sh` / `install.ps1`. Lets the channels follow this repo to another org or a fork. Does not rewrite an `UPDATE_URL` already set |
| `SELF_CHECK_CRON` | `0 3 * * *` | Nightly schedule; `disabled` removes the cron entry |
| `MESH_OS_UPDATES` | `on` | Debian hosts only. `on`: the self-check sets up `unattended-upgrades` to follow Debian stable (point releases, `-updates`, `-security`) and Docker CE `stable` within the majors held in `scripts/library/docker.sh` (apt pin `/etc/apt/preferences.d/mesh-docker`), and installs them **in the nightly run only** (Docker upgrades restart every app). Debian's own ~06:00 upgrade timer is turned off. Never reboots: a pending kernel shows in the log. The nightly run also records what is left to do in `data/os-updates/status.json` (a new Docker major beyond the pin, a patch not installed two nights running, a new Debian stable), served without a login at `https://maison-<box>/status/os` for an uptime monitor: one word and a timestamp, no versions. An Ubuntu host records the Docker-major check alone, from the apt index its own timer refreshes. `off`: removes those two files and leaves updates to you. Ubuntu hosts are left to their own setup |
| `MESH_UPDATES_MANAGED_BY` | _(unset)_ | Name of an operator that drives this box's updates (e.g. `Yundera`). When set, the box cannot change its own source: `tools/set-update-channel.sh` exits `77`, a no-argument `install.sh` refuses, and Mesh Console's Update page is read-only ("managed by …"). The operator pins `UPDATE_URL` (typically a commit tarball, `…/archive/<sha>.tar.gz`) and runs the self-check itself, usually with `SELF_CHECK_CRON=disabled`. Running the self-check by hand stays available — it only syncs to the pinned source and repairs |
| `EMAIL_SYNC` | `true` | Set `false` when `EMAIL` is provisioned by an operator rather than looked up from the mesh backend: `ensure-email-synced.sh` then leaves it alone |
| `MESH_UPDATE_CHANNEL` / `MESH_TEMPLATE_URL` | _(unset)_ | **Deprecated** pre-rename keys, still read as fallbacks for one release. Migrated to `UPDATE_URL` automatically |
| `DEFAULT_SERVICE_HOST` | `maison` | Container answering on the root domain and the custom-domain catch-all. Must be on the `pcs` network — see [the mesh stack README](stacks/mesh/README.md) |
| `DEFAULT_SERVICE_PORT` | `80` | Port that container listens on |
| `PUBLIC_IP_MODE` | `egress` | How `ensure-public-ip.sh` finds this box's address. `egress`: ask the outside world which address the box connects from — right behind NAT (a home server with forwarded ports). `interface`: take the globally-routable address on a local interface and nothing else — right for a cloud VM, where the egress address can be an upstream NAT gateway that is not this machine; an address the backend cannot ping is dropped, and IPv6 is used when the box has no public IPv4 of its own |
| `MESH_ROUTING_FORCE` | `auto` | The path public traffic takes behind the gateway. `auto`: the agent's direct route (priority 1) wins whenever the box has one, the tunnel (2) otherwise. `tunnel`: the agent keeps running but registers at priority 3, so the tunnel wins within seconds and the direct route stays registered. Set it with `scripts/tools/set-routing-mode.sh <auto\|tunnel\|confirm> [--revert-after <secs>]` (Mesh Console's Diagnostics page, which always schedules a revert to `auto` unless confirmed); a hand edit applies at the next self-check. Derives `MESH_AGENT_ROUTE_PRIORITY`, which is not meant to be edited. `MESH_ROUTING_HOLD` wins over it |
| `MESH_PRIMARY_FORM` | `dot` | The form of the box's primary app names: `dot` (`<app>.<domain>`, the default when unset) or `dash` (`<app>-<domain>`). The primary is Maison's first routing domain: tiles open there and store apps get it as `APP_URL`; both forms stay routed. `dash` is the deprecated form, an opt-out until it is phased out. Store apps only: the platform stacks keep their dash names. Set it with `scripts/tools/set-primary-form.sh <dash\|dot>` (Mesh Console's Domain page), which applies it at once; a hand edit applies at the next self-check. Derives `PRIMARY_FORM_ACTIVE`, which is not meant to be edited |
| `MESH_USAGE_REPORT` | `on` | Usage reporting to the backend in `PROVIDER_STR`, for its Daily Active Users count ("boxes where someone opened app X today"). `on`: mesh-router-caddy streams its access log to mesh-router-agent over the `pcs` network (UDP, nothing written to disk); the agent keeps the page opens from outside the box and, whenever a day's set grows, sends that day's **date and app names** — no addresses, paths, user agents or counts. `off`: Caddy keeps no access log and nothing is sent. Set it with `scripts/tools/set-usage-report.sh <on\|off>` (Mesh Console's Overview page), which applies it at once; a hand edit applies at the next self-check. The owner's to choose: `MESH_UPDATES_MANAGED_BY` does not lock it. What was collected and sent: `data/usage/state.json` |
| `MESH_ACCESS_LOG` | _(follows `MESH_GUARD`)_ | `on`: mesh-router-caddy also writes its access log to `data/caddy/log/access.log` (JSON, rolled at 20 MiB with 2 gzipped copies), for an intrusion detector such as CrowdSec. It keeps the request line, status, client IP and host, and drops every header. `off`: no file. Independent of `MESH_USAGE_REPORT`. A hand edit applies at the next self-check |
| `MESH_GUARD` | `off` | `on`: deploys the guard stack ([stacks/guard](stacks/guard/README.md)) in `${DATA_ROOT}/AppData/guard`: CrowdSec reads sshd's journal and Caddy's access log, and `mesh-router-guard` drops banned sources at the packet level, on every port of the direct path. Gateways, tunnel and backend are never dropped. `off`: the stack is brought down and every ban lifted; its folder is kept. A hand edit applies at the next self-check |
| `MESH_GUARD_EXEMPT` | _(unset)_ | Extra addresses or CIDRs the guard never drops (space- or comma-separated), beside the private ranges, the box and the backend's gateways |
| `MESH_GUARD_SSO_ALLOW_DAYS` | `90` | Days a source that completed an SSO login on the box, or made a signed-in request to Maison there, stays allowlisted there (never banned by this box, and its bans lifted). An IPv6 source counts as its /64 |
| `MESH_GUARD_LAPI_PORT` | `8089` | Loopback port of CrowdSec's local API (`127.0.0.1` only), where `mesh-router-guard` reads the decisions |
| `MESH_GUARD_REPORT` | `on` | `on`: `guard-sync` sends the backend in `PROVIDER_STR` what this box's own CrowdSec banned (**address, scenario, time** only), toward the fleet ban list: an address reported by boxes of 3 different owners within 24 h is banned on every box. `off`: nothing is sent; the box still imports the list. Never sent: allowlisted sources (SSO logins, the owner's list), imported and manual bans. A hand edit applies at the next self-check |
| `MESH_GUARD_IMPORT` | `on` | `on`: `guard-sync` imports the fleet list (fleet bans plus the public lists Spamhaus DROP, DShield and blocklist.de, ~25 k entries) into CrowdSec every hour, leaving out what this box allowlists. `off`: local detection only (imported bans expire within 2 days). A hand edit applies at the next self-check |
| `BRAND_NAME` | _(unset)_ | Product name shown as the TOTP issuer and on the password-reset mail. Unset, the box names itself by its domain |
| `DEX_THEME_SRC` | _(unset)_ | Directory shaped like `dex-theme/` (`templates/*.html`, `themes/<name>/`) that replaces the login UI |
| `PLATFORM_PROJECTS` | `mesh,auth,maison` | Compose projects that are the platform, not user apps: Mesh Console lists them as platform containers, and `tools/migrate.sh` neither stops nor starts them as apps |
| `OPERATOR_API`, `TRUSTED_PUBKEY_HOST_SUFFIXES` | _(unset)_ | For a box run by an operator: the control-plane URL the Access page reads the support SSH key from, and the key-comment host suffixes it marks as trusted. Inert when empty |
| `SETUP_URL` | _(unset)_ | Where an owner finishes setting the box up. While no sign-in method exists yet (unclaimed, no drop-in connector) the registrar returns it with its `503`. AppShield 4.x gates linked to it from their sign-in page; 5.x gates do not. Inert when empty |
| `ACCOUNT_SETUP_URL` | _(unset)_ | Where the owner creates the box's local account. While that account is unclaimed and another login exists (a deployment's drop-in connector, e.g. Yundera Login), the template raises a "Create your local account" notification in Maison (`maison incident set auth.local-account`, cleared once the account is claimed); this URL becomes its button and the digest mail's link. Empty: the notification has no button. An operator layer writes it (template-root: the admin app's account step). See [stacks/auth](stacks/auth/README.md#the-create-your-local-account-notification) |
| `FEEDBACK_URL`, `FEEDBACK_TOKEN` | _(unset)_ | For a box run by an operator: the endpoint Maison's "Send feedback" posts to, and the bearer token it sends. Both or neither. Inert when empty — the menu entry does not exist. `ensure-maison-stack.sh` hands them to Maison as its managed `feedback` setting (token in Maison's secret store) and releases it when they are empty. Contract: Maison's `docs/feedback.md` |
| `MAISON_SETTINGS_OWNER` | `mesh` | The name Maison shows on the settings this template manages for it ("Managed by …"): mail, feedback, routing. An operator layer sets its own (template-root: `Yundera`) |
| `IP_ZONE` | _(from the provider)_ | The zone a [mesh-router-nameserver](https://github.com/NSL-SH/mesh-router-nameserver) serves this box's IP names in (`ip.nsl.sh`: `<ip-dashed>.ip.nsl.sh` → that IP). The agent registers its direct routes there and Maison publishes every app on `<app>-<ip-dashed>.<IP_ZONE>` (`APP_IP_ZONE` in `.env.app`); the backend signs `*.<IP_ZONE>` into the box certificate (`CERT_EXTRA_SANS`). **Required**: there is no nip.io fallback. Unset or empty, `ensure-ip-zone.sh` fills it from the `ipZone` the backend publishes (`<backend>/router/api/version`) and fails when there is none — the box then has no direct route, only its tunnel. A non-empty value is left alone |
| `SSLIP_ROUTES` | `on` | `off` drops sslip.io from the box's routing domains: no `<app>-<ip-dashed>.sslip.io` route for Maison's apps or the platform stacks, and no sslip.io login-callback suffix. For a box rebuilt every day (a demo), which never keeps a Let's Encrypt certificate for those names. Since the CF worker's retirement (2026-11-16) no gateway falls back to sslip.io; the box still needs a working `IP_ZONE` for its agent route. The root `<ip-dashed>.sslip.io` site in the Caddyfile stays |
| `MESH_ZONE_CERTS` | `box` | `gateway`: mesh-router-caddy never orders the zone's Let's Encrypt certificates (`${DOMAIN}` + `*.${DOMAIN}`), even once the zone is delegated: the root stays on the gateway CA, the wildcard on Caddy's internal CA, no CAA is reported, and the nameservers keep answering the gateway, which terminates every name with its per-user fallback certificate. For a box rebuilt every day (a demo), which would otherwise order both on every rebuild. |
| `REDIRECT_HOST_SUFFIXES` | _(derived)_ | The domains an app's login callback may land on, as `<app>-<suffix>`: the box's domain, the `IP_ZONE` names, sslip.io. **Rewritten every self-check** from the same list Maison's routing setting is built from (`routing_domains` in `scripts/library/common.sh`), so a hand edit does not stick |
| `ROUTING_DOMAINS` | _(derived)_ | The same domains with each one's proxy labels (`<suffix>[;<label>=<value>…]`, comma-separated, primary first), for a layer on top of this template to route its own stacks from (template-root reads it back). Rewritten every self-check, like the row above |

**Not in the `.env`: a stack's own state.** A secret an ensure-script mints for one stack
alone lives in that stack's folder, in `.stack.env` (0600, never regenerated). For the
auth stack, `/DATA/AppData/auth/.stack.env` holds `DEX_SESSION_KEY` (AES key for Dex's
session cookie; rotating it costs one round of re-logins), `AUTHELIA_DEX_SECRET` (the
Dex↔Authelia client secret; Authelia keeps only its hash) and
`AUTH_CONSOLE_ASSERTION_SECRET` (shared by the auth-console gate and app; deleting it
only logs everyone out of the console). Each stack's generated `.env` holds just the keys
its compose file interpolates, from the mesh `.env` and its `.stack.env`. A box that
predates this has the three in the mesh `.env`: the scripts that own them move them over
(`stack_env_adopt`, `scripts/library/common.sh`), saving the `.env` as it was to
`.env.<YYYY-MM-DD>.old` first.

### Retired: `DEFAULT_PWD`

The box used to generate one shared password, `DEFAULT_PWD`, and hand it to every app as
`APP_DEFAULT_PASSWORD` / `DefaultPassword` through Maison's `.env.app`. Nothing generates or
forwards it any more (Maison 1.1.78+ on the fleet, and the official store names it only as a
seed, `${APP_DEFAULT_PASSWORD}|alnum:32`). An app installed with it keeps the copy in its own
`.env`, so updates still find the value its data was set up with. A `DEFAULT_PWD=` line left in
an existing mesh `.env` is inert. Stores other than the official one may still read it directly;
those apps get an empty value on a fresh install.

`PROVIDER_STR` and `SELF_CHECK_CRON` were previously named `PROVIDER` and
`MESH_SELF_CHECK_CRON`. Existing boxes are renamed in place by
`scripts/migrations/2026-08-02-01-rename-env-keys.sh` (values are moved, never regenerated);
`ensure-env-valid.sh` carries the same fix as a fallback for boxes the migration never reaches
(`MESH_AUTO_UPDATE=false`). The names match `Yundera/template-root`, which is where they came
from — see [doc/alignment-with-template-root.md](doc/alignment-with-template-root.md).

Because the compose file and `Caddyfile` are template-owned, **hand-edits to the live
`docker-compose.yml` or `${DATA_ROOT}/AppData/mesh/Caddyfile` are lost on the next sync** —
pin with `MESH_AUTO_UPDATE=false` if you need local changes. `.env` is the supported knob:
it is only ever backfilled, never overwritten.

**The platform's own routes are generated too.** No compose file here names a domain:
`stacks/<stack>/routes` lists each stack's routes (`stacks/mesh/routes` for this compose), and
every self-check renders them, once per routing domain, into `docker-compose.override.yml`
beside the live stack (`render_routing_override` in `scripts/library/common.sh`). The routing
domains are one list, `routing_domains` in the same file: Maison's app routes, the login
suffixes and these all come from it. The bare `<ip>.<IP_ZONE>` host has no Caddyfile block:
the custom-domain catch-all serves it.

### Manual run

```bash
sudo bash /DATA/AppData/mesh/scripts/self-check.sh            # streams full output
sudo bash /DATA/AppData/mesh/scripts/self-check.sh --display  # per-step checklist
tail -f /DATA/AppData/mesh/log/mesh.log
```

Script updates take effect one run late by design: the sync copies new scripts during run N,
the new versions execute on run N+1.

## Moving the box to another machine

`scripts/tools/migrate.sh` moves a box (domain, apps, data) onto another machine. It runs
on the **old** box, which copies its data root over SSH, brings the new box up, moves the
domain across and retires itself. Mesh Console's Migration page drives the same script.
Design and reasons: [doc/migration.md](doc/migration.md).

```bash
sudo bash /DATA/AppData/mesh/scripts/tools/migrate.sh key                       # 1. this box's migration public key
sudo bash /DATA/AppData/mesh/scripts/tools/migrate.sh preflight --to migration@new-box   # 2. check the target
sudo bash /DATA/AppData/mesh/scripts/tools/migrate.sh start --to migration@new-box       # 3. go
sudo bash /DATA/AppData/mesh/scripts/tools/migrate.sh log -f                    # follow it (status | cancel)
```

**The target is yours to prepare; nothing is installed on it beforehand.** `preflight` checks:

- Ubuntu or Debian, reachable over SSH from this box
- an account (`migration` by convention) with the key from step 1 in its
  `~/.ssh/authorized_keys` and passwordless sudo (`<user> ALL=(ALL) NOPASSWD:ALL`)
- `rsync` installed
- free disk at least what this box uses, plus 5 GiB
- no box on it yet: `${DATA_ROOT}/AppData` absent or empty
- clocks within 60 s

Docker is installed by the target's own self-check during the migration.

What happens:

- The data is copied twice: once with apps running, then again with them stopped, so the
  downtime is the second, incremental copy.
- The target comes up with `MESH_ROUTING_HOLD` set, which keeps its agent and tunnel off
  the domain until it has been checked.
- The cutover stops this box's agent and tunnel and lets the target publish.
- This box ends **retired** (`MESH_ROUTING_HOLD=retired:<new-ip>`). Its self-check never
  brings routing back. To undo, delete the key from `.env` and run the self-check.
- Any failure rolls back, and this box serves again. The target is left as it is for you
  to inspect or wipe.
- Getting the new machine and deleting the old one are up to you.

| Key | Default | Purpose |
|---|---|---|
| `MESH_ROUTING_HOLD` | _(unset)_ | Set by `migrate.sh`. Keeps `mesh-router-agent` / `mesh-router-tunnel` absent: `migrating:<id>` during a migration, `retired:<ip>` on a box that was moved away. Wins over `MESH_ROUTING_FORCE`: `set-routing-mode.sh` exits `76` while it is set |
| `MIGRATE_TARGET_SELF_CHECK` | _(unset)_ | A second self-check to run on the target after the mesh one, for a deployment with a template of its own |
| `MIGRATE_HOLD_LOCKS` | _(unset)_ | Comma-separated lock files `migrate.sh` holds for the whole run, so another self-check on this box skips meanwhile |

State lives in `${DATA_ROOT}/AppData/mesh/data/migrate/`: the key, `status.json` (steps,
copy progress, the result) and `migrate.log`. The directory is never copied. The target
gets the log and final status under `data/migrate/arrived/`.

## Uninstall

```bash
curl -fsSL https://nsl.sh/manage/uninstall.sh | sudo bash -s -- --yes
# or from the synced template already on the box:
sudo bash /DATA/AppData/mesh/template/uninstall.sh
```

`uninstall.sh` stops and removes the `mesh`, `auth` and `maison` stacks and their volumes,
removes the nightly self-check cron entry and `/etc/logrotate.d/mesh-router`, and deletes
`/DATA/AppData/mesh` (which holds the auth stack's data too), `/DATA/AppData/maison`, the auth
stack's generated files in `/DATA/AppData/auth`, and the compatibility symlink left at the old
`/DATA/AppData/casaos/apps/mesh` path.
It never touches Docker, user-installed apps, or user data (`/DATA/Documents`, `/DATA/Downloads`,
`/DATA/Media`, other `/DATA/AppData` apps). Run without `--yes` for an interactive confirmation.

## License

MIT
