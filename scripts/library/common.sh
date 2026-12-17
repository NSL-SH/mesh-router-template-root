#!/bin/bash
# Shared setup for mesh-router self-check scripts. Source this first.
#
# Layout (see README.md "Self-check & auto-update"):
#   /DATA/AppData/mesh/   — everything: docker-compose.yml, .env, template/, scripts/,
#                           log/, data/, dex/, auth/, migration-markers/
#
# The compose file and .env used to live in a separate /DATA/AppData/casaos/apps/mesh —
# a CasaOS-visible surface. CasaOS is gone, and Maison's managed-app scan looks for
# ${DATA_ROOT}/AppData/<name>/docker-compose.yml, so collapsing the two directories is
# what makes this stack a managed tile instead of an "UNMANAGED" one.

APP_DIR="/DATA/AppData/mesh"

# TRANSITION SHIM — remove with the other shims, once the fleet has migrated.
#
# Resolve the pre-move location when the new one has no .env yet. Without this the
# ordering between migrations becomes load-bearing: migrations source THIS file, so on
# a box that runs the whole backlog in one cycle, the earlier migrations would resolve
# ENV_FILE to a path the move migration has not created yet, find no .env, and mark
# themselves applied having done nothing. With the fallback, every script works either
# side of the move and the migrations can run in any order.
if [ ! -f "$APP_DIR/.env" ] && [ -f "/DATA/AppData/casaos/apps/mesh/.env" ]; then
    APP_DIR="/DATA/AppData/casaos/apps/mesh"
fi
ENV_FILE="$APP_DIR/.env"

# Load the stack .env (PROVIDER_STR, DOMAIN, DATA_ROOT, MESH_AUTO_UPDATE, ...).
#
# Parsed, NOT sourced. The .env is the one user-owned file in this layout, and
# `source` executes it: a value with a space in it — `SELF_CHECK_CRON=0 3 * * *`
# is the obvious one, and it is exactly what the old writer produced — parses as
# an assignment followed by a command, fails, and takes down every script that
# sources this file, since they all run under `set -e`. That turned a hand-edit
# into a box that silently stops self-checking (and, once migrations run here,
# stops updating).
#
# Same rules docker compose applies to a .env, so the two agree on what a value
# is: split on the first `=`, ignore blanks/comments and non-identifier keys,
# strip at most one layer of surrounding quotes. No expansion, no execution.
load_env_file() {
    local file="$1" line key value
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"          # tolerate a .env saved with CRLF
        case "$line" in ''|'#'*) continue ;; esac
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        if [ "${#value}" -ge 2 ]; then
            case "$value" in
                \"*\") value="${value:1:${#value}-2}" ;;
                \'*\') value="${value:1:${#value}-2}" ;;
            esac
        fi
        printf -v "$key" '%s' "$value"
        export "${key?}"
    done < "$file"
}

load_env_file "$ENV_FILE"

MESH_ROOT="${DATA_ROOT:-/DATA}/AppData/mesh"
SCRIPTS_DIR="$MESH_ROOT/scripts"
TEMPLATE_DIR="$MESH_ROOT/template"
LOG_FILE="${LOG_FILE:-$MESH_ROOT/log/mesh.log}"

# The auth stack's own folder, and the state inside it. Each stack keeps its
# state in the folder named after it: mesh under $MESH_ROOT/data, auth here.
# Until 2026-10-01 Authelia's and Dex's state sat in the mesh root (auth/, dex/,
# dex-frontend/), a leftover from when they were mesh services; adopt_auth_state
# below moves it. Same layout as Yundera/template-root.
AUTH_STACK_DIR="${DATA_ROOT:-/DATA}/AppData/auth"
AUTHELIA_HOME="$AUTH_STACK_DIR/authelia"   # users_database.yml, db.sqlite, configuration.yml, secrets/, oidc/
DEX_HOME="$AUTH_STACK_DIR/dex"             # dex.db, config.yaml, connectors.d/, frontend/
# The auth stack's own secrets — DEX_SESSION_KEY, AUTHELIA_DEX_SECRET,
# AUTH_CONSOLE_ASSERTION_SECRET. See "Per-stack state" below.
AUTH_STACK_ENV="$AUTH_STACK_DIR/.stack.env"

_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$_COMMON_DIR/log.sh"

check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        log_error "This script must be run as root"
        exit 1
    fi
}

# .env accessors. Both delegate to tools/env-file-manager.sh, which writes
# atomically AND restores the file's pre-existing mode and owner afterwards.
# That last part is load-bearing: the .env is owned by PUID:PGID (the dashboard
# uid) so the dashboard can read it and group the stack, rather than showing the
# mesh containers as individual "External Apps". The hand-rolled mktemp+mv this
# replaced re-chowned the file to whoever ran the script — root, under cron.
ENV_MGR="$_COMMON_DIR/../tools/env-file-manager.sh"

# Read KEY from the stack .env (raw value, empty if absent).
get_env_value() {
    bash "$ENV_MGR" get "$1" "$ENV_FILE"
}

# Set KEY=VALUE in the stack .env.
set_env_value() {
    # A first-ever write has no file to inherit metadata from, so seed it here.
    if [ ! -f "$ENV_FILE" ]; then
        install -m 600 -o "${PUID:-1000}" -g "${PGID:-1000}" /dev/null "$ENV_FILE" 2>/dev/null \
            || { touch "$ENV_FILE"; chmod 600 "$ENV_FILE"; }
    fi
    bash "$ENV_MGR" set "$1" "$2" "$ENV_FILE"
}

# --- Routing force: MESH_ROUTING_FORCE -------------------------------------------
#
# The owner's choice of path behind the gateway (tools/set-routing-mode.sh, the
# console's Diagnostics page): `auto` (default) or `tunnel`. Applied by DEMOTING the
# agent, not stopping it. The backend keeps each source's routes under its own key
# for its route TTL (10 min) and nothing deregisters them, so an agent that is
# merely absent keeps winning that long. An agent restarted at priority 3 — below
# the tunnel's 2 — re-registers at once and overwrites its own key: the switch takes
# seconds, both ways, and the direct route stays registered for the CF worker, which
# only follows domain routes.
#
# The priority is DERIVED into .env (MESH_AGENT_ROUTE_PRIORITY, absent = the agent's
# own default of 1) rather than exported for one `docker compose up`: every `up` of
# this project — install.sh, Maison starting the stack, one run by hand — has to see
# the same value, or it recreates the agent at priority 1.
ROUTING_FORCE_STATE="$APP_DIR/data/routing/force.json"

routing_force() {
    case "$(get_env_value MESH_ROUTING_FORCE)" in
        tunnel) echo tunnel ;;
        *)      echo auto ;;
    esac
}

