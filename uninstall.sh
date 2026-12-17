#!/usr/bin/env bash
set -euo pipefail
trap 'echo "[FAIL] uninstall.sh line $LINENO exited $?" >&2' ERR

# Mesh Router Uninstaller
#
# Removes the mesh-router install WITHOUT touching user data. It:
#   - stops & removes the docker stack `mesh` (tunnel, agent, caddy, smtp,
#     casaos) and its caddy volumes
#   - removes the nightly self-check cron entry and the logrotate config
#   - deletes the two mesh-owned folders:
#       /DATA/AppData/mesh               (everything: compose, .env, scripts, data)
#       ${DATA_ROOT}/AppData/mesh        (template, scripts, log, data/certs+caddy)
#
# It does NOT remove: Docker, user-installed apps, the `pcs` network if it is
# still in use, or any user data (/DATA/Documents, /DATA/Downloads, /DATA/Media,
# /DATA/AppData/<other apps>).
#
# Usage:
#   curl -fsSL https://nsl.sh/manage/uninstall.sh | sudo bash -s -- --yes
#   sudo bash uninstall.sh [--yes] [--data-root /DATA]

APP_DIR="/DATA/AppData/mesh"   # everything for this stack
ENV_FILE="$APP_DIR/.env"

ASSUME_YES=false
DATA_ROOT_OVERRIDE=""

usage() {
  cat <<EOF
Mesh Router Uninstaller

Usage:
  uninstall.sh [options]

Options:
  -y, --yes        Skip the confirmation prompt
  --data-root DIR  Data root to clean (default: read from .env, else /DATA)
  --help           Show this help

Removes the mesh stack, its cron + logrotate, and the mesh folders.
User data under /DATA is never touched.
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes)    ASSUME_YES=true; shift ;;
    --data-root) DATA_ROOT_OVERRIDE="$2"; shift 2 ;;
    --help)      usage ;;
    *)           echo "Unknown option: $1"; usage ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Error: this uninstaller must run as root." >&2
  exit 1
fi

# Resolve DATA_ROOT: explicit override > .env > default /DATA
DATA_ROOT="/DATA"
if [[ -n "$DATA_ROOT_OVERRIDE" ]]; then
  DATA_ROOT="$DATA_ROOT_OVERRIDE"
elif [[ -f "$ENV_FILE" ]]; then
  ENV_DATA_ROOT=$(grep -E '^DATA_ROOT=' "$ENV_FILE" | head -n1 | cut -d= -f2- || true)
  [[ -n "$ENV_DATA_ROOT" ]] && DATA_ROOT="$ENV_DATA_ROOT"
fi
MESH_ROOT="$DATA_ROOT/AppData/mesh"

# Safety: never rm -rf an unexpected path
if [[ -z "$DATA_ROOT" || "$DATA_ROOT" == "/" ]]; then
  echo "Error: refusing to operate with DATA_ROOT='$DATA_ROOT'" >&2
  exit 1
fi
case "$MESH_ROOT" in
  */AppData/mesh) : ;;
  *) echo "Error: refusing to remove unexpected MESH_ROOT='$MESH_ROOT'" >&2; exit 1 ;;
esac

echo "=== Mesh Router Uninstaller ==="
echo ""
echo "This will remove:"
echo "  - docker stacks 'mesh' (tunnel, agent, caddy, smtp, mesh-console), 'auth'"
echo "    (dex, authelia, auth-registrar), 'maison' (dashboard + gate) and 'guard' (crowdsec)"
echo "    + their volumes"
echo "  - the nightly self-check cron entry + /etc/logrotate.d/mesh-router"
echo "  - $MESH_ROOT"
# Named explicitly: this IS deleted, and until now the prompt did not say so —
# it listed $APP_DIR and $MESH_ROOT, which are the same path since phase 3.
echo "  - ${DATA_ROOT:-/DATA}/AppData/maison (dashboard settings + store cache)"
echo "  - ${DATA_ROOT:-/DATA}/AppData/auth (the auth stack: its compose + .env, AND the"
echo "    local accounts - Authelia's user store and Dex's state)"
# Only when they differ — phase 3 collapsed APP_DIR into MESH_ROOT, so on a
# current box printing both would list the same path twice.
[ "$APP_DIR" != "$MESH_ROOT" ] && echo "  - $APP_DIR"
echo ""
echo "It will NOT touch Docker, user-installed apps, or user data"
echo "(/DATA/Documents, /DATA/Downloads, /DATA/Media, other /DATA/AppData apps)."
echo ""

if [[ "$ASSUME_YES" != true ]]; then
  if [[ -r /dev/tty ]]; then
    printf "Type 'yes' to proceed: "
    read -r reply < /dev/tty || reply=""
    if [[ "$reply" != "yes" ]]; then
      echo "Aborted."
      exit 0
    fi
  else
    echo "Error: no terminal to confirm. Re-run with --yes to proceed." >&2
    exit 1
  fi
fi

