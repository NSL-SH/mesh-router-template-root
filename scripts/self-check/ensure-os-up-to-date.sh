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

OS_ID="$( . /etc/os-release 2>/dev/null; printf '%s' "${ID:-}" )"
if [ "$OS_ID" != "debian" ]; then
    echo "Host is '${OS_ID:-unknown}', not Debian: OS updates left to the distro's own setup"
    exit 0
fi

UU_CONF_FILE="/etc/apt/apt.conf.d/52mesh-unattended-upgrades"

if [ "${MESH_OS_UPDATES:-on}" = "off" ]; then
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

if [ "${SELF_CHECK_NIGHTLY:-0}" = "1" ]; then
    run_upgrade
fi
report_state