# Bring MESH_AGENT_ROUTE_PRIORITY in step with MESH_ROUTING_FORCE. Says so when it
# changed anything; the next `up` recreates the agent.
routing_force_sync_env() {
    local current
    current="$(get_env_value MESH_AGENT_ROUTE_PRIORITY)"
    if [ "$(routing_force)" = "tunnel" ]; then
        if [ "$current" != "3" ]; then
            set_env_value MESH_AGENT_ROUTE_PRIORITY 3
            echo "Tunnel forced: mesh-router-agent registers at priority 3, below the tunnel"
        fi
    elif [ -n "$current" ]; then
        bash "$ENV_MGR" delete MESH_AGENT_ROUTE_PRIORITY "$ENV_FILE" >/dev/null
        echo "Routing back to auto: mesh-router-agent registers at its default priority"
    fi
    routing_force_export
}

# Make this shell agree with .env. load_env_file EXPORTS every key, and compose
# lets the environment win over .env: a value deleted from the file but still
# exported — by this run, or inherited from the script that started it — would
# keep the agent demoted. Called by routing_force_sync_env and before every `up`.
routing_force_export() {
    local v
    v="$(get_env_value MESH_AGENT_ROUTE_PRIORITY)"
    if [ -n "$v" ]; then
        export MESH_AGENT_ROUTE_PRIORITY="$v"
    else
        unset MESH_AGENT_ROUTE_PRIORITY
    fi
}

# --- Named volumes: semi-transient state (doc/volumes.md) --------------------------
#
# State a stack wants across a restart but can lose (sessions, caches, certificates
# the agent re-fetches, CrowdSec's database) lives in a named volume, not under
# AppData: AppData is what backups and migrations carry. Compose names a project's
# volume <project>_<key>; migrate.sh leaves platform projects' volumes behind on
# purpose.

# Host path of a named volume, empty when it does not exist. For host-side readers
# (tools/guard.sh) — this template's scripts run as root on the host.
volume_path() {
    docker volume inspect -f '{{.Mountpoint}}' "$1_$2" 2>/dev/null || true
}

# Carry a bind-mounted directory into the named volume that replaces it:
#   adopt_dir_into_volume <project> <key> <src-dir> [container-to-stop...]
#
# For the migration that ships the compose change, so the first `up` on the new
# file finds the state it had. A no-op when the volume exists already (adopted, or
# created by compose on a fresh box) or when the source holds nothing (fresh box).
# The source is left in place, unread: a later release removes it.
#
# The volume is created with compose's labels, as migrate.sh's r_create_volume does,
# so compose adopts it without a warning. The copy runs on the host into the
# volume's Mountpoint (no image needed); the volume's root takes the source
# directory's owner and mode, since a process that is not root (AppShield's 65534)
# must be able to create files in it.
#
# Containers named after the source are stopped for the copy (a live SQLite file
# copied mid-write is a corrupt one) and started again after it, whatever the
# outcome: the deploy later in the same self-check recreates them on the new file.
# On a failed copy the volume is removed again, so the next run retries from scratch.
adopt_dir_into_volume() {
    local project="$1" key="$2" src="$3"
    shift 3
    local vol="${project}_${key}" dst c rc=0
    local -a stopped=()

    docker volume inspect "$vol" >/dev/null 2>&1 && return 0
    [ -d "$src" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ] || return 0

    docker volume create --label "com.docker.compose.project=$project" \
        --label "com.docker.compose.volume=$key" "$vol" >/dev/null || return 1
    dst="$(docker volume inspect -f '{{.Mountpoint}}' "$vol" 2>/dev/null)"
    if [ -z "$dst" ] || [ ! -d "$dst" ]; then
        log_error "adopt_dir_into_volume: $vol has no host path to copy into"
        docker volume rm "$vol" >/dev/null 2>&1 || true
        return 1
    fi

    for c in "$@"; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = "true" ]; then
            docker stop -t 30 "$c" >/dev/null && stopped+=("$c")
        fi
    done

    cp -a "$src/." "$dst/" \
        && chown "$(stat -c '%u:%g' "$src")" "$dst" \
        && chmod "$(stat -c '%a' "$src")" "$dst" \
        || rc=1

    for c in "${stopped[@]}"; do
        docker start "$c" >/dev/null 2>&1 || log_warn "adopt_dir_into_volume: could not restart $c"
    done

    if [ "$rc" -ne 0 ]; then
        log_error "adopt_dir_into_volume: could not copy $src into $vol"
        docker volume rm "$vol" >/dev/null 2>&1 || true
        return 1
    fi
    echo "Copied $src into volume $vol"
}

# --- Per-stack state: <stack>/.stack.env ----------------------------------------
#
# The mesh .env is the box's configuration: identity, owner knobs, values shared by
# several stacks. A secret a stack's ensure-script mints for that stack ALONE lives
# in the stack's own folder instead, in .stack.env — the auth stack's in
# $AUTH_STACK_ENV. Only that stack's scripts write it and nothing regenerates it;
# deploy-stack.sh builds the stack's .env from the mesh .env and this file, through
# the same compose-key filter (emit_env_for_compose below).

# Read KEY from a .stack.env (raw value, empty if absent).
get_stack_env_value() {
    bash "$ENV_MGR" get "$1" "$2"
}

# Set KEY=VALUE in a .stack.env, creating it 0600 (owned like the .env files) first:
# env-file-manager.sh would otherwise create it at the umask, and it holds secrets.
stack_env_set() {
    local key="$1" value="$2" file="$3"
    if [ ! -f "$file" ]; then
        mkdir -p "$(dirname "$file")"
        install -m 600 -o "${PUID:-1000}" -g "${PGID:-1000}" /dev/null "$file" 2>/dev/null \
            || { touch "$file"; chmod 600 "$file"; }
    fi
    bash "$ENV_MGR" set "$key" "$value" "$file" >/dev/null
}

# Move KEYs out of a shared file (the mesh .env) into a stack's .stack.env.
# Idempotent; done by the scripts that own the keys rather than by a migration, so
# it also happens on a box with MESH_AUTO_UPDATE=false, where no migration runs.
#
#   stack_env_adopt <legacy-file> <stack-env> KEY...
#
# - a key only in LEGACY is copied to STACK, read back, then deleted from LEGACY;
# - a key in both is deleted from LEGACY: STACK wins;
# - before LEGACY is first modified, it is copied whole to
#   <legacy>.<YYYY-MM-DD>.old (0600, kept). A template rollback finds the keys gone
#   and mints new ones (one round of re-logins); the values stay recoverable there.
stack_env_adopt() {
    local legacy="$1" stack="$2"
    shift 2
    local key value current snapshot=""
    [ -f "$legacy" ] || return 0

    for key in "$@"; do
        bash "$ENV_MGR" exists "$key" "$legacy" 2>/dev/null || continue
        value="$(bash "$ENV_MGR" get "$key" "$legacy")"

        if [ -z "$snapshot" ]; then
            snapshot="$legacy.$(date +%F).old"
            if [ ! -e "$snapshot" ]; then
                cp -p "$legacy" "$snapshot"
                chmod 600 "$snapshot"
                log_info "Saved $legacy as $(basename "$snapshot") before moving keys out"
            fi
        fi

        if bash "$ENV_MGR" exists "$key" "$stack" 2>/dev/null; then
            current="$(bash "$ENV_MGR" get "$key" "$stack")"
            [ "$current" = "$value" ] || log_warn "$key differs between $legacy and $stack - keeping $stack's"
        elif [ -n "$value" ]; then
            stack_env_set "$key" "$value" "$stack"
            if [ "$(bash "$ENV_MGR" get "$key" "$stack")" != "$value" ]; then
                log_error "stack_env_adopt: $key did not read back from $stack - leaving it in $legacy"
                return 1
            fi
            log_info "Moved $key from $legacy to $stack"
        fi
        bash "$ENV_MGR" delete "$key" "$legacy" >/dev/null
    done
}

