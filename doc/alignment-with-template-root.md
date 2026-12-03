# Aligning this template with `Yundera/template-root`

Working record of bringing the FOSS mesh template (`mesh-router-template-root`,
the `install.sh` self-serve product) into step with the managed Yundera PCS
template (`Yundera/template-root`, provisioned by `pcs-orchestrator`).

## Scope

**In scope**, and the subject of releases 1-5 below:

1. **Maison instead of CasaOS** - CasaOS dropped entirely.
2. **Dex + Authelia** - Authelia is the box-local credential; `casaos-oidc-bridge` gone.
3. **Relevant self-checks** - port what applies, skip what only makes sense on a VM
   Yundera provisioned.
4. **Env naming** - best-effort convergence on Yundera's key names.
5. **Dex sessions** - real single-logout, custom login theme, `dex-grpc` alias.
6. **Onboarding** - the owner claims the box's login, at install time or over SSH.

**Permanently OUT of scope.** These are not "later", they are decided:

| Not ported | Why |
|---|---|
| The admin app (`settings-center-app`) | A managed-PCS surface. This template's admin interface is the shell. What was "phase 4" below is cancelled, not deferred. |
| Yundera-cloud integration | `YUNDERA_API`, `USER_JWT`, `OPERATOR_API`, the support key, `ensure-yundera-user-data.sh` - all assume a control plane this product does not have. |
| The "Yundera Login" connector | `ensure-connector-yundera.sh` (formerly `ensure-yundera-login.sh`) federates to Yundera's IdP. The `connectors.d/` mechanism it used IS ported, so a fork can add its own; the connector is not. |
| Backup / kopia | The credentials come from `YUNDERA_API` with a `USER_JWT`. Porting it means designing a bring-your-own-storage path first - a separate piece of work. |

The three-file env split (`.pcs.env` / `.pcs.secret.env` / `.ynd.user.env`) is also
deliberately not adopted. It exists because the orchestrator stages two of those
files before `pcs-init.sh` runs. There is no orchestrator here - `install.sh`
writes one file the user owns, and that stays.

## The constraint that shapes the release train

`self-check.sh` slurps `scripts-config.txt` into memory and runs a **single pass**
("Script updates take effect on the NEXT run"). `Yundera/template-root` runs a second pass;
this repo does not.

So on the cycle that applies a new template:

- the new `docker-compose.yml` **is** copied, and `ensure-stack-up.sh` (still in the old
  list) brings it up;
- but ensure-scripts newly **added** to `scripts-config.txt` do **not** run until the next
  nightly cycle.

A release that adds a service *and* the ensure-script that provisions it therefore leaves
boxes with an unprovisioned service for up to 24h. That is what makes the migration engine
a hard prerequisite rather than a nicety: migrations run from the **newly downloaded tree,
before it is swapped in**, so they can prepare state for a version that is not on disk yet.

The engine cannot bootstrap itself — the *old* `ensure-template-sync.sh` is what runs during
the cycle that installs the new one. **Phase 0 must therefore ship alone, one release ahead
of everything else.**

`ensure-template-sync.sh` copies scripts with `cp -a` and no `--delete`, so scripts removed
from a release linger on disk instead of erroring. That is why this repo avoids the "one
noisy self-check cycle" that `template-root` documented for its CasaDash→Maison rebrand.
Dead files are untidy, not harmful; sweeping them is a separate change.

## Release train

Each release needs one nightly cycle to land on existing boxes. Allow a day on `main`
before merging to `stable`.

| Release | Contents |
|---|---|
| 1 | **Phase 0** - migration engine, `env-file-manager.sh`, two-pass self-check, env key renames ✅ shipped |
| 2 | **Phases 1+2** - Authelia/Dex, Maison in, CasaOS out, plus one convergence migration ✅ implemented |
| 3 | **Phase 3** - move `/DATA/AppData/casaos/apps/mesh` → `/DATA/AppData/mesh` ✅ implemented |
| 4 | ~~admin app~~ **CANCELLED** - out of scope, see the table above |
| 5 | **Version bumps + Dex sessions + onboarding** ✅ implemented, see "Release 5" below |

Phases 1 and 2 combine safely. Phase 3 is kept separate: it is the only step that touches
the stack's on-disk identity, and it deserves its own rollback boundary.

---

## Phase 0 — migration engine and env rename (release 1)

**Port from `template-root`:**

- `scripts/tools/env-file-manager.sh` — atomic set/get/delete/exists/sanitize with
  mode/owner preservation. Replaces the raw `grep`/`mv` pair in `library/common.sh`.
- `scripts/tools/run-migrations.sh` — filename-ordered, marker-tracked one-shots plus
  `.always.sh` variants. Markers live in `${MESH_ROOT}/migration-markers/`.
- `scripts/migrations/` + its README.

**Wire-up:** `ensure-template-sync.sh` runs migrations from the extracted tree **before**
the atomic swap into `template/`. A failed migration aborts the sync with nothing yet
propagated — no restore-from-backup needed, unlike `template-root`, which rsyncs first.

**Two-pass `self-check.sh`:** after pass 1, re-read `scripts-config.txt` and run entries
that were not in the in-memory list. Makes any future multi-part release converge in one
cycle instead of two.

**Renames:**

| Old | New | Why |
|---|---|---|
| `PROVIDER` | `PROVIDER_STR` | what `settings-center-app` reads (`getConfigBackend.ts`, `DomainPanel`) |
| `DEFAULT_PASSWORD` | `DEFAULT_PWD` | same |
| `MESH_SELF_CHECK_CRON` | `SELF_CHECK_CRON` | the admin app's cron endpoint writes this key |
| `ensure-self-check-cron.sh` | `ensure-nightly-self-check.sh` | the admin app invokes it by name |

Kept as-is: `MESH_AUTO_UPDATE`, `MESH_UPDATE_CHANNEL`, `MESH_TEMPLATE_URL`. Nothing
cross-repo reads them, and the channel model is better than Yundera's single-zip
`UPDATE_URL`.

**Also:** `ensure-public-ip.sh` gains `PUBLIC_IPV4(_DASH)` / `PUBLIC_IPV6(_DASH)` — Maison's
`.env.app` forwards all four to every app it installs.

**Migration:** `2026-08-02-01-rename-env-keys.sh`. `ensure-env-valid.sh` also carries an
in-place fallback (old key present, new key absent → migrate) so a box self-heals whatever
order things land in.

### What the first live test changed (2026-08-02, test2.nsl.sh)

