# auth stack

The box's identity layer. Every app on the box logs in through it: **Dex** is the OIDC
broker apps talk to, **Authelia** holds the local account behind Dex, and
**auth-registrar** registers each app's OIDC client in Dex (RFC 7591). **auth-console** is
the stack's web UI.

| Host | Serves |
|---|---|
| `auth.${DOMAIN}` | Dex — **issuer**, login page, `/.well-known/openid-configuration` (also on `auth-${DOMAIN}`, which still routes) |
| `local-auth.${DOMAIN}` | Authelia — the "Local Account" login and password reset, and the connector's issuer (also on `local-auth-${DOMAIN}`, which still routes for links mailed before the move) |
| `auth-console-${DOMAIN}` | auth-console — Account and Access pages (also the Maison **Auth** tile) |

Each host also answers on the `-${PUBLIC_IP_DASH}.${IP_ZONE}` and `.sslip.io` variants.

Deployed to `${DATA_ROOT}/AppData/auth` (project name `auth`). This README is copied
there on every deploy.

## Services

| Container | Image | Networks | Role |
|---|---|---|---|
| `dex` | `dexidp/dex:v2.46.0` **by digest** | `pcs`, `dex-internal` | OIDC broker. Web on `5556`, client-management gRPC on `5557` |
| `authelia` | `authelia/authelia:4.39.x` | `pcs` | Local credential store, Dex's only built-in connector |
| `auth-registrar` | `mesh-auth` | `dex-internal`, `oidc-registration` | RFC 7591 `/oidc/register` (Maison and the gate scripts, on `oidc-registration`) → the app's client in Dex over gRPC |
| `auth-console` | `appshield` | `pcs` | AppShield gate, the only public route to the console |
| `auth-console-app` | `auth-console` | `pcs` | Console backend. Holds the Docker socket |

Pin rules, explained in full in `docker-compose.yml`:

- **Dex is pinned by digest, not by a tag.** RP-Initiated and Back-Channel Logout are
  merged upstream but not in any release yet. Re-pin to a release once one ships with
  both. When you do, re-check that the image still has its CA bundle at
  `/etc/ssl/certs/ca-certificates.crt` (see `SSL_CERT_DIR` below).
- **Never lower the Authelia pin.** Authelia migrates `db.sqlite` forward on every
  start, and an older binary then exits with a misleading *"encryption key does not
  appear to be valid"* error. `AUTHELIA_IMAGE` is repeated in `ensure-authelia.sh` and
  `tools/authelia-user-manager.sh`, so change all three together. As a safety net,
  `pre-up.sh` raises a pin that is older than the box's database
  (`authelia_enforce_db_floor`).

## How it is built

Nothing in this folder is hand-written. Each self-check renders it in this order (from
`scripts/self-check/scripts-config.txt`):

```
ensure-authelia.sh   secrets (generate-once)        → auth/authelia/secrets/, oidc/private.pem
                     auth/configuration.yml.tmpl    → auth/authelia/configuration.yml
                     owner seed / email refresh     → auth/authelia/users_database.yml
                     AUTHELIA_DEX_SECRET            → auth/.stack.env (plaintext) + secrets/dex-client-hash
                     "Local Account" connector      → auth/dex/connectors.d/authelia.yaml  (only once claimed)
                     restart authelia, wait until it serves

ensure-dex.sh        DEX_SESSION_KEY (generate-once) → auth/.stack.env
                     scripts/self-check/dex.config.yaml.tmpl  ┐
                     + every auth/dex/connectors.d/*.yaml      ┘→ auth/dex/config.yaml
                     connector count                 → auth/dex/connector-count
                     dex-theme/                      → auth/dex/frontend/  (tools/provision-dex-frontend.sh)
                     restart dex — or remove it when there are 0 connectors

ensure-stack-up.sh   mesh stack (Caddy, smtp, the `pcs` network)

ensure-auth-stack.sh AUTH_CONSOLE_ASSERTION_SECRET   → auth/.stack.env
                     tools/deploy-stack.sh auth …:
                       stacks/auth/docker-compose.yml → auth/docker-compose.yml
                       stacks/auth/icon.svg           → auth/.icon.svg
                       stacks/auth/README.md          → auth/README.md
                       mesh .env + auth/.stack.env,
                       filtered to the compose's keys → auth/.env
                       pull → evict name squatters → pre-up.sh → up
                     (`--scale dex=0` when dex_wanted says no)
```

