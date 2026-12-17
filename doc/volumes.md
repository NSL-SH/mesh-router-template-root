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

## Current state (2026-12-17)

The stacks predate this policy and mostly use bind mounts, including for semi-transient
data. Kept here so the gaps are visible. Fix them when the stack is next touched, with a
migration that moves the data across.

| Stack | Path / volume | Kind | Mount today | Matches policy |
|---|---|---|---|---|
| mesh | `mesh_smtp-data` | semi-transient (mail delivery stats) | named volume | yes |
| mesh | `caddy_data`, `caddy_config` | none, declared but unused | named volume | **no**: remove the declarations |
| mesh | `Caddyfile` | rendered config | bind `:ro` | yes |
| mesh | `data/certs` | semi-transient (re-fetched at agent start); agent ↔ Caddy | bind | **no**: named volume |
| mesh | `data/ca` | semi-transient; shared with the auth stack (dex) | bind | yes (shared) |
| mesh | `data/caddy/{data,config}` | semi-transient (ACME state, rebuilt on loss) | bind | **no**: named volume |
| mesh | `data/caddy/log` | semi-transient; shared with the guard stack (crowdsec) | bind | yes (shared) |
| mesh | `data/usage` | semi-transient (usage report state) | bind | **no**: named volume |
| mesh | `mesh-console/gate-data` | semi-transient (sessions) | bind | **no**: named volume |
| auth | `dex` | semi-transient ("CACHE, not precious data") + rendered config and frontend | bind | partly: the config/frontend part is rendered config, `dex.db` is not |
| auth | `authelia` | **persistent** (local account, 2FA, secrets) | bind | mount yes, **but not backed up**: the auth stack has `backup: skip` |
| auth | `auth-console/gate-data` | semi-transient (sessions) | bind | **no**: named volume |
| guard | `crowdsec/nsl` | rendered config | bind `:ro` | yes |
| guard | `crowdsec/{etc,data}` | semi-transient (hub, credentials, decision database) | bind | **no**: named volume |
| guard | `state`, `state/sync` | semi-transient (last gateway list, pinned list key) | bind | **no**: named volume |
| maison | `gate-data` | semi-transient (sessions, MCP OAuth state) | bind | **no**: named volume |
| maison | `${DATA_ROOT}` → `/DATA` | host interface (Maison manages all app data) | bind | yes |

Every stack in this template declares `backup: skip` (mesh because stopping it takes the box
offline). The only persistent data among them is Authelia's, and **it has no backup today**.
That is the gap that matters most.
