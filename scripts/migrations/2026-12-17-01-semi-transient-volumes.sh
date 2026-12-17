#!/bin/bash
# Migration: carry semi-transient state from bind mounts into named volumes
#
# doc/volumes.md: a bind mount under AppData means "this matters" (backed up, carried
# by a migration); a named volume means "nice to keep, fine to lose". This release
# moves the state that rebuilds itself or costs no more than a sign-in out of AppData:
#
#   mesh   data/certs               -> mesh_certs                   (agent cert + key)
#   mesh   data/usage               -> mesh_usage                   (usage-report state)
#   mesh   data/caddy/config        -> mesh_caddy-config            (Caddy autosave)
#   mesh   mesh-console/gate-data   -> mesh_mesh-console-gate-data  (sessions)
#   auth   auth-console/gate-data   -> auth_auth-console-gate-data  (sessions)
#   maison gate-data                -> maison_gate-data             (sessions, MCP OAuth)
#   guard  crowdsec/etc             -> guard_crowdsec-etc           (hub, credentials)
#   guard  crowdsec/data            -> guard_crowdsec-data          (decision database)
#   guard  state/sync               -> guard_guard-sync             (pinned list key)
#   guard  state (minus sync/)      -> guard_guard-state            (last gateway list)
#
# COPIED, NOT MOVED. Runs before the new compose files are on disk, while the running
# containers still bind the old paths: emptying them now would pull certificates out
# from under a running Caddy. The sources are left as they are, read by nothing once
# the stacks are recreated later in this self-check; a later release removes them.
#
# Copied at all, rather than left to start fresh (which the policy allows), so the
# release costs nobody a sign-in and no box re-requests its certificates at once.
# CrowdSec is stopped for its copy: its database is SQLite, and a copy taken mid-write
# is a corrupt one. The others are written by atomic rename or are plain files.
#
# Each volume is created only when it does not exist and its source holds something
# (adopt_dir_into_volume), so a fresh install and a re-run are no-ops. A failed copy
# fails the migration, which keeps the box on its current template: the next sync
# retries.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SELF_DIR/../library/common.sh"

APPDATA="${DATA_ROOT:-/DATA}/AppData"

adopt_dir_into_volume mesh certs                  "$MESH_ROOT/data/certs"
adopt_dir_into_volume mesh usage                  "$MESH_ROOT/data/usage"
adopt_dir_into_volume mesh caddy-config           "$MESH_ROOT/data/caddy/config"
adopt_dir_into_volume mesh mesh-console-gate-data "$MESH_ROOT/mesh-console/gate-data"
adopt_dir_into_volume auth auth-console-gate-data "$APPDATA/auth/auth-console/gate-data"
adopt_dir_into_volume maison gate-data            "$APPDATA/maison/gate-data"
adopt_dir_into_volume guard crowdsec-etc          "$APPDATA/guard/crowdsec/etc"  crowdsec
adopt_dir_into_volume guard crowdsec-data         "$APPDATA/guard/crowdsec/data" crowdsec
adopt_dir_into_volume guard guard-sync            "$APPDATA/guard/state/sync"

# guard-state is the state folder WITHOUT its sync/ subfolder, which has a volume of
# its own: copy the top-level files only.
STATE="$APPDATA/guard/state"
if ! docker volume inspect guard_guard-state >/dev/null 2>&1 \
    && [ -n "$(find "$STATE" -maxdepth 1 -type f 2>/dev/null | head -1)" ]; then
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    chown "$(stat -c '%u:%g' "$STATE")" "$TMP" && chmod "$(stat -c '%a' "$STATE")" "$TMP"
    find "$STATE" -maxdepth 1 -type f -exec cp -a {} "$TMP/" \;
    adopt_dir_into_volume guard guard-state "$TMP"
fi

# The auth-console gate runs as 65534. ensure-auth-stack.sh chowned its folder to that
# uid on every run, so the copy is already owned right; this covers a box whose folder
# was not (a self-check that failed before that step), at no cost to the others.
GATE_VOL="$(volume_path auth auth-console-gate-data)"
[ -n "$GATE_VOL" ] && chown -R 65534:65534 "$GATE_VOL"

echo "Semi-transient state is in named volumes"
