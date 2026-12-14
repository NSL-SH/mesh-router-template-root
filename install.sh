#!/usr/bin/env bash
set -euo pipefail
trap 'echo "[FAIL] install.sh line $LINENO exited $?" >&2' ERR

# Mesh Router Installer
#
# Thin bootstrap: lay down the template (docker-compose.yml + self-check scripts)
# and a minimal .env, then hand off to self-check.sh. The self-check installs
# Docker, backfills .env defaults, syncs the template, pulls images, brings the
# stack up, and verifies routing — shown live as a per-step checklist (--display).
#
# Usage (first install, at a terminal):
#   curl -fsSL https://nsl.sh/manage/install.sh | bash        (as root)
#     (staging: curl -fsSL https://inojob.com/manage/main/install.sh | bash -s -- --backend https://inojob.com)
#
# There is no account: an OWNER KEY proves the domain is yours. The first install
# makes one on this machine (24 words and a QR code to write down, shown once, never
# stored on the server or the box), or takes the one you already have (its words, or
# the key from the old nsl.sh dashboard). After the confirmation the name is claimed
# with a signature from the key, the box's PROVIDER_STR is derived from it, and the
# key is forgotten. The words are the only way to rotate the key (if the box is
# compromised), release or move the domain: docker run --rm -it ghcr.io/nsl-sh/nsl-cli help
#
# Usage (unattended first install, no terminal: Yundera, CI, scripts): the claim is
# made where the key is held, and the result passed in:
#   docker run --rm -it ghcr.io/nsl-sh/nsl-cli keygen                    # on your computer
#   echo "<24 words>" | docker run --rm -i ghcr.io/nsl-sh/nsl-cli claim alice --backend https://nsl.sh
#   curl -fsSL https://nsl.sh/manage/install.sh | bash -s -- --provider "<printed>" --domain alice.nsl.sh --yes
#
# Usage (update an existing box):
#   sudo bash install.sh
#
# Fire and forget: at a terminal, every question (the owner key and the name for a
# first install, the owner's login, email, usage reporting) is asked FIRST, followed
# by a summary and one confirmation. After that nothing is asked, SIGHUP is ignored
# and the output is copied to $MESH_ROOT/log/install-<date>.log, so the run finishes
# even if the SSH session drops. Without a terminal (or with --yes) nothing is
# asked at all: flags and the existing .env decide. Re-runs ask nothing about keys.
#
# Re-running with NO arguments is the supported manual update path. Every value
# the installer needs is already in the .env on disk, so it is read back rather
# than re-typed: the run prints the configuration it found, asks for one
# confirmation, and proceeds. This is how a box with MESH_AUTO_UPDATE=false —
# where the nightly self-check never syncs the template — gets a new template at
# all. Passing --provider/--domain on top is a deliberate identity change; the
# summary shows the old value beside the new one.
#
# Installs track the 'stable' branch by default. Add --channel main to follow the
# development branch, or --update-url for an arbitrary tarball. Either way the
# resolved FULL URL is persisted as UPDATE_URL in .env, so the nightly self-check
# keeps updating from the same source. UPDATE_URL is the same key name and shape
# Yundera/template-root uses — see doc/alignment-with-template-root.md.
#
# Windows/WSL (--windows) installs are Linux-self-check-incompatible (cron,
# logrotate, apt) and stay on a direct one-shot path: compose up, no auto-update.

# The whole script is one brace group, closed on its last line, so bash parses all of
# it before running any of it. Under `curl ... | bash`, stdin IS the script, and bash
# otherwise reads it a line at a time as it goes: any child that reads stdin (one
# does, inside the self-check) swallowed everything after it — the claim and the
# summary — and bash, at EOF, exited 0. The box was left unclaimed with no word said.
{

APP_DIR="/DATA/AppData/mesh"   # everything: compose, .env, template/, scripts/, data/

# Defaults
PROVIDER_STR=""
DOMAIN=""
EMAIL_ARG=""
PUBLIC_IP=""
DATA_ROOT="/DATA"
DATA_ROOT_ARG=""   # set only when --data-root was passed, so the value already in
                   # .env survives an argument-less update
LOCAL_COMPOSE=""
WINDOWS_MODE=false
CHANNEL="stable"   # convenience: resolved to a branch URL unless --update-url is given
CHANNEL_ARG=""     # set only when --channel was actually passed. Without this
                   # sentinel a no-argument update could not tell "the user asked
                   # for stable" from "the user asked for nothing" and would
                   # silently drag a --channel main box back to stable.
UPDATE_URL_ARG=""  # explicit full tarball URL; wins over --channel
PUID="1000"
PGID="1000"
# Onboarding. The box seeds its owner account DISABLED, so an install that ends
# without a claim leaves a login nobody can use — see the claim step at the end.
CLAIM_USER=""
CLAIM_PASSWORD=""
CLAIM_GENERATE=false
ASSUME_YES=false
CLEAN_RESTART=false
# First install with an owner key (see "Owner key" below)
BACKEND="${MESH_BACKEND:-https://nsl.sh}"   # the mesh's server (--backend wins); staging: https://inojob.com
BACKEND="${BACKEND%/}"
KEY_NAME=""                # --name: the label wanted (alice for alice.nsl.sh)
KEY_MODE=""                # new | existing (--existing-key); asked when empty

usage() {
  cat <<EOF
Mesh Router Installer

Usage:
  install.sh [--backend <url>] [options]                                # install, at a terminal
  install.sh --provider <provider-string> --domain <domain> --yes      # install, unattended
  install.sh [options]                                                  # update

A first install at a terminal makes your OWNER KEY (24 words to write down; or
takes the one you have) and claims your name with it: there is no account.

Run with no arguments on a server that already has Mesh Router installed to
update it in place: the provider string, domain and update source are read
back from the existing .env, so nothing has to be re-typed. Use this when
MESH_AUTO_UPDATE=false and the nightly self-check is not syncing the template.

First install with an owner key (at a terminal):
  --backend     The mesh's server (default: \$MESH_BACKEND, else https://nsl.sh;
                staging https://inojob.com)
  --name        The name wanted (alice for alice.nsl.sh); asked when missing
  --existing-key
                Use a key you already have (skips the new-or-existing question)

First install without a terminal (the claim was made with the nsl CLI, which
printed both; a re-run reads both from .env):
  --provider    Provider connection string (backend_url,userid,signature)
  --domain      Your domain (e.g. alice.nsl.sh)

At a terminal, every question is asked before anything is changed, then one
confirmation; after that the run needs nobody, survives an SSH disconnect, and
logs to /DATA/AppData/mesh/log/install-<date>.log.

Options:
  --email       Account email exposed to installed apps (default: admin@<domain>)
  --channel     Update branch: stable (default) or main (development branch).
                Resolved to a full URL and persisted as UPDATE_URL in .env.
                Omit it on a re-run to keep the channel the box already has.
  --update-url  Full template tarball URL (.tar.gz), for forks/tags/mirrors.
                Overrides --channel. Persisted as UPDATE_URL.
  --public-ip   Server public IP (auto-detected by self-check if omitted)
  --data-root   Data storage path (default: /DATA)
  --local       Path to a local docker-compose.yml (also pulls scripts/ beside
                it); skips the CDN and disables auto-update — for dev/testing
  --windows     Windows/WSL mode (DATA_ROOT=/c/DATA, user 0:0, no rshared,
                no self-check)

Onboarding (the local login for this box):
  --claim-user  Username for the owner account (lowercase; a-z 0-9 _ -)
  --claim-password
                Password for it (8 characters at least). Omit both and you are
                asked up front, if a terminal is available; a re-run that finds
                the box already claimed asks nothing.
  --generate    Mint a random password and print it once instead of asking
                (also what a blank answer to the password question does).
  --clean-restart
                Take the stack down before the self-check even when the
                identity is unchanged (a domain or provider change always does).
  --yes, -y     Never prompt, not even the confirmation. With no
                credentials given, the box is left
                UNCLAIMED and you claim it later over SSH with
                scripts/tools/authelia-user-manager.sh claim <username>.
  --help        Show this help
EOF
  exit 1
}

# Parse arguments
#
# need_value guards every option that takes one. Without it a trailing
# `--domain` with no argument ran `shift 2` past the end of "$@" and surfaced as
# an unbound-variable trace from somewhere further down, instead of saying which
# flag was incomplete.
need_value() {
  [[ $# -ge 2 ]] || { echo "Error: $1 requires a value"; usage; }
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --provider)  need_value "$@"; PROVIDER_STR="$2"; shift 2 ;;
    --domain)    need_value "$@"; DOMAIN="$2"; shift 2 ;;
    --email)     need_value "$@"; EMAIL_ARG="$2"; shift 2 ;;
    --channel)    need_value "$@"; CHANNEL_ARG="$2"; shift 2 ;;
    --update-url) need_value "$@"; UPDATE_URL_ARG="$2"; shift 2 ;;
    --public-ip) need_value "$@"; PUBLIC_IP="$2"; shift 2 ;;
    --data-root) need_value "$@"; DATA_ROOT_ARG="$2"; shift 2 ;;
    --local)     need_value "$@"; LOCAL_COMPOSE="$2"; shift 2 ;;
    --windows)   WINDOWS_MODE=true; shift ;;
    --claim-user)     need_value "$@"; CLAIM_USER="$2"; shift 2 ;;
    --claim-password) need_value "$@"; CLAIM_PASSWORD="$2"; shift 2 ;;
    --generate)  CLAIM_GENERATE=true; shift ;;
    --clean-restart) CLEAN_RESTART=true; shift ;;
    --yes|-y)    ASSUME_YES=true; shift ;;
    --backend)   need_value "$@"; BACKEND="${2%/}"; shift 2 ;;
    --name)      need_value "$@"; KEY_NAME="$2"; shift 2 ;;
    --existing-key) KEY_MODE=existing; shift ;;
    --help)      usage ;;
    *)           echo "Unknown option: $1"; usage ;;
  esac