# The variable names a compose file interpolates, one per line, unique. Only
# ${NAME} references count (every compose file here uses braces); a $${NAME} escape
# is compose's literal dollar, and a reference on a comment line is not one — so a
# comment naming ${DEFAULT_PWD} cannot pull a secret into a stack's .env.
compose_env_keys() {
    grep -vE '^[[:space:]]*#' "$1" \
        | grep -oE '(^|[^$])\$\{[A-Za-z_][A-Za-z0-9_]*' | sed -E 's/.*\$\{//' | sort -u
}

# KEY=value lines for the keys COMPOSE_FILE interpolates, from the mesh .env and
# then the stack's own .stack.env (later wins: compose keeps the last line for a
# key), each line verbatim. A stack's .env used to be the WHOLE mesh .env, so the
# maison and terminal folders carried PROVIDER_STR, DEFAULT_PWD and every console
# secret for compose files that read none of them. Deriving the list from the
# compose file means there is no list to keep in step: a new ${VAR} in a compose
# file is delivered as soon as either file carries it. Ported from
# Yundera/template-root (scripts/library/env.sh, env_emit_for_compose).
#
#   emit_env_for_compose <compose-file> [<stack-env>]
emit_env_for_compose() {
    local compose_file="$1" stack_env="${2:-}" keys f
    keys="$(compose_env_keys "$compose_file" | paste -sd'|' -)"
    [ -n "$keys" ] || return 0
    for f in "$ENV_FILE" ${stack_env:+"$stack_env"}; do
        [ -f "$f" ] || continue
        grep -E "^(${keys})=" "$f" || true
    done
}

# --- The box's routing domains ---------------------------------------------------
#
# One list, every consumer: Maison's managed `routing` setting (the domains every app
# is published on), the auth-registrar's REDIRECT_HOST_SUFFIXES (the domains an app's
# OIDC callback may land on), and the routes of the platform's own stacks (maison,
# auth, mesh-console here; admin and kopia in template-root, through ROUTING_DOMAINS).
# A domain one of them lacks routes something its login then refuses, or leaves a
# platform host to the catch-all — which is how the ip zone shipped.
#
# One line per domain, primary first (Maison opens tiles and names APP_URL there):
#   <name>|<suffix>|<label>=<value>[;<label>=<value>...]
# The suffix is written with the mesh .env's names, unexpanded. The labels are the
# proxy's, added to every route on the domain: gateway_tls is the box's own CA, which
# the gateway and the CF worker trust; sslip.io has none and falls through to Let's
# Encrypt. The CF worker reaches the box on <app>-<ip>.<IP_ZONE>, falling back to
# sslip.io. A box without IP_ZONE is misconfigured (ensure-ip-zone.sh) and gets no
# IP-zone domain: there is no nip.io fallback. SSLIP_ROUTES=off drops sslip.io (a box
# rebuilt daily, which never keeps its Let's Encrypt certificates); the Caddyfile's
# root <ip>.sslip.io site stays either way.
routing_domains() {
    # shellcheck disable=SC2016 # expanded by the renderers below, not here
    local dot='dot|{name}.${DOMAIN}|'
    local form
    form="$(primary_form)"
    {
        # The first domain is Maison's primary: tiles open there and apps get it as
        # APP_URL. The dot form, unless its owner chose dash (primary_form).
        [ "$form" = dot ] && printf '%s\n' "$dot"
        printf '%s\n' 'gateway|${DOMAIN}|import=gateway_tls'
        # Dot form <app>.${DOMAIN}, always: no labels, the Caddyfile's *.${DOMAIN} site
        # covers it (a local certificate until the zone is delegated to the mesh
        # nameservers, its DNS-01 wildcard after: mesh-router-caddy decides). The {name}
        # template is skipped by the resolved lists below (so ROUTING_DOMAINS and the
        # registrar's suffixes stay dash-form, primary or not); render_routing_override
        # adds the platform stacks' dot names itself.
        [ "$form" = dot ] || printf '%s\n' "$dot"
        if [ -n "$(get_env_value IP_ZONE)" ]; then
            printf '%s\n' 'ip|${PUBLIC_IP_DASH}.${IP_ZONE}|import=gateway_tls'
        fi
        if [ "$(get_env_value SSLIP_ROUTES)" != off ]; then
            printf '%s\n' 'sslip|${PUBLIC_IP_DASH}.sslip.io|'
        fi
    }
}

# The form of the box's primary names, dot (<app>.${DOMAIN}) or dash (<app>-${DOMAIN}):
# dot, unless the owner chose dash (MESH_PRIMARY_FORM=dash, from tools/set-primary-form.sh
# or mesh-console). Dash is the deprecated form, kept as an opt-out until it is phased
# out; nothing falls back to it. Store apps only: the platform stacks keep their dash
# names, Dex and Authelia always.
primary_form() {
    if [ "$(get_env_value MESH_PRIMARY_FORM)" != dash ]; then
        echo dot
    else
        echo dash
    fi
}

# Maison's `routing` setting, as JSON. Hosts stay templated with the names .env.app
# gives every app (${APP_DOMAIN}, …), so a route follows the box when its IP or zone
# changes without the setting being rewritten.
routing_setting_json() {
    local name suffix labels l json out=""
    local -a kv
    while IFS='|' read -r name suffix labels; do
        suffix="${suffix//\$\{/\$\{APP_}"
        json=""
        IFS=';' read -ra kv <<<"$labels"
        for l in "${kv[@]}"; do
            json+="${json:+,}\"${l%%=*}\":\"${l#*=}\""
        done
        [ -n "$json" ] && json=",\"labels\":{$json}"
        # a suffix that places {name} itself (dot form) is the whole host template
        case "$suffix" in *"{name}"*) ;; *) suffix="{name}-$suffix" ;; esac
        out+="${out:+,}{\"name\":\"$name\",\"domain\":\"$suffix\"$json}"
    done < <(routing_domains)
    # cert-store: where this stack's Caddy keeps its certificates, for apps that ask
    # Maison for a copy (x-compose-app `certificates`: IMAPS and other listeners
    # Caddy does not carry). A host path; Maison picks a host per app from it.
    # `routing_setting_json legacy` leaves it out, for a Maison older than the field
    # (it decodes the setting strictly and would refuse the whole value).
    if [ "${1:-}" = legacy ]; then
        printf '{"renderer":"labels","dialect":"caddy","domains":[%s]}' "$out"
    else
        printf '{"renderer":"labels","dialect":"caddy","domains":[%s],"cert-store":"%s"}' \
            "$out" "$MESH_ROOT/data/caddy/data/caddy/certificates"
    fi
}

