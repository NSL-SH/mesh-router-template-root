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
# pin slowly turns back into "no security updates". Trello #1122: an Uptime Kuma
# monitor compares Docker's latest major with the values in this file.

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