Installing `stable` and updating to this tree on a real box found two problems. Both fixes
are in phase 0.

**1. The sync destroyed the interpreters running it.** `ensure-template-sync.sh` propagated
new scripts with a plain `cp` onto the live paths — including `self-check.sh` and itself,
both of which were executing. Bash parses lazily by byte offset, so both resumed inside the
new bytes:

```
ensure-template-sync.sh: line 121: syntax error near unexpected token `('   # from a 105-line file
self-check.sh: line 85: syntax error near unexpected token `then'
```

The files were valid on disk the whole time. Latent since long before phase 0 — it only
bites when a release shifts file length enough to move the parser onto a bad boundary, and
phase 0 grew both files by ~45 lines. **It will bite phases 1–3 harder.** Fixed by copying
each script to a temp file in the destination directory and `mv`-ing it into place: the
rename gives a new inode and the running interpreter reads its own unlinked copy to the end.

Note the asymmetry: **the fix cannot protect the cycle that installs it**, because the *old*
sync is the one running then. A box coming from a pre-fix template will always take one
noisy cycle. That is survivable — see below — and every cycle after it is clean.

**2. The transition cycle ran the stack on blank credentials.** In that same cycle the new
`docker-compose.yml` is installed and `ensure-stack-up.sh` applies it, but the rename
migration cannot have run yet. `mesh-router-agent` came up with an empty `PROVIDER`. The
public URLs kept answering for the ~600s route TTL and would then have gone dark until the
next nightly cycle — up to 24h. Fixed with two transition shims, to be removed together one
release after this one has rolled out:

- `docker-compose.yml` reads `${PROVIDER_STR:-${PROVIDER}}` / `${DEFAULT_PWD:-${DEFAULT_PASSWORD}}`.
- `library/common.sh` aliases the three renamed keys **in memory only** (`: "${NEW:=${OLD}}"`),
  so scripts reading the new name work before the file is rewritten. It writes nothing, so the
  migration and `heal_renamed_key` still see the real file state and still perform the rename.

**Rollout shape for phase 0, confirmed on the box:**

| Cycle | What happens |
|---|---|
| 1 | Old sync self-destructs (two syntax errors, exit 2). New scripts land anyway. `.env` still on old names. **Stack stays on valid credentials via the shims**; all endpoints 200. |
| 2 | Fixed sync runs. Migration renames the keys, marker written. 12/12, exit 0. |
| 3+ | Clean. Migration skipped via marker. |

Verified end to end: `PROVIDER_STR` and `DEFAULT_PWD` fingerprints identical before and
after (values moved, never regenerated), `.env` still `600` / `1000:1000`, `PUBLIC_IPV4/6`
backfilled, cron running under the new script name, no blank-variable warnings, CasaOS and
the Dex connector chooser both rendering.

Regression coverage lives in the scratchpad harnesses (56 assertions): the self-overwrite
case is reproduced with no network and no docker by serving the tree as a `file://` tarball
through `MESH_TEMPLATE_URL`.

### `UPDATE_URL` — the update source, renamed

`UPDATE_URL` is now the canonical key and holds a **full tarball URL**, matching
`template-root`'s key name and shape, and matching what `settings-center-app`'s
`/api/admin/update-channel` reads and writes through `env-file-manager.sh`. That endpoint is
why this rename mattered enough to do before the rest: without it the admin app's update
panel cannot drive this template (phase 4).

- Resolution order in `mesh_template_url()`: `UPDATE_URL` → `MESH_TEMPLATE_URL` (deprecated)
  → `MESH_UPDATE_CHANNEL` (deprecated, expanded to a branch URL) → stable branch.
- `install.sh` keeps `--channel` as a convenience and gains `--update-url` for an arbitrary
  tarball; either way the resolved full URL is persisted.
- Migrated by `scripts/migrations/2026-08-02-02-rename-update-url.sh`.
- **Format difference kept:** this template ships `.tar.gz` and extracts with `tar`;
  `template-root` ships `.zip`. A `.zip` URL is rejected with an explicit message rather
  than failing inside `tar` — same key, still not interchangeable archives. Adding `unzip`
  support would close that, at the cost of a new host dependency.

**Rollback trap found while testing this, and designed around.** The first version of the
migration *deleted* `MESH_UPDATE_CHANNEL` and `MESH_TEMPLATE_URL` once `UPDATE_URL` was
written. Pre-rename code reads `MESH_TEMPLATE_URL` and knows nothing about `UPDATE_URL`, so
a box that ran the migration and was then put back on an older tree — a reverted `main`, or
a pin to a `stable` that predates the rename — resolved nothing, fell through to the
built-in default, and **silently started tracking `stable` instead of the branch it was
on**. Reproduced on the test box: `mesh_template_url()` returned the stable URL while
`.env` clearly said `main`.

The migration and `install.sh` therefore **mirror** the resolved URL into
`MESH_TEMPLATE_URL` instead of deleting it, so old and new code agree either way.
`MESH_UPDATE_CHANNEL` is dropped immediately — old code prefers `MESH_TEMPLATE_URL` over it,
so it can no longer influence anything. `MESH_TEMPLATE_URL` goes with the other transition
shims one release later.

## Phases 1+2 — IMPLEMENTED (release 2)

**The port target moved before this was written.** `template-root` finished its own
phases 2 and 3 on 2026-08-02: `casaos` and `stacks/casaos/` are gone there,
`ensure-casaos-stack.sh` is deleted, and only `stacks/maison/` remains. So the
cohabitation shape planned below was skipped — this repo ports the **final** state
directly, which is simpler and matches upstream today.

What shipped:

| | |
|---|---|
| Added to the mesh stack | `authelia` (4.39) on `local-auth-${DOMAIN}` |
| Removed from the mesh stack | `casaos`, `casaos-oidc-bridge` |
| New stack | `stacks/maison/` → deployed to `${DATA_ROOT}/AppData/maison` |
| New scripts | `ensure-authelia.sh`, `ensure-maison-stack.sh`, `ensure-maison-app-mirror.sh`, `tools/deploy-stack.sh` |
| New template | `auth/configuration.yml.tmpl` |
| Dex connector | `casaos` → `authelia`; `enablePasswordDB` + break-glass admin removed |
| Root domain | `DEFAULT_SERVICE_HOST` `casaos:8080` → `maison:80` |
| Migration | `2026-08-02-03-authelia-maison.sh` |

Two things worth knowing about the implementation:

- **`stacks/` and `auth/` are read from `$TEMPLATE_DIR`, not a live location.**
  `ensure-template-sync.sh` propagates only `docker-compose.yml`, the `Caddyfile` and
  `scripts/`. Rather than adding two more propagation steps, `deploy-stack.sh` and
  `ensure-authelia.sh` read from `template/` — a pristine copy of the whole repo,
  refreshed on every sync, so it is always current. `install.sh --local` had to be
  taught to mirror both directories, since that path assembles `template/` by hand.
- **`uninstall.sh` no longer names containers.** It now runs `docker compose down
  --remove-orphans -v` against both project directories, with a named sweep only as a
  fallback. The old hand-maintained list already missed `dex`, `casaos-oidc-bridge`
  and `auth-registrar`; this release would have added three more.

The original plan for these phases follows, kept for the reasoning.

## Phase 1 — Authelia + Dex (release 2, part 1)

**Add:** `auth/configuration.yml.tmpl`, `ensure-authelia.sh`, and an `authelia` service
(`authelia/authelia:4.39`) on `local-auth-${DOMAIN}` with the usual
domain / nip.io / sslip.io label triple.

**Remove:** the `casaos-oidc-bridge` service, `BRIDGE_SECRET`, and the disposable
break-glass admin in `ensure-dex.sh` (its `httpd:2.4-alpine` bcrypt step and the
`dex/admin-password` + `dex/admin-hash` files). Authelia's own reset flow is the recovery
path now.

**Swap:** the `casaos` connector in `dex.config.yaml.tmpl` for the `authelia` one, keyed on
`AUTHELIA_DEX_SECRET`.

**Ordering:** `ensure-authelia.sh` immediately before `ensure-dex.sh` — it mints
`AUTHELIA_DEX_SECRET`, which the same cycle's Dex render interpolates into the connector.

Adaptations rather than verbatim copies:

- Keep this repo's pure-bash `${VAR//…/…}` substitution instead of `envsubst`. Not depending
  on gettext matters for an installer targeting arbitrary boxes. Note the pbkdf2 hash and
  the RSA PEM carry `$` sequences — that is exactly why `template-root` injects them through
  a heredoc outside `envsubst`; bash parameter expansion handles them natively.
- `notifier.smtp` points at `smtp://smtp:587`, the mail-gateway container already in this
  stack, so password reset works unchanged. Retag `sender` / `subject` off "Yundera".
- Port the Yundera Login connector block at the tail of `ensure-dex.sh` as-is: it already
  no-ops when `YUNDERA_API` / `USER_JWT` are unset, and gives forks a hook for their own IdP.
- Port `dex-theme/` but rename the theme directory off `yundera`.

> **User-visible break.** The local credential moves from CasaOS to a fresh Authelia `admin`
> account seeded from `DEFAULT_PWD`. Existing CasaOS passwords do not carry over. Needs
> release notes.

## Phase 2 — Maison in, CasaOS out (release 2, part 2)

**Add:** `stacks/` plus `tools/deploy-stack.sh` (verbatim — copies the stack template,
regenerates `<dest>/.env` from the unified `.env`, pulls and ups with backoff),
`stacks/maison/docker-compose.yml`, `ensure-maison-stack.sh` (minus its CasaDash
legacy-locations block — this repo never shipped `casadash`), `ensure-maison-app-mirror.sh`.

The mirror is still needed with CasaOS gone: existing boxes have apps under
`/DATA/AppData/casaos/apps/<app>`, which Maison lists as *unmanaged* (no env / compose /
update tabs) until mirrored into `/DATA/AppData/<app>/`.

> **Retired since.** `ensure-maison-app-mirror.sh` is deleted, as it was upstream on
> 2026-09-08 (template-root's `doc/root-migration.md`). CasaOS stopped writing
> `casaos/apps/<app>` the day it was removed, so the mirror was copying a frozen tree: the
> copy was the migration, and it was complete. Its nightly rewrite of each app's `.env` had
> also become harmful — it replaced the whole file, dropping the keys Maison computes
> (`DATA_ROOT`, `DATA_HOST_PATH`) until the app's next start. The old tree and the
> `.casaos-mirror` markers stay in place, unread.

**Remove:** the `casaos` service, and its references in `uninstall.sh`, `install.sh`,
`install.ps1`, `dev/docker-compose.yml`, `dev/README.md`.

**Flip:** `DEFAULT_SERVICE_HOST` from `casaos` to `maison` — the AppShield gate, **not**
`maison-app` — in `ensure-env-valid.sh`, the `Caddyfile` comments, and the three places
`README.md` documents it. Rewrite the root `x-casaos` block. Wire `${PUID}` / `${PGID}` into
`maison-app` (`template-root` hardcodes 1000).

Lost with CasaOS, with no Maison equivalent: the file manager, and CasaOS's magic-link email
sign-in (`USER_EMAIL` + `SMTP_HOST`). Everything else — app grid, store install, updates,
per-app env injection — Maison covers.

**Convergence migration** (this is what makes 1+2 safe in one release). It runs before the
new compose is copied and does the provisioning the newly-added ensure-scripts would
otherwise only do a cycle later:

```
scripts/migrations/2026-XX-XX-01-authelia-maison.sh
  1. mint AUTHELIA_DEX_SECRET into .env, run the NEW tree's ensure-authelia.sh
  2. run the NEW tree's ensure-dex.sh          (renders the authelia connector)
  3. sweep BRIDGE_SECRET, dex/admin-{password,hash}, casaos-oidc-bridge/
  4. docker rm -f casaos casaos-oidc-bridge
  5. retarget DEFAULT_SERVICE_HOST casaos -> maison (only if still 'casaos')
```

Maison itself needs no migration step: `ensure-maison-stack.sh` runs in pass 2 of the same
cycle, and until it does the root domain 502s rather than serving something wrong.

## Phase 3 — folder move — IMPLEMENTED (release 3)

`APP_DIR` is now `/DATA/AppData/mesh`, the same directory as `MESH_ROOT`, so compose,
`.env`, `template/`, `scripts/`, `log/` and `data/` all live in one place. Migration:
`2026-08-02-04-move-app-dir.sh`.

Two things the implementation needed beyond the plan:

- **The old path becomes a symlink, not a deletion** — as planned, for the stale
  `APP_DIR` in the running cycle and for rollback. `uninstall.sh` removes the link
  (never its target).
- **`common.sh` falls back to the old path when the new one has no `.env`.** Without
  it, migration *ordering* becomes load-bearing: migrations source `common.sh`, so on a
  box running the whole backlog in one cycle the earlier migrations would resolve
  `ENV_FILE` to a path the move migration has not created yet, find no `.env`, and mark
  themselves applied having done nothing. With the fallback every script works either
  side of the move and the migrations can run in any order. This shim goes with the
  others.

The Mesh Router tile in Maison flips from `UNMANAGED` to managed as a side effect —
Maison's managed scan is `stat(${DATA_ROOT}/AppData/<name>/docker-compose.yml)`.

The original plan follows.

### Original plan

`/DATA/AppData/casaos/apps/mesh` → `/DATA/AppData/mesh`, collapsing into the existing
`${DATA_ROOT}/AppData/mesh` so compose folder, scripts, template, log and data share one
root. The stack then becomes a *managed* Maison tile for free (Maison scans `/DATA/AppData`
and skips dotted names), which is why this repo needs no equivalent of `template-root`'s
`ensure-maison-yundera-mirror.sh`.

Must come after phase 2 — while CasaOS is installed, that path is the CasaOS-visible surface.

Touches `library/common.sh` (`APP_DIR`), `install.sh`, `install.ps1`, `uninstall.sh`,
`ensure-template-sync.sh`, `ensure-logrotate.sh`, `README.md`.

**The hazard:** `APP_DIR` and `ENV_FILE` are resolved when `common.sh` is sourced at the top
of a run. The migration that moves the directory executes *inside* `ensure-template-sync.sh`,
which then does `cp "$TEMPLATE_DIR/docker-compose.yml" "$APP_DIR/…"` against the now-stale
old path — recreating the directory it just moved, with `ensure-stack-up.sh` afterwards
running `docker compose` from there.

**The fix:** move, then symlink the old path at the new one. Every stale `APP_DIR` reference
keeps resolving for the rest of that cycle regardless of which `common.sh` is in effect; a
later release drops the symlink. The migration must be re-entrant — it briefly takes the
stack down.

## Phase 4 — admin app — CANCELLED

Not deferred, cancelled. The admin app (`settings-center-app`) is a managed-PCS
surface; this product's admin interface is the shell. See the scope table at the
top.

Two consequences worth recording, because they undo earlier decisions:

- **The script-name convergence is off.** `ensure-env-valid.sh` vs
  `ensure-env-vars-valid.sh`, `ensure-scripts-executable.sh` vs
  `ensure-script-executable.sh`, `ensure-stack-{pulled,up}.sh` vs
  `ensure-user-compose-{pulled,stack-up}.sh` — the only reason to rename was that
  the admin app invokes some of them by name. Keep this repo's names.
- **Phase 0's key renames are now unmotivated but stay anyway.** `PROVIDER_STR`,
  `DEFAULT_PWD` and `SELF_CHECK_CRON` were renamed because `settings-center-app`
  reads those names. They have shipped and boxes have migrated; renaming back
  would cost another migration for nothing.

## Release 5 — version bumps, Dex sessions, onboarding — IMPLEMENTED

### Version bumps

| Image | was | now |
|---|---|---|
| `mesh-router-tunnel` | 1.2.10 | 1.3.0 |
| `mesh-router-agent` | 1.0.11 | 1.1.1 |
| `mesh-router-caddy` | 1.2.5 | 1.2.6 |
| `mesh-auth` | 1.1.3 | 1.1.6 |
| `authelia` | 4.39 | 4.39.20 |
| `dex` | v2.43.1 | digest `af946950…a026b` |
| `maison` | 1.1.0 | 1.1.25 |
| `appshield` | 2.0.6 | 3.0.0 |

Only two carried mandatory config changes.

**`PROTECTED_APPS` → `x-compose-app.view: system`.** Maison **1.1.5 removed
`PROTECTED_APPS`**, so on 1.1.25 the key is silently ignored and the platform
stack becomes stoppable and uninstallable from the dashboard — and since phase 3
the mesh stack is a *managed* Maison tile, so it is directly exposed. `view` does
not raise `schema_version` and is inert on older images, so it shipped in its own
commit **before** the bump. It is set in both `stacks/maison/docker-compose.yml`
and the root `docker-compose.yml`.

**`APPSTORE_URL` became overridable**, and its comment now carries the pin
relationship: compose-relative store assets need Maison ≥ 1.1.21, so the image pin
and the store URL move together. This repo was already on the wrong side of that
— maison 1.1.0 against a post-conformance `AppStore@main` — so the store grid was
rendering iconless before this release.

Also picked up: `ROOT_CLIENT_ID: "${DEFAULT_SERVICE_HOST:-maison}"` on
`auth-registrar` (mesh-auth ≥ 1.1.4), which names the one app allowed to register
callbacks on the **bare** `${DOMAIN}`. Without it a login on the bare domain is
bounced to `<app>-${DOMAIN}` mid-flow — "SSO moved me to a different URL". And the
Maison tile icon URL, which had been 404ing since the AppStore repo renamed
`Apps/CasaDash/` to `Apps/CasaOS/`.

**AppShield 3.0.0 is drop-in here.** It removed `AUTH_HASH`/`AUTH_HASH_MODE`,
which this template never set. Its identity-propagation variables all live on the
admin gate, which does not exist here.

### Dex sessions, theme, and the `dex-grpc` alias

`DEX_SESSIONS_ENABLED=true` plus the `sessions:` block — **these move together**,
Dex refuses to start with one and not the other. 720h absolute *and* idle: Dex
defaults to 24h absolute with a **1h idle** timeout, so taking the defaults would
quietly cut SSO to one hour of inactivity.

The image is pinned **by digest to a `master` build**, deliberately. RP-Initiated
Logout (PR #4674) and Back-Channel Logout with a `sid` claim (PR #4945) are merged
upstream but unreleased; v2.45.1 predates both and advertises no logout at all.
By digest and not `:master` so a push to trunk cannot reach the fleet on its own.
**Repin to a release as soon as one carries both PRs.**

`ensure-dex.sh` mints `DEX_SESSION_KEY` (folded in from `ensure-dex-session-key.sh`) — 24 random bytes as base64,
which is exactly 32 ASCII characters. Dex accepts only 16/24/32 **bytes**, so
`openssl rand -hex 32` (64 chars) would be rejected.

`dex-theme/` lives at the repo root and is read through the
own-tree-then-`$TEMPLATE_DIR` fallback that `ensure-authelia.sh` already uses for
its config template — `ensure-template-sync.sh` propagates only compose, the
Caddyfile and `scripts/`, so `template/` is the only copy in the live layout.
The theme is renamed off `yundera` to `mesh`; `icon-yundera.svg` and
`icon-casaos.svg` are dropped with their CSS rules, since neither connector
exists here. The login page names the box's own domain (`frontend.issuer`), which
is both vendor-neutral and the anti-phishing cue.

`tools/provision-dex-frontend.sh` is a **tools/** script with two callers
(`ensure-dex.sh` and `ensure-stack-up.sh`) because compose bind-mounts
`login.html`/`header.html` as single FILES: any `docker compose up` before they
exist makes Docker create them as DIRECTORIES and `dex` can never start again.
It empties the theme directory in place rather than `rm -rf`-ing it — a bind mount
follows the **inode**, so recreating the directory leaves a running container
mounted on the deleted one and every asset 404s.

The pinned `ipv4_address: 172.31.7.2` is replaced by a network-scoped `dex-grpc`
alias. Docker will not reconfigure an existing network's IPAM, so
`migrations/2026-09-07-10-drop-dex-internal-ipam.always.sh` sweeps the stale
bridge. It is `.always.sh`, **not** a one-shot: `run-migrations.sh` writes a
one-shot's marker on *any* successful exit, so a deferral (the network still has
attached endpoints mid-cycle) would be recorded as done and the sweep would never
happen.

### Onboarding

The box now seeds its owner account **unclaimed** — present but `disabled: true`,
which Authelia enforces at authentication. Two hard Authelia 4.39 schema
constraints shape that seed, and violating either kills the container at startup,
taking every interactive login with it: a user entry must carry a **non-empty
`password:`** (hence a throwaway random hash, never printed), and `users:` must
**not be empty** (hence a placeholder key that `claim` renames rather than
create-then-delete).

`DEFAULT_PWD` is no longer the login password. It is an app-seed secret injected
into every installed app as `default_pwd` / `PCS_DEFAULT_PASSWORD` /
`APP_DEFAULT_PASSWORD`, so using it as the human credential put the owner's own
password in every app's environment. It still flows to apps unchanged.

`install.sh` gained the precedence ladder **flag > existing `.env` > prompt >
default**, so a re-run to update asks nothing — every value is already on disk.
Prompts read `/dev/tty`, not stdin: the documented install path is
`curl … | bash`, where stdin is the script itself and `[ -t 0 ]` is false even
with a terminal present. Four paths, all exercised:

| Invocation | Result |
|---|---|
| `--claim-user` + `--claim-password` | claimed, no prompt |
| `--generate` | claimed, password printed once, never stored |
| neither, with a terminal | prompts for username + password (twice, no echo) |
| `--yes` with neither | left unclaimed, prints the SSH claim command |

`tools/authelia-user-manager.sh` is ported nearly verbatim, which is why
`ensure-yq-installed.sh` exists: `yq` is a deliberate exception to this repo's
no-host-dependencies rule, taken so the read-modify-write over
`users_database.yml` is one implementation rather than two. It is **not** a
dependency of login — `ensure-dex.sh`'s claimed-ness probe fails **open** without
it, and the installer treats a failed yq install as non-fatal.

The Local Account connector moved out of `dex.config.yaml.tmpl` into
`ensure-dex.sh` and is now conditional on claimed-ness, which is also what makes
the `connectors.d/` drop-in mechanism possible (drop-ins cannot be appended to a
template whose `connectors:` key already has inline items). An unclaimed box
renders **zero** connectors. That is a legitimate transient state, but Dex refuses to
start on it ("server: no connectors specified"), so the script logs it loudly with the
exact fix command and keeps the `dex` container **absent** until a connector exists
(`dex_wanted`, `library/common.sh`; the auth stack comes up with `--scale dex=0`).
Before 2026-10-02 Dex was left to crash-loop there, which failed the auth stack's
settle check and every fresh Yundera create. Since then Local Account is itself a
drop-in, `connectors.d/authelia.yaml`, written by `ensure-authelia.sh`:
`ensure-dex.sh` owns no connector.

`authentication_backend.file.watch: true` was added to the Authelia config: the
user manager rewrites `users_database.yml` from the host, and without `watch` a
claim or password change does not take effect until `docker restart authelia`,
which drops every session on the box.

## Auth stack split — IMPLEMENTED (unreleased, 2026-09-30)

`dex`, `authelia` and `auth-registrar` left the mesh stack for their own compose project,
`auth` (`stacks/auth/`, deployed to `${DATA_ROOT}/AppData/auth` by
`ensure-auth-stack.sh`). Done in step with the same split in `Yundera/template-root`, which
also gains a `mesh` stack there; the shared conventions:

- **Only the project moves.** Container names, hostnames, labels, env and bind-mount paths
  are unchanged, and the data stays under `${DATA_ROOT}/AppData/mesh`. Moving it is a
  separate migration, if ever.
- **`pcs` is external in every stack** and created by `ensure_pcs_network`, so no stack
  owns it and none has to come up first. `dex-internal` moved with Dex and belongs to the
  auth project; `adopt_network` drops the mesh-owned copy once it is empty.
- **Cutover without a login gap.** The mesh `up` skips `--remove-orphans` while it still
  holds containers the auth stack declares (`services_handed_over`); the auth deploy then
  evicts them (`evict_name_squatters`) and recreates them. If the auth deploy fails, the old
  containers keep serving.
- `deploy-stack.sh` gained a per-stack `pre-up.sh` hook, run after the eviction and before
  `up`: the auth stack uses it for `adopt_network` and the Authelia pin floor, which moved
  off `ensure-stack-up.sh` with the service.

Closed gap: Mesh Console's "default app" action used to recreate only the mesh stack, so
`auth-registrar`'s `ROOT_CLIENT_ID` lagged until the next self-check. Since mesh-console
1.2.0 the console calls the template's own `scripts/tools/set-default-app.sh <host> <port>`
— a contract both templates implement for their own layout — which writes the setting and
re-runs `ensure-stack-up.sh` then `ensure-auth-stack.sh`.

Rolling a box back to a pre-split template leaves the three containers in the `auth`
project, and the old `ensure-stack-up.sh` has `evict_name_squatters` (6548236), so its mesh
`up` evicts and recreates them under `mesh`; `${DATA_ROOT}/AppData/auth` is left behind as
an inert directory. `ensure_pcs_network` creates `pcs` carrying the mesh project's compose
labels for exactly this case: the old compose declares `pcs` as its own, and compose refuses
a same-named network whose `com.docker.compose.network` label does not match.

## Auth state move — IMPLEMENTED (unreleased, 2026-10-01)

The split above moved the compose project and left the state in the mesh root. It has now
followed, to the same layout `Yundera/template-root` adopted the same day — each stack keeps
its state in the folder named after it:

| Was | Is |
|---|---|
| `${DATA_ROOT}/AppData/mesh/auth` | `${DATA_ROOT}/AppData/auth/authelia` |
| `${DATA_ROOT}/AppData/mesh/dex` | `${DATA_ROOT}/AppData/auth/dex` |
| `${DATA_ROOT}/AppData/mesh/dex-frontend` | `${DATA_ROOT}/AppData/auth/dex/frontend` (re-rendered, not moved) |

`${DATA_ROOT}/AppData/mesh/data` (certs, Caddy) was already the mesh stack's own and stays.

- **A rename, with nothing stopped.** `adopt_auth_state` (`library/common.sh`) `mv`s the two
  directories; a container bound to the old path keeps the same inode until the auth deploy
  recreates it on the new one. Both pairs are checked before either is touched, and it refuses
  when both sides hold files rather than guessing.
- **Two callers, deliberately.** `migrations/2026-10-01-10-move-auth-state-into-auth-folder.sh`
  is the normal path: it fails hard, which aborts the sync with the old tree — still matching
  the old layout — in place. But migrations never run with `MESH_AUTO_UPDATE=false`, so
  `ensure-authelia.sh`, `ensure-dex.sh`, `ensure-auth-stack.sh` and `authelia-user-manager.sh`
  call it too, fatally. That is a departure from `template-root`, which is migration-only: it
  has no equivalent of a box that takes new scripts without running migrations.
- **`restart_if_bound`** replaces the bare `docker restart` in `ensure-authelia.sh` and
  `ensure-dex.sh`. Between the rename and the deploy an old-bound container must not be
  started again — Docker would recreate the missing bind source as an empty directory.
- The old `dex-frontend/` is swept by `ensure-auth-stack.sh` once the stack is up on the new
  theme path. Not by a migration: a one-shot that defers exits 0 and gets its marker anyway.
- `uninstall.sh` now removes `${DATA_ROOT}/AppData/auth` whole, like `maison/`.
- **Not done on the `--windows` / `install.ps1` path.** It runs no self-check, so nothing
  renders Authelia's or Dex's config there in the first place.

**Rolling back** to a template that predates this binds the old paths, which Docker creates
empty: the box comes up unclaimed while the real state sits in `AppData/auth`. Move it back
first:

```bash
M=/DATA/AppData/mesh
docker rm -f authelia dex
mv /DATA/AppData/auth/authelia $M/auth
mv /DATA/AppData/auth/dex      $M/dex
# then sync the older template and run self-check.sh
```

## Convergence with `template-root` — script-level, 2026-10-01

Background: `Yundera/template-root` is to stop carrying its own copies of the mesh, auth,
maison and terminal scripts and run this template's self-check unmodified, adding only what
is Yundera-specific around it (its `doc/mesh-stock-switch.md`). "Keep the best version of
both, here" is therefore the rule for anything generic. Done in this pass:

- **`self-check.sh` re-runs the whole list when the sync changed it**, instead of appending
  the new entries after the old ones. Ordering rules in `scripts-config.txt` now hold on the
  cycle that first delivers a script. Also from `template-root`: the exec-bit bootstrap before
  the first script runs, and skipping (not failing) a script the update removed mid-run.
- **`library/authelia-ready.sh`** (`wait_for_authelia`). `ensure-authelia.sh` now returns only
  once Authelia serves again, and `ensure-auth-stack.sh` gives Dex one more start, after
  Authelia answers, whenever the deploy recreated it. Dex opens connectors once, at startup.
- The state layout above, and `restart_if_bound`.

In the other direction, `template-root` renamed its auth network `yundera-auth` back to
`dex-internal`, the name used here.

### Second pass, same day — the rest of the ports, and the seams

**Ported:**

- **`ensure-public-ip.sh`: `PUBLIC_IP_MODE` and the reachability probe.** The two templates
  answered "what is my public IP" in opposite ways, each right for its own box, so both are
  kept and the mode is stated in `.env`. `egress` (default, unchanged) asks the outside world;
  `interface` is `template-root`'s rule — the address on a local interface, IPv6 when there is
  no public IPv4, `127.0.0.1` when there is neither. Both ask mesh-router-backend's
  `POST /router/api/probe` (URL from `PROVIDER_STR`, never derived from `DOMAIN`): in
  `interface` mode an address that does not answer is dropped; in `egress` mode it is a
  warning, because the address is a NAT device's and a router that drops ICMP is ordinary.
  Parsed with `sed` — no `python3`, unlike the original. Not ported: the netplan / `ens19`
  step, which stays a Yundera host step and must run first.

  One addition the original lacks: every probe carries a **control address** per family
  (Cloudflare's resolvers), and a family whose control comes back unreachable gets no
  verdict. Found on watch.nsl.sh the day this was written — the nsl.sh backend had no IPv6
  connectivity and reported every IPv6 address as unreachable, which in `interface` mode
  would have cleared a working address.
- **auth-console gate as `65534`**, with `ensure-auth-stack.sh` creating and chowning
  `auth-console/gate-data` before `up`. A gate still running as root is stopped first: it
  rewrites `sessions.json` as itself on shutdown, which on watch landed after the chown and
  cost the console its sessions once.
- **`cpu_shares`** on tunnel, agent, Caddy, smtp, Dex, Authelia and the registrar — the same
  weights as `template-root`.

**Seams** — values `template-root` hardcodes that are really a deployment's own. Each is an
`.env` key with this template's behaviour as the default, so a stock tree can carry another
product's values without a fork:

| Key | Default | Replaces, in `template-root` |
|---|---|---|
| `BRAND_NAME` | the box's domain (`PCS` as mail sender name) | `Yundera` as TOTP issuer, mail sender and subject tag |
| `DEX_THEME_SRC` | the shipped `dex-theme/` | its own `dex-theme/themes/yundera` |
| `PLATFORM_PROJECTS` | `mesh,auth,maison,mesh-console` | `mesh,auth,yundera,maison,kopia,terminal` |
| `OPERATOR_API`, `TRUSTED_PUBKEY_HOST_SUFFIXES` | empty (feature off) | the operator URL and `yundera.com` on auth-console |
| `PUBLIC_IP_MODE` | `egress` | `interface`, above |
| `TERMINAL_USER` | `root` | `admin` (already a key) |

The theme is installed into a fixed slot (`themes/mesh`) whatever the source calls it, so the
Dex config and the compose mount do not have to follow a name. Left as they are: Authelia's
JWKS `key_id` (`pcs` here, `yundera-pcs` there — a one-time key rotation at adoption, not
worth a knob) and the `x-casaos` metadata blocks.

## Mesh CA and on-box issuer pins — IMPLEMENTED (unreleased, 2026-10-01)

Ported from `template-root`. Dex's calls to Authelia (`local-auth-${DOMAIN}`) and every
first-party gate's calls to Dex (`auth-${DOMAIN}`) used to resolve those names publicly: out
through the gateway and back into the same machine. They now stay on the box — by two
different means.

- **The gates: no pin, no CA.** `auth-registrar` (mesh-auth 1.1.7) is given
  `INTERNAL_ISSUER_URL=http://dex:5556` and returns it as `internal_issuer_url`; AppShield
  3.1 sends its discovery, token and key requests there and keeps the public issuer as the
  identity. The mesh-console, auth-console and Maison gates mount nothing from the mesh
  stack. (They briefly carried the same pin as Dex, in the working tree only; it never
  shipped.)
- **Dex: superseded 2026-10-28, see "Dex → Authelia on the auth stack's own TLS" below.**
  The pin was `extra_hosts: "local-auth-${DOMAIN}:host-gateway"`. The issuer string
  is unchanged; only the lookup moves, to this host's `:443`, which is mesh-router-caddy.
- **The trust.** On that path Caddy serves the mesh certificate (`gateway_tls`), so Dex
  gets `SSL_CERT_DIR=/ca` and a read-only mount of `data/ca`. A directory adds
  roots to the image's bundle; `SSL_CERT_FILE` would replace it.
- **The CA in its own folder.** `CA_CERT_PATH=/app/ca/ca-cert.pem` on the agent, so the mount
  never carries `key.pem`. Without it the agent writes the CA beside the key.
- **Moved, not copied.** `ensure-stack-up.sh` moves `data/certs/ca-cert.pem` to
  `data/ca/ca-cert.pem` before `up` — one CA file, the agent its only writer — and only when
  the compose file about to start sets `CA_CERT_PATH`. The agent requests a fresh certificate
  at every start and rewrites the CA at that path, so the moved file is refreshed in place and
  a rolled-back agent just writes `data/certs/ca-cert.pem` again.
- **The probe is a warning here.** `ensure-dex.sh` checks Authelia's discovery document over
  the on-box path and logs when it fails, but renders the Local Account connector either way.
  `template-root` omits the connector instead, which suits a box that normally has a second
  one; here it is usually the only one.
- Not ported: the `(dex_router*)` Caddy snippets. They move Dex's TLS choice and upstream
  from labels into the Caddyfile and change nothing about the path.
- Not covered: the Terminal gate (a copy of the store app, on both templates), and store apps
  in general — each gets the on-box path when its AppShield pin reaches 3.1. A new CA reaches
  the file at the next agent start, but Dex would need a restart to load it — Go reads its
  roots once.

Tested on watch.nsl.sh 2026-10-01 from the working tree (`file://` tarball), two runs, 19/19:
the CA moved, Dex opened the Local Account connector over the pinned path, and all three
gates registered and redirected to Dex. A browser login end to end was not done.

This is the real fix for the cold-boot crash loop listed below: Dex no longer needs the public
route to be registered to open its connector.


## Dex → Authelia on the auth stack's own TLS — IMPLEMENTED (unreleased, 2026-10-28)

Replaces Dex's pin above. The pin terminated on mesh-router-caddy with the mesh certificate,
so the Local Account connector depended on what that certificate covered; backend 2.0.43
dropped `*.<zone>` from it and the connector failed on every box at its next renewal
("Connector failed to initialize"). The mesh no longer appears on that path at all:

- **Authelia serves TLS itself on 443** (`server.tls`), with a self-signed certificate for
  `local-auth-${DOMAIN}` that `ensure-authelia.sh` mints into `authelia/tls/`, and mints again
  when DOMAIN changes or it nears expiry. Authelia refuses OIDC over plain HTTP
  (`invalid X-Forwarded-Proto header value 'http'`) and on a host it is not configured for, so
  neither `http://authelia:9091` nor Dex's `issuerAlias` can replace it.
- **Dex reaches it by its public name on `authelia-internal`**, a network of the two alone,
  where Authelia carries the alias `local-auth-${DOMAIN}`. No `extra_hosts`.
- **The trust is in the connector**: `rootCAs` holds the certificate inline (base64), written
  by `ensure-authelia.sh` with the rest of the connector. Dex adds it to the system pool for
  that connector only. No `SSL_CERT_DIR`, no mesh CA mount, no file shared between the two.
- **Caddy proxies the browser routes over HTTPS** (`tls` option in `stacks/auth/routes`),
  without verifying the upstream: the hop stays on `pcs`, like every plain-HTTP upstream.
- The readiness probe (`library/authelia-ready.sh`) asks Authelia the same way, over pcs with
  the same certificate, and no longer waits for Caddy to re-add the route after a restart.

`data/ca` stays where it is: the agent still writes it, but nothing in the auth stack reads it.

## What a Yundera PCS will rely on here — decided 2026-10-01

The switch on the `template-root` side has not started; these are the decisions that make
this template's behaviour fleet-facing once it does (`template-root/doc/mesh-stock-switch.md`
has the whole picture).

- **`install.sh` from jsDelivr is how a PCS gets this template.** `--yes --provider --domain
  --email --channel`, no claim flags (the box stays unclaimed). A change to the installer is
  therefore a change to PCS provisioning, and the jsDelivr purge is part of releasing it.
- **A failed run fails the PCS create**, the check-only steps included (`ensure-root-domain`,
  `ensure-route-registered`). Keep them strict and keep their retry budget honest about a
  cold route registration.
- **Yundera drives this template's version on a PCS (changed 2026-10-07).** The earlier
  rule — "each template updates itself from its own channel; the update panel is neither
  hidden nor locked" — is reversed: a mesh release must not reach production PCS boxes
  before Yundera promotes it. `template-root` pins a mesh commit and writes, on every run,
  `UPDATE_URL=…/archive/<sha>.tar.gz`, `SELF_CHECK_CRON=disabled` and
  `MESH_UPDATES_MANAGED_BY=Yundera`; its own nightly run then runs this template's
  self-check, which syncs to the pin through the normal path (migrations, revision marker).
  `MESH_AUTO_UPDATE` stays `true` — `false` would skip migrations. One cron per box.
  The knob is generic: any operator-provisioned box can use it.
- **`EMAIL`: `EMAIL_SYNC=false`.** On a PCS the orchestrator's value is authoritative, so the
  Yundera layer sets `EMAIL_SYNC=false` and upserts `EMAIL` itself; `ensure-email-synced.sh`
  then leaves the key alone. Generic: any operator-provisioned box wants the same knob.
- **A provider string may contain `@`.** A Yundera PCS's user id is `<uid>@yundera.com`, and
  `install.sh`'s allowlist used to reject it — every PCS install would have failed. Its error
  output now redacts the signature as well: an operator running the installer from its own
  self-check keeps that output in a log.
- **Adoption is `install.sh`, with no outage.** The installer takes the mesh stack down only
  on an identity change or `--clean-restart`; a plain re-run — which is how an existing PCS
  adopts this tree — lets the self-check recreate the changed services in place.

## Per-stack state and a filtered `.env` — IMPLEMENTED (unreleased, 2026-10-05)

Both templates now split a stack's env the same way:

- **`<stack>/.stack.env`** (0600, never regenerated) holds what a stack's own
  ensure-scripts mint for it alone. Here, `auth/.stack.env`: `DEX_SESSION_KEY`
  (`ensure-dex.sh`), `AUTHELIA_DEX_SECRET` (`ensure-authelia.sh`),
  `AUTH_CONSOLE_ASSERTION_SECRET` (`ensure-auth-stack.sh`). `MESH_CONSOLE_ASSERTION_SECRET`
  stays in the mesh `.env`, the mesh stack's own folder. In template-root:
  `yundera/.stack.env` (`ADMIN_ASSERTION_SECRET`) and `kopia/.stack.env` (`BACKUP_*`).
- **Each generated `<stack>/.env`** holds only the keys its compose interpolates
  (`emit_env_for_compose`, ported from template-root's `env_emit_for_compose`), from the
  mesh `.env` then `.stack.env`, plus `deploy-stack.sh`'s extras. It used to be a
  wholesale copy, so auth/maison/terminal each carried `PROVIDER_STR`, `DEFAULT_PWD` and
  every console secret.
- **Moving an existing box** is done by the scripts that own the keys
  (`stack_env_adopt`, `library/common.sh`), not by a migration, so it also happens with
  `MESH_AUTO_UPDATE=false`. The source file is first saved whole as
  `.env.<YYYY-MM-DD>.old` (0600), then each key is copied, read back and deleted from
  the `.env`. **Rolling back** to a tree that predates this re-mints the three secrets
  (one round of re-logins); the old values are in that `.old` file.
- Yundera's `library/mesh.sh` stopped seed-once-ing the three into the mesh `.env`, or
  each night would put back what the mesh had just moved out.
- Not covered: `install.ps1` writes `auth/.env` itself on Windows.

## Open follow-ups

- **Delete the `.env.<date>.old` snapshots** left by the per-stack state move, once the
  fleet has run on it without a rollback.

- ~~`MESH_UPDATE_CHANNEL` is a branch name, not a URL.~~ **Done** — see below.
- ~~`uninstall.sh` removes a stale container list.~~ **Done** with phases 1+2 — it now
  runs `docker compose down --remove-orphans -v` against both project directories.
- ~~**Dex cold-boot crash loop.**~~ **Addressed** by the on-box issuer pin above (to confirm
  on a fresh install). Was: on a fresh install Dex validates its connector's issuer over
  the *public* gateway before `ensure-route-registered.sh` has run, gets
  `502 {"error":"No routes available"}` and exits; `restart: unless-stopped` recovers it a
  few seconds later. Cosmetic but alarming in logs. Phase 1 does not fix it — Authelia's
  issuer is gateway-routed the same way. Real fix is ordering, or lazy connector opening.

  Release 5 narrows the window without meaning to: an **unclaimed** box renders no
  connectors at all, so there is nothing for Dex to resolve on that first boot (since
  2026-10-02 Dex is not even started then). The loop is back the moment the box is
  claimed.
- **Repin Dex to a release.** The digest pin is a `master` build. Repin as soon as an
  upstream release carries PR #4674 and PR #4945 (expected > v2.45.1). Tracked here
  rather than only in the compose comment, so it surfaces on the next pass.
- **Drop the phase-0 transition shims.** `${PROVIDER_STR:-${PROVIDER}}` /
  `${DEFAULT_PWD:-${DEFAULT_PASSWORD}}` in `docker-compose.yml`, the in-memory aliases in
  `library/common.sh`, the `MESH_TEMPLATE_URL` mirror, and the old-`APP_DIR` symlink from
  phase 3. All were "remove one release later"; that release has not happened. With the
  admin app cancelled there is nothing left to coordinate with, so this is now free.

## Not ported

`template-root`'s self-check runs on a VM the orchestrator provisioned. This one runs on a
machine the user already administers, so these would have the installer reconfigure a box
that is not ours:

`ensure-pcs-user.sh`, `ensure-ssh.sh` (rewrites sshd config), `ensure-swap.sh`,
`ensure-support-key.sh`, `ensure-yundera-user-data.sh`, `ensure-outbound-ip-family.sh`, and
the Proxmox/LVM handling in `library/common.sh`.

OS updates are the exception, and went the other way (2026-12, Yundera Trello #1072).
template-root's `ensure-ubuntu-up-to-date.sh` never upgraded anything: it ran `apt-get update`
and listed what was pending, and patching depended on whatever the distro image set up — on
Debian, nothing. The real job now lives here, in `ensure-os-up-to-date.sh` (Debian:
`unattended-upgrades` on Debian stable + Docker CE stable within a pinned major, upgrades in
the nightly run only), so FOSS boxes get it too. A machine whose owner patches it
themselves opts out with `MESH_OS_UPDATES=off`.

Nor the pieces listed in the scope table at the top: the admin app and its
`ensure-admin-user.sh` / `ensure-admin-gate-secret.sh`, `ensure-connector-yundera.sh`,
`ensure-maison-yundera-mirror.sh` (unnecessary since phase 3 made this stack a managed
tile), and the whole backup/kopia set (`ensure-backup-{config,credentials}.sh`,
`ensure-kopia-stack.sh`, `stacks/kopia/`, `library/kopia.sh`).

`onboarding.sh` is **not** ported either, but for a different reason: it is a thin wrapper
over the `claim` verb plus a state marker the admin app's wizard reads. `install.sh` and
`authelia-user-manager.sh claim` cover the same ground here. Its deployment-override seam
(an executable drop-in in the runtime data dir, `exec`'d in place of the shipped script)
is worth remembering if this template ever needs per-deployment onboarding behaviour.
