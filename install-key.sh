#!/usr/bin/env bash
# install-key.sh — first install of a box with an OWNER KEY instead of an account.
#
#   curl -fsSL https://cdn.jsdelivr.net/gh/yundera/mesh-router-template-root@main/install-key.sh | sudo bash
#
# Preview of the account-less nsl.sh (epic: nsl.sh without accounts). It runs NEXT TO the
# usual path: install.sh and the dashboard's install command are unchanged, and this script
# ends by running that same install.sh. What it adds is the front:
#
#   1. Questions, all of them up front: a new owner key or one you already have, the name
#      you want, your email, the box login. A new key is 24 words (and a QR code) to write
#      down, checked by retyping three of them; it is made on this machine in a throwaway
#      container. An existing key is typed in (its 24 words, or the dashboard-era key).
#      Either way the key stays in memory only: never written to disk, never sent anywhere.
#   2. A summary and ONE confirmation.
#   3. Unattended: the name is claimed with a signature from the key (nothing else proves
#      ownership; there is no account), the box's PROVIDER_STR is derived from it, the key
#      is forgotten, and install.sh --provider … --domain … --yes does the rest. With an
#      existing key that already owns the name (reinstall, new machine), nothing is claimed:
#      the key signs a PROVIDER_STR for that name, checked by the server before going on.
#
# The 24 words are the only way to rotate the key (if the box is compromised), release
# or move the domain: `docker run --rm -it ghcr.io/nsl-sh/nsl-cli help`.
#
# Unattended install (no terminal): make the key and claim on your own computer, then run
# install.sh directly with what `nsl claim` printed:
#   docker run --rm -it ghcr.io/nsl-sh/nsl-cli keygen
#   echo "<24 words>" | docker run --rm -i ghcr.io/nsl-sh/nsl-cli claim alice --backend https://nsl.sh
#   curl -fsSL …/install.sh | sudo -E bash -s -- --provider "<printed>" --domain alice.nsl.sh --yes
#
# Options:
#   --backend <url>   the mesh's server (default https://nsl.sh; staging: https://inojob.com)
#   --channel <name>  template update branch for install.sh and the box (default: main, the
#                     only branch whose install.sh takes the password from the environment yet)
#   --name <label>    the name wanted (alice for alice.nsl.sh); asked when missing
#   --email <addr>    passed to install.sh --email; asked when missing (blank = its default)
#   --existing-key    use a key you already have (skips the new-or-existing question)
#   --help
set -euo pipefail

BACKEND="https://nsl.sh"
CHANNEL="main"
NAME=""
EMAIL=""
KEY_MODE=""   # new | existing
NSL_CLI_IMAGE="${NSL_CLI_IMAGE:-ghcr.io/nsl-sh/nsl-cli:2.1.1}"
TEMPLATE_CDN="https://cdn.jsdelivr.net/gh/yundera/mesh-router-template-root"

usage() { sed -n '2,38p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//' || true; exit "${1:-0}"; }

need_value() { [[ $# -ge 2 && -n "$2" ]] || { echo "Error: $1 requires a value" >&2; exit 1; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend) need_value "$@"; BACKEND="${2%/}"; shift 2 ;;
    --channel) need_value "$@"; CHANNEL="$2"; shift 2 ;;
    --name)    need_value "$@"; NAME="$2"; shift 2 ;;
    --email)   need_value "$@"; EMAIL="$2"; shift 2 ;;
    --existing-key) KEY_MODE=existing; shift ;;
    --help|-h) usage 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

