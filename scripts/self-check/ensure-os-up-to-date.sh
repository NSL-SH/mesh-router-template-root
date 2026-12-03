#!/bin/bash
# Keep the host OS and Docker CE patched (Yundera Trello #1072).
#
# Debian: the box follows Debian stable (point releases, stable-updates and
# -security) and Docker CE's `stable` channel within the majors held in
# library/docker.sh, through unattended-upgrades. Box owners are not expected to
# be technical: nothing here waits for anyone to act.
#
# The upgrade itself runs only in the NIGHTLY self-check (SELF_CHECK_NIGHTLY=1,
# set on the cron line by ensure-nightly-self-check.sh — or by Yundera's
# template-root on a managed PCS, whose nightly run calls this self-check). A
# Docker upgrade restarts dockerd and with it every app: that belongs in the night
# window, not in install.sh, a manual run or a run started from an admin UI.
# Debian's own apt-daily-upgrade timer (~06:00 plus up to an hour) is switched
# off for the same reason. Every other run only converges the configuration.
#
# No automatic reboot: a kernel update is installed and waits for the next
# reboot; the log says when one is pending.
#
# Other distros (Ubuntu): left as they are. Ubuntu cloud images already run
# unattended-upgrades daily for the security pocket.
#
# MESH_OS_UPDATES=off in .env opts out: for an owner who patches their own
# machine. The files this script wrote are removed, the rest is left as found.

set -e

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/library/common.sh"
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/library/docker.sh"

export DEBIAN_FRONTEND=noninteractive

if [ -f /.dockerenv ]; then
    echo "Inside Docker - dev environment detected. Skipping."
    exit 0
fi

# What the box reports about its own updates, for an operator's uptime monitor
# (Trello #1122): Maison serves it without a login at /status/os (OS_STATUS_FILE in
# the maison stack). A word from a fixed list and the time of the check, nothing
# else — Maison relays no other field and refuses any other word. See
# library/docker.sh for what to do when it says new-major.
OS_STATUS_DIR="$MESH_ROOT/data/os-updates"
OS_STATUS_FILE="$OS_STATUS_DIR/status.json"
# Set the first night a Docker patch of the held major is out but not installed;
# patch-lag is reported only from the second night on (one failed night is noise).
PATCH_LAG_MARK="$OS_STATUS_DIR/patch-lag-since"

write_os_status() {
    mkdir -p "$OS_STATUS_DIR"
    printf '{"state":"%s","checked_at":"%s"}\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$OS_STATUS_FILE.tmp"
    chmod 644 "$OS_STATUS_FILE.tmp"
    mv -f "$OS_STATUS_FILE.tmp" "$OS_STATUS_FILE"
}

# Prints "new-major" when Docker's apt index has an Engine or Compose major beyond
# the ones library/docker.sh holds, nothing otherwise; the details go to stderr.
# A fleet-wide fact, not one about this box: it holds on any host that reads
# Docker's repository, Ubuntu included.
docker_major_state() {
    local newest found=""
    newest="$(docker_repo_newest_major docker-ce)"
    if [ -n "$newest" ] && [ "$newest" -gt "$DOCKER_MAJOR" ]; then
        echo "→ Docker Engine $newest is out; this template holds $DOCKER_MAJOR (library/docker.sh)" >&2
        found=1
    fi
    newest="$(docker_repo_newest_major docker-compose-plugin)"
    if [ -n "$newest" ] && [ "$newest" -gt "$DOCKER_COMPOSE_MAJOR" ]; then
        echo "→ Docker Compose $newest is out; this template holds $DOCKER_COMPOSE_MAJOR (library/docker.sh)" >&2
        found=1
    fi
    if [ -n "$found" ]; then echo new-major; fi
}

OS_ID="$( . /etc/os-release 2>/dev/null; printf '%s' "${ID:-}" )"
if [ "$OS_ID" != "debian" ]; then
    echo "Host is '${OS_ID:-unknown}', not Debian: OS updates left to the distro's own setup"
    # The Docker-major check still runs, nightly, on the apt index the distro's own
    # timer keeps fresh (Ubuntu's apt-daily): nothing here updates or installs. A
    # host without apt has nothing to compare and says so.
    if [ "${SELF_CHECK_NIGHTLY:-0}" = "1" ]; then
        if command -v apt-cache >/dev/null 2>&1; then
            state="$(docker_major_state)"
            write_os_status "${state:-ok}"
            echo "→ OS update state: ${state:-ok}"
        else
            write_os_status unmanaged
        fi
    fi
    exit 0
fi

UU_CONF_FILE="/etc/apt/apt.conf.d/52mesh-unattended-upgrades"

if [ "${MESH_OS_UPDATES:-on}" = "off" ]; then
    write_os_status off
    if [ -f "$UU_CONF_FILE" ] || [ -f "$DOCKER_APT_PIN_FILE" ]; then
        rm -f "$UU_CONF_FILE" "$DOCKER_APT_PIN_FILE"
        echo "→ MESH_OS_UPDATES=off: removed this template's unattended-upgrades config and Docker pin"
    fi
    echo "OS updates left to the owner (MESH_OS_UPDATES=off)"
    exit 0
fi

# Origins lists in apt.conf append across files, so these add to whatever
# Debian's own 50unattended-upgrades lists; the scalars below override it
# (52 sorts after 50).
uu_conf_content() {
    cat <<'EOF'
// Managed by the mesh self-check (mesh-router-template-root ensure-os-up-to-date.sh).
// Edits are overwritten.

// Follow Debian stable, and Docker CE stable within the majors pinned in
// /etc/apt/preferences.d/mesh-docker.
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename},label=Debian";
    "origin=Debian,codename=${distro_codename}-updates,label=Debian";
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
    "origin=Docker,label=Docker CE,archive=${distro_codename},component=stable";
};