done
# The password may also come from the environment (an operator's script can pass it
# so), which keeps it out of the process list; the flag wins.
[[ -n "$CLAIM_PASSWORD" ]] || CLAIM_PASSWORD="${MESH_CLAIM_PASSWORD:-}"
unset MESH_CLAIM_PASSWORD

# Everything below reads and writes under /DATA, and the discovery step needs to
# read a root-owned .env, so the privilege check comes before it.
if [[ $EUID -ne 0 ]]; then
  echo "Error: this installer must run as root." >&2
  echo "Try: curl -fsSL <url> | sudo -E bash -s -- --provider ... --domain ..." >&2
  exit 1
fi

echo "=== Mesh Router Installer ==="
echo ""

# Windows/WSL mode, part 1: the symlink only.
# On Windows/WSL, host paths use /c/DATA but containers see /DATA. We keep APP_DIR
# at /DATA/... so docker compose labels match, and symlink /DATA -> /c/DATA so files
# land on the Windows filesystem. Creating it has to happen BEFORE config discovery
# below, because $APP_DIR/.env is only reachable through it — which is also why
# this half is driven by the FLAG alone: on a first Windows install there is no
# .env to consult yet, and on a re-run the symlink is already there.
if [[ "$WINDOWS_MODE" == true ]]; then
  mkdir -p /c/DATA
  if [[ ! -e /DATA ]]; then
    ln -sf /c/DATA /DATA
    echo "[OK] Symlinked /DATA -> /c/DATA"
  fi
fi

# ---------------------------------------------------------------------------
# Discover an existing installation.
#
# The .env on disk is the record of how this box was installed, and re-reading it
# is what makes `install.sh` with no arguments a working UPDATE. Reading happens
# here, before the legacy .env is MOVED into place further down (that move needs
# APP_DIR to exist and belongs with the rest of the on-disk layout work), so both
# locations are probed. Mirrors the APP_DIR fallback in scripts/library/common.sh.
# ---------------------------------------------------------------------------
LEGACY_APP_DIR="/DATA/AppData/casaos/apps/mesh"
ENV_SRC=""
if [[ -f "$APP_DIR/.env" ]]; then
  ENV_SRC="$APP_DIR/.env"
elif [[ ! -L "$LEGACY_APP_DIR" && -f "$LEGACY_APP_DIR/.env" ]]; then
  ENV_SRC="$LEGACY_APP_DIR/.env"
fi

# Read a key out of the existing .env, if there is one. This is the middle rung
# of the precedence ladder every input follows:
#
#     explicit flag  >  value already in .env  >  interactive prompt  >  default
#
# The practical effect is that a RE-RUN TO UPDATE asks for nothing beyond one
# confirmation: every value is already on disk, so each prompt is skipped for the
# same reason a flag would skip it. There is no separate "am I updating?" branch
# anywhere in this script — only the confirmation below knows the difference.
env_get() {
  local key="$1"
  [[ -n "$ENV_SRC" ]] || { echo ""; return 0; }
  grep -E "^${key}=" "$ENV_SRC" | head -n1 | cut -d= -f2- || true
}

# usage_report_notice <how to turn it off>: say what this box reports, at the end of
# every install. Read from the .env actually written ($ENV_FILE): absent = on.
usage_report_notice() {
  local state backend
  state="$(grep -E '^MESH_USAGE_REPORT=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- || true)"
  backend="${PROVIDER_STR%%,*}"
  if [[ "$state" == off ]]; then
    echo "Usage reporting: off."
  else
    echo "Usage reporting: on. Once a day's list grows, this box sends ${backend:-its backend}"
    echo "the date and the names of the apps opened from outside it (nothing else)."
    echo "Turn it off in Mesh Console (Overview) or with: $1"
  fi
}

ENV_FILE="$APP_DIR/.env"
env_set() {
  # Upsert KEY=VALUE in $ENV_FILE without disturbing other keys (atomic). This
  # is what keeps the auth secrets (and anything ensure-env-valid backfilled)
  # intact when the installer is re-run to update — regenerating them would
  # log everyone out and break the Dex <-> Authelia client.
  local key="$1" value="$2" tmp
  tmp=$(mktemp "$APP_DIR/.env.XXXXXX")
  if [[ -f "$ENV_FILE" ]]; then
    grep -v -E "^${key}=" "$ENV_FILE" > "$tmp" || true
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  chmod 600 "$tmp"
  # Own the .env by PUID:PGID so CasaOS (uid 1000) can read it and group the
  # stack in its dashboard instead of showing it as individual "External Apps".
  chown "${PUID}:${PGID}" "$tmp" 2>/dev/null || true
  mv "$tmp" "$ENV_FILE"
}

# Prompt on the CONTROLLING TERMINAL, not stdin.
#
# The documented install path is `curl -fsSL ... | bash -s -- ...`, where stdin
# is the SCRIPT ITSELF — so `read` without a redirect would eat the script's own
# remaining bytes, and `[ -t 0 ]` is false even when the user is sitting at a
# terminal. Reading from /dev/tty is what makes a prompt work in a pipe at all.
# Same idiom as uninstall.sh's confirmation.
#
# Returns 1 when there is no terminal, so callers can fall back rather than hang.
#
# `-r /dev/tty` is not enough: inside a container or under a systemd unit the
# device node exists and tests readable, but opening it fails with ENXIO. The
# probe below actually opens it, so a non-interactive run falls back silently
# instead of spraying "/dev/tty: No such device or address" for every prompt.
have_tty() {
  [[ "$ASSUME_YES" != true ]] || return 1
  { : < /dev/tty; } 2>/dev/null
}

prompt_line() {
  local prompt="$1" __var="$2" reply=""
  have_tty || return 1
  printf '%s' "$prompt" > /dev/tty
  read -r reply < /dev/tty || return 1
  printf -v "$__var" '%s' "$reply"
}

prompt_secret() {
  local prompt="$1" __var="$2" reply=""
  have_tty || return 1
  # No echo, and restore the terminal even if the read is interrupted. Echo goes off
  # BEFORE the prompt: input typed or pasted right after it (an owner key's words) is
  # never shown.
  stty -echo < /dev/tty 2>/dev/null || true
  printf '%s' "$prompt" > /dev/tty
  read -r reply < /dev/tty || { stty echo < /dev/tty 2>/dev/null || true; return 1; }
  stty echo < /dev/tty 2>/dev/null || true
  printf '\n' > /dev/tty
  printf -v "$__var" '%s' "$reply"
}

# Snapshot what the command line actually supplied, before the ladder fills the
# gaps in. Only an argument-less run is an "update this box"; naming an identity
# is a deliberate change (still confirmed at a terminal, like any run).
PROVIDER_ARG="$PROVIDER_STR"
DOMAIN_ARG="$DOMAIN"

# The identity this box ran with before this run, so the teardown below can tell
# an identity change (which needs it) from a plain update (which does not).
PREV_PROVIDER_STR="$(env_get PROVIDER_STR)"
PREV_DOMAIN="$(env_get DOMAIN)"

# Apply the ladder: explicit flag > value already in .env > default.
[[ -n "$PROVIDER_STR" ]] || PROVIDER_STR="$(env_get PROVIDER_STR)"
[[ -n "$DOMAIN"       ]] || DOMAIN="$(env_get DOMAIN)"
DATA_ROOT="${DATA_ROOT_ARG:-$(env_get DATA_ROOT)}"
[[ -n "$DATA_ROOT" ]] || DATA_ROOT="/DATA"

# Windows/WSL mode, part 2: --windows is STICKY.
# It is recorded in .env, because an argument-less update carries no flags — and a
# Windows box that fell through to the Linux path would run the self-check and try
# to set up cron, logrotate and apt, none of which work there. The flag still wins
# for a first install; after that the box remembers.
if [[ "$WINDOWS_MODE" == true || "$(env_get MESH_WINDOWS_MODE)" == "true" ]]; then
  WINDOWS_MODE=true
  echo "[!!] Windows mode enabled"
  PUID="0"
  PGID="0"
  DATA_ROOT="/c/DATA"   # pinned regardless of what any earlier install recorded
fi

MESH_ROOT="$DATA_ROOT/AppData/mesh"
SCRIPTS_DIR="$MESH_ROOT/scripts"
TEMPLATE_DIR="$MESH_ROOT/template"

# Validate argument *shape* before anything lands in .env.
# These values are written verbatim into .env (PROVIDER_STR=..., DOMAIN=...), which
# is later sourced by bash. An unfilled placeholder like "<SIGNATURE>" — or any
# other shell metacharacter — turns into a redirect/expansion and aborts the
# whole stack with the cryptic "syntax error near unexpected token `newline`"
# instead of telling the user their provider string is wrong. Fail loudly here.
#
# Each validate_* exits through die_bad_arg. The interview below runs them in a
# subshell, `( validate_x "$v" )`, so a bad typed answer prints the same explanation
# and asks again instead of ending the run.
die_bad_arg() {
  # $1 = arg name, $2 = bad value, rest = explanation lines
  local name="$1" value="$2"; shift 2
  # The provider string's third field is a credential, and this output lands in
  # logs (an operator running the installer from its own self-check keeps it).
  # Never print it whole; the rest of the string is what a reader needs.
  local shown="$value" _url="" _uid="" _sig=""
  if [[ "$name" == provider ]]; then
    IFS=',' read -r _url _uid _sig <<<"$value"
    [[ -n "$_sig" ]] && shown="${_url},${_uid},${_sig:0:4}…(hidden)"
  fi
  [[ "$name" == claim-password ]] && shown="(hidden)"
  if [[ -n "${ASKING:-}" ]]; then
    echo "  That ${name/claim-/} is not valid: ${shown}" >&2
  else
    echo "Error: --${name} is invalid." >&2
    echo "       Got: ${shown}" >&2
  fi
  local line
  for line in "$@"; do echo "       ${line}" >&2; done
  # Say where the bad value came from. On an argument-less update it was read
  # back from .env, and telling the user to fix "--provider" sends them looking
  # for a flag they never typed.
  local from_env=""
  case "$name" in
    provider) [[ -z "${PROVIDER_ARG:-}" ]] && from_env="$ENV_SRC" ;;
    domain)   [[ -z "${DOMAIN_ARG:-}"   ]] && from_env="$ENV_SRC" ;;
  esac
  if [[ -n "$from_env" ]]; then
    echo "       Source: ${from_env} — this run read it back from that file rather" >&2
    echo "               than from a flag. Fix it there, or pass --${name} once." >&2
  fi
  if [[ "$value" == *'<'* || "$value" == *'>'* ]]; then
    echo "       Hint: '<' or '>' means you pasted a literal placeholder (e.g." >&2
    echo "             \"<SIGNATURE>\") instead of the generated value. Make sure" >&2
    echo "             your key/signature was actually generated before installing." >&2
  fi
  exit 1
}

