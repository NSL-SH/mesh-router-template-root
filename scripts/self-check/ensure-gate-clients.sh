#!/bin/bash
# ensure-gate-clients.sh - an OIDC client at the box's Dex for each platform gate.
#
# The AppShield gates this template deploys (mesh-console, auth-console, maison) run in
# AppShield's static mode: OIDC_ISSUER_URL, OIDC_CLIENT_ID, OIDC_CLIENT_SECRET,
# PUBLIC_URL. This registers each one through auth-registrar's RFC 7591 endpoint and
# keeps its redirect URIs in step with the box's routing domains (library/oidc-gate.sh
# has the details). Store apps are not here: Maison provisions those.
#
# Each stack's own ensure-script also calls register_platform_gate right before it
# deploys, so on a box whose registrar is up the gate starts with its client and no
# extra restart. This step is the catch-up, and it is what a fresh box relies on: the
# registrar comes up with the auth stack, after mesh-console, and Dex only once the
# owner has claimed the box. Whatever changed here is handed to the running gate,
# which is recreated alone.
#
# ORDERING: after ensure-maison-stack.sh (all three gates are deployed by then). Also
# run by ensure-dex.sh whenever it starts Dex (a claim, or the first drop-in connector
# a host template writes), so the gates get their clients at once.
#
# A NEW DEX: the registrar answers 503 until Dex serves its gRPC, a few seconds after
# the container starts. A gate told "no Dex" while the dex container runs is retried
# for up to DEX_WAIT_SECONDS rather than left for the next self-check. With no dex
# container at all (an unclaimed box, no connector) "no Dex" is the expected answer.
#
# A gate with no client yet shows "Sign-in is starting up" (its compose falls back to
# client_id=<name> and a placeholder secret), never a password nobody knows.
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/library/common.sh"

if ! register_platform_gates_possible; then
    exit 0
fi

DEX_WAIT_SECONDS="${DEX_WAIT_SECONDS:-60}"
dex_running() { [ "$(docker container inspect -f '{{.State.Running}}' dex 2>/dev/null || true)" = true ]; }

FAILED=0
gate() {
    local name="$1" env="$2" dir="$3" rc=0 waited=0
    [ -f "$dir/docker-compose.yml" ] || return 0
    register_platform_gate "$name" "$env" || rc=$?
    while [ "$rc" = 2 ] && dex_running && [ "$waited" -lt "$DEX_WAIT_SECONDS" ]; do
        sleep 5
        waited=$((waited + 5))
        rc=0
        register_platform_gate "$name" "$env" || rc=$?
    done
    case "$rc" in
        0) [ "$OIDC_GATE_CHANGED" = 1 ] && { oidc_gate_apply "$env" "$(oidc_gate_prefix "$name")" "$dir" "$name" || FAILED=1; } ;;
        2) ;; # no Dex yet: expected on an unclaimed box
        *) FAILED=1 ;;
    esac
    return 0
}

gate mesh-console "$ENV_FILE" "$APP_DIR"
gate auth-console "$AUTH_STACK_ENV" "$AUTH_STACK_DIR"
gate maison "$MAISON_STACK_DIR/.stack.env" "$MAISON_STACK_DIR"

exit "$FAILED"