# The domains resolved against the mesh .env, as one .env value: per domain
# `<suffix>[;<label>=<value>...]`, comma-separated, primary first — ROUTING_DOMAINS,
# which a layer on top of this template (template-root) renders its own stacks'
# routes from. Empty when a value they need is not known yet.
routing_domains_value() {
    local name suffix labels var out=""
    while IFS='|' read -r name suffix labels; do
        # dash-form consumers only (see routing_domains)
        case "$suffix" in *"{name}"*) continue ;; esac
        for var in DOMAIN PUBLIC_IP_DASH IP_ZONE; do
            suffix="${suffix//\$\{$var\}/$(get_env_value "$var")}"
        done
        case "$suffix" in "" | .* | *..* | *.) return 0 ;; esac
        out+="${out:+,}$suffix${labels:+;$labels}"
    done < <(routing_domains)
    printf '%s' "$out"
}

# The suffixes alone, comma-separated: REDIRECT_HOST_SUFFIXES.
routing_host_suffixes() {
    local entry out=""
    local -a entries
    IFS=',' read -ra entries <<<"$(routing_domains_value)"
    for entry in "${entries[@]}"; do
        out+="${out:+,}${entry%%;*}"
    done
    printf '%s' "$out"
}

# render_routing_override <domains> <routes-file> <out>
#
# A stack's routes as Caddy labels — one group per route per domain — in a compose
# override beside the stack: how the platform's own stacks follow the box's domains,
# the way Maison does it for store apps. <domains> is a ROUTING_DOMAINS value;
# <routes-file> lists the stack's routes, `<service>|<name>|<port>[|<options>]` per line,
# `#` for comments. Written only when it changes. With <domains> empty (the IP not
# known yet) nothing is written, so the stack keeps the routes it had.
#
# Each route also gets the dot form <name>.${DOMAIN}, with no proxy labels: the
# Caddyfile's *.${DOMAIN} site covers it (see routing_domains). The fourth field is a
# comma list of options:
#   nodot  keep the dash form only (no platform route uses it since Dex and Authelia
#          moved their issuers to the dot form);
#   tls    the upstream serves HTTPS itself. Caddy does not verify its certificate:
#          the hop stays on the box's docker network, the same trust the plain-HTTP
#          upstreams get, and the upstream's certificate is its stack's own business;
#   authlog  copy the upstream's X-Maison-Auth response header into the access log as
#          "maison_auth" (log_append): the signed-in signal sso-allowlist.sh reads.
#          Maison's route only. The access log drops every header, so this is the
#          one value of them that reaches it.
#
# The override's name is the one compose loads by itself, so a hand-run
# `docker compose up` in the stack's folder, and Maison starting the stack, carry the
# routes too. A caller passing -f explicitly must pass it (stack_compose below).
render_routing_override() {
    local domains="$1" spec="$2" out="$3"
    local svc name port opts entry suffix l n tmp dot upstream dash_only
    local -a services=() entries=() kv=()
    local -A labels=() count=()
    [ -n "$domains" ] && [ -f "$spec" ] || return 0
    IFS=',' read -ra entries <<<"$domains"
    dot="$(get_env_value DOMAIN)"
    while IFS='|' read -r svc name port opts; do
        svc="${svc//[[:space:]]/}" name="${name//[[:space:]]/}" port="${port//[[:space:]]/}" opts="${opts//[[:space:]]/}"
        case "$svc" in "" | \#*) continue ;; esac
        dash_only=0
        upstream="      caddy_N.reverse_proxy: \"{{upstreams $port}}\""$'\n'
        case ",$opts," in *,nodot,*) dash_only=1 ;; esac
        case ",$opts," in
            *,tls,*)
                upstream="      caddy_N.reverse_proxy: \"{{upstreams https $port}}\""$'\n'
                upstream+="      caddy_N.reverse_proxy.transport: http"$'\n'
                upstream+="      caddy_N.reverse_proxy.transport.tls_insecure_skip_verify: \"\""$'\n'
                ;;
        esac
        case ",$opts," in
            *,authlog,*) upstream+="      caddy_N.log_append: \"maison_auth {http.response.header.X-Maison-Auth}\""$'\n' ;;
        esac
        if [ -z "${count[$svc]+set}" ]; then
            services+=("$svc")
            count[$svc]=0
        fi
        for entry in "${entries[@]}"; do
            suffix="${entry%%;*}"
            n="${count[$svc]}"
            labels[$svc]+="      caddy_$n: $name-$suffix"$'\n'
            if [ "$entry" != "$suffix" ]; then
                IFS=';' read -ra kv <<<"${entry#*;}"
                for l in "${kv[@]}"; do
                    labels[$svc]+="      caddy_$n.${l%%=*}: ${l#*=}"$'\n'
                done
            fi
            labels[$svc]+="${upstream//caddy_N/caddy_$n}"
            count[$svc]=$((n + 1))
        done
        if [ -n "$dot" ] && [ "$dash_only" -eq 0 ]; then
            n="${count[$svc]}"
            labels[$svc]+="      caddy_$n: $name.$dot"$'\n'
            labels[$svc]+="${upstream//caddy_N/caddy_$n}"
            count[$svc]=$((n + 1))
        fi
    done < <(tr -d '\r' <"$spec")

    tmp="$(mktemp)"
    {
        echo "# GENERATED by the mesh template from the box's routing domains and"
        echo "# $(basename "$(dirname "$spec")")/routes — rewritten on every self-check, do not edit."
        echo "services:"
        for svc in "${services[@]}"; do
            printf '  %s:\n    labels:\n%s' "$svc" "${labels[$svc]}"
        done
    } >"$tmp"
    if cmp -s "$tmp" "$out"; then
        rm -f "$tmp"
        return 0
    fi
    mv "$tmp" "$out"
    chmod 644 "$out"
    echo "Updated $out from the routing domains"
}

# stack_compose <dir> <compose args...> — docker compose on a stack folder with its
# routes: -f disables compose's own lookup of docker-compose.override.yml, so a caller
# that names the compose file names the override too.
stack_compose() {
    local dir="$1"
    shift
    local -a files=(-f "$dir/docker-compose.yml")
    [ -f "$dir/docker-compose.override.yml" ] && files+=(-f "$dir/docker-compose.override.yml")
    docker compose --project-directory "$dir" "${files[@]}" "$@"
}