// A changed config file keeps the local version instead of blocking the package.
Dpkg::Options {
    "--force-confdef";
    "--force-confold";
};

// Never reboot on our own.
Unattended-Upgrade::Automatic-Reboot "false";

// The upgrade runs from the nightly self-check, not from apt's own ~06:00 timer.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "0";
EOF
}

ensure_uu_config() {
    local want
    want="$(uu_conf_content)"
    if [ -f "$UU_CONF_FILE" ] && [ "$(cat "$UU_CONF_FILE")" = "$want" ]; then
        return 0
    fi
    printf '%s\n' "$want" > "$UU_CONF_FILE"
    echo "→ unattended-upgrades configured: Debian stable + Docker CE stable, from the nightly self-check, no automatic reboot"
}

# apt-get waits for the dpkg lock itself (cloud-init, apt-daily) instead of failing.
apt_update() {
    apt-get -o DPkg::Lock::Timeout=900 update -qq
}

installed_versions() {
    dpkg-query -W -f='${binary:Package} ${Version}\n' 2>/dev/null | LC_ALL=C sort -k1,1
}

# Runs the upgrade and prints one line per changed package.
run_upgrade() {
    local before after changed rc=0
    before="$(installed_versions)"
    unattended-upgrade || rc=$?
    after="$(installed_versions)"

    changed="$(LC_ALL=C join -a 2 -e '-' -o '0,1.2,2.2' <(printf '%s\n' "$before") <(printf '%s\n' "$after") \
        | awk '$2 != $3 { print "  " $1 " " $2 " → " $3 }')"
    if [ -n "$changed" ]; then
        echo "→ Upgraded $(printf '%s\n' "$changed" | wc -l) package(s):"
        printf '%s\n' "$changed"
    fi
    if [ "$rc" -ne 0 ]; then
        echo "✗ unattended-upgrade exited $rc — see /var/log/unattended-upgrades/unattended-upgrades.log"
        return "$rc"
    fi
}

report_state() {
    local list pending security
    list="$(apt list --upgradable 2>/dev/null | grep upgradable || true)"
    pending="$(printf '%s' "$list" | grep -c . || true)"
    security="$(printf '%s' "$list" | grep -c -- '-security' || true)"
    if [ "$pending" -gt 0 ]; then
        echo "→ $pending update(s) pending, $security of them security"
    else
        echo "✓ OS and Docker up to date"
    fi
    if [ -f /var/run/reboot-required ]; then
        echo "→ Reboot required since $(date -r /var/run/reboot-required '+%Y-%m-%d') ($(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null))"
    fi
}

retry_net "apt-get update" apt_update

if ! dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "install ok installed"; then
    echo "→ Installing unattended-upgrades"
    retry_net "apt-get install unattended-upgrades" \
        apt-get -o DPkg::Lock::Timeout=900 install -y -qq unattended-upgrades >/dev/null
fi
ensure_uu_config
docker_ensure_apt_pin

# The words for status.json, after the upgrade: whatever is still to do once the
# box has done all it can on its own. Prints one log line per reason.
os_state() {
    local reasons=() major installed candidate pkg lagging="" since codename stable
    major="$(docker_major_state)"
    if [ -n "$major" ]; then reasons+=("$major"); fi

    for pkg in docker-ce docker-compose-plugin; do
        installed="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
        candidate="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ { print $2 }')"
        if [ -n "$installed" ] && [ -n "$candidate" ] && [ "$candidate" != "(none)" ] \
            && dpkg --compare-versions "$candidate" gt "$installed"; then
            echo "→ $pkg $candidate is out, $installed installed" >&2
            lagging=1
        fi
    done
    if [ -n "$lagging" ]; then
        [ -f "$PATCH_LAG_MARK" ] || date +%s > "$PATCH_LAG_MARK"
        since="$(cat "$PATCH_LAG_MARK" 2>/dev/null || echo 0)"
        # 20h: last night's run set it, not this one.
        if [ $(( $(date +%s) - since )) -ge 72000 ]; then
            reasons+=(patch-lag)
        fi
    else
        rm -f "$PATCH_LAG_MARK"
    fi

    # Debian stable moving on (14 "forky") is a template release too. Read from
    # Debian's own Release file; no answer is no news, not an alert.
    codename="$( . /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}" )"
    stable="$(curl -fsS --max-time 20 https://deb.debian.org/debian/dists/stable/Release 2>/dev/null \
        | sed -n 's/^Codename: *//p' | head -1)"
    if [ -n "$codename" ] && [ -n "$stable" ] && [ "$stable" != "$codename" ]; then
        echo "→ Debian stable is now '$stable'; this host runs '$codename'" >&2
        reasons+=(new-debian)
    fi

    if [ "${#reasons[@]}" -eq 0 ]; then
        echo ok
    else
        (IFS=,; echo "${reasons[*]}")
    fi
}

# A failed upgrade still gets its status written (it is what the monitor is for),
# then fails the script as before.
upgrade_rc=0
if [ "${SELF_CHECK_NIGHTLY:-0}" = "1" ]; then
    run_upgrade || upgrade_rc=$?
fi
report_state
# Only the nightly run: it is the one that upgrades, so a lag seen by a daytime run
# (a patch out since 03:00) is not one, and checked_at stays the night's.
if [ "${SELF_CHECK_NIGHTLY:-0}" = "1" ]; then
    state="$(os_state)"
    write_os_status "$state"
    echo "→ OS update state: $state"
fi
exit "$upgrade_rc"
