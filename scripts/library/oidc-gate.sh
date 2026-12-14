#!/bin/bash
# oidc-gate.sh - the platform's own AppShield gates as OIDC clients of the box's Dex.
#
# Store apps get their client from Maison, which registers one per app that declares
# `x-compose-app.oidc`. The gates a template deploys itself (maison, auth-console and
# mesh-console here; admin and kopia in template-root) are not Maison's to provision,
# so the template registers them, through the same RFC 7591 endpoint Maison uses:
# auth-registrar's `POST http://auth-registrar-dcr:9093/oidc/register`, on the
# --internal `oidc-registration` network, with OIDC_REGISTRATION_TOKEN (the auth
# stack's .stack.env). AppShield 5.0 has no registrar mode, so this is how a platform
# gate gets the OIDC_CLIENT_ID / OIDC_CLIENT_SECRET / PUBLIC_URL its static mode reads.
#
# One client per gate, client_name = the gate's container name. The registrar keeps
# its own host rules (`<name>-<suffix>`, `<name>.<DOMAIN>`, and the bare domain for
# ROOT_CLIENT_ID), so this file cannot register a host the gate is not routed on.
#
# What is registered, for each public origin of the gate:
#   redirect_uris              <origin>/AppShield/sso/callback
#   post_logout_redirect_uris  <origin>/AppShield/logged-out
#   backchannel_logout_uri     http://<name>/AppShield/sso/backchannel-logout
#                              (Dex POSTs it container to container on `pcs`)
#
# Kept in the gate's stack state (its .stack.env; the mesh .env for mesh-console),
# under <PREFIX>_ (MAISON_, AUTH_CONSOLE_, …):
#   <P>_OIDC_CLIENT_ID, <P>_OIDC_CLIENT_SECRET, <P>_OIDC_PUBLIC_URL   the compose reads these
#   <P>_OIDC_REGISTRATION_ACCESS_TOKEN, <P>_OIDC_REGISTRATION_CLIENT_URI   RFC 7592
#   <P>_OIDC_REGISTERED        sha256 of the metadata last accepted
# The last three are never interpolated by a compose file, so they never reach a
# container. Deleting them all re-registers (a new secret; the gate is recreated).
#
# When the metadata changes (a new routing domain, the root app moving), the client is
# updated in place with an RFC 7592 PUT, which keeps the secret. A PUT answered 401 or
# 404 (the client is gone from Dex) registers again. With nothing changed, no request
# is sent at all.
#
# The calls run in a one-shot curl container on oidc-registration: the host is not on
# that network, and has no jq either, so the answers are read with sed (mesh-auth
# writes compact JSON whose values here are hex, base64url and plain URLs).
#
# This file is shared verbatim between mesh-router-template-root and template-root
# (scripts/library/oidc-gate.sh in both). Keep them identical.
#
# Needs: docker; bash; sha256sum. Callers set OIDC_GATE_ENV_MGR to their
# env-file-manager.sh (default: ../tools/env-file-manager.sh beside this file).

_OIDC_GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OIDC_GATE_ENV_MGR="${OIDC_GATE_ENV_MGR:-$_OIDC_GATE_DIR/../tools/env-file-manager.sh}"
OIDC_GATE_DCR_URL="${OIDC_GATE_DCR_URL:-http://auth-registrar-dcr:9093/oidc/register}"
OIDC_GATE_NETWORK="${OIDC_GATE_NETWORK:-oidc-registration}"
OIDC_GATE_CURL_IMAGE="${OIDC_GATE_CURL_IMAGE:-curlimages/curl:8.11.1}"
OIDC_GATE_TOKEN_FILE="${OIDC_GATE_TOKEN_FILE:-${DATA_ROOT:-/DATA}/AppData/auth/.stack.env}"
OIDC_GATE_SCOPE="${OIDC_GATE_SCOPE:-openid profile email groups}"

