#!/bin/bash
# Docker CE: the majors this template lets a box run.
#
# Every PCS follows Docker's `stable` channel on its own: unattended-upgrades
# installs each patch and minor release in the nightly self-check
# (self-check/ensure-os-up-to-date.sh). The MAJOR is held here, because a
# major can drop old Docker API versions (Docker 29 raised the minimum API
# version, and older clients stopped working), and that would break Maison, the
# admin app and every store app using the Docker socket on the whole fleet in one
# night. Owners are not technical: nobody on a box will ever bump anything.
#
# Bumping a major = changing the value below in a template release. Every box
# takes it on its next self-check: the apt pin is rewritten, and the next
# nightly run upgrades to the new major. Test on holyhorse / watch first.
#
# Docker patches a major only for a while after the next one ships, so a stale
# pin slowly turns back into "no security updates". So every box watches for the
# next major itself (Trello #1122): the nightly run compares the newest major in
# Docker's apt index with the values below and writes the result to
# data/os-updates/status.json, which Maison serves without a login at
# https://maison-<box>/status/os (the bare domain only while Maison is the root
# app). Yundera's Uptime Kuma pulls https://maison-yunderateam.nsl.sh/status/os
# and mails devops@ when the state is not "ok".
#
# WHEN THAT MONITOR SAYS "new-major": read the new major's release notes (API
# versions dropped, compose changes), bump the value below, test on holyhorse /
# watch (the next nightly run upgrades them; check Maison, the admin app and a
# socket-using store app), then release the template. The monitor clears on its
# own once yunderateam has upgraded.

# docker-ce, docker-ce-cli, docker-ce-rootless-extras (versions "5:<major>.x").
DOCKER_MAJOR=29
# docker-compose-plugin has its own version line ("<major>.x"); the template
# drives everything through `docker compose`, so its majors are held too.
DOCKER_COMPOSE_MAJOR=5

DOCKER_APT_PIN_FILE="/etc/apt/preferences.d/mesh-docker"

# The apt preferences that hold the majors above. apt applies the first stanza
# that matches a version: versions of the held major get the default priority
# (500, so they upgrade normally), every other version from Docker's repository
# gets -1 (never installed). containerd.io and docker-buildx-plugin are left
# free: docker-ce's own dependencies keep them compatible with the engine.
docker_apt_pin_content() {
    cat <<EOF
# Managed by the mesh self-check (mesh-router-template-root scripts/library/docker.sh).
# Edits are overwritten. The Docker majors move with the template.
Package: docker-ce docker-ce-cli docker-ce-rootless-extras
Pin: version 5:${DOCKER_MAJOR}.*
Pin-Priority: 500

Package: docker-ce docker-ce-cli docker-ce-rootless-extras
Pin: origin download.docker.com
Pin-Priority: -1

Package: docker-compose-plugin
Pin: version ${DOCKER_COMPOSE_MAJOR}.*
Pin-Priority: 500

Package: docker-compose-plugin
Pin: origin download.docker.com
Pin-Priority: -1
EOF
}

# The newest major of a Docker package in the apt index, whatever the pin above
# holds back: madison lists every version the index has, pins ignored. Handles
# the engine's epoch ("5:29.10.1-1~debian.13~trixie" → 29) and compose's lack of
# one ("5.8.1-1~debian.13~trixie" → 5). Empty when the index has none.
docker_repo_newest_major() {
    apt-cache madison "$1" 2>/dev/null \
        | awk -F'|' '{ v = $2; gsub(/ /, "", v); sub(/^[0-9]+:/, "", v); split(v, p, "."); if (p[1] ~ /^[0-9]+$/) print p[1] }' \
        | sort -n | tail -1
}

# Write the pin when it differs. Prints what it did; returns 0 either way.
docker_ensure_apt_pin() {
    local want
    want="$(docker_apt_pin_content)"
    if [ -f "$DOCKER_APT_PIN_FILE" ] && [ "$(cat "$DOCKER_APT_PIN_FILE")" = "$want" ]; then
        return 0
    fi
    mkdir -p "$(dirname "$DOCKER_APT_PIN_FILE")"
    printf '%s\n' "$want" > "$DOCKER_APT_PIN_FILE"
    echo "→ Docker apt pin set: engine ${DOCKER_MAJOR}.x, compose ${DOCKER_COMPOSE_MAJOR}.x"
}