# PROVIDER_STR must be exactly: backend_url,userid,signature
# Allowlist the characters real values use (URL + base58/base64/hex, and `@`,
# which operator-issued user ids carry — a Yundera PCS's is `<uid>@yundera.com`);
# anything else (angle brackets, spaces, quotes, $, backticks, ...) is rejected.
validate_provider() {
  local v="$1" _f
  if [[ ! "$v" =~ ^[A-Za-z0-9._:/,+=@-]+$ ]]; then
    die_bad_arg provider "$v" \
      "Expected: backend_url,userid,signature" \
      "It contains characters that aren't valid in a provider string."
  fi
  local -a parts
  IFS=',' read -r -a parts <<<"$v"
  if [[ "${#parts[@]}" -ne 3 ]]; then
    die_bad_arg provider "$v" \
      "Expected 3 comma-separated fields (backend_url,userid,signature)," \
      "got ${#parts[@]}."
  fi
  if [[ -z "${parts[0]}" || -z "${parts[1]}" || -z "${parts[2]}" ]]; then
    die_bad_arg provider "$v" \
      "One of backend_url,userid,signature is empty."
  fi
  if [[ ! "${parts[0]}" =~ ^https?://[A-Za-z0-9.-]+ ]]; then
    die_bad_arg provider "$v" \
      "The backend URL (first field) must start with http:// or https://." \
      "Got URL: ${parts[0]}"
  fi
  # Catch placeholder words pasted without angle brackets (SIGNATURE, USERID, ...).
  for _f in "${parts[@]}"; do
    case "$(printf '%s' "$_f" | tr '[:upper:]' '[:lower:]')" in
      signature|userid|user-id|user_id|your-signature|your-userid|changeme|placeholder|todo|xxx)
        die_bad_arg provider "$v" \
          "Still contains a placeholder field ('${_f}')." \
          "Generate your real userid/signature before installing." ;;
    esac
  done
}

# DOMAIN must be a plain hostname (no scheme, no path, no metacharacters).
validate_domain() {
  if [[ ! "$1" =~ ^[A-Za-z0-9.-]+$ || "$1" != *.* ]]; then
    die_bad_arg domain "$1" \
      "Expected a hostname like alice.nsl.sh (letters, digits, dots, hyphens)."
  fi
}

# EMAIL lands in .env too — keep it free of shell metacharacters.
validate_email() {
  if [[ ! "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]+$ ]]; then
    die_bad_arg email "$1" "Expected an address like you@example.com."
  fi
}

# The owner's login. Same rules as validate_username in
# scripts/tools/authelia-user-manager.sh, which applies them again at claim time;
# checked here too so a bad name is refused before the run, not after it.
validate_claim_user() {
  if [[ ${#1} -gt 32 || ! "$1" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    die_bad_arg claim-user "$1" \
      "Allowed: a lowercase letter or '_', then lowercase letters, digits, '-' or '_'" \
      "(32 characters at most)."
  fi
}

# Same minimum as `authelia-user-manager.sh claim`.
validate_claim_password() {
  if [[ ${#1} -lt 8 ]]; then
    die_bad_arg claim-password "$1" "It must be at least 8 characters."
  fi
}

# ask_valid <var> <prompt> <validator> [default]: prompt until the answer passes
# <validator> (blank takes the default). Returns 1 when there is no terminal, or
# it closed (Ctrl-D), leaving <var> untouched.
ask_valid() {
  local __var="$1" prompt="$2" check="$3" def="${4:-}" v
  while :; do
    v=""
    prompt_line "$prompt" v || return 1
    [[ -n "$v" ]] || v="$def"
    [[ -n "$v" ]] || continue
    if ( ASKING=1; "$check" "$v" ) 2>/dev/tty; then
      printf -v "$__var" '%s' "$v"
      return 0
    fi
  done
}

# ask_yes_no <var> <prompt> <default y|n>: sets <var> to "y" or "n".
ask_yes_no() {
  local __var="$1" prompt="$2" def="$3" v
  while :; do
    v=""
    prompt_line "$prompt" v || return 1
    case "${v:-$def}" in
      y|Y|yes|Yes|YES) printf -v "$__var" y; return 0 ;;
      n|N|no|No|NO)    printf -v "$__var" n; return 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Owner key: a first install at a terminal with no --provider.
#
# There is no account. The owner key proves the domain is yours: a new one is made
# here, in a throwaway container (the nsl CLI image), and shown once as 24 words and a
# QR code; an existing one is typed in (its words, or the dashboard-era key). Either
# way it stays in this shell's memory only: never written to disk, never sent. After
# the confirmation the name is claimed with a signature from it (POST /owner/v1/claim),
# the claim returns the box's PROVIDER_STR, and the key is forgotten. With an existing
# key that already owns the name (reinstall, new machine) nothing is claimed: the key
# signs a PROVIDER_STR for it, checked by the server (/verify) before going on.
#
# Questions first like the rest of this installer: key and name here, the login and
# email in the interview below, a new key's words last (the screen is cleared after
# them), then the summary and the one confirmation. Nothing is claimed before it.
# ---------------------------------------------------------------------------
NSL_CLI_IMAGE="${NSL_CLI_IMAGE:-ghcr.io/nsl-sh/nsl-cli:2.1.1}"
KEY_FLOW=false
KEY_REUSE=false
KEY_WORDS=""
KEY_SERVER_DOMAIN=""

key_die() { echo "Error: $*" >&2; exit 1; }
json_field() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"; }
nsl_cli() { docker run --rm -i "$NSL_CLI_IMAGE" "$@"; }

# The backend's zone, Docker (the key tool runs in a container) and the key tool.
# Docker is installed here when missing (the self-check would install it later anyway).
key_prepare() {
  [[ "$BACKEND" =~ ^https?://[A-Za-z0-9.:-]+$ ]] || key_die "--backend must look like https://nsl.sh"
  KEY_SERVER_DOMAIN="$(curl -fsS --max-time 15 "$BACKEND/router/api/version" 2>/dev/null | json_field serverDomain || true)"
  [[ -n "$KEY_SERVER_DOMAIN" ]] || key_die "cannot reach $BACKEND/router/api/version (is --backend right?)"
  if ! command -v docker >/dev/null 2>&1; then
    echo "[..] Installing Docker first: your owner key is made with it (a minute or two)..."
    local get_docker; get_docker="$(mktemp)"
    curl -fsSL --max-time 120 https://get.docker.com -o "$get_docker" || key_die "cannot download the Docker installer"
    sh "$get_docker" >/dev/null 2>&1 || sh "$get_docker" || key_die "Docker could not be installed"
    rm -f "$get_docker"
    echo "[OK] Docker installed"
  fi
  docker info >/dev/null 2>&1 || key_die "Docker is installed but not running."
  echo "[..] Getting the key tool..."
  docker pull -q "$NSL_CLI_IMAGE" >/dev/null || key_die "cannot pull $NSL_CLI_IMAGE"
}

# New or existing key, then the name (with a live availability check). Sets KEY_MODE,
# KEY_WORDS (existing key), KEY_NAME, DOMAIN, and KEY_REUSE + PROVIDER_STR when the key
# already owns the name.
key_interview() {
  local choice="" key_id="" key_domain="" avail="" owner="" str="" sig=""
  echo "No existing installation found: this is a first install on ${KEY_SERVER_DOMAIN}."
  echo ""
  if [[ -z "$KEY_MODE" ]]; then
    echo "Your OWNER KEY proves the domain is yours: there is no account."
    echo "  1) make a new key (first box)"
    echo "  2) I already have one (its 24 words, or the key from the nsl.sh dashboard)"
    while :; do
      choice=""
      prompt_line "Choice [1]: " choice || exit 1
      case "${choice:-1}" in 1) KEY_MODE=new; break ;; 2) KEY_MODE=existing; break ;; esac
    done
  fi
  if [[ "$KEY_MODE" == existing ]]; then
    while :; do
      KEY_WORDS=""
      prompt_secret "Your key (hidden; type or paste it, then Enter): " KEY_WORDS || exit 1
      # words: any case and spacing; a dashboard-era key is one base36 word, case kept
      KEY_WORDS="$(printf '%s' "$KEY_WORDS" | tr -s ' \t' '  ' | sed 's/^ //; s/ $//')"
      [[ "$KEY_WORDS" == *' '* ]] && KEY_WORDS="$(printf '%s' "$KEY_WORDS" | tr 'A-Z' 'a-z')"
      key_id="$(printf '%s' "$KEY_WORDS" | nsl_cli recover --json 2>/dev/null | json_field userid || true)"
      [[ -n "$key_id" ]] && break
      echo "  That is not a valid key (24 words from the nsl list, or a dashboard key). Again."
    done
    # a key that claimed its name with this installer: suggest that name
    key_domain="$(curl -sS --max-time 15 "$BACKEND/router/api/domain/$key_id" 2>/dev/null | json_field domainName || true)"
    echo "  Key accepted.$([[ -n "$key_domain" ]] && printf ' It owns %s.%s.' "$key_domain" "$KEY_SERVER_DOMAIN")"
    [[ -z "$KEY_NAME" && -n "$key_domain" ]] && KEY_NAME="$key_domain"
  fi
  echo ""

  while :; do
    [[ -n "$KEY_NAME" ]] || prompt_line "Name for this box (you get <name>.${KEY_SERVER_DOMAIN}): " KEY_NAME || exit 1
    KEY_NAME="$(printf '%s' "$KEY_NAME" | tr 'A-Z' 'a-z')"
    if [[ ! "$KEY_NAME" =~ ^[a-z0-9]{1,63}$ ]]; then
      echo "  Lowercase letters and digits only (63 at most)."; KEY_NAME=""; continue
    fi
    avail="$(curl -sS --max-time 15 "$BACKEND/router/api/available/$KEY_NAME" 2>/dev/null || true)"
    if [[ "$avail" == *'"available":true'* ]]; then
      if [[ -n "$key_domain" ]]; then
        echo "  This key already owns ${key_domain}.${KEY_SERVER_DOMAIN} (one name per key): use that name, or a new key."
        KEY_NAME=""; continue
      fi
      break
    fi
    # taken: with an existing key it may be the key's own (reinstall, new machine)
    if [[ "$KEY_MODE" == existing ]]; then
      owner="$(curl -sS --max-time 15 "$BACKEND/router/api/resolve/v2/$KEY_NAME" 2>/dev/null | json_field userId || true)"
      if [[ -n "$owner" ]]; then
        str="$(printf '%s' "$KEY_WORDS" | nsl_cli provider-str --backend "$BACKEND" --userid "$owner" 2>/dev/null || true)"
        sig="${str##*,}"
        if [[ -n "$sig" && "$(curl -sS --max-time 15 "$BACKEND/router/api/verify/$owner/$sig" 2>/dev/null || true)" == *"\"domainName\":\"$KEY_NAME\""* ]]; then
          KEY_REUSE=true
          PROVIDER_STR="$str"
          echo "  ${KEY_NAME}.${KEY_SERVER_DOMAIN} is yours: this box takes it over (nothing new is claimed)."
          break
        fi
      fi
    fi
    echo "  ${KEY_NAME}.${KEY_SERVER_DOMAIN} is not available$([[ "$avail" == *message* ]] && printf ': %s' "$(printf '%s' "$avail" | json_field message | sed 's/\.$//')")."
    KEY_NAME=""
  done
  DOMAIN="${KEY_NAME}.${KEY_SERVER_DOMAIN}"
  echo ""
}

# A new key: made now, its words and QR code shown once, the screen cleared after.
key_new_words() {
  # shellcheck disable=SC2034  # ok only waits for Enter
  local keyjson="" ok=""
  local -a w=()
  echo ""
  echo "Now your new OWNER KEY. Have a pen ready (or your phone, for the QR code)."
  keyjson="$(docker run --rm "$NSL_CLI_IMAGE" keygen --json 2>/dev/tty < /dev/null)" || key_die "key generation failed"
  KEY_WORDS="$(printf '%s' "$keyjson" | sed -n 's/.*"words":"\([a-z ]*\)".*/\1/p')"
  read -r -a w <<<"$KEY_WORDS"
  [[ ${#w[@]} -eq 24 ]] || key_die "key generation returned no words"
  # no retype check: the words are on screen anyway, so it would only test copying
  prompt_line "Written them down (or scanned the QR code)? Press Enter to go on; the screen is cleared. " ok || exit 1
  printf '\033[2J\033[H' > /dev/tty
}

# After the confirmation: claim the name (unless the key already owns it) and keep
# only the PROVIDER_STR the claim returns. The key is forgotten here.
key_claim() {
  local claim=""
  if [[ "$KEY_REUSE" != true ]]; then
    echo "[..] Claiming ${DOMAIN}..."
    claim="$(printf '%s' "$KEY_WORDS" | nsl_cli claim "$KEY_NAME" --backend "$BACKEND" --json)" \
      || key_die "claiming ${DOMAIN} failed (see above). Nothing was installed; your key is still valid, run this again."
    PROVIDER_STR="$(printf '%s' "$claim" | json_field providerStr)"
    [[ -n "$PROVIDER_STR" ]] || key_die "the claim returned no provider string"
  fi
  KEY_WORDS=""
  echo "[OK] ${DOMAIN} is yours."
}

if [[ -z "$ENV_SRC" && -z "$PROVIDER_STR" && "$WINDOWS_MODE" != true ]] && have_tty; then
  KEY_FLOW=true
  if [[ -n "$DOMAIN" && -z "$KEY_NAME" ]]; then
    KEY_NAME="${DOMAIN%%.*}"   # --domain alice.nsl.sh: the name wanted
  fi
  key_prepare
  key_interview
fi

# Validate that we ended up with an identity, from either source (a new claim makes
# its PROVIDER_STR after the confirmation).
if [[ "$KEY_FLOW" == true && -n "$DOMAIN" ]]; then
  :
elif [[ -z "$PROVIDER_STR" || -z "$DOMAIN" ]]; then
  if [[ -n "$ENV_SRC" ]]; then
    _missing=""
    [[ -z "$PROVIDER_STR" ]] && _missing="PROVIDER_STR"
    [[ -z "$DOMAIN" ]] && _missing="${_missing:+$_missing and }DOMAIN"
    echo "Error: $ENV_SRC exists but has no $_missing." >&2
    echo "       An update reads the identity back from that file; since it is not" >&2
    echo "       there, pass the missing value(s) explicitly this once." >&2
  else
    echo "Error: no existing installation found at $APP_DIR." >&2
    echo "       A first install needs a terminal (to make or enter your owner key)," >&2
    echo "       or --provider and --domain (from 'nsl claim', see the top of this" >&2
    echo "       script). Only a re-run over an existing install reads them from disk." >&2
  fi
  echo "" >&2
  usage
fi

[[ -z "$PROVIDER_STR" && "$KEY_FLOW" == true ]] || validate_provider "$PROVIDER_STR"
validate_domain "$DOMAIN"
[[ -z "$EMAIL_ARG" ]] || validate_email "$EMAIL_ARG"
[[ -z "$CLAIM_USER" ]] || validate_claim_user "$CLAIM_USER"
[[ -z "$CLAIM_PASSWORD" ]] || validate_claim_password "$CLAIM_PASSWORD"

# CHANNEL is persisted to .env and interpolated into a GitHub branch URL, so
# restrict it to a plain git ref name (letters, digits, ., _, /, -).
[[ -n "$CHANNEL_ARG" ]] && CHANNEL="$CHANNEL_ARG"
if [[ ! "$CHANNEL" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  die_bad_arg channel "$CHANNEL" \
    "Expected a branch name like stable or main."
fi

# Resolve the template tarball source.
#
#   --update-url > --channel (only when actually passed) > UPDATE_URL /
#   MESH_TEMPLATE_URL from the ENVIRONMENT > UPDATE_URL / MESH_TEMPLATE_URL from
#   the box's .env > the default channel
#
# The .env rung is what keeps an argument-less update on the source this box was
# installed from. Without it a re-run fell through to the ${CHANNEL} default and
# silently dragged a `--channel main` box back to stable — and then persisted
# that downgrade, because the resolved value is written to .env below.
#
# Environment variables still outrank the file: `UPDATE_URL=file:///... bash
# install.sh` is the documented way to test a local template tree on a real box,
# and that has to win over whatever the box already recorded. This is the one
# deliberate divergence from common.sh's mesh_template_url(), which sees .env
# already sourced into its environment and so cannot tell the two rungs apart.
#
# A channel name expands against MESH_REPO_URL (environment > .env > the default
# repo), the same key scripts/library/common.sh reads.
MESH_REPO_URL="${MESH_REPO_URL:-$(env_get MESH_REPO_URL)}"
MESH_REPO_URL="${MESH_REPO_URL:-https://github.com/nsl-sh/mesh-router-template-root}"
MESH_REPO_URL="${MESH_REPO_URL%/}"
MESH_REPO_URL="${MESH_REPO_URL%.git}"
if [[ ! "$MESH_REPO_URL" =~ ^https://[A-Za-z0-9._/-]+$ ]]; then
  echo "Error: MESH_REPO_URL is invalid (environment or ${ENV_SRC:-.env})." >&2
  echo "       Got: $MESH_REPO_URL" >&2
  echo "       Expected a repo URL like https://github.com/<owner>/mesh-router-template-root." >&2
  exit 1
fi
TARBALL_URL="$UPDATE_URL_ARG"
[[ -z "$TARBALL_URL" && -n "$CHANNEL_ARG" ]] && TARBALL_URL="$MESH_REPO_URL/archive/refs/heads/${CHANNEL_ARG}.tar.gz"
[[ -z "$TARBALL_URL" ]] && TARBALL_URL="${UPDATE_URL:-}"
[[ -z "$TARBALL_URL" ]] && TARBALL_URL="${MESH_TEMPLATE_URL:-}"
[[ -z "$TARBALL_URL" ]] && TARBALL_URL="$(env_get UPDATE_URL)"
[[ -z "$TARBALL_URL" ]] && TARBALL_URL="$(env_get MESH_TEMPLATE_URL)"
[[ -z "$TARBALL_URL" ]] && TARBALL_URL="$MESH_REPO_URL/archive/refs/heads/${CHANNEL}.tar.gz"

if [[ "$TARBALL_URL" == *.zip ]]; then
  die_bad_arg update-url "$TARBALL_URL" \
    "This template is distributed as .tar.gz and extracts with tar. Use the .tar.gz form."
fi

# ---------------------------------------------------------------------------
# Ask everything first, then run without asking anything.
#
# Every question this run has is asked HERE, before anything is touched: the
# owner's login, the account email, usage reporting. Then one summary and one
# confirmation, and from there the run is hands-off — the self-check takes minutes
# (Docker, image pulls) and the certificate wait up to 20 more, and a prompt that
# only appeared at the end of that used to keep the box waiting for whoever had
# walked away.
#
# Asking is not the same as applying: the claim itself still has to come after the
# self-check (ensure-authelia.sh, inside it, creates the account the claim enables).
# The answers wait in this shell's memory until then. The password is never
# written to disk nor exported, so neither the self-check nor anything it starts
# sees it; it reaches the claim over stdin and is unset right after.
#
# The confirmation is deliberately NOT a two-way "reuse this / start fresh" choice:
# starting fresh would mean discarding, on a box that predates auth/.stack.env,
# AUTHELIA_DEX_SECRET and DEX_SESSION_KEY — breaking every login — which is not
# something anyone should reach by picking the second menu item. Changing the
# identity is `--domain` / `--provider`; starting over is uninstall.sh first.
#
# Without a terminal (--yes, a pipe from an operator's own self-check) none of
# this asks anything: flags and .env decide, as before, and a box given no
# credentials is left unclaimed.
# ---------------------------------------------------------------------------

# The third field of the provider string is a credential. Never print it.
redact_provider() {
  local url="" uid="" sig=""
  IFS=',' read -r url uid sig <<<"$1"
  if [[ -n "$sig" ]]; then
    printf '%s,%s,%s…(hidden)' "$url" "$uid" "${sig:0:4}"
  else
    printf '%s' "$1"
  fi
}

USER_MGR="$SCRIPTS_DIR/tools/authelia-user-manager.sh"

# Is the owner account already claimed? Answered from disk before the run, so the
# interview can skip the login questions. `claim` records LOCAL_ADMIN_USER; the
# list covers a box claimed before that key existed. A fresh box has neither, and
# reads as unclaimed. The claim step re-checks after the self-check either way.
box_claimed() {
  [[ -n "$(env_get LOCAL_ADMIN_USER)" ]] && return 0
  [[ -x "$USER_MGR" ]] && "$USER_MGR" list 2>/dev/null | grep -q '"disabled":false'
}

IS_UPDATE=false   # an argument-less re-run over an existing install
[[ -n "$ENV_SRC" && -z "$PROVIDER_ARG" && -z "$DOMAIN_ARG" ]] && IS_UPDATE=true

if [[ "$IS_UPDATE" == true ]]; then
  # A box whose updates are managed by an operator (MESH_UPDATES_MANAGED_BY):
  # the operator pins UPDATE_URL and moves it itself, so a manual update here would
  # be undone at its next run — or, if it changed the source, fight it. The
  # operator's own runs pass --provider/--domain and do not come through here.
  _managed="$(env_get MESH_UPDATES_MANAGED_BY)"
  if [[ -n "$_managed" ]]; then
    echo "Updates on this box are managed by ${_managed}; nothing was changed." >&2
    echo "To run its repairs now: sudo bash ${SCRIPTS_DIR}/self-check.sh" >&2
    exit 1
  fi
  unset _managed
fi

INTERACTIVE=false
have_tty && INTERACTIVE=true

# The Windows path claims nothing (it runs no self-check), so it has no login to ask
# about either.
NEED_CLAIM=false
if [[ "$WINDOWS_MODE" != true ]] && ! box_claimed; then
  NEED_CLAIM=true
fi
USAGE_REPORT_CHOICE=""   # on|off, set only when asked this run

# The account email. When the provider's backend has one on file, the self-check
# (ensure-email-synced.sh) writes it into .env on every run, over whatever was there
# — so an email typed here would be replaced a minute later. Look it up now, with the
# same signed call, so the interview does not ask a question that has no effect and
# the summary can say where the address comes from. Best effort: no answer (backend
# down, nothing on file, EMAIL_SYNC off) leaves the question as it was.
ACCOUNT_EMAIL=""
account_email_lookup() {
  case "$(env_get EMAIL_SYNC)" in false|0|off|no|disabled) return 0 ;; esac
  local url="" uid="" sig="" r="" e=""
  IFS=',' read -r url uid sig <<<"$PROVIDER_STR"
  [[ -n "$url" && -n "$uid" && -n "$sig" ]] || return 0
  r=$(curl -fsS --max-time 10 "${url%/}/router/api/user/email/${uid}/${sig}" 2>/dev/null) || return 0
  e=$(printf '%s' "$r" | sed -n 's/.*"email"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [[ "$e" == *@*.* ]] && ( validate_email "$e" ) >/dev/null 2>&1; then
    ACCOUNT_EMAIL="$e"
  fi
  return 0
}
[[ "$WINDOWS_MODE" == true ]] || account_email_lookup

if [[ "$INTERACTIVE" == true && "$WINDOWS_MODE" != true ]]; then
  _asked=false
  _intro() {
    [[ "$_asked" == true ]] && return 0
    _asked=true
    echo "A few questions first. After that the $([[ "$IS_UPDATE" == true ]] && echo update || echo install) runs on its own:"
    echo "nothing else will be asked, and you can walk away."
    echo ""
  }

  if [[ "$NEED_CLAIM" == true ]]; then
    # Username: flag > prompt (default admin)
    if [[ -z "$CLAIM_USER" ]]; then
      _intro
      ask_valid CLAIM_USER "Username for this server's login [admin]: " validate_claim_user admin || true
    fi
    # Password: flag > --generate > prompt twice (blank = generate)
    if [[ -n "$CLAIM_USER" && -z "$CLAIM_PASSWORD" && "$CLAIM_GENERATE" != true ]]; then
      _intro
      while :; do
        _p1=""; _p2=""
        prompt_secret "Password (at least 8 characters; leave blank to generate one): " _p1 || break
        if [[ -z "$_p1" ]]; then
          CLAIM_GENERATE=true
          break
        fi
        ( ASKING=1; validate_claim_password "$_p1" ) 2>/dev/tty || continue
        prompt_secret "Repeat it: " _p2 || break
        if [[ "$_p1" == "$_p2" ]]; then
          CLAIM_PASSWORD="$_p1"
          break
        fi
        echo "The two passwords did not match. Try again." > /dev/tty
      done
      unset _p1 _p2
    fi
  fi

  # Email: the account's (it wins anyway) > flag > value already in .env > prompt
  # (default admin@<domain>, which is also what ensure-env-valid backfills, so
  # accepting it writes nothing).
  if [[ -z "$ACCOUNT_EMAIL" && -z "$EMAIL_ARG" && -z "$(env_get EMAIL)" ]]; then
    _intro
    _email=""
    ask_valid _email "Your email, given to the apps you install [admin@${DOMAIN}]: " validate_email "admin@${DOMAIN}" || true
    [[ -z "$_email" || "$_email" == "admin@${DOMAIN}" ]] || EMAIL_ARG="$_email"
    unset _email
  fi

  # Usage reporting: asked on a first install only. An existing box keeps what it
  # has (absent = on); Mesh Console and set-usage-report.sh change it later.
  if [[ -z "$ENV_SRC" && -z "$(env_get MESH_USAGE_REPORT)" ]]; then
    _intro
    _to="${PROVIDER_STR%%,*}"; [[ -n "$_to" ]] || _to="$BACKEND/router/api"
    echo "Usage reporting: once a day's list grows, this server sends ${_to}"
    unset _to
    echo "the date and the names of the apps opened from outside it (nothing else)."
    _u=""
    if ask_yes_no _u "Turn usage reporting on? [Y/n] " y; then
      [[ "$_u" == y ]] && USAGE_REPORT_CHOICE=on || USAGE_REPORT_CHOICE=off
    fi
    unset _u
  fi
  [[ "$_asked" == true ]] && echo ""
  unset -f _intro
  unset _asked
fi
# Non-interactive with credentials but no name: the seed's own default.
if [[ "$NEED_CLAIM" == true && -z "$CLAIM_USER" ]] \
   && [[ -n "$CLAIM_PASSWORD" || "$CLAIM_GENERATE" == true ]]; then
  CLAIM_USER="admin"
fi

# A new owner key: its words last, just before the summary (the screen is cleared after)
[[ "$KEY_FLOW" == true && "$KEY_MODE" == new ]] && key_new_words

# ---- Summary ----------------------------------------------------------------
_was() { [[ -n "$1" && "$1" != "$2" ]] && printf '  (was %s)' "$3"; }
if [[ "$IS_UPDATE" == true ]]; then
  echo "Found an existing installation at $(dirname "$ENV_SRC")"
elif [[ -n "$ENV_SRC" ]]; then
  echo "Reinstalling over the existing installation at $(dirname "$ENV_SRC")"
else
  echo "Ready to install"
fi
_auto="$(env_get MESH_AUTO_UPDATE)"; [[ -n "$_auto" ]] || _auto="true"
_email="${EMAIL_ARG:-$(env_get EMAIL)}"
echo ""
echo "  Domain:       ${DOMAIN}$(_was "$PREV_DOMAIN" "$DOMAIN" "$PREV_DOMAIN")"
if [[ "$KEY_FLOW" == true && "$KEY_REUSE" == true ]]; then
  echo "  Owner key:    existing; it already owns ${DOMAIN}, nothing is claimed"
  [[ "$(curl -sS --max-time 15 "$BACKEND/router/api/resolve/v2/$KEY_NAME" 2>/dev/null || true)" == *'"source"'* ]] \
    && echo "                ⚠ it is online now: stop the other box first, or both answer for it"
elif [[ "$KEY_FLOW" == true ]]; then
  echo "  Owner key:    ${KEY_MODE}; ${DOMAIN} is claimed with it on ${BACKEND} after you confirm"
else
  echo "  Provider:     $(redact_provider "$PROVIDER_STR")$(_was "$PREV_PROVIDER_STR" "$PROVIDER_STR" "$(redact_provider "$PREV_PROVIDER_STR")")"
fi
if [[ -n "$ACCOUNT_EMAIL" ]]; then
  echo "  Email:        ${ACCOUNT_EMAIL} (from your account at ${PROVIDER_STR%%,*})"
  if [[ -n "$EMAIL_ARG" && "$EMAIL_ARG" != "$ACCOUNT_EMAIL" ]]; then
    echo "                --email ${EMAIL_ARG} is replaced by it at every self-check;"
    echo "                set EMAIL_SYNC=false in .env to keep your own"
  fi
else
  echo "  Email:        ${_email:-admin@${DOMAIN} (default)}"
fi
echo "  Data root:    ${DATA_ROOT}"
echo "  Update from:  ${TARBALL_URL}"
[[ -n "$ENV_SRC" ]] && echo "  Auto-update:  $([[ "$_auto" == "false" ]] && echo "disabled" || echo "enabled")"
if [[ "$WINDOWS_MODE" == true ]]; then
  :
elif [[ "$NEED_CLAIM" != true ]]; then
  _login="$(env_get LOCAL_ADMIN_USER)"
  echo "  Login:        already claimed${_login:+ (${_login})}"
elif [[ -n "$CLAIM_PASSWORD" ]]; then
  echo "  Login:        ${CLAIM_USER}, with the password you chose"
elif [[ "$CLAIM_GENERATE" == true ]]; then
  echo "  Login:        ${CLAIM_USER}, with a generated password shown once at the end"
else
  echo "  Login:        NOT CLAIMED — no password given; claim it later over SSH"
fi
if [[ -n "$USAGE_REPORT_CHOICE" ]]; then
  echo "  Usage report: ${USAGE_REPORT_CHOICE}"
elif [[ -n "$ENV_SRC" ]]; then
  echo "  Usage report: $([[ "$(env_get MESH_USAGE_REPORT)" == off ]] && echo off || echo on)"
fi
echo ""
unset -f _was
unset _auto _email _login

if [[ "$INTERACTIVE" == true ]]; then
  _reply=""
  ask_yes_no _reply "$([[ "$IS_UPDATE" == true ]] && echo "Update this installation?" || echo "Proceed?") [Y/n] " y || _reply=n
  if [[ "$_reply" != y ]]; then
    echo ""
    echo "Aborted. Nothing was changed$([[ "$KEY_FLOW" == true ]] && echo ", nothing was claimed")."
    if [[ -n "$ENV_SRC" ]]; then
      echo ""
      echo "  To change the domain or provider, re-run with --domain / --provider."
      echo "  To start over from scratch (this DELETES .env and every platform"
      echo "  secret in it, so installed apps lose their credentials):"
      echo "      sudo bash ${TEMPLATE_DIR}/uninstall.sh"
    fi
    exit 0
  fi
  unset _reply

  # The owner key's claim, first thing after the confirmation: if it fails nothing
  # has been installed yet. Sets PROVIDER_STR; the key is forgotten.
  if [[ "$KEY_FLOW" == true ]]; then
    trap '' HUP
    key_claim
    validate_provider "$PROVIDER_STR"
  fi

  # Hands-off from here. A remote run must survive its SSH session: ignore SIGHUP
  # (children inherit the ignore, so the self-check and docker do too), stop
  # reading the terminal, and copy everything to a log that can be followed from a
  # new session. tee warns and carries on when the terminal goes away, so the log
  # keeps filling. Nothing secret is printed past this point: the generated
  # password, if any, goes to the terminal alone (see the summary at the end).
  mkdir -p "$MESH_ROOT/log"
  INSTALL_LOG="$MESH_ROOT/log/install-$(date +%Y%m%d-%H%M%S).log"
  ( umask 077; : > "$INSTALL_LOG" )
  trap '' HUP
  exec < /dev/null
  exec > >(tee -a "$INSTALL_LOG" --output-error=warn 2>/dev/null) 2>&1
  TEE_PID=$!
  # Let tee drain before the shell prompt comes back, on every exit path.
  trap 'exec >&- 2>&-; wait "$TEE_PID" 2>/dev/null || true' EXIT
  echo "[OK] Nothing else will be asked. If you get disconnected, the run carries on;"
  echo "     follow it with: sudo tail -f ${INSTALL_LOG}"
  echo ""
fi
[[ "$IS_UPDATE" == true ]] && echo "[..] Updating existing installation..."

# 2. Create directories
# APP_DIR now holds everything for this stack; the rest of the tree
# (data, template, scripts, log) lives under ${DATA_ROOT}/AppData/mesh.
echo "[..] Creating directories..."
mkdir -p "$APP_DIR" "$DATA_ROOT" \
  "$MESH_ROOT/data/certs" \
  "$MESH_ROOT/data/ca" \
  "$MESH_ROOT/data/caddy/data" \
  "$MESH_ROOT/data/caddy/config" \
  "$MESH_ROOT/data/caddy/log" \
  "$MESH_ROOT/log" \
  "$SCRIPTS_DIR" "$TEMPLATE_DIR"
echo "[OK] Layout under $MESH_ROOT"

# Auto-update toggle (nightly self-check re-syncs compose + scripts from main).
# Preserve a user's opt-out across reruns; default off for --local dev installs
# so the sync doesn't clobber local files with the published template.
MESH_AUTO_UPDATE="$(env_get MESH_AUTO_UPDATE)"
if [[ -z "$MESH_AUTO_UPDATE" ]]; then
  if [[ -n "$LOCAL_COMPOSE" ]]; then
    MESH_AUTO_UPDATE="false"
  else
    MESH_AUTO_UPDATE="true"
  fi
fi

# mirror_scripts <src> <dst> - copy <src>/ over <dst>/, then remove from <dst> what
# <src> does not have: scripts/ is an exact mirror of the template's, as
# ensure-template-sync.sh keeps it every night. rsync is not a dependency, hence find.
mirror_scripts() {
  local src="$1" dst="$2" f rel
  mkdir -p "$dst"
  cp -a "$src/." "$dst/"
  while IFS= read -r -d '' f; do
    rel="${f#"$dst/"}"
    [[ -e "$src/$rel" ]] || rm -f "$f"
  done < <(find "$dst" \( -type f -o -type l \) -print0)
  find "$dst" -mindepth 1 -type d -empty -delete 2>/dev/null || true
}

# Fetch the repo tarball and lay down template/, scripts/, and compose.
download_template() {
  local tmp; tmp=$(mktemp -d)
  # 5 tries with backoff, each failure said out loud (same wording as retry_net in
  # scripts/library/log.sh, which this standalone script cannot source yet).
  local attempt=1 backoff=5
  until curl -fsSL --max-time 120 "$TARBALL_URL" -o "$tmp/template.tar.gz"; do
    if [[ "$attempt" -ge 5 ]]; then
      echo "Error: template download failed after $attempt attempts ($TARBALL_URL)" >&2
      rm -rf "$tmp"
      exit 1
    fi
    echo "WARN: retry: template download failed (attempt $attempt/5), retrying in ${backoff}s" >&2
    sleep "$backoff"; backoff=$((backoff * 2)); attempt=$((attempt + 1))
  done
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/template.tar.gz" -C "$tmp/extract"
  local src; src=$(find "$tmp/extract" -mindepth 1 -maxdepth 1 -type d | head -n1)
  if [[ -z "$src" || ! -f "$src/docker-compose.yml" || ! -f "$src/scripts/self-check.sh" || ! -f "$src/Caddyfile" ]]; then
    echo "Error: downloaded template is incomplete (missing compose, Caddyfile or self-check.sh)" >&2
    rm -rf "$tmp"
    exit 1
  fi
  rm -rf "$TEMPLATE_DIR"
  cp -a "$src" "$TEMPLATE_DIR"
  mirror_scripts "$TEMPLATE_DIR/scripts" "$SCRIPTS_DIR"
  cp "$TEMPLATE_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml"
  rm -rf "$tmp"
}

# 3. Copy template into place (compose + scripts)
# The base Caddyfile is deliberately NOT placed here on the Linux path: it is
# template-owned, and the self-check below propagates it
# (ensure-template-sync.sh) or restores it from template/ when the sync was
# skipped or failed (ensure-stack-up.sh). All this needs to guarantee is that
# template/ contains a copy. --windows is the exception — it runs no self-check
# and brings the stack up itself, so it places the file explicitly.
if [[ -n "$LOCAL_COMPOSE" ]]; then
  src_dir=$(cd "$(dirname "$LOCAL_COMPOSE")" && pwd)
  if [[ -d "$src_dir/scripts" ]]; then
    echo "[..] Copying template from $src_dir..."
    cp "$LOCAL_COMPOSE" "$APP_DIR/docker-compose.yml"
    mirror_scripts "$src_dir/scripts" "$SCRIPTS_DIR"
    # Mirror compose + Caddyfile + scripts into template/ for layout consistency
    # (local mode has auto-update off, so template/ is reference-only and never
    # re-synced).
    mkdir -p "$TEMPLATE_DIR"
    cp "$LOCAL_COMPOSE" "$TEMPLATE_DIR/docker-compose.yml"
    mirror_scripts "$src_dir/scripts" "$TEMPLATE_DIR/scripts"
    cp "$src_dir/Caddyfile" "$TEMPLATE_DIR/Caddyfile"
    # stacks/ and auth/ are read from template/ at runtime (deploy-stack.sh,
    # ensure-authelia.sh) rather than propagated to a live location, so a --local
    # install has to mirror them here too or Maison and Authelia have no source.
    for extra in stacks auth dex-theme; do
      if [[ -d "$src_dir/$extra" ]]; then
        rm -rf "${TEMPLATE_DIR:?}/$extra"
        cp -a "$src_dir/$extra" "$TEMPLATE_DIR/$extra"
      fi
    done
    echo "[OK] Template + Caddyfile + scripts + stacks + dex-theme copied from $src_dir"
  else
    echo "[..] No scripts/ beside $LOCAL_COMPOSE — fetching template from CDN..."
    download_template
    cp "$LOCAL_COMPOSE" "$APP_DIR/docker-compose.yml"
    echo "[OK] Scripts fetched; compose taken from $LOCAL_COMPOSE"
  fi
else
  echo "[..] Downloading template..."
  download_template
  echo "[OK] Template installed"
fi
find "$SCRIPTS_DIR" -type f -name '*.sh' -exec chmod +x {} +

# ---------------------------------------------------------------------------
# Windows: no Linux self-check (cron/logrotate/apt). Write a complete .env and
# bring the stack up directly — there is no ensure-*.sh to backfill anything.
# ---------------------------------------------------------------------------
if [[ "$WINDOWS_MODE" == true ]]; then
  echo "[..] Patching docker-compose for Windows (remove rshared)..."
  sed -i '/bind:/,/propagation: rshared/d' "$APP_DIR/docker-compose.yml"

  if [[ -z "$PUBLIC_IP" ]]; then
    PUBLIC_IP=$(curl -4s --max-time 5 ifconfig.me 2>/dev/null || echo "")
  fi
  PUBLIC_IP_DASH=$(echo "$PUBLIC_IP" | tr '.:' '-')
  EMAIL="${EMAIL_ARG:-admin@${DOMAIN}}"

  # Upsert rather than rewrite: same reason as the Linux path below. A Windows
  # box is re-run to update just like a Linux one, and a wholesale rewrite would
  # drop every key this installer does not name — anything added by hand
  # included.
  env_set PROVIDER_STR "$PROVIDER_STR"
  env_set DOMAIN "$DOMAIN"
  env_set PUBLIC_IP "$PUBLIC_IP"
  env_set PUBLIC_IP_DASH "$PUBLIC_IP_DASH"
  env_set DATA_ROOT "$DATA_ROOT"
  env_set EMAIL "$EMAIL"
  env_set DEFAULT_SERVICE_HOST "maison"
  env_set DEFAULT_SERVICE_PORT "80"
  env_set PUID "$PUID"
  env_set PGID "$PGID"
  env_set MESH_AUTO_UPDATE "false"
  env_set MESH_WINDOWS_MODE "true"
  env_set UPDATE_URL "$TARBALL_URL"
  echo "[OK] .env written"

  # No self-check on this path, so nothing else will place the base Caddyfile
  # that the compose file bind-mounts into mesh-router-caddy. Docker would
  # materialise the missing bind source as a directory and Caddy would not
  # start. On Linux this is handled by ensure-template-sync/ensure-stack-up.
  if [[ -d "$MESH_ROOT/Caddyfile" ]]; then
    rm -rf "$MESH_ROOT/Caddyfile"
  fi
  cp "$TEMPLATE_DIR/Caddyfile" "$MESH_ROOT/Caddyfile"

  echo "[..] Restarting stack (clean down then up)..."
  cd "$APP_DIR"
  docker compose down --remove-orphans 2>/dev/null || true
  # `pcs` is external in every stack, so on this path nothing else creates it.
  # Same labels as ensure_pcs_network in library/common.sh — read why there.
  docker network inspect pcs >/dev/null 2>&1 || docker network create \
    --label com.docker.compose.network=pcs --label com.docker.compose.project=mesh \
    pcs >/dev/null
  docker compose up -d

  # dex, authelia and auth-registrar are their own stack (stacks/auth/). The
  # `down` above already removed any pre-split copies in the mesh project, and
  # deploy-stack.sh evicts anything else holding their names.
  echo "[..] Starting the auth stack..."
  bash "$SCRIPTS_DIR/tools/deploy-stack.sh" auth "$DATA_ROOT/AppData/auth" \
    || echo "[!!] The auth stack did not come up; routing works, but nobody can log in"

  echo ""
  echo "=== Installation complete (Windows) ==="
  echo "  Domain:  https://${DOMAIN}"
  echo "  Install: ${APP_DIR}"
  echo ""
  echo "Open https://${DOMAIN} to sign in to the Maison dashboard."
  echo "To update, re-run this installer with no arguments."
  echo ""
  usage_report_notice "MESH_USAGE_REPORT=off in ${ENV_FILE}, then re-run this installer"
  exit 0
fi

# ---------------------------------------------------------------------------
# Linux: write a MINIMAL .env (only what self-check can't derive) and hand off.
# ensure-env-valid backfills service host/port, PUID/PGID, and EMAIL; ensure-public-ip detects PUBLIC_IP; ensure-template-sync owns compose.
# ---------------------------------------------------------------------------
# Adopt a pre-move .env from the CasaOS-era path BEFORE writing anything.
#
# Until scripts/migrations/2026-08-02-04-move-app-dir.sh has run, the live .env
# is at /DATA/AppData/casaos/apps/mesh/.env while APP_DIR here is already the new
# /DATA/AppData/mesh. Writing straight to APP_DIR creates a SECOND .env, and that
# migration — which runs later in this same invocation, from inside the self-check —
# resolves the clash by keeping the old file. Everything env_set writes below
# (UPDATE_URL, the renamed keys) and everything the migrations then apply to it
# (the casaos:8080 -> maison:80 repoint) is silently discarded, and the box comes
# up on stale config with a 502 on the root domain.
#
# Moving the old file into place first is what makes the "preserving existing keys
# on re-run" promise true ACROSS the layout change: the box's real state
# (PROVIDER_STR, and on an older box the auth secrets, ...) is the base, and this
# run's values are overlaid on it. Mirrors the APP_DIR fallback in
# scripts/library/common.sh — keep the two in sync. Moving the DIRECTORY (and
# leaving the symlink behind) still belongs to the migration.
# LEGACY_APP_DIR is set in the discovery step above, which has already READ this
# file; this is the move that makes it the live one.
if [[ ! -L "$LEGACY_APP_DIR" && -f "$LEGACY_APP_DIR/.env" && ! -f "$APP_DIR/.env" ]]; then
  mv "$LEGACY_APP_DIR/.env" "$APP_DIR/.env"
  ENV_SRC="$APP_DIR/.env"
  echo "[OK] Adopted existing .env from $LEGACY_APP_DIR"
fi

echo "[..] Writing .env (preserving existing keys on re-run)..."
env_set PROVIDER_STR "$PROVIDER_STR"
env_set DOMAIN "$DOMAIN"
env_set DATA_ROOT "$DATA_ROOT"
env_set MESH_AUTO_UPDATE "$MESH_AUTO_UPDATE"
env_set UPDATE_URL "$TARBALL_URL"
# Mirror into the DEPRECATED key, same reasoning as the -02- migration: pre-rename
# code reads MESH_TEMPLATE_URL and cannot see UPDATE_URL, so a box rolled back to
# an older tree would otherwise lose its source and silently fall back to stable.
# Both carry the same URL for one release; MESH_TEMPLATE_URL goes with the other
# transition shims. MESH_UPDATE_CHANNEL is dropped now — old code prefers
# MESH_TEMPLATE_URL over it, so it can no longer have any effect.
env_set MESH_TEMPLATE_URL "$TARBALL_URL"
sed -i -E '/^MESH_UPDATE_CHANNEL=/d' "$ENV_FILE"
[[ -n "$EMAIL_ARG" ]] && env_set EMAIL "$EMAIL_ARG"
[[ -n "$PUBLIC_IP" ]] && env_set PUBLIC_IP "$PUBLIC_IP"
[[ -n "$USAGE_REPORT_CHOICE" ]] && env_set MESH_USAGE_REPORT "$USAGE_REPORT_CHOICE"
echo "[OK] .env written"

# Take the stack down before the self-check brings it back up — but only when
# the IDENTITY changed (new domain or provider), or on --clean-restart. That is
# the one case an in-place `up -d` — what the nightly self-check does — cannot
# apply cleanly: it can leave stale WireGuard/network state and a stale caddy
# config behind, which surfaces as a 502 on the tunnel path.
#
# A plain update (same identity, new tree) does not need it: ensure-stack-up
# recreates exactly the services whose definition changed and leaves the rest
# serving, so re-running install.sh to update or adopt a box costs no outage.
# It used to take the stack down on every run, which made the recommended update
# path the one that blacked the box out.
#
# Guarded: a fresh install has no Docker yet (ensure-docker-installed runs in the
# self-check below) and no stack to stop, so this is skipped on first install.
IDENTITY_CHANGED=false
if [[ -n "$PREV_PROVIDER_STR$PREV_DOMAIN" ]] \
   && [[ "$PREV_PROVIDER_STR" != "$PROVIDER_STR" || "$PREV_DOMAIN" != "$DOMAIN" ]]; then
  IDENTITY_CHANGED=true
fi
if [[ "$IDENTITY_CHANGED" == true || "$CLEAN_RESTART" == true ]] \
   && command -v docker >/dev/null 2>&1 && [[ -f "$APP_DIR/docker-compose.yml" ]]; then
  echo "[..] Stopping existing stack for a clean restart..."
  (cd "$APP_DIR" && docker compose down --remove-orphans) || true
  echo "[OK] Stack stopped"
fi

echo ""
echo "[..] Running self-check (installs Docker, brings up the stack, verifies routing)..."
echo ""
SELF_CHECK_RC=0
bash "$SCRIPTS_DIR/self-check.sh" --display || SELF_CHECK_RC=$?

# ---------------------------------------------------------------------------
# Claim the owner account.
#
# AFTER the self-check, not before: ensure-authelia.sh runs inside it and is what
# creates users_database.yml in the first place, seeding the owner DISABLED. The
# claim names that account, sets its password and enables it.
#
# The password is the owner's own and never reaches an app: the box no longer
# has an app-wide password at all (the retired DEFAULT_PWD / APP_DEFAULT_PASSWORD).
#
# Skipped silently when the box is already claimed, which is what makes a re-run
# to update ask nothing. The username and password were collected up front (see
# "Ask everything first"); nothing here prompts.
# ---------------------------------------------------------------------------
CLAIM_RESULT=""
CLAIMED_NOW=false

# Name of the account that can log in, for the summary at the end. `claim` records
# it in LOCAL_ADMIN_USER; the list fallback covers a box claimed before that key
# existed, or one where the .env write failed (claim only warns on that). Empty is
# a valid answer — the caller prints a pointer instead of guessing "admin", which
# would be wrong for anyone who chose a different name.
claimed_login_name() {
  local name
  name="$(grep -m1 -E '^LOCAL_ADMIN_USER=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)" || true
  if [[ -z "$name" ]]; then
    name="$("$USER_MGR" list 2>/dev/null \
      | grep -o '{"username":"[^"]*"[^{]*"disabled":false' \
      | head -1 | sed 's/{"username":"\([^"]*\)".*/\1/')" || true
  fi
  printf '%s' "$name"
}

if [[ "$SELF_CHECK_RC" -eq 0 && -x "$USER_MGR" ]]; then
  if "$USER_MGR" list 2>/dev/null | grep -q '"disabled":false'; then
    : # already claimed — nothing to do, and nothing to say
  else
    [[ -n "$CLAIM_USER" ]] || CLAIM_USER="admin"
    if [[ "$CLAIM_GENERATE" == true ]]; then
      CLAIM_RESULT="$("$USER_MGR" claim --generate "$CLAIM_USER" 2>&1)" && CLAIMED_NOW=true || true
    elif [[ -n "$CLAIM_PASSWORD" ]]; then
      # Password over stdin so it never lands in this script's argv or the host
      # process list — see the note in authelia-user-manager.sh.
      CLAIM_RESULT="$(printf '%s' "$CLAIM_PASSWORD" | "$USER_MGR" claim "$CLAIM_USER" 2>&1)" && CLAIMED_NOW=true || true
    fi
    unset CLAIM_PASSWORD

    if [[ "$CLAIMED_NOW" != true && -n "$CLAIM_RESULT" ]]; then
      echo "[!!] Could not claim the account: $CLAIM_RESULT"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Wait for the box's names to serve a browser-trusted certificate publicly.
#
# The self-check proves the box serves, not that a browser accepts it. A new box's
# dot names (<app>.${DOMAIN}, where Maison's tiles open: the primary form; dash names
# are legacy) have no trusted certificate until every gateway holds the user's fallback
# *.${DOMAIN} (ordered when the domain was assigned, backend 2.0.72) or the box its
# own. Handing out the URL before that sends the owner to a certificate error.
#
# Asked through EVERY gateway (the backend's gatewayIps), not plain DNS: DNS answers a
# new box's names with all of them, so one gateway still without the certificate is a
# certificate error for part of the visits; and a home box behind NAT may not reach its
# own public address (no hairpin). Plain DNS when the backend names no gateway.
#
# A first install or identity change waits up to MESH_INSTALL_HTTPS_WAIT seconds
# (default 1200; 0 = check once); an update checks once. Skipped for an
# operator-managed box (its operator provisions on its own schedule, and checks the
# same before its own handover) and --local.
# ---------------------------------------------------------------------------
HTTPS_READY=""
https_trusted() {
  # $1 = host, $2 = gateway IP or empty. Trusted = TLS verified and not a 5xx.
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    ${2:+--resolve "$1:443:$2"} "https://$1/" 2>/dev/null)" || return 1
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]
}
if [[ "$SELF_CHECK_RC" -eq 0 && -z "$LOCAL_COMPOSE" \
      && -z "$(grep -m1 -E '^MESH_UPDATES_MANAGED_BY=.' "$ENV_FILE" 2>/dev/null)" ]]; then
  _wait=0
  if [[ -z "$PREV_PROVIDER_STR$PREV_DOMAIN" || "$IDENTITY_CHANGED" == true ]]; then
    _wait="${MESH_INSTALL_HTTPS_WAIT:-1200}"
    [[ "$_wait" =~ ^[0-9]+$ ]] || _wait=1200
  fi
  # every address DNS answers for this user (backend 2.0.72 /resolve/v2 dns.answerIps),
  # else every gateway the backend names, else plain DNS (""); asked again each round.
  # A direct answer (the box's own trusted certificate) is checked through the gateways,
  # which pass it through: the box may not reach its own public address (no hairpin).
  https_targets() {
    local _base="${PROVIDER_STR%%,*}/router/api" _ips _r
    _r="$(curl -s --max-time 10 "${_base}/resolve/v2/${DOMAIN%%.*}" 2>/dev/null || true)"
    _ips=""
    grep -q '"answer":"direct"' <<<"$_r" \
      || _ips="$(grep -o '"answerIps":\[[^]]*\]' <<<"$_r" | grep -oE '[0-9]+(\.[0-9]+){3}' || true)"
    [[ -n "$_ips" ]] || _ips="$(curl -s --max-time 10 "${_base}/version" 2>/dev/null \
      | grep -o '"gatewayIps":\[[^]]*\]' | grep -oE '[0-9]+(\.[0-9]+){3}' || true)"
    echo $_ips
  }
  # the apex (the gateways' *.<zone>) and a dot name (the user's fallback *.${DOMAIN})
  _hosts=("$DOMAIN" "maison.$DOMAIN")
  _deadline=$(( $(date +%s) + _wait ))
  _said=false
  HTTPS_READY=false
  while :; do
    _gws=($(https_targets))
    (( ${#_gws[@]} )) || _gws=("")
    _good=0
    for _g in "${_gws[@]}"; do
      _ok=true
      for _h in "${_hosts[@]}"; do https_trusted "$_h" "$_g" || { _ok=false; break; }; done
      [[ "$_ok" == true ]] && _good=$(( _good + 1 ))
    done
    if (( _good == ${#_gws[@]} )); then HTTPS_READY=true; break; fi
    (( $(date +%s) < _deadline )) || break
    if [[ "$_said" == false ]]; then
      echo ""
      echo "[..] Waiting for https://maison.${DOMAIN} to serve a trusted certificate through"
      echo "     every gateway (a new domain takes a minute or two; up to $(( (_wait + 59) / 60 )) min)..."
      _said=true
    fi
    sleep 10
  done
  if [[ "$_said" == true ]]; then
    [[ "$HTTPS_READY" == true ]] && echo "[OK] Certificates trusted" \
      || echo "[!!] Not trusted yet (${_good}/${#_gws[@]} gateways)"
  fi
  unset _wait _gws _g _good _hosts _deadline _said _ok _h
  unset -f https_targets
fi

echo ""
if [[ "$SELF_CHECK_RC" -eq 0 ]]; then
  echo "=== Installation complete ==="
  echo "  Domain:  https://${DOMAIN}"
  echo "  Install: ${APP_DIR}"
  echo ""
  if [[ "$HTTPS_READY" == false ]]; then
    echo "[!!] HTTPS IS NOT READY: https://maison.${DOMAIN} does not serve a trusted"
    echo "     certificate through every gateway yet, so your browser may show a"
    echo "     certificate warning. This normally takes a minute or two; if it lasts,"
    echo "     report it. Check again with:"
    echo "       curl -sS -o /dev/null -w '%{http_code}\\n' https://maison.${DOMAIN}/"
    echo ""
  fi
  if [[ "$CLAIMED_NOW" == true ]]; then
    echo "Open https://${DOMAIN} in your browser and sign in."
    echo ""
    echo "  Login:    ${CLAIM_USER}"
    if [[ "$CLAIM_GENERATE" == true ]]; then
      # The ONLY time this password is ever shown. It is not stored anywhere in
      # plaintext — only its argon2 digest reaches users_database.yml. An
      # interactive run copies its output to INSTALL_LOG, so there the password
      # goes to the terminal alone, never through the log.
      _gen="$(printf '%s' "$CLAIM_RESULT" | sed -n 's/.*"password":"\([^"]*\)".*/\1/p')"
      if [[ -z "${INSTALL_LOG:-}" ]]; then
        echo "  Password: ${_gen}"
        echo "            (shown once and never stored — save it now)"
      elif { printf '  Password: %s\n            (shown once and never stored — save it now)\n' "$_gen" > /dev/tty; } 2>/dev/null; then
        # The terminal has it; only the log needs to be told why it does not.
        echo "  Password: generated — shown on the terminal only, never in this log" >> "$INSTALL_LOG"
      else
        echo "  Password: generated, but your terminal was gone by the end of the run,"
        echo "            so it could not be shown. Set a new one over SSH with:"
        echo "              sudo ${USER_MGR} set-password ${CLAIM_USER}"
      fi
      unset _gen
    else
      echo "  Password: the one you just chose"
    fi
  elif "$USER_MGR" list 2>/dev/null | grep -q '"disabled":false'; then
    # Re-run against an already-claimed box: the claim block above was skipped, so
    # CLAIM_USER is empty here. Nothing can print the password — only its argon2
    # digest is on disk — but naming the account still saves a trip into
    # users_database.yml to recall which login this particular box uses.
    _login="$(claimed_login_name)"
    echo "Open https://${DOMAIN} in your browser and sign in."
    echo ""
    if [[ -n "$_login" ]]; then
      echo "  Login:    ${_login}"
    else
      echo "  Login:    see: sudo ${USER_MGR} list"
    fi
    echo "  Password: the one you set when you claimed this server"
    echo "            (forgotten? sudo ${USER_MGR} set-password ${_login:-<username>})"
    unset _login
  else
    echo "This server is NOT CLAIMED YET: no local account can log in, and sign-in"
    echo "stays unavailable (Dex is not started) until it is. Claim it over SSH with:"
    echo ""
    echo "  sudo ${USER_MGR} claim <username>"
    echo "      (reads the password from stdin, or pass --generate)"
  fi
  echo ""
  echo "To update later, re-run this installer with NO arguments — it reads this"
  echo "box's configuration back from ${ENV_FILE}:"
  echo ""
  echo "  sudo bash ${TEMPLATE_DIR}/install.sh"
  echo ""
  usage_report_notice "sudo bash ${SCRIPTS_DIR}/tools/set-usage-report.sh off"
else
  echo "=== Installation finished with self-check failures (exit ${SELF_CHECK_RC}) ==="
  echo "  Log:    ${MESH_ROOT}/log/mesh.log"
  echo "  Re-run: sudo bash ${SCRIPTS_DIR}/self-check.sh --display"
fi

exit "$SELF_CHECK_RC"
}