_og_log() {
    local level="$1"
    shift
    case "$level" in
        warn) if declare -F log_warn >/dev/null; then log_warn "$*"; else echo "WARN: $*" >&2; fi ;;
        *) echo "$*" ;;
    esac
}
_og_get() { bash "$OIDC_GATE_ENV_MGR" get "$1" "$2" 2>/dev/null || true; }
_og_set() {
    local key="$1" value="$2" file="$3"
    if [ ! -f "$file" ]; then
        mkdir -p "$(dirname "$file")"
        install -m 600 -o "${PUID:-1000}" -g "${PGID:-1000}" /dev/null "$file" 2>/dev/null \
            || { touch "$file"; chmod 600 "$file"; }
    fi
    bash "$OIDC_GATE_ENV_MGR" set "$key" "$value" "$file" >/dev/null
}
# The string value of KEY in a compact JSON object, or nothing.
_og_field() { sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p" <<<"$1" | head -n1; }

# oidc_gate_prefix <name> — MAISON for maison, AUTH_CONSOLE for auth-console.
oidc_gate_prefix() { printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_'; }

# oidc_gate_origins <name> <suffixes-csv> <domain> <primary-form> [root-name] [nodot]
#
# The gate's public origins, as the routes render them (render_routing_override):
# https://<name>-<suffix> per routing suffix, and https://<name>.<domain> unless the
# route is nodot. The primary form (dot|dash) goes first: AppShield sends a request on
# an address it does not know through the first one. When <name> is the root app
# (ROOT_CLIENT_ID = DEFAULT_SERVICE_HOST), the bare domain and suffixes are its too —
# the Caddyfile sends them to it, and the registrar adds them to the client.
oidc_gate_origins() {
    local name="$1" suffixes="$2" domain="$3" form="$4" root="${5:-}" nodot="${6:-}"
    local -a dash=() bare=() entries=()
    local s dot="" out=""
    IFS=',' read -ra entries <<<"$suffixes"
    for s in "${entries[@]}"; do
        s="${s%%;*}"
        [ -n "$s" ] || continue
        dash+=("https://$name-$s")
        bare+=("https://$s")
    done
    [ -n "$domain" ] && [ -z "$nodot" ] && dot="https://$name.$domain"
    if [ "$form" = dot ] && [ -n "$dot" ]; then out="$dot"; dot=""; fi
    for s in "${dash[@]}"; do out+="${out:+,}$s"; done
    [ -n "$dot" ] && out+="${out:+,}$dot"
    if [ -n "$root" ] && [ "$root" = "$name" ]; then
        [ -n "$domain" ] && out+="${out:+,}https://$domain"
        for s in "${bare[@]}"; do
            case ",$out," in *",$s,"*) ;; *) out+=",$s" ;; esac
        done
    fi
    printf '%s' "$out"
}

# Compose takes a variable from the environment over the project's .env, and the
# mesh template's common.sh exports every key of the mesh .env when it is sourced. A
# value just rewritten here would lose to that stale copy, so drop it from the
# environment: every later `docker compose` in this shell then reads the file.
_og_forget() {
    unset "${1}_OIDC_CLIENT_ID" "${1}_OIDC_CLIENT_SECRET" "${1}_OIDC_PUBLIC_URL"
}

# _og_call <method> <url> <bearer> <body> — prints the body, then the HTTP status on
# its own last line. The bearer goes through the environment, not the command line.
# Only what runs in the container is captured (curl's own error included, so a failed
# call logs why): the docker CLI's stderr stays out of it. On a box without the curl
# image, `docker run` prints "Unable to find image" and the pull progress there, which
# used to land in front of the answer and fill the 300 characters a failure logs;
# --quiet drops that, and anything else the CLI says goes to the log, not the parse.
_og_call() {
    printf '%s' "$4" | OG_BEARER="$3" docker run --rm -i --quiet --network "$OIDC_GATE_NETWORK" -e OG_BEARER \
        --entrypoint sh "$OIDC_GATE_CURL_IMAGE" -c \
        'curl -sS -m 20 -X "$0" -H "Authorization: Bearer $OG_BEARER" -H "Content-Type: application/json" --data-binary @- -w "\n%{http_code}" "$1" 2>&1' \
        "$1" "$2"
}