# 1. Stop & remove the docker stack
#
# EVERY project, on EVERY path. This used to be an if/else: the mesh project was
# torn down when its compose file existed, and the loop below only ran in the
# `else`, i.e. when that file was MISSING. So on an ordinary uninstall — the
# common case, where the file is present — the maison project was never brought
# down at all, and step 4 then deleted ${DATA_ROOT}/AppData/maison out from under
# two still-running containers. The symptoms are `maison` and `maison-app` left
# Up with no project directory, and `pcs` refusing to go because they are still
# attached to it.
#
# Tear projects down rather than naming containers: the old hand-maintained name
# list had already missed dex, casaos-oidc-bridge and auth-registrar before
# authelia, maison and maison-app were added, and the next release will add more.
# `down` also removes each project's own networks.
if command -v docker >/dev/null 2>&1; then
  echo "[..] Stopping stacks (docker compose down)..."
  # guard included: since 2026-12 its state is in named volumes, which only `down -v`
  # removes (doc/volumes.md).
  for proj_dir in "$APP_DIR" "${DATA_ROOT:-/DATA}/AppData/auth" "${DATA_ROOT:-/DATA}/AppData/maison" \
                  "${DATA_ROOT:-/DATA}/AppData/guard"; do
      if [[ -f "$proj_dir/docker-compose.yml" ]]; then
          docker compose --project-directory "$proj_dir" \
              -f "$proj_dir/docker-compose.yml" down --remove-orphans -v >/dev/null 2>&1 || true
      fi
  done

  # Belt and braces for anything a broken, absent or already-deleted compose file
  # left behind — including a box uninstalled by an older version of this script,
  # which is precisely how orphaned maison containers come to exist.
  docker rm -f mesh-router-tunnel mesh-router-agent mesh-router-caddy smtp \
      mesh-console mesh-console-app dex authelia auth-registrar \
      casaos casaos-oidc-bridge maison maison-app \
      crowdsec mesh-router-guard guard-sync >/dev/null 2>&1 || true

  # Remove the networks only if nothing else is attached (fails harmlessly
  # otherwise). Must come AFTER the sweep above: while any container is still on
  # `pcs`, this is the "resource is still in use" that used to be the only hint
  # that something had been left running.
  docker network rm pcs dex-internal >/dev/null 2>&1 || true
  echo "[OK] Stack removed"
else
  echo "[!!] docker not found; skipping container removal"
fi

# 2. Remove the nightly self-check cron entry (marker-based, like the installer)
if command -v crontab >/dev/null 2>&1; then
  MARKER="# MESH_ROUTER_SELFCHECK"
  CURRENT=$(crontab -l 2>/dev/null || true)
  if echo "$CURRENT" | grep -qF "$MARKER"; then
    FILTERED=$(echo "$CURRENT" | grep -vF "$MARKER" || true)
    printf '%s\n' "$FILTERED" | crontab - || true
    echo "[OK] Removed self-check cron entry"
  else
    echo "[OK] No self-check cron entry found"
  fi
fi

# 3. Remove the logrotate config
if [[ -f /etc/logrotate.d/mesh-router ]]; then
  rm -f /etc/logrotate.d/mesh-router
  echo "[OK] Removed /etc/logrotate.d/mesh-router"
fi

# 4. Remove the mesh-owned folders (no user data lives here)
echo "[..] Removing mesh folders..."
rm -rf "$APP_DIR"
rm -rf "$MESH_ROOT"
# The compatibility symlink left by the app-dir move migration. `rm -f` removes the
# LINK, never its target — and the target is $APP_DIR, already gone above.
[ -L /DATA/AppData/casaos/apps/mesh ] && rm -f /DATA/AppData/casaos/apps/mesh
# The maison stack directory — its compose, .env, .env.app, gate sessions and the
# dashboard's own settings/store cache. NOT the sibling ${DATA_ROOT}/AppData/<app>
# folders: those are user app data and predate this stack.
rm -rf "${DATA_ROOT:-/DATA}/AppData/maison"
# The auth stack's directory, whole — like maison's. It is the stack's own folder:
# the generated compose + .env, the console gate's sessions, and since the state
# move Authelia's user store (authelia/) and Dex's state (dex/) too. A box that
# never ran the move still has those two under $MESH_ROOT, removed above.
rm -rf "${DATA_ROOT:-/DATA}/AppData/auth"
# The guard stack's folder: rendered CrowdSec config and .stack.env (its state was in
# volumes, removed by `down -v` above).
rm -rf "${DATA_ROOT:-/DATA}/AppData/guard"
# Name all three. This used to print "$APP_DIR and $MESH_ROOT" — the same value
# twice once phase 3 collapsed them — and never mentioned the maison directory it
# had just deleted.
echo "[OK] Removed $MESH_ROOT, ${DATA_ROOT:-/DATA}/AppData/maison, ${DATA_ROOT:-/DATA}/AppData/auth and ${DATA_ROOT:-/DATA}/AppData/guard"

echo ""
echo "=== Uninstall complete ==="
echo "User data under /DATA (Documents, Downloads, Media, other apps) was left intact."