# Default branch when nothing is configured.
MESH_DEFAULT_CHANNEL="stable"
# The GitHub repo a channel name expands to. MESH_REPO_URL in .env (or the
# environment) replaces it — for the move of this repo between GitHub orgs, or a
# fork that wants its channel names to mean its own branches. Mirrored in
# install.sh, install.ps1 and Mesh Console (internal/update).
MESH_REPO_URL_DEFAULT="https://github.com/nsl-sh/mesh-router-template-root"
mesh_repo_url() {
    local u="${MESH_REPO_URL:-$MESH_REPO_URL_DEFAULT}"
    u="${u%/}"
    printf '%s\n' "${u%.git}"
}
mesh_channel_url() {
    printf '%s/archive/refs/heads/%s.tar.gz\n' "$(mesh_repo_url)" "$1"
}

# Resolve the template tarball URL.
#
# UPDATE_URL is the canonical key and holds a FULL URL — the same name and shape
# Yundera/template-root uses, and the same one settings-center-app's
# /api/admin/update-channel reads and writes via env-file-manager. Aligning on it
# is what lets that panel drive this template unmodified (alignment doc, phase 4).
#
# UPDATE_URL when set, else the stable branch. The deprecated MESH_TEMPLATE_URL
# and MESH_UPDATE_CHANNEL (renamed 2026-08-02) are no longer read here:
# ensure-env-valid.sh, which runs before the sync, folds a leftover into
# UPDATE_URL and deletes it.
#
# install.sh carries an inline copy of this resolution because it bootstraps
# before this library exists on disk — keep the two in sync.
mesh_template_url() {
    if [ -n "${UPDATE_URL:-}" ]; then
        printf '%s\n' "$UPDATE_URL"
        return 0
    fi
    mesh_channel_url "$MESH_DEFAULT_CHANNEL"
}

# Never start Authelia on an image older than its database.
#
# Authelia migrates db.sqlite FORWARD on every start, and an older binary cannot
# open what a newer one wrote. It does not say so: v4.39.21 added V0025
# StorageAAD (encrypted rows gain associated data), and v4.39.20 pointed at that
# database exits with
#     the configured encryption key does not appear to be valid for this database
# about a key that is perfectly fine. Dex crash-loops behind it (its only
# connector answers 503) and every interactive login on the box is gone.
#
# Not hypothetical. The compose file tracked the floating `4.39` tag, so nightly
# pulls took boxes to 4.39.21/.22; pinning 4.39.20 on 2026-09-07 downgraded every
# one of them the following night. The error text points at rotating the storage
# key, which would have thrown the database away for nothing.
#
# `storage migrate history` records the Authelia version that applied each
# migration. Its last row is a binary known to open this exact database, so a pin
# older than that is raised to it — never to anything newer, never lowered.
#
# Read-only and secret-free: the history query does not check the encryption key,
# so the probe mounts the auth dir :ro, with no network and a throwaway key. Fails
# open (changes nothing) whenever it cannot tell: no database yet, a pin that is
# not an exact X.Y.Z (a floating tag or a digest), or a probe that errors.
# Returns non-zero only when it found a downgrade and could not rewrite the pin.
#
# Usage: authelia_enforce_db_floor <compose-file> <auth-dir>
authelia_enforce_db_floor() {
    local compose="$1" auth_dir="$2"
    local pinned pinned_ver probe_dir out db_ver

    [ -f "$auth_dir/db.sqlite" ] && [ -f "$compose" ] || return 0
    command -v docker >/dev/null 2>&1 || return 0

    pinned="$(grep -oE '^[[:space:]]*image:[[:space:]]*authelia/authelia:[^[:space:]"#]+' "$compose" \
        | head -n1 | sed -E 's/^[[:space:]]*image:[[:space:]]*//' || true)"
    pinned_ver="${pinned##*:}"
    [[ "$pinned_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0

    probe_dir="$(mktemp -d)"
    printf 'storage:\n  encryption_key: %s\n  local:\n    path: /auth/db.sqlite\n' \
        'migration-history-probe-not-a-real-key' > "$probe_dir/probe.yml"
    chmod 644 "$probe_dir/probe.yml"
    if ! out="$(docker run --rm --network none \
            -v "$auth_dir:/auth:ro" -v "$probe_dir/probe.yml:/probe.yml:ro" \
            "$pinned" authelia storage migrate history --config /probe.yml 2>&1)"; then
        rm -rf "$probe_dir"
        log_warn "Authelia pin check skipped: could not read the migration history with $pinned"
        return 0
    fi
    rm -rf "$probe_dir"

    db_ver="$(printf '%s\n' "$out" \
        | awk '$NF ~ /^v[0-9]+\.[0-9]+\.[0-9]+$/ { v = $NF } END { sub(/^v/, "", v); print v }')"
    [ -n "$db_ver" ] || return 0
    # Equal or newer pin: sort -V puts the database version first.
    [ "$(printf '%s\n' "$pinned_ver" "$db_ver" | sort -V | head -n1)" = "$db_ver" ] && return 0

    sed -i -E "s#^([[:space:]]*image:[[:space:]]*authelia/authelia:)${pinned_ver//./\\.}([[:space:]]|\$)#\1${db_ver}\2#" "$compose"
    if ! grep -qE "^[[:space:]]*image:[[:space:]]*authelia/authelia:${db_ver//./\\.}([[:space:]]|\$)" "$compose"; then
        log_error "Authelia $pinned_ver cannot open $auth_dir/db.sqlite (last migrated by v$db_ver) and the pin in $compose could not be raised: Authelia will not start"
        return 1
    fi
    log_warn "Authelia $pinned_ver cannot open $auth_dir/db.sqlite (last migrated by v$db_ver). Raised the pin in $compose to $db_ver; the template pin needs to be at least that."
}

# Wait until every container of the compose project in the current directory is
# running and has stayed up for <stable> seconds.
#
# `docker compose up -d` exits 0 once the containers are CREATED. A service that
# dies on start under `restart: unless-stopped` just loops, and nothing else looks:
# on 2026-09-10 an update printed "Self-check complete: 18/18 OK" and
# "Installation complete" while authelia and dex were both crash-looping and the
# box had no working login.
#
# A crash loop never reaches <stable> — it is back in `restarting` within a second
# of each start — while a one-off restart during boot (Dex starting before
# Authelia answers) recovers well inside <timeout>. Every service in this stack is
# long-running; a one-shot service added later would need excluding here.
#
# On failure prints each unsettled container with its last error lines, returns 1.
#
# Usage: wait_stack_settled [timeout-seconds] [stable-seconds]
wait_stack_settled() {
    local timeout="${1:-90}" stable="${2:-15}"
    local ids id deadline now line name status started uptime entry
    local -a unsettled=()

    ids="$(docker compose ps -a -q)"
    [ -n "$ids" ] || return 0
    deadline=$(( $(date +%s) + timeout ))

    while :; do
        now="$(date +%s)"
        unsettled=()
        for id in $ids; do
            line="$(docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}}' "$id" 2>/dev/null || true)"
            read -r name status started <<<"$line"
            name="${name#/}"
            if [ "${status:-}" != "running" ]; then
                unsettled+=("${name:-$id}:${status:-gone}")
                continue
            fi
            # An unparseable timestamp counts as settled rather than failing a healthy stack.
            uptime=$(( now - $(date -d "$started" +%s 2>/dev/null || echo 0) ))
            [ "$uptime" -ge "$stable" ] || unsettled+=("$name:up ${uptime}s")
        done
        [ "${#unsettled[@]}" -eq 0 ] && return 0
        [ "$now" -lt "$deadline" ] || break
        sleep 3
    done

    echo "ERROR: containers not running stably ${timeout}s after 'up' (each needs ${stable}s of uptime): ${unsettled[*]}"
    for entry in "${unsettled[@]}"; do
        name="${entry%%:*}"
        echo "  --- $name, last errors:"
        docker logs --tail 40 "$name" 2>&1 \
            | grep -iE 'error|fatal|panic|failed' | tail -n 3 | cut -c1-300 | sed 's/^/  /' || true
    done
    return 1
}

# Remove any container that holds a `container_name` this compose project claims
# but belongs to a DIFFERENT project (or to none).
#
# Container names are host-wide, and `up --remove-orphans` only sweeps orphans of
# its own project, so a squatter from another project makes `up` abort on
# "Conflict. The container name ... is already in use" — and compose aborts the
# WHOLE up, not just that service. On 2026-09-29 watch.nsl.sh went fully dark this
# way: mesh-console moved from its own `mesh-console` stack into the mesh stack
# (21721e8), the old stack still held the names, and install.sh had already taken
# the mesh stack down for its clean restart.
#
# The template is authoritative for the names it declares, so the squatter goes.
# Only the container is removed — its volumes and bind mounts are left alone, and
# its compose project (if any) can be brought back by hand. Loud on purpose: every
# eviction is a template/fleet drift worth knowing about.
#
# Reads the project name and names from `docker compose config` (normalised YAML:
# `name:` at the top, `container_name:` per service), so it needs no yq.
#
# Usage: evict_name_squatters [docker compose global args...]
#   e.g. evict_name_squatters                                  (compose in $PWD)
#        evict_name_squatters --project-directory DIR -f FILE
evict_name_squatters() {
    local config project name owner rc=0
    config="$(docker compose "$@" config 2>/dev/null)" || return 0
    project="$(sed -n 's/^name: *//p' <<<"$config" | head -n 1)"
    [ -n "$project" ] || return 0

    while read -r name; do
        [ -n "$name" ] || continue
        # `container inspect`, not `inspect`: never match an image or volume by name.
        owner="$(docker container inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$name" 2>/dev/null)" || continue
        [ "$owner" = "$project" ] && continue
        echo "WARN: container '$name' is declared by the '$project' stack but belongs to '${owner:-no compose project}' - removing it so '$project' can start"
        docker rm -f "$name" >/dev/null || rc=1
    done < <(sed -n 's/^ *container_name: *//p' <<<"$config" | tr -d "\"'")

    return "$rc"
}