# oidc_gate_register <state-env> <prefix> <name> <origins-csv>
#
# Makes sure <name> has a client whose metadata matches <origins-csv>. Sets
# OIDC_GATE_CHANGED=1 when it wrote anything the gate reads (a new client, or new
# origins), 0 otherwise. Returns 0 when the client is in place, 2 when the registrar
# answered that sign-in is not available yet (Dex absent on an unclaimed box: expected,
# retried next time), 1 on any other failure. Never touches the state on failure.
oidc_gate_register() {
    local env="$1" p="$2" name="$3" origins="$4"
    local -a list=()
    local o redirects="" logouts="" meta fp token id secret rat uri resp status body
    OIDC_GATE_CHANGED=0

    case "$name$origins" in *'"'* | *'\'* | *' '*)
        _og_log warn "oidc-gate: refusing to register $name: a name or origin contains a quote, backslash or space"
        return 1 ;;
    esac
    IFS=',' read -ra list <<<"$origins"
    if [ "${#list[@]}" -eq 0 ]; then
        _og_log warn "oidc-gate: $name has no public origin yet (routing domains unknown); not registering"
        return 1
    fi
    for o in "${list[@]}"; do
        redirects+="${redirects:+,}\"$o/AppShield/sso/callback\""
        logouts+="${logouts:+,}\"$o/AppShield/logged-out\""
    done
    meta="\"client_name\":\"$name\",\"redirect_uris\":[$redirects],\"post_logout_redirect_uris\":[$logouts],\"backchannel_logout_uri\":\"http://$name/AppShield/sso/backchannel-logout\",\"scope\":\"$OIDC_GATE_SCOPE\""
    fp="$(printf '%s' "$meta" | sha256sum | cut -c1-64)"

    id="$(_og_get "${p}_OIDC_CLIENT_ID" "$env")"
    secret="$(_og_get "${p}_OIDC_CLIENT_SECRET" "$env")"
    rat="$(_og_get "${p}_OIDC_REGISTRATION_ACCESS_TOKEN" "$env")"
    uri="$(_og_get "${p}_OIDC_REGISTRATION_CLIENT_URI" "$env")"
    if [ -n "$id" ] && [ -n "$secret" ] && [ -n "$rat" ] && [ -n "$uri" ] \
        && [ "$(_og_get "${p}_OIDC_REGISTERED" "$env")" = "$fp" ]; then
        if [ "$(_og_get "${p}_OIDC_PUBLIC_URL" "$env")" != "$origins" ]; then
            _og_set "${p}_OIDC_PUBLIC_URL" "$origins" "$env"
            _og_forget "$p"
            OIDC_GATE_CHANGED=1
        fi
        return 0
    fi

    token="$(_og_get OIDC_REGISTRATION_TOKEN "$OIDC_GATE_TOKEN_FILE")"
    if [ -z "$token" ]; then
        _og_log warn "oidc-gate: no OIDC_REGISTRATION_TOKEN in $OIDC_GATE_TOKEN_FILE; $name keeps its current client"
        return 1
    fi

    # RFC 7592 update: same client, same secret, new metadata.
    if [ -n "$id" ] && [ -n "$secret" ] && [ -n "$rat" ] && [ -n "$uri" ]; then
        resp="$(_og_call PUT "$uri" "$rat" "{\"client_id\":\"$id\",$meta}")" || true
        status="${resp##*$'\n'}"
        body="${resp%$'\n'*}"
        case "$status" in
            200)
                o="$(_og_field "$body" registration_access_token)"
                [ -n "$o" ] && [ "$o" != "$rat" ] && _og_set "${p}_OIDC_REGISTRATION_ACCESS_TOKEN" "$o" "$env"
                _og_set "${p}_OIDC_PUBLIC_URL" "$origins" "$env"
                _og_set "${p}_OIDC_REGISTERED" "$fp" "$env"
                _og_forget "$p"
                OIDC_GATE_CHANGED=1
                _og_log info "oidc-gate: updated client $id (${#list[@]} origin(s))"
                return 0
                ;;
            401 | 404)
                _og_log info "oidc-gate: client $id is gone from the registrar ($status); registering $name again"
                ;;
            503)
                # No Dex right now, as for a registration below: the gate keeps its
                # client and the update is retried at the next run. Seen on a migration
                # target, where ensure-dex.sh leaves out a connector whose issuer is
                # down and the box may be left with none.
                _og_log info "oidc-gate: sign-in is not available on this box right now (no Dex); $name keeps its client until it is"
                return 2
                ;;
            *)
                _og_log warn "oidc-gate: updating client $id failed (${status:-no answer}): ${body:0:300}"
                return 1
                ;;
        esac
    fi

    # RFC 7591 registration. For a client_id Dex already has (one a 4.x gate registered
    # through /register), the registrar replaces it and issues a new secret.
    resp="$(_og_call POST "$OIDC_GATE_DCR_URL" "$token" "{$meta}")" || true
    status="${resp##*$'\n'}"
    body="${resp%$'\n'*}"
    case "$status" in
        201) ;;
        503)
            _og_log info "oidc-gate: sign-in is not available yet on this box (no Dex); $name is registered once it is"
            return 2
            ;;
        *)
            _og_log warn "oidc-gate: registering $name failed (${status:-no answer}): ${body:0:300}"
            return 1
            ;;
    esac
    id="$(_og_field "$body" client_id)"
    secret="$(_og_field "$body" client_secret)"
    rat="$(_og_field "$body" registration_access_token)"
    uri="$(_og_field "$body" registration_client_uri)"
    if [ -z "$id" ] || [ -z "$secret" ] || [ -z "$rat" ] || [ -z "$uri" ]; then
        _og_log warn "oidc-gate: the registrar's answer for $name lacks client_id, client_secret or the RFC 7592 fields"
        return 1
    fi
    _og_set "${p}_OIDC_CLIENT_ID" "$id" "$env"
    _og_set "${p}_OIDC_CLIENT_SECRET" "$secret" "$env"
    _og_set "${p}_OIDC_REGISTRATION_ACCESS_TOKEN" "$rat" "$env"
    _og_set "${p}_OIDC_REGISTRATION_CLIENT_URI" "$uri" "$env"
    _og_set "${p}_OIDC_PUBLIC_URL" "$origins" "$env"
    _og_set "${p}_OIDC_REGISTERED" "$fp" "$env"
    _og_forget "$p"
    OIDC_GATE_CHANGED=1
    _og_log info "oidc-gate: registered client $id (${#list[@]} origin(s))"
}