Templates use literal bash substitution, not `envsubst`, so the installer does not
depend on gettext. `dex.config.yaml.tmpl` substitutes only `${DOMAIN}` and
`${DEX_SESSION_KEY}`. Connector drop-ins substitute only `${DOMAIN}`, and any other
`$…` passes through unchanged.

`pre-up.sh` runs after the eviction and before `up`. It hands the `dex-internal`
network over from the old mesh project (`adopt_network`) and enforces the Authelia
database floor.

### Dex's config, piece by piece

The comments in `scripts/self-check/dex.config.yaml.tmpl` are the reference. What it
contains:

- **`issuer: https://auth.${DOMAIN}`** (the dot form: it resolves to the box and carries the zone's public wildcard), stored in **sqlite** at `/data/dex.db`.
- **`grpc.addr: dex-grpc:5557`.** The client API is **unauthenticated**. `dex-grpc` is a
  network-scoped alias that exists only on `dex-internal`, so Dex binds that one
  interface and only auth-registrar can reach the API. Do not change it to `dex`,
  `0.0.0.0` or a fixed IP; the template comment explains why each one breaks.
- **`frontend`.** `dir: /srv/dex/web` is required, or Dex ignores the files mounted
  over it. `theme: mesh`, and the heading shows the box's own domain.
- **`oauth2.skipApprovalScreen: true`.** Every app on the box is first-party.
- **`sessions`** (needs `DEX_SESSIONS_ENABLED=true` on the container, or Dex refuses to
  start). The 30-day absolute and idle lifetimes are what keep SSO at 30 days instead
  of Dex's default 1 h idle. `ssoSharedWithDefault: all` shares one session across all
  clients, which skips the connector chooser. It also makes Dex advertise
  `end_session_endpoint` and back-channel logout, so a single logout ends every app.
- **No password DB and no static clients.** Dex is a pure broker. Clients are created at
  runtime by auth-registrar, and connectors come from `connectors.d/`.
- **`connectors:`** is empty in the template. `ensure-dex.sh` appends the drop-ins
  after it.

## Connectors (`auth/dex/connectors.d/`)

Each Dex connector is a drop-in file, written by the script that owns the
connector's issuer. The template ships one: `authelia.yaml` (Local Account), written by
`ensure-authelia.sh` once the owner account is claimed. A deployment adds its own
login sources in the same way, without changing this template.

A drop-in holds one or more items of the `connectors:` list, indented two spaces:

```yaml
  - type: oidc
    id: example            # unique; `authelia` is taken
    name: Example
    config:
      issuer: https://example.org
      clientID: …
      clientSecret: …
      redirectURI: https://auth.${DOMAIN}/callback
```

The directory is runtime data, so template syncs never touch it. After writing or
removing a drop-in, run `scripts/self-check/ensure-dex.sh` to apply it right away.

> **A broken drop-in takes down every login on the box.** Dex resolves each OIDC
> connector's discovery document *at startup* and exits if one fails
> (`failed to get provider: 502`), and a YAML error has the same effect. Before writing
> a drop-in, the script must check that its issuer answers. When it cannot, it must
> **remove** the file rather than leave the last good copy in place.

### Zero connectors = no Dex

Dex will not start with an empty connector list. A freshly installed box seeds its
owner **disabled (unclaimed)**, and Authelia treats a disabled user as nonexistent, so
there is no Local Account connector yet. In that state:

- `ensure-dex.sh` records `0` in `connector-count`, and the `dex` container is
  **absent**. That is expected, not a crash.
- auth-registrar answers registrations with `503` (with `SETUP_URL` when it is set),
  and every gate shows "sign-in unavailable".
- To leave this state, claim the account:
  `scripts/tools/authelia-user-manager.sh claim <user>`. It runs
  `ensure-authelia.sh --connector-only` and then `ensure-dex.sh`, which writes the
  drop-in and starts Dex immediately.

### The "Create your local account" notification

The template owns the claimed/unclaimed rule, so it also tells the owner about it:
Maison never infers it. `report_local_account_incident` (`scripts/library/common.sh`)
reads the same predicate as the connector step (at least one user in
`users_database.yml` not `disabled`; on any doubt, claimed) and the drop-ins:

| Local account | Another login in `connectors.d/` | Maison notification `auth.local-account` |
|---|---|---|
| claimed | any | cleared |
| unclaimed | yes (a drop-in other than `authelia.yaml` and `demo-open-entry.yaml` with a connector item, e.g. Yundera Login's `yundera.yaml`) | raised, warning: "Create your local account", with a button to `ACCOUNT_SETUP_URL` when the mesh `.env` sets it |
| unclaimed | no | cleared (nobody can sign in to read it; the deployment's own setup covers that state) |

It runs at the end of the connector step (every self-check, and every
`ensure-authelia.sh --connector-only`: a `claim`, an onboarding reset) and again at the
end of `ensure-maison-stack.sh`, since on a first install Maison is not running yet
when ensure-authelia runs. A Maison without the `incident` CLI verb is skipped, and a
refused call only warns: it never fails the self-check.

## How an app logs in

Every app's OIDC client is registered for it, over the registrar's RFC 7591 endpoint: by
Maison for store apps, by the template's scripts for the platform's own gates.

### A store app, native OIDC (Immich, …) or behind an AppShield 5 gate: Maison registers it

1. The listing declares `x-compose-app.oidc` (its callback paths). On install and on every
   start, Maison sends RFC 7591 `POST http://auth-registrar-dcr:9093/oidc/register` with
   `client_name` = the app id and the redirect URIs built from the app's own addresses
   (`APP_URLS`). It authenticates with `OIDC_REGISTRATION_TOKEN` (minted into
   `auth/.stack.env` by `ensure-auth-stack.sh`, handed to Maison as the managed `oidc`
   setting by `ensure-maison-stack.sh`).
2. The registrar checks every URI against the app's own hosts: `<name>-<suffix>` for each
   suffix in `REDIRECT_HOST_SUFFIXES`, `<name>.${DOMAIN}`, and the bare `${DOMAIN}` only
   for `ROOT_CLIENT_ID` (= `DEFAULT_SERVICE_HOST`). It creates the client in Dex and
   answers RFC 7591 metadata with the secret. A later route change is an RFC 7592 `PUT`;
   an uninstall a `DELETE`.
3. Maison writes `OIDC_ISSUER_URL` (`https://auth.${DOMAIN}`), `OIDC_CLIENT_ID` and
   `OIDC_CLIENT_SECRET` into the app's `.env`, and the listing maps them to the app's own
   settings (an AppShield gate passes them through). The app talks to Dex as any OIDC
   client would; `auth.${DOMAIN}` resolves to this box and carries the zone's public
   wildcard, so its server-side calls stay here. Maison also writes
   `OIDC_INTERNAL_ISSUER_URL=http://dex:5556` (the setting's `internal_issuer`, from
   `ensure-maison-stack.sh`), which a gate's listing passes through for discovery, the
   token exchange and JWKS, so they stay on the box even when it cannot reach its own
   public address. No listing writes Dex's address itself.

That endpoint exists only on the `oidc-registration` network (Maison, the registrar and
the gate scripts' one-shot curl, created by `ensure_oidc_registration_network`), not on
`pcs` where the apps are.

### The platform's gates (maison, mesh-console, auth-console, …): the template registers them

Each stack's ensure-script registers its gate's client right before its deploy
(`scripts/library/oidc-gate.sh`, the same endpoint and rules) and keeps it in that stack's
`.stack.env`; `ensure-gate-clients.sh` catches up afterwards. A gate deployed while
there was no Dex (an unclaimed box) has no client yet: whenever `ensure-dex.sh` **starts**
Dex — a claim, or the first drop-in connector a host template writes — it runs that
catch-up at once, which retries for up to a minute while the new Dex is not serving yet
(the registrar answers 503 until then). The browser goes to
`auth.${DOMAIN}`, Dex shows the connector chooser and sends the user on to Authelia (or
another connector), then back.

The registrar keeps no state: the caller keeps each secret, and a client's registration
access token is derived from `OIDC_REGISTRATION_TOKEN`. mesh-auth 2.0 removed the
PTR-attested `POST /register` on `:9092` that AppShield 4.x gates called themselves.

Dex reaches **Authelia** directly, never through Caddy: on the `authelia-internal`
network `local-auth.${DOMAIN}` (and the legacy `local-auth-${DOMAIN}`) is an alias of the
Authelia container, which serves HTTPS with this stack's own self-signed certificate. The
Local Account connector carries that certificate inline (`rootCAs`), so no mesh CA is
involved. The connector's issuer is the dot name once Authelia holds that alias, the dash
name before (`local_auth_host`, `scripts/library/authelia-ready.sh`).

## On disk

```
${DATA_ROOT}/AppData/auth/
├── docker-compose.yml  .env  .icon.svg  README.md   regenerated every self-check — don't edit
├── authelia/                         STATE — back it up
│   ├── configuration.yml             rendered every run
│   ├── users_database.yml            the accounts (Authelia owns it after the seed)
│   ├── db.sqlite                     sessions, regulation, schema version
│   ├── secrets/                      session, storage, reset, oidc-hmac, dex-client-hash
│   └── oidc/private.pem              JWKS signing key
├── dex/
│   ├── config.yaml  connector-count  rendered every run
│   ├── dex.db                        STATE — the OIDC clients apps registered, codes, refresh tokens, keys
│   ├── connectors.d/                 drop-ins: rebuilt only by the scripts that own them
│   └── frontend/                     rendered login theme (bind-mounted :ro)
└── .stack.env                        STATE — the stack's minted secrets

docker volume auth_auth-console-gate-data   the console gate's sessions (uid 65534)
```

**This folder is persistent but not backed up yet** (`backup: skip` in the compose file;
`doc/volumes.md`). A Maison backup restarts the stack through Maison, whose route sync
strips the routes this template writes into `docker-compose.override.yml`, so the
backup stays off until that is fixed. The gate's sessions are in a named volume.

Losing `authelia/` puts the box back to **unclaimed**. It is recoverable over SSH,
but the account is gone. Losing `dex.db` costs a re-login on each app, and the SSO of
any app whose client was registered there until its caller re-registers (ensure-dex.sh).

## What it needs from the other stacks

Nothing below is a `depends_on`, because that cannot point at another project. Each is
a reference by name or by path:

- **mesh** — `mesh-router-caddy` routes all three hosts. `mesh-router-agent` writes the
  mesh CA to `AppData/mesh/data/ca`, which Dex mounts. `smtp` relays Authelia's
  reset mail. The mesh `.env` is the source of this stack's `.env`.
- **`pcs` network** — external, created by `ensure_pcs_network` before any stack comes
  up. `dex-internal` belongs to this stack, and nothing outside it may join.
- **Order** — runs after the mesh stack and before `maison`, because its gate
  registers here.

## Day-to-day

```bash
# accounts (stdout is JSON)
sudo /DATA/AppData/mesh/scripts/tools/authelia-user-manager.sh list
printf '%s' 'pw' | sudo …/authelia-user-manager.sh claim <user>     # or: claim --generate <user>
sudo …/authelia-user-manager.sh add|delete|set-password|set-email …

# re-render one piece
sudo bash /DATA/AppData/mesh/scripts/self-check/ensure-dex.sh        # config + connectors
sudo bash /DATA/AppData/mesh/scripts/self-check/ensure-auth-stack.sh # redeploy the stack

# look
curl -s https://auth-<domain>/.well-known/openid-configuration | jq .
cat /DATA/AppData/auth/dex/connector-count
docker logs dex | head          # startup errors name the failing connector
docker logs auth-registrar      # `root app:` line, registration decisions
```

## Known traps

| Symptom | Cause |
|---|---|
| `dex` container missing | No connector (unclaimed and no drop-in). Expected; claim the account |
| Dex exits `failed to get provider` | A drop-in's issuer is down or not routed yet. Fix or remove the drop-in |
| Dex fails with `login.html … not a directory` | `compose up` ran before the frontend existed, so Docker created a directory. `provision-dex-frontend.sh` fixes it |
| Authelia: "encryption key does not appear to be valid" | The image is older than `db.sqlite`. Raise the pin; never lower it |
| Dex "Address already in use" on gRPC | A fixed IP was reintroduced on `dex-internal`. Use the alias |
| Gate logs `back-channel via the public issuer` | Its compose lacks `OIDC_INTERNAL_ISSUER_URL: http://dex:5556` |
| A 4.x gate stays on "sign-in unavailable" | AppShield 4.x registrar mode is gone (mesh-auth 2.0). Update the app to its AppShield 5 listing |
| Login on the bare domain bounces to `<app>-${DOMAIN}` | `ROOT_CLIENT_ID` was rejected; check the registrar's `root app:` log line |
| Logout leaves apps logged in | Dex image without session/logout support, or `DEX_SESSIONS_ENABLED` missing |

## See also

- `docker-compose.yml`, `scripts/self-check/dex.config.yaml.tmpl` and
  `auth/configuration.yml.tmpl`: the rationale behind every setting.
- `scripts/self-check/ensure-{authelia,dex,auth-stack}.sh`: their headers.
- `doc/alignment-with-template-root.md`: history of the split and the CasaOS removal.