die() { echo "Error: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root: curl -fsSL <url> | sudo bash"
[[ "$BACKEND" =~ ^https?://[A-Za-z0-9.:-]+$ ]] || die "--backend must look like https://nsl.sh"
[[ "$CHANNEL" =~ ^[A-Za-z0-9._-]+$ ]] || die "--channel: letters, digits, . _ - only"
command -v docker >/dev/null 2>&1 || die "Docker is required (Debian: https://docs.docker.com/engine/install/debian/)."
docker info >/dev/null 2>&1 || die "Docker is installed but not running."
command -v curl >/dev/null 2>&1 || die "curl is required."
{ : < /dev/tty; } 2>/dev/null || die "a terminal is needed for the questions; for an unattended install see the top of this script."

for env_file in /DATA/AppData/mesh/.env /DATA/AppData/casaos/apps/mesh/.env; do
  [[ -f "$env_file" ]] && die "this box is already installed ($env_file). To update it run install.sh with no arguments; to change its key use the nsl CLI (rotate)."
done

API="$BACKEND/router/api"
SERVER_DOMAIN="$(curl -fsS --max-time 15 "$API/version" | sed -n 's/.*"serverDomain":"\([^"]*\)".*/\1/p')" \
  || die "cannot reach $API/version"
[[ -n "$SERVER_DOMAIN" ]] || die "$API/version did not say which domain it serves"

# answers, set by ask/ask_secret through printf -v
p1="" p2="" w="" ok="" choice=""
ask() { local __v="$1" reply; printf '%s' "$2" > /dev/tty; IFS= read -r reply < /dev/tty || exit 1; printf -v "$__v" '%s' "$reply"; }
ask_secret() {
  local __v="$1" reply
  # echo off BEFORE the prompt: input typed or pasted right after it is never shown
  stty -echo < /dev/tty 2>/dev/null || true
  printf '%s' "$2" > /dev/tty
  IFS= read -r reply < /dev/tty || { stty echo < /dev/tty 2>/dev/null || true; exit 1; }
  stty echo < /dev/tty 2>/dev/null || true
  printf '\n' > /dev/tty
  printf -v "$__v" '%s' "$reply"
}

nsl() { docker run --rm -i "$NSL_CLI_IMAGE" "$@"; }
json_field() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"; }

echo "=== nsl.sh box install with an owner key ($SERVER_DOMAIN) ==="
echo "Getting the key tool…"
docker pull -q "$NSL_CLI_IMAGE" >/dev/null || die "cannot pull $NSL_CLI_IMAGE"

# --- 1. questions -------------------------------------------------------------
# The owner key proves the domain is yours: there is no account.
WORDS="" KEY_ID="" KEY_DOMAIN=""
if [[ -z "$KEY_MODE" ]]; then
  echo ""
  echo "Your OWNER KEY proves the domain is yours: there is no account."
  echo "  1) make a new key (first box)"
  echo "  2) I already have one (its 24 words, or the key from the nsl.sh dashboard)"
  while :; do
    ask choice "Choice [1]: "
    case "${choice:-1}" in 1) KEY_MODE=new; break ;; 2) KEY_MODE=existing; break ;; esac
  done
fi
if [[ $KEY_MODE == existing ]]; then
  while :; do
    ask_secret WORDS "Your key (hidden; type or paste it, then Enter): "
    # words: any case and spacing; a dashboard-era key is one base36 word, case kept
    WORDS="$(printf '%s' "$WORDS" | tr -s ' \t' '  ' | sed 's/^ //; s/ $//')"
    [[ "$WORDS" == *' '* ]] && WORDS="$(printf '%s' "$WORDS" | tr 'A-Z' 'a-z')"
    KEY_ID="$(printf '%s' "$WORDS" | nsl recover --json 2>/dev/null | json_field userid || true)"
    [[ -n "$KEY_ID" ]] && break
    echo "  That is not a valid key (24 words from the nsl list, or a dashboard key). Again."
  done
  # a key that claimed its name with this installer: suggest that name
  KEY_DOMAIN="$(curl -sS --max-time 15 "$API/domain/$KEY_ID" | json_field domainName || true)"
  echo "  Key accepted.$( [[ -n "$KEY_DOMAIN" ]] && printf ' It owns %s.%s.' "$KEY_DOMAIN" "$SERVER_DOMAIN")"
  [[ -z "$NAME" && -n "$KEY_DOMAIN" ]] && NAME="$KEY_DOMAIN"
fi
echo ""

# The name. With an existing key a taken name may be the key's own (reinstall, new
# machine): then nothing is claimed, the key signs the box's PROVIDER_STR for it.
REUSE=false PROVIDER_STR=""
while :; do
  [[ -n "$NAME" ]] || ask NAME "Name for this box (you get <name>.$SERVER_DOMAIN): "
  NAME="$(printf '%s' "$NAME" | tr 'A-Z' 'a-z')"
  if [[ ! "$NAME" =~ ^[a-z0-9]{1,63}$ ]]; then
    echo "  Lowercase letters and digits only (63 at most)."; NAME=""; continue
  fi
  avail="$(curl -sS --max-time 15 "$API/available/$NAME" || true)"
  if [[ "$avail" == *'"available":true'* ]]; then
    if [[ -n "$KEY_DOMAIN" ]]; then
      echo "  This key already owns $KEY_DOMAIN.$SERVER_DOMAIN (one name per key): use that name, or a new key."
      NAME=""; continue
    fi
    break
  fi
  if [[ $KEY_MODE == existing ]]; then
    owner="$(curl -sS --max-time 15 "$API/resolve/v2/$NAME" | json_field userId || true)"
    if [[ -n "$owner" ]]; then
      str="$(printf '%s' "$WORDS" | nsl provider-str --backend "$BACKEND" --userid "$owner" 2>/dev/null || true)"
      sig="${str##*,}"
      if [[ -n "$sig" && "$(curl -sS --max-time 15 "$API/verify/$owner/$sig" || true)" == *"\"domainName\":\"$NAME\""* ]]; then
        REUSE=true PROVIDER_STR="$str"
        echo "  $NAME.$SERVER_DOMAIN is yours: this box takes it over (nothing new is claimed)."
        break
      fi
    fi
  fi
  echo "  $NAME.$SERVER_DOMAIN is not available$( [[ "$avail" == *message* ]] && printf ': %s' "$(printf '%s' "$avail" | sed -n 's/.*"message":"\([^"]*\)".*/\1/p' | sed 's/\.$//')")."
  NAME=""
done
DOMAIN="$NAME.$SERVER_DOMAIN"

if [[ -z "$EMAIL" ]]; then
  ask EMAIL "Your email, given to the apps you install (blank: admin@$DOMAIN): "
fi
if [[ -n "$EMAIL" && ! "$EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]+$ ]]; then
  die "that email does not look like you@example.com"
fi

CLAIM_USER=""
while [[ -z "$CLAIM_USER" ]]; do
  ask CLAIM_USER "Login name for this box [admin]: "
  CLAIM_USER="${CLAIM_USER:-admin}"
  if [[ ${#CLAIM_USER} -gt 32 || ! "$CLAIM_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    echo "  Lowercase letters, digits, - and _ (starting with a letter or _), 32 at most."; CLAIM_USER=""
  fi
done
CLAIM_PASSWORD="" GENERATE=false
while :; do
  ask_secret p1 "Password for $CLAIM_USER (8+ characters, blank = generate one): "
  if [[ -z "$p1" ]]; then GENERATE=true; break; fi
  if [[ ${#p1} -lt 8 ]]; then echo "  At least 8 characters."; continue; fi
  ask_secret p2 "Again: "
  [[ "$p1" == "$p2" ]] && { CLAIM_PASSWORD="$p1"; break; }
  echo "  They differ, again."
done
unset p1 p2

if [[ $KEY_MODE == new ]]; then
echo ""
echo "Now your new OWNER KEY. Have a pen ready (or your phone, for the QR code)."
KEYJSON="$(docker run --rm "$NSL_CLI_IMAGE" keygen --json 2>/dev/tty)" || die "key generation failed"
WORDS="$(printf '%s' "$KEYJSON" | sed -n 's/.*"words":"\([a-z ]*\)".*/\1/p')"
unset KEYJSON
read -r -a W <<<"$WORDS"
[[ ${#W[@]} -eq 24 ]] || die "key generation returned no words"

# check they were written down: three positions, retyped
declare -A picked=()
while [[ ${#picked[@]} -lt 3 ]]; do picked[$((RANDOM % 24 + 1))]=1; done
mapfile -t positions < <(printf '%s\n' "${!picked[@]}" | sort -n)
echo "Check: type the words you wrote down at these positions."
for pos in "${positions[@]}"; do
  tries=0
  while :; do
    ask w "  word #$pos: "
    [[ "$(printf '%s' "$w" | tr 'A-Z' 'a-z' | tr -d ' ')" == "${W[$((pos - 1))]}" ]] && break
    tries=$((tries + 1))
    if [[ $tries -ge 3 ]]; then
      echo "  Not matching. Here is the key again:"
      printf '%s' "$WORDS" | docker run --rm -i "$NSL_CLI_IMAGE" show 2>/dev/tty || true
      tries=0
    else
      echo "  That is not word #$pos."
    fi
  done
done
unset w
printf '\033[2J\033[H' > /dev/tty  # clear the words off the screen
fi

# --- 2. summary + one confirmation -------------------------------------------
echo "=== Summary ==="
if [[ $REUSE == true ]]; then
  echo "  Domain:   $DOMAIN (already yours: existing key, nothing claimed)"
  [[ "$(curl -sS --max-time 15 "$API/resolve/v2/$NAME" || true)" == *'"source"'* ]] \
    && echo "            ⚠ it is online now: stop the other box first, or both answer for it."
else
  echo "  Domain:   $DOMAIN (claimed with your $KEY_MODE owner key on $BACKEND)"
fi
echo "  Email:    ${EMAIL:-admin@$DOMAIN}"
echo "  Login:    $CLAIM_USER ($([[ $GENERATE == true ]] && echo "password generated and shown at the end" || echo "password set"))"
echo "  Channel:  $CHANNEL (template updates)"
echo ""
ask ok "Install now? Nothing is asked after this. [y/N] "
[[ "$ok" =~ ^[Yy] ]] || { echo "Cancelled: nothing was claimed or changed."; exit 1; }

# --- 3. unattended ------------------------------------------------------------
trap '' HUP
if [[ $REUSE != true ]]; then
  echo "Claiming $DOMAIN…"
  CLAIM="$(printf '%s' "$WORDS" | nsl claim "$NAME" --backend "$BACKEND" --json)" \
    || die "claiming $DOMAIN failed (see above). Nothing was installed; your key is still valid, run this again."
  PROVIDER_STR="$(printf '%s' "$CLAIM" | json_field providerStr)"
  [[ -n "$PROVIDER_STR" ]] || die "the claim returned no provider string"
fi
unset WORDS W
echo "[OK] $DOMAIN is yours."

args=(--provider "$PROVIDER_STR" --domain "$DOMAIN" --claim-user "$CLAIM_USER" --yes)
[[ -n "$EMAIL" ]] && args+=(--email "$EMAIL")
args+=(--channel "$CHANNEL")
[[ $GENERATE == true ]] && args+=(--generate)

INSTALLER="$(mktemp)"
trap 'rm -f "$INSTALLER"' EXIT
curl -fsSL "$TEMPLATE_CDN@$CHANNEL/install.sh" -o "$INSTALLER" || die "cannot download install.sh"
# the password goes through the environment, not argv (visible in ps)
MESH_CLAIM_PASSWORD="$CLAIM_PASSWORD" bash "$INSTALLER" "${args[@]}"