# oidc_gate_apply <state-env> <prefix> <compose-dir> <service>
#
# Hands a changed client to a gate that is already running: copies the three keys the
# compose reads into the stack's generated .env (when that is a different file from
# the state; the next deploy regenerates it with the same values), then recreates the
# gate alone. A gate with no container (a stack not deployed, kopia's UI profile off)
# is left alone: its next `up` reads the new values.
oidc_gate_apply() {
    local env="$1" p="$2" dir="$3" svc="$4" key files
    [ -n "$(docker ps -aq --filter "name=^${svc}\$" 2>/dev/null)" ] || return 0
    if [ "$env" != "$dir/.env" ] && [ -f "$dir/.env" ]; then
        for key in OIDC_CLIENT_ID OIDC_CLIENT_SECRET OIDC_PUBLIC_URL; do
            bash "$OIDC_GATE_ENV_MGR" set "${p}_$key" "$(_og_get "${p}_$key" "$env")" "$dir/.env" >/dev/null
        done
    fi
    files=(-f "$dir/docker-compose.yml")
    [ -f "$dir/docker-compose.override.yml" ] && files+=(-f "$dir/docker-compose.override.yml")
    # env -u: see _og_forget. Compose recreates the gate only if its config changed.
    env -u "${p}_OIDC_CLIENT_ID" -u "${p}_OIDC_CLIENT_SECRET" -u "${p}_OIDC_PUBLIC_URL" \
        docker compose --project-directory "$dir" "${files[@]}" up -d --no-deps "$svc" >/dev/null 2>&1 \
        && _og_log info "oidc-gate: handed the client to $svc"
}