# Create the shared `pcs` network if it does not exist yet.
#
# Every stack joins `pcs` as `external: true` — mesh, auth, maison — so no
# project owns it. It used to belong to the mesh stack, which made the order stacks
# came up in load-bearing (nothing else could start until mesh had created it) and
# meant a `docker compose down` of mesh tried to delete a network every other stack
# was still attached to. A box that has one already keeps it: the compose labels it
# carries from the mesh project are harmless to an external user.
#
# CREATED WITH THOSE SAME LABELS, and that is for rollback. A pre-split template
# declares `pcs` as the mesh project's own network, and compose refuses outright to
# use a same-named network without a matching com.docker.compose.network label
# ("has incorrect label ... set to """): rolled back, a box whose `pcs` came from
# a plain `docker network create` would get no mesh stack at all. With the labels
# it is indistinguishable from the network the old template created (verified,
# compose v5.3). Keep in step with install.sh / install.ps1 (--windows paths).
#
# Usage: ensure_pcs_network
ensure_pcs_network() {
    docker network inspect pcs >/dev/null 2>&1 && return 0
    docker network create \
        --label com.docker.compose.network=pcs \
        --label com.docker.compose.project=mesh \
        pcs >/dev/null && echo "Created network 'pcs'"
}

# The network between Maison and auth-registrar's RFC 7591 endpoint, and nothing
# else (see the auth stack's docker-compose.yml) — plus the one-shot curl containers
# of library/oidc-gate.sh. --internal: no egress, and nothing on it needs any. Owned
# by no stack, like pcs, so that the maison stack, which
# joins it as external, never depends on the auth stack having come up. Never give it
# to an app: the endpoint mints OIDC clients.
#
# Usage: ensure_oidc_registration_network
ensure_oidc_registration_network() {
    docker network inspect oidc-registration >/dev/null 2>&1 && return 0
    docker network create --internal oidc-registration >/dev/null \
        && echo "Created network 'oidc-registration'"
}

# Remove a network another compose project created, so <project> can recreate it
# as its own.
#
# Compose attaches to a same-named network owned by another project with only a
# warning ("was not created for project ..."), and that project's `down` never
# removes it — so after a service moves between stacks, its private network would
# keep the old owner label, and the warning, forever. Only an EMPTY network is
# removed: run it after evict_name_squatters, which is what detaches the moved
# containers. A network still in use is left alone and retried next cycle.
#
# Usage: adopt_network <network-name> <project>
adopt_network() {
    local net="$1" project="$2" owner attached
    owner="$(docker network inspect -f '{{index .Labels "com.docker.compose.project"}}' "$net" 2>/dev/null)" || return 0
    [ "$owner" = "$project" ] && return 0
    attached="$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$net" 2>/dev/null || true)"
    if [ -n "${attached// /}" ]; then
        echo "WARN: network '$net' belongs to '${owner:-no compose project}', not '$project', and is still in use by: ${attached% } - leaving it for a later cycle"
        return 0
    fi
    docker network rm "$net" >/dev/null && echo "Removed network '$net' (owned by '${owner:-no compose project}') so '$project' recreates it"
}

# Print the services of <project>'s containers that another stack now declares.
#
# A service that moves between stacks is an orphan of its old project from the
# moment the old compose file stops listing it — and `up --remove-orphans` on that
# project would delete it before the new stack has taken it over. On the cycle a
# template moves dex/authelia/auth-registrar from mesh to auth, ensure-stack-up.sh
# runs first, so that is the difference between a login that stays up and one that
# is gone until ensure-auth-stack.sh; if the auth deploy then fails, it is the
# difference between a login that stays up and none at all. The caller keeps the
# orphans (skips --remove-orphans) while this prints anything; the new stack's own
# evict_name_squatters is what retires them.
#
# Usage: services_handed_over <project> <compose-file>...
services_handed_over() {
    local project="$1" file svc declared="" running
    shift
    for file in "$@"; do
        [ -f "$file" ] || continue
        # No interpolation needed to list services; a missing .env only warns.
        declared+="$(docker compose -f "$file" config --services 2>/dev/null || true)"$'\n'
    done
    [ -n "${declared//$'\n'/}" ] || return 0
    running="$(docker ps -a --filter "label=com.docker.compose.project=$project" \
        --format '{{.Label "com.docker.compose.service"}}' 2>/dev/null || true)"
    for svc in $running; do
        grep -qx -- "$svc" <<<"$declared" && echo "$svc"
    done
    return 0
}

