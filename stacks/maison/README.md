# maison stack

The box's dashboard: the app grid and the app store, in a single Go binary that drives
the host Docker socket. It reads the CasaOS app-store format unchanged. Maison has **no
authentication of its own**, so an AppShield gate in the same stack is the only way in.

`pcs` is shared with every store app, so any app container can reach `maison-app:8080`
directly. That is why "not published" is not enough on its own. The gate signs an
`X-AppShield-Assertion` with `MAISON_ASSERTION_SECRET`, and Maison answers 401 to any
`/api` request or `/ws` upgrade that lacks a valid one. Plain `Remote-User` headers
prove nothing, and neither does a dashboard `Host`. The `maison` CLI is not affected
(it uses the container's admin socket). Neither is the launch page Maison shows on a
stopped app's host. This needs a Maison image that reads `IDENTITY_ASSERTION_SECRET`.
An older one ignores the key and stays open to `pcs`.

| Host | Serves |
|---|---|
| `maison-${DOMAIN}` | The gate, then the dashboard |
| `${DOMAIN}` (bare) | Also Maison by default, through the Caddyfile's root route (`DEFAULT_SERVICE_HOST=maison`) |

The gate also answers on the `-${PUBLIC_IP_DASH}.${IP_ZONE}` and `.sslip.io` variants.

Deployed to `${DATA_ROOT}/AppData/maison` (project name `maison`). This README is copied
there on every deploy.

## Services

| Container | Image | Networks | Role |
|---|---|---|---|
| `maison` | `appshield` | `pcs` | AppShield gate. The service of the stack's route (`routes`), listens on `80`, runs as root |
| `maison-app` | `maison` | `pcs` | The dashboard on `8080`. Holds the Docker socket, `${DATA_ROOT}` (rshared) and the host's `/proc` read-only |

**The names matter.** The gate's client is registered as `client_name=maison`, and
auth-registrar only allows redirect URIs under that name's hosts (`maison-<suffix>`,
`maison.${DOMAIN}`) and back-channel logout to `http://maison/…`. The gate therefore has
to be called `maison`, which leaves the `-app` suffix for the backend.

Pin rules, explained in full in `docker-compose.yml`:

- **The Maison image pin and `APPSTORE_URL` move together.** Store assets use
  compose-relative paths, which only Maison 1.1.21 or later resolves. An older image
  shows an iconless grid.
- **The image pin and the stop/uninstall guard move together.** A current Maison
  reads it from `x-compose-app.lifecycle`; images from 1.1.5 up to that change derive
  it from `view: system` instead, and before 1.1.5 there is no guard at all. The
  block declares `lifecycle`, so it relies on the pin being past that change.
- **`view: system` with no `webui-host` needs a Maison after 1.1.69.** Older images
  grey a URL-less system tile out instead of opening its settings.
- The `SMTP_*` keys need Maison 1.1.23 or later, and `.env.app` needs an image that
  reads it. An older image expects `REF_NET` and attaches apps to no network.

## How it is built

`ensure-maison-stack.sh`, which runs after `ensure-auth-stack.sh`, does this:

```
DOCKER_GID     stat -c %g /var/run/docker.sock        → passed to deploy-stack.sh
TZ             /etc/timezone or /etc/localtime        → passed to deploy-stack.sh
.env.app       mesh .env (DOMAIN, PUBLIC_IP*, EMAIL, IP_ZONE),
               + OIDC_ISSUER_URL / _CLIENT_ID / _CLIENT_SECRET (mesh .env, bring-your-own
                 provider only; empty on a box that runs its own login)
                                                      → maison/.env.app   (tmp + mv, 0600)
MAISON_ASSERTION_SECRET   openssl rand -hex 32, once  → maison/.stack.env (0600)
tools/deploy-stack.sh maison … DOCKER_GID=… TZ=…:
  stacks/maison/docker-compose.yml → maison/docker-compose.yml
  stacks/maison/icon.png           → maison/.icon.png
  stacks/maison/README.md          → maison/README.md
  mesh .env + maison/.stack.env, filtered to the compose's keys, + the two keys → maison/.env
  pull → evict name squatters → up
```

- **`.env`** is what the stack needs to run itself: `DOCKER_GID` (added through
  `group_add` so Maison can use the socket), `TZ`, and so on.
