#!/bin/bash
# Build-time service step. The shared build runs every script under
# /usr/libexec/ultus-atomic/build.d/ in name order, so the service stack's
# account and enablement travel with modules/services.
set -ouex pipefail

# The containers write as uid 1001 inside the rootful store, so the host account
# that owns /var/srv/forgejo and /var/srv/gitout carries the same id. No
# subordinate range: the Quadlets run rootful, not rootless. login.defs would
# allocate one anyway, and a stray range invites a rootless run of this account.
groupadd -g 1001 services
useradd -u 1001 -g services -M -d /var/lib/services -s /sbin/nologin \
  -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 \
  -c "ultus service stack" services

# A Quadlet-generated unit cannot be enabled; the generator applies its
# [Install] at boot. Only the plain units and timers are enabled here, and each
# is asserted in the same pass.
units=(
  gitout.timer
  ultus-ingress.service
  # The agent workloads carry --label io.containers.autoupdate=registry and the
  # Quadlets carry AutoUpdate=registry, so nothing pulls without this timer.
  podman-auto-update.timer
)
systemctl enable "${units[@]}"
for unit in "${units[@]}"; do
  enabled=$(systemctl is-enabled "$unit" || true)
  [[ $enabled == enabled ]] || {
    echo "$unit is not enabled (got: ${enabled:-nothing}); it would never run on the host" >&2
    exit 1
  }
done

# The generator reads this directory at boot, and a missing file produces no
# unit and no error, so assert what this module ships.
for quadlet in forgejo.container gitout.container; do
  [[ -f /usr/share/containers/systemd/$quadlet ]] || {
    echo "$quadlet is missing from the image; no service would start" >&2
    exit 1
  }
done