# True when <dir> holds at least one file or symlink, at any depth. A tree of
# empty directories — what a `mkdir -p` or Docker's handling of a missing bind
# source leaves behind — counts as nothing.
_state_has_files() {
    [ -n "$(find "$1" -mindepth 1 \( -type f -o -type l \) -print -quit 2>/dev/null)" ]
}

# Move Authelia's and Dex's state from the mesh root into the auth stack's folder:
#
#   $MESH_ROOT/auth  ->  $AUTHELIA_HOME   (${DATA_ROOT}/AppData/auth/authelia)
#   $MESH_ROOT/dex   ->  $DEX_HOME        (${DATA_ROOT}/AppData/auth/dex)
#
# The rendered login theme ($MESH_ROOT/dex-frontend) is not moved: it is rebuilt
# from the template on every run, now at $DEX_HOME/frontend, and
# ensure-auth-stack.sh sweeps the old copy once the stack runs from the new one.
#
# THE MOVE IS A RENAME, AND THAT IS WHAT MAKES IT SAFE ON A LIVE BOX. Both sides
# are on one filesystem, so `mv` changes a name and nothing else: a container
# still bound to the old path keeps the same directory, because a bind mount
# holds the inode, not the path. Nothing is stopped. The auth stack deploy that
# follows recreates the containers on the new path — the same directory again.
#
# What an old-bound container must NOT do in between is start again: Docker
# recreates a missing bind source as an empty directory, so the service would
# come up on nothing. Hence restart_if_bound below, for the config-reload
# restarts that sit between the move and the deploy.
#
# BOTH OR NEITHER: every pair is checked before anything is touched.
#
#   old missing                   nothing to do (fresh box, or moved earlier)
#   new missing or holds nothing  rename
#   old holds nothing             an empty leftover — removed
#   both hold files               refuse (return 1): which one is the box's state
#                                 is not something to guess at
#
# CALLED FROM TWO PLACES, deliberately. scripts/migrations/
# 2026-10-01-10-move-auth-state-into-auth-folder.sh is the normal path: it runs
# before the new tree is swapped in, so a failure aborts the sync and the box
# keeps a tree that still agrees with where the state is. But migrations only run
# inside ensure-template-sync.sh, which exits at the top on MESH_AUTO_UPDATE=false
# (every --local install, every pinned box) — so the scripts that read or write
# this state call it too, and treat a failure as fatal: rendering into, or
# bringing the stack up on, an empty folder would silently drop the box back to
# an unclaimed login. One stat per pair when there is nothing to do.
#
# ROLLING BACK to a template that predates this makes the old compose file bind
# the old paths, which Docker then creates EMPTY. Move the two directories back
# first (doc/alignment-with-template-root.md, "Auth state move").
#
# Usage: adopt_auth_state
adopt_auth_state() {
    local pairs=("$MESH_ROOT/auth|$AUTHELIA_HOME" "$MESH_ROOT/dex|$DEX_HOME")
    local pair old new parent

    for pair in "${pairs[@]}"; do
        old="${pair%%|*}"; new="${pair##*|}"
        [ -d "$old" ] && [ ! -L "$old" ] || continue
        _state_has_files "$old" || continue
        if [ -e "$new" ] && _state_has_files "$new"; then
            echo "ERROR: both $old and $new hold files - refusing to choose between them."
            echo "       $new is the current location; if it holds the box's real accounts, move $old aside and re-run."
            return 1
        fi
        # A rename only. Across filesystems `mv` degrades to copy-and-delete, which
        # would strand the running containers on a directory that no longer exists.
        parent="$(dirname "$new")"
        while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
        if [ "$(stat -c %d "$old")" != "$(stat -c %d "$parent")" ]; then
            echo "ERROR: $old and $new are on different filesystems - not moving live state by copy"
            return 1
        fi
    done

    for pair in "${pairs[@]}"; do
        old="${pair%%|*}"; new="${pair##*|}"
        [ -d "$old" ] && [ ! -L "$old" ] || continue
        if ! _state_has_files "$old"; then
            find "$old" -depth -type d -empty -delete 2>/dev/null || true
            continue
        fi
        # Only ever a tree of empty directories here — the check above refused
        # anything else.
        if [ -e "$new" ]; then
            find "$new" -depth -type d -empty -delete 2>/dev/null || true
        fi
        mkdir -p "$(dirname "$new")"
        mv "$old" "$new" || return 1
        echo "Moved $old to $new"
    done
    return 0
}

# `docker restart <container>`, but only when it already binds <host-dir>.
# Returns 1 when it did not restart: no such container (cold boot), or one bound
# somewhere else.
#
# For the config-reload restarts in ensure-authelia.sh / ensure-dex.sh. After
# adopt_auth_state renames a state directory, the running container keeps working
# on it — a bind mount holds the inode — until the stack deploy recreates it on
# the new path. STARTING it again in between is what breaks: Docker re-resolves
# the bind by path, finds nothing, and creates an empty directory there, so the
# service comes up on no state and leaves a stray directory behind. Such a
# container is skipped; the deploy that follows picks up whatever the restart
# was for.
#
# Paths are compared with repeated and trailing slashes squeezed out, which is
# how Docker reports a bind source — so a DATA_ROOT written as `/DATA/` still
# matches.
#
# Usage: restart_if_bound <container> <host-dir>
restart_if_bound() {
    local name="$1" dir sources
    dir="$(printf '%s' "$2" | sed -E 's#/+#/#g; s#(.)/$#\1#')"
    sources="$(docker container inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$name" 2>/dev/null)" || return 1
    if ! grep -qxF "$dir" <<<"$sources"; then
        echo "$name does not bind $dir - not restarting it; the stack deploy recreates it"
        return 1
    fi
    docker restart "$name" >/dev/null 2>&1 || true
}

# --- Dex presence ------------------------------------------------------------
# Dex refuses to start with an empty `connectors:` list ("failed to initialize
# server: server: no connectors specified") — and that is a normal state, not a
# misconfiguration: an unclaimed box with no drop-in in connectors.d/ has none.
# A Dex left to crash-loop there failed the auth stack's settle check, and with it
# every fresh install whose owner account starts unclaimed (2026-10-02).
#
# So with no connector the `dex` container does not exist at all: the auth stack is
# brought up with `--scale dex=0`, which removes it. Absent rather than stopped,
# because a stopped container is still started again by every `up` and every
# `docker restart`, and is reported as broken by wait_stack_settled and by
# mesh-console. Its state is on the bind mount, so removing it loses nothing. With
# Dex gone its Caddy labels go too: auth-${DOMAIN} falls to the catch-all (Maison's
# AppShield gate), and every gate shows its "sign-in unavailable" page.
#
# ensure-dex.sh decides, from the config it just rendered, and records the
# decision here; ensure-auth-stack.sh reads it back for its `up`.
DEX_CONNECTOR_COUNT_FILE="$DEX_HOME/connector-count"