- **Managed settings.** After the deploy, `ensure-maison-stack.sh` hands Maison the
  settings this template owns, through the `maison` CLI inside the container
  (`docker exec -i maison-app maison …`, Maison's `docs/config.md`), never by editing
  Maison's files:
  - `smtp`: this stack's relay (`smtp:587`, no TLS); `SMTP_TO` diverts the recipient.
    Read-only in the dashboard, "Managed by `MAISON_SETTINGS_OWNER`".
  - `feedback`: from `FEEDBACK_URL` / `FEEDBACK_TOKEN`, which an operator layer writes
    into the mesh `.env`; the token goes to Maison's secret store. Released when they
    are empty, which is a stock box.
  - the store: `stores ensure $APPSTORE_URL` makes sure the deployment's store is on
    the list. The list itself is the user's; removing the store lasts until the next
    self-check.

  A refusal fails the self-check with Maison's reason. An image older than the CLI is
  detected and skipped: it still reads `SMTP_*`, `FEEDBACK_*` and `APPSTORE_URL` from
  the compose environment, which keeps passing them for that reason.
- **`.env.app`** is what every installed app *receives*: `APP_NET=pcs`,
  `APP_DOMAIN`/`domain`, the `APP_PUBLIC_IP*` keys, `APP_IP_ZONE`, `APP_EMAIL`. No
  shared password: `APP_DEFAULT_PASSWORD`/`DefaultPassword` are retired. Maison forwards these into each app's own
  `.env` at install time and again on every start, so apps follow the box when its
  domain or IP changes. The file is written **before** the first deploy. Without it,
  Maison falls back to its standalone default (`APP_NET=mesh`, no domain), and every
  app would fail to start.
- **`DATA_HOST_PATH` equals `DATA_ROOT` here**, because the data folder is mounted at
  the same path. Maison 1.1.49+ maps host paths through `DATA_HOST_PATH`, so the two
  may differ elsewhere; older images opened the `working_dir` label unmapped.

## How it tiles itself

Maison scans `${DATA_ROOT}/AppData` for managed apps and skips any folder whose name
contains a dot. The folder name is `maison`, with no dot, so the dashboard lists itself.
That is deliberate: the stack is not hidden.

The trailing `x-compose-app` block is the tile's metadata, and Maison reads it field by
field in preference to `x-casaos`:

- `view: system` puts the tile in the System grid, beside the mesh and auth stacks.
  That is all it does on a current Maison.
- `lifecycle: {stoppable: false, uninstallable: false}` makes Maison **refuse to stop or
  uninstall** it. Restart is still offered.
- `backup.skip: true`: this folder is Maison's own state and holds the archive tree, and
  backing an app up stops it.
- There is **no `webui-host`**: the tile is the dashboard you are already on, so a
  link would only reopen the same page. Clicking it opens its settings instead.
- `tips` keeps the address, `https://maison-${DOMAIN}/`, for completeness. Tips are
  rendered against the stack's `.env`, which carries `DOMAIN`. It points at the gate
  and must match the route (`routes`).
- The tile image comes from `.icon.png`, which deploy-stack.sh copies in. There is no
  `icon:` URL fallback.

## How a login works

The gate is a static OIDC client (AppShield 5): `ensure-maison-stack.sh` registers its
client over auth-registrar's RFC 7591 endpoint before the deploy and keeps it in this
stack's `.stack.env`. Its `OIDC_INTERNAL_ISSUER_URL` (`http://dex:5556`) keeps discovery,
the token exchange and JWKS on `pcs`; the browser still sees `https://auth.${DOMAIN}`.
While Dex is absent (an unclaimed box), the gate shows its "sign-in unavailable" page.

Because the gate also serves the bare `${DOMAIN}`, which `REDIRECT_HOST_SUFFIXES`
cannot express, the registrar decides those callbacks (`ROOT_CLIENT_ID` in the auth
stack). `ALLOWED_PATHS` lets exactly `manifest.webmanifest` and `icons` through without
a session, so the PWA can be installed. Every identity header is still stripped on
those paths.

There is no machine/API path. If one is ever needed, set `OAUTH_RESOURCE` on the gate.
AppShield 3.0 removed `AUTH_HASH`.

## On disk

```
${DATA_ROOT}/AppData/maison/
├── docker-compose.yml  .env  .icon.png  README.md   regenerated every self-check — don't edit
├── .env.app                           regenerated every self-check (0600)
└── settings.json, store cache, …      Maison's own STATE (STATE_DIR defaults to this folder)

docker volume maison_gate-data         the gate's sessions.json and OAuth state
```

deploy-stack.sh only writes the compose file, `.env`, the icon and this README, so it
never touches Maison's state. Without the `gate-data` volume, recreating the container
would log everyone out. It is semi-transient (`doc/volumes.md`): not backed up, and a
migration leaves it behind, which costs a sign-in. The gate runs as root (`0:0`).

## What it needs from the other stacks

- **auth** — `auth-registrar` (on `oidc-registration`) for the gate's client, and `dex`
  by name on `pcs`. This is why it deploys after `ensure-auth-stack.sh`.
- **mesh** — `mesh-router-caddy` routes `maison-*` and the bare domain. `smtp` is
  Maison's relay for backup-health and install mails (`SMTP_HOST=smtp`, no TLS, no
  auth). With no `SMTP_HOST`, nothing is sent.
- **`pcs` network** — external, created by `ensure_pcs_network`.

## Day-to-day

```bash
sudo bash /DATA/AppData/mesh/scripts/self-check/ensure-maison-stack.sh   # redeploy
cat /DATA/AppData/maison/.env.app                                        # what apps receive
docker logs maison        # gate: registration, sessions
docker logs maison-app    # dashboard, store fetches, app operations
```

## Known traps

| Symptom | Cause |
|---|---|
| Login lands on `maison-gate-…` or another unrouted host | The gate container was renamed. It must be `maison` |
| No app tiles at all | `DATA_HOST_PATH` ≠ `DATA_ROOT` |
| Store grid empty | `APPSTORE_URL` points at a deleted branch, or a persisted source list overrides it |
| Store grid iconless | Maison image older than the store's compose-relative assets |
| Apps start on no network / wrong domain | `.env.app` missing or stale. Re-run `ensure-maison-stack.sh` |
| Everyone logged out after a recreate | the `maison_gate-data` volume was removed (`down -v`, a prune) |
| Tips show a literal `https://maison-${DOMAIN}/` | `DOMAIN` missing from the stack's `.env` |

**Never add `ports:`** to either service. Maison with the Docker socket and no
authentication amounts to root on the host.

## See also

- `docker-compose.yml`, the rationale behind every setting.
- `scripts/self-check/ensure-maison-stack.sh`, the `.env.app` contract.
- Maison's own `docs/app-env.md` and `docs/app-model.md`.
