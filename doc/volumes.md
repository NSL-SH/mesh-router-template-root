# Volume policy: bind mount or named volume

Applies to every stack this template deploys (`mesh`, `auth`, `guard`, `maison`) and to the
stacks Yundera's `template-root` deploys on top of it (`yundera`, `kopia`; see that repo's
`doc/volumes.md`). Store apps follow their store's own rules, not this page.

## The rule

The mount type says **how much the data matters**. A reader can tell what a box loses on a
migration or a dead host by looking at the mount type alone.

| Kind of data | Mount | Backed up | Lost on migration / host failure |
|---|---|---|---|
| **Persistent:** user data, or state the owner would have to re-create by hand | bind mount, `${DATA_ROOT}/AppData/<stack>/…` | **yes** | no, it is restored |
| **Semi-transient:** should survive a restart or recreate, but the box rebuilds it or does fine without it | **named volume** | no | yes, and that is accepted |
| **Template-rendered config:** files the self-check writes from the host before the stack starts | bind mount (`:ro` where the container only reads) | no | no harm, the next sync re-renders them |
| **Shared between stacks:** one stack writes, another stack reads | bind mount under the writer's folder | follows the data's own kind | follows the data's own kind |
| **Host interfaces:** docker socket, `/proc`, cgroups, journal, `/etc/localtime` | bind mount, `:ro` where possible | n/a | n/a |
| **Scratch:** must not survive a restart | `tmpfs` | n/a | n/a |

In short: **a bind mount under `AppData` means "this matters"**, and **a named volume means
"nice to keep, fine to lose"**.

### Why the two exceptions to "semi-transient → named volume"

- **Template-rendered config.** The scripts render these files on the host (`ensure-dex.sh`,
  `ensure-guard-stack.sh`, `ensure-template-sync.sh`), before `docker compose up`. A named
  volume would force them to write under `/var/lib/docker/volumes/` or go through a helper
  container. Docker turns a *missing* bind source into a directory, so a single-file mount
  must be created before the stack comes up (see the Caddyfile and dex `login.html` comments).
- **Shared between stacks.** A named volume shared by two compose projects must be
  `external: true` and created before either project starts, which adds an ordering
  constraint between stacks. A bind path under the writer's folder has no such constraint.

### Naming and placement

- Declare named volumes at the bottom of the stack's compose file, with a comment saying what
  they hold and that the data is expendable. Compose prefixes them with the project name
  (`smtp-data` → `mesh_smtp-data`).
- Bind mounts live under the stack's own folder: `${DATA_ROOT}/AppData/<stack>/…`. Never
  under another stack's folder, except to *read* shared data (see above).
- Do not declare a named volume no service mounts.

### Things to keep in mind

- **Disk.** Named volumes live in `/var/lib/docker/volumes`, on the root filesystem, not
  under `/DATA`. Something that grows (logs, databases) puts pressure on the root disk.
- **Removal.** `docker compose down --volumes`, `docker volume prune` and an uninstall that
  deletes data all remove named volumes. Semi-transient data must survive that without a
  support ticket: the next self-check, or the service's own start, rebuilds it.
- **Migrations.** A migration that moves a stack to another host or folder copies the bind
  mounts and drops the named volumes. That is the point of the split. A migration must not
  try to carry them over.
- **Backups.** Maison backs up a stack's folder unless the stack declares `backup: skip`.
  A stack holding persistent data must not skip, or must back that data up another way. A
  stack that skips must hold no persistent data.

## Where each stack stands

Aligned on 2026-12-17 (`scripts/migrations/2026-12-17-01-semi-transient-volumes.sh` copies
the old directories into the new volumes; the old directories stay behind, unread, until a
later release removes them).

| Stack | Path / volume | Kind | Mount | Backed up |
|---|---|---|---|---|
| mesh | `Caddyfile` | rendered config | bind `:ro` | no (stack skips) |
| mesh | `mesh_certs` | semi-transient (agent cert + key, re-fetched at start); **carried by a migration**, the target's Caddy needs it while the routing hold keeps the agent down | named volume, read by Caddy and Mesh Console | no |
| mesh | `mesh_usage` | semi-transient (usage-report state) | named volume, read by Mesh Console | no |
| mesh | `mesh_caddy-config` | semi-transient (Caddy's autosave) | named volume | no |
| mesh | `mesh_mesh-console-gate-data` | semi-transient (sessions) | named volume | no |
| mesh | `mesh_smtp-data` | semi-transient (mail delivery stats) | named volume | no |
| mesh | `data/ca` | semi-transient, **shared**: the auth stack reads it | bind | no |
| mesh | `data/caddy/data` | semi-transient (ACME state), **shared**: Maison copies certificates from it (`cert-store`) | bind | no |
| mesh | `data/caddy/log` | semi-transient, **shared**: CrowdSec reads it | bind | no |
| auth | `authelia/` | **persistent**: the local account, 2FA devices, secrets | bind | **not yet** (see below) |
| auth | `dex/dex.db` | **persistent**: the OIDC clients apps registered (a lost one is not re-registered until its caller's record changes) | bind | **not yet** |
| auth | `dex/config.yaml`, `connectors.d/`, `frontend/` | rendered config | bind | not yet (to be included: keeps a restore startable) |
| auth | `.stack.env` | **persistent**: the stack's minted secrets | file in the folder | **not yet** |
| auth | `auth_auth-console-gate-data` | semi-transient (sessions) | named volume | no |
| maison | `maison_gate-data` | semi-transient (sessions, MCP OAuth state) | named volume | no |
| maison | `${DATA_ROOT}` → `/DATA` | host interface (Maison manages all app data) | bind | n/a |
| guard | `crowdsec/nsl` | rendered config | bind `:ro` | no (stack skips) |
| guard | `guard_crowdsec-etc`, `guard_crowdsec-data` | semi-transient (hub, credentials, decision database) | named volumes | no |
| guard | `guard_guard-state`, `guard_guard-sync` | semi-transient (last gateway list, pinned list key) | named volumes | no |

The auth stack holds persistent data and is meant to be backed up, but it still declares
`backup: skip`: an **open gap**. A backup stops the stack and Maison starts it again, and
Maison's route sync rewrites the stack's `docker-compose.override.yml` on that start,
keeping only the first host of each service. Dex loses its issuer `auth.${DOMAIN}` and
local sign-in breaks until the next self-check (wisera, 2026-12-17). Once Maison leaves a
platform stack's override alone, the stack switches to `skip: false`, excluding only
`auth-console/gate-data/`. The mesh, maison and guard stacks skip backups and hold no
persistent data. Losing the shared bind mounts above costs
what a lost named volume would (a re-issued certificate, a fresh log); they are bind mounts
only because another stack reads them.