# Prints 1 when the dex container should exist, 0 when it should not.
# Fails OPEN: no record (ensure-dex.sh has not run on this tree yet) or an
# unreadable one means 1 — today's behaviour, never a Dex removed on a guess.
dex_wanted() {
    local count
    count="$(cat "$DEX_CONNECTOR_COUNT_FILE" 2>/dev/null || true)"
    case "$count" in
        ''|*[!0-9]*) echo 1 ;;
        0) echo 0 ;;
        *) echo 1 ;;
    esac
}

# --- The platform gates' OIDC clients ---------------------------------------------
#
# mesh-console, auth-console and maison run AppShield in static mode, each with a
# client of its own at the box's Dex, registered over auth-registrar's RFC 7591
# endpoint (library/oidc-gate.sh). Each stack's ensure-script registers its gate
# right before its deploy; self-check/ensure-gate-clients.sh catches up afterwards.
MAISON_STACK_DIR="${DATA_ROOT:-/DATA}/AppData/maison"
OIDC_GATE_ENV_MGR="$ENV_MGR"
OIDC_GATE_TOKEN_FILE="$AUTH_STACK_ENV"
# shellcheck disable=SC1091
source "$_COMMON_DIR/oidc-gate.sh"

# True when a registration can be attempted at all: the registrar runs and the
# registration token exists. Quiet otherwise — a box mid-install, or one without the
# auth stack, just keeps the gates on their fallback until it can.
register_platform_gates_possible() {
    [ "$(docker container inspect -f '{{.State.Running}}' auth-registrar 2>/dev/null || true)" = true ] \
        && [ -n "$(get_stack_env_value OIDC_REGISTRATION_TOKEN "$AUTH_STACK_ENV" 2>/dev/null || true)" ]
}

# register_platform_gate <name> <state-env>
#
# Registers (or updates) <name>'s client from the box's routing domains, into
# <state-env>. Same return codes as oidc_gate_register (0 ok, 2 no Dex yet, 1 failed);
# sets OIDC_GATE_CHANGED. The origins follow render_routing_override: every routing
# suffix, the dot name, and the bare domains when <name> is the root app.
register_platform_gate() {
    local name="$1" env="$2" origins root
    root="$(get_env_value DEFAULT_SERVICE_HOST)"
    origins="$(oidc_gate_origins "$name" "$(routing_host_suffixes)" "$(get_env_value DOMAIN)" \
        "$(primary_form)" "${root:-maison}")"
    oidc_gate_register "$env" "$(oidc_gate_prefix "$name")" "$name" "$origins"
}

# Before a stack's deploy: register its gate when the registrar is reachable, so the
# deploy starts the gate with its client. Never fails the caller — the catch-up step
# (ensure-gate-clients.sh) reports what is still missing.
register_platform_gate_before_deploy() {
    OIDC_GATE_CHANGED=0
    register_platform_gates_possible || return 0
    register_platform_gate "$1" "$2" || true
}

# --- the "Create your local account" notification ----------------------------
# Raised in Maison (`maison incident set/clear`) while the local account is unclaimed
# AND another login exists on the box (a deployment's drop-in connector, e.g. Yundera
# Login's yundera.yaml): the owner can already sign in, but has no door that works
# when that other login is down. Unclaimed with no other login there is no one to
# tell (nobody can open the dashboard; the deployment's own setup flow covers it), so
# the notification is cleared, as it is once the account is claimed.
#
# This template owns the claimed/unclaimed rule, so it is the reporter: Maison never
# infers it. Called from write_local_account_connector (every self-check and every
# `--connector-only` run: claim, onboarding reset) and from ensure-maison-stack.sh
# once Maison is up (on a first install it is not running yet when ensure-authelia
# runs).
#
# The button: ACCOUNT_SETUP_URL in the mesh .env (an operator layer writes it;
# template-root: the admin app's account step). Empty, the notification has none.
#
# Never fails the caller: a Maison older than the `incident` verb, or not running,
# is skipped silently; a refused call only warns. Always returns 0.
#
# Claimed-ness: same predicate as write_local_account_connector (ensure-authelia.sh)
# and is_claimed (tools/authelia-user-manager.sh) — keep the three in sync. Here,
# on any doubt (no yq, unreadable or malformed users DB) the account counts as
# claimed: the notification is then cleared, never raised on a guess.
LOCAL_ACCOUNT_INCIDENT_ID="auth.local-account"
report_local_account_incident() {
    local users_db="${1:-$AUTHELIA_HOME/users_database.yml}"
    local help claimed=1 enabled="" other=0 other_name="" f url

    help="$(docker exec maison-app maison help 2>&1)" || return 0
    case "$help" in *incident*) ;; *) return 0 ;; esac

    if [ -f "$users_db" ] && command -v yq >/dev/null 2>&1; then
        if enabled="$(yq -e '[.users[] | select(.disabled != true)] | length' "$users_db" 2>/dev/null)"; then
            [ "$enabled" -gt 0 ] 2>/dev/null || claimed=0
        fi
    fi

    if [ "$claimed" = "0" ]; then
        for f in "$DEX_HOME"/connectors.d/*.yaml "$DEX_HOME"/connectors.d/*.yml; do
            [ -f "$f" ] || continue
            case "$(basename "$f")" in authelia.yaml | demo-open-entry.yaml) continue ;; esac
            if grep -q '^  - ' "$f" 2>/dev/null; then
                other=1
                # The connector's display name ("Yundera Login"), for the detail text.
                other_name="$(sed -n 's/^    name:[[:space:]]*//p' "$f" 2>/dev/null | head -n 1 | tr -d '"'"'"'\r')" || true
                break
            fi
        done
    fi

    if [ "$claimed" = "0" ] && [ "$other" = "1" ]; then
        url="$(get_env_value ACCOUNT_SETUP_URL 2>/dev/null || true)"
        local args=(incident set "$LOCAL_ACCOUNT_INCIDENT_ID" --kind auth.local-account
            --severity warning --title "Create your local account")
        [ -z "$url" ] || args+=(--action-url "$url")
        if printf 'You sign in with %s today. A local account, kept on this box, lets you sign in even when %s is unavailable.\n' \
                "${other_name:-another login service}" "${other_name:-that service}" \
            | docker exec -i maison-app maison "${args[@]}" >/dev/null 2>&1; then
            log_info "Local account unclaimed; notified the owner in Maison"
        else
            log_warn "Maison refused the local-account notification (incident set $LOCAL_ACCOUNT_INCIDENT_ID)"
        fi
    else
        docker exec maison-app maison incident clear "$LOCAL_ACCOUNT_INCIDENT_ID" >/dev/null 2>&1 \
            || log_warn "Maison refused to clear the local-account notification (incident clear $LOCAL_ACCOUNT_INCIDENT_ID)"
    fi
    return 0
}
