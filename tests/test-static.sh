#!/usr/bin/env bash
# tests/test-static.sh — cheap sanity checks for the image definition.
# The base tag and the package manifest are gates here; the image build and
# tests/verify-image.sh prove the resolved package set.

set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
failures=0

if [[ ! -f $repo_root/Containerfile ]]; then
  echo "FAIL Containerfile is missing" >&2
  failures=$((failures + 1))
else
  # The base floats on one approved repository and tag. A pinned digest would
  # block the weekly rebuild-and-promote path (#195).
  base_re='^FROM registry\.fedoraproject\.org/fedora-bootc:latest$'
  for cf in "$repo_root"/Containerfile*; do
    [[ -f $cf ]] || continue
    name=${cf##*/}
    if grep -q 'ARG BASE_IMAGE' "$cf"; then
      echo "FAIL ${name} still declares BASE_IMAGE; the base must be a literal FROM" >&2
      failures=$((failures + 1))
      continue
    fi
    total=$(grep -cE '^FROM ' "$cf" || true)
    scratch=$(grep -cE '^FROM scratch( AS [A-Za-z0-9_.-]+)?$' "$cf" || true)
    approved=$(grep -cE "$base_re" "$cf" || true)
    if ((total != scratch + approved)); then
      echo "FAIL ${name} has ${total} FROM lines but ${scratch} scratch and ${approved} approved base lines; every base must be registry.fedoraproject.org/fedora-bootc:latest" >&2
      failures=$((failures + 1))
    else
      echo "ok   ${name} uses only scratch stages and the approved base tag"
    fi
  done
fi

# Every Containerfile carries the same base tag.
mapfile -t base_tags < <(grep -hoE '^FROM registry\.fedoraproject\.org/fedora-bootc:latest$' "$repo_root"/Containerfile* | sort -u)
if ((${#base_tags[@]} != 1)); then
  echo "FAIL the Containerfiles do not share one base tag" >&2
  failures=$((failures + 1))
else
  echo "ok   every Containerfile carries the same base tag"
fi

# The floating model forbids a digest in the image definition.
digest_hits=$(grep -lE '@sha256:[0-9a-f]{64}' "$repo_root"/Containerfile* 2>/dev/null || true)
if [[ -n $digest_hits ]]; then
  echo "FAIL a digest pin reappeared in a Containerfile:"$'\n'"$digest_hits" >&2
  failures=$((failures + 1))
else
  echo "ok   no Containerfile carries an image digest"
fi

manifest=$repo_root/manifests/packages-common.txt
if [[ ! -f $manifest ]]; then
  echo "FAIL manifests/packages-common.txt is missing" >&2
  failures=$((failures + 1))
else
  bad_lines=$(grep -nEv '^[[:space:]]*(#.*)?$|^[A-Za-z0-9][A-Za-z0-9+._-]*$' "$manifest" || true)
  if [[ -n $bad_lines ]]; then
    echo "FAIL packages-common.txt has non-package lines:"$'\n'"$bad_lines" >&2
    failures=$((failures + 1))
  else
    echo "ok   packages-common.txt is one package per line"
  fi
fi

# The server image installs packages-common.txt plus packages-server.txt. A
# desktop package left in the base ships Steam and an X server to a headless
# box, so name the failure here rather than in an image build.
server_manifest=$repo_root/manifests/packages-server.txt
desktop_manifest_early=$repo_root/manifests/packages-desktop.txt
overlap=$(grep -Ev '^[[:space:]]*(#.*)?$' "$desktop_manifest_early" |
  while read -r name; do grep -qx "$name" "$repo_root/manifests/packages-common.txt" && echo "$name"; done) || true
if [[ ! -f $server_manifest ]]; then
  echo "FAIL manifests/packages-server.txt is missing" >&2
  failures=$((failures + 1))
elif [[ -n $overlap ]]; then
  echo "FAIL packages-common.txt still names desktop packages:"$'\n'"$overlap" >&2
  failures=$((failures + 1))
elif ! grep -qx 'tailscale' "$repo_root/manifests/packages-common.txt"; then
  echo "FAIL packages-common.txt does not name tailscale, so the server ships no tailnet" >&2
  failures=$((failures + 1))
elif ! grep -qx 'restic' "$server_manifest"; then
  echo "FAIL packages-server.txt does not name restic" >&2
  failures=$((failures + 1))
else
  echo "ok   the base names tailscale and no desktop package, and the server names restic"
fi

# Every Containerfile runs build/common.sh, so an enable there reaches all
# three roles. A module-level enable would leave one role without a daemon,
# which only the image gate would catch (#151).
if ! grep -qx 'systemctl enable tailscaled.service' "$repo_root/build/common.sh"; then
  echo "FAIL build/common.sh does not enable tailscaled.service for every image" >&2
  failures=$((failures + 1))
elif ! grep -qF 'systemctl is-enabled tailscaled.service' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh does not check that tailscaled.service is enabled" >&2
  failures=$((failures + 1))
else
  echo "ok   every image enables tailscaled.service, and the image gate checks it"
fi

# The server runs its agents as a dedicated rootless user. A missing linger flag
# means no runtime directory, so rootless Podman cannot start; a missing range
# means containers cannot map their own users. Both are silent at build time, so
# name them here.
server_hook=$repo_root/modules/server/usr/libexec/ultus-atomic/build.d/50-server.sh
prepare_unit=$repo_root/modules/server/usr/lib/systemd/system/ultus-data-prepare.service
if ! grep -qF 'useradd -u 1000 -g agents' "$server_hook"; then
  echo "FAIL the server hook does not create the agents user with uid 1000" >&2
  failures=$((failures + 1))
elif ! grep -qF 'var/lib/systemd/linger/agents' "$server_hook"; then
  echo "FAIL the server hook does not write the linger flag, so rootless podman cannot start" >&2
  failures=$((failures + 1))
elif ! grep -qF 'usermod --add-subuids 100000-165535 --add-subgids 100000-165535 agents' "$server_hook"; then
  echo "FAIL the server hook does not give agents a subordinate range" >&2
  failures=$((failures + 1))
elif ! grep -qF -- '-K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0' "$server_hook"; then
  echo "FAIL useradd keeps login.defs subuid allocation, so agents gets two ranges" >&2
  failures=$((failures + 1))
elif ! grep -qF 'ConditionPathIsMountPoint=/var/srv' "$prepare_unit"; then
  echo "FAIL ultus-data-prepare.service does not refuse an unmounted /var/srv" >&2
  failures=$((failures + 1))
elif ! grep -qF 'gitout.timer' "$repo_root/tests/verify-image.sh" ||
     ! grep -qF 'getent passwd services' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh does not assert the services account or the service timers" >&2
  failures=$((failures + 1))
elif ! grep -qF 'ULTUS_SERVICES:ok' "$repo_root/tests/vm/boot-smoke-server.sh"; then
  echo "FAIL the server boot test does not prove the Quadlet generator produced the service units" >&2
  failures=$((failures + 1))
else
  echo "ok   the server hook creates agents with a range and linger, and the prepare unit refuses an unmounted disk"
fi

for pair in 'opencode-env.service:opencode' 'hermes-env.service:hermes'; do
  unit=${pair%%:*}
  role=${pair##*:}
  if ! grep -qF "/usr/libexec/ultus/ultus-env ${role}" \
      "$repo_root/modules/server/usr/lib/systemd/system/${unit}"; then
    echo "FAIL ${unit} does not derive the ${role} environment" >&2
    failures=$((failures + 1))
  else
    echo "ok   ${unit} derives the ${role} environment"
  fi
done

# `serve --service` ignores OPENCODE_PASSWORD and reads the basic-auth password
# from service.json on the data disk. A unit that starts the server without
# seeding that file comes up with a random password, so the operator and Hermes
# cannot log in. Name the seed, its source and the API the boot test drives, so a
# dropped line reds here instead of at the end of a long boot.
opencode_unit=$repo_root/modules/server/usr/lib/systemd/system/opencode.service
hermes_unit=$repo_root/modules/server/usr/lib/systemd/system/hermes.service
service_config=$repo_root/modules/server/usr/libexec/ultus/opencode-service-config
server_boot_test=$repo_root/tests/vm/boot-smoke-server.sh
if ! grep -qF 'ExecStartPre=/usr/libexec/ultus/opencode-service-config' "$opencode_unit" ||
   ! grep -qF 'serve --service' "$opencode_unit" ||
   ! grep -qF 'jq --arg password "$OPENCODE_PASSWORD"' "$service_config" ||
   ! grep -qF 'ULTUS_SERVICE_PASSWORD:(ok|mismatch|missing)' "$server_boot_test" ||
   ! grep -qF '/api/session' "$server_boot_test"; then
  echo "FAIL opencode.service does not seed service.json from OPENCODE_PASSWORD before serve --service" >&2
  failures=$((failures + 1))
else
  echo "ok   opencode.service seeds the service password from the secret"
fi

# A hosted runner has no /dev/kvm, and OpenCode's runtime aborts under QEMU TCG
# (run 45780444809, trap invalid opcode), so the session assertions must state
# their skip instead of failing the job. A text check alone would pass for a
# branch that skipped unconditionally, so pin the guard's body, its single
# assignment, both markers, and the KVM probes that must stay beside them
# (#164).
session_guard_ok=0
if [[ $(grep -cF 'session_skip=1' "$server_boot_test") == 1 ]] &&
   awk '/^if \[\[ \$accel != kvm \]\]; then$/ { getline; if ($0 == "  session_skip=1") found = 1 }
        END { exit found ? 0 : 1 }' "$server_boot_test" &&
   grep -qF 'ULTUS_SESSION:skipped-tcg' "$server_boot_test" &&
   grep -qF 'ULTUS_SESSION_READ:skipped-tcg' "$server_boot_test" &&
   grep -qF '"$session_read_marker"' "$server_boot_test" &&
   grep -qF 'ULTUS_SESSION:(ok|missing)' "$server_boot_test" &&
   grep -qF 'ULTUS_SESSION_READ:(ok|missing)' "$server_boot_test"; then
  session_guard_ok=1
fi
if ((session_guard_ok == 0)); then
  echo "FAIL boot-smoke-server.sh does not skip the session assertions only on TCG, or lost the KVM probes" >&2
  failures=$((failures + 1))
else
  echo "ok   the server boot test skips the session API on TCG and says so"
fi

# The workloads float on tags. A digest record would pin what the design moves
# by pull (#195), so the workload references must be tag-based end to end: the
# two units, the workload Containerfile, the server boot smoke, the workload
# workflow, and the workload healthcheck.
#
# The workload Containerfile is not under the repo root, so the Containerfile*
# single-base rule above never sees it: it uses a different base and is checked
# separately here.
workload_containerfile=$repo_root/containers/opencode/Containerfile
workload_workflow=$repo_root/.github/workflows/workload-image.yml
workload_healthcheck=$repo_root/containers/opencode/healthcheck.sh
workload_files=(
  "$opencode_unit"
  "$hermes_unit"
  "$workload_containerfile"
  "$server_boot_test"
  "$workload_workflow"
  "$workload_healthcheck"
)
digest_refs=$(grep -hE '@sha256:[0-9a-f]{64}' "${workload_files[@]}" || true)
workload_tag=$(grep -hoE '^Environment=OPENCODE_IMAGE=[^ ]+:prod$' "$opencode_unit" | sed 's/^Environment=OPENCODE_IMAGE=//')
if [[ -e $repo_root/containers/opencode/digest || -e $repo_root/containers/hermes/digest ]]; then
  echo "FAIL a workload digest record survives; the workloads float (#195)" >&2
  failures=$((failures + 1))
elif [[ -n $digest_refs ]]; then
  echo "FAIL a workload reference still pins a digest: ${digest_refs}" >&2
  failures=$((failures + 1))
elif [[ -z $workload_tag ]]; then
  echo "FAIL opencode.service does not float its image on the :prod tag" >&2
  failures=$((failures + 1))
elif ! grep -qE '^Environment=HERMES_IMAGE=[^ ]+:latest$' "$hermes_unit"; then
  echo "FAIL hermes.service does not float its image on a :latest tag" >&2
  failures=$((failures + 1))
elif ! grep -qxF "devbox_image=${workload_tag}" "$server_boot_test"; then
  echo "FAIL the server boot smoke does not run the same floating image as opencode.service" >&2
  failures=$((failures + 1))
elif ! grep -qF -- '--label io.containers.autoupdate=registry' "$opencode_unit"; then
  echo "FAIL opencode.service does not opt its container into podman auto-update" >&2
  failures=$((failures + 1))
elif ! grep -qF -- '--label io.containers.autoupdate=registry' "$hermes_unit"; then
  echo "FAIL hermes.service does not opt its container into podman auto-update" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'FROM registry.fedoraproject.org/fedora-toolbox:latest' "$workload_containerfile"; then
  echo "FAIL containers/opencode/Containerfile does not float its base on the fedora-toolbox:latest tag" >&2
  failures=$((failures + 1))
elif grep -qE '^ARG BASE=' "$workload_containerfile"; then
  echo "FAIL containers/opencode/Containerfile hides the base behind an ARG, which no reader can resolve" >&2
  failures=$((failures + 1))
else
  echo "ok   every workload reference floats on tags, matches the unit, and opts into podman auto-update"
fi

# The workload image builds in its own workflow, and that workflow must not
# publish: nothing publishes before the #154 gate passes (#185).
if [[ ! -f $workload_workflow ]]; then
  echo "FAIL .github/workflows/workload-image.yml is missing" >&2
  failures=$((failures + 1))
elif ! grep -qF 'containers/opencode/**' "$workload_workflow"; then
  echo "FAIL the workload workflow is not path-filtered on containers/opencode" >&2
  failures=$((failures + 1))
elif ! grep -qF 'podman build -t localhost/ultus-opencode:ci containers/opencode' "$workload_workflow"; then
  echo "FAIL the workload workflow does not build the workload image" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tests/workload-image-smoke.sh localhost/ultus-opencode:ci' "$workload_workflow"; then
  echo "FAIL the workload workflow does not smoke the image it builds" >&2
  failures=$((failures + 1))
elif grep -qE 'podman push|docker push|podman login|docker login' "$workload_workflow"; then
  echo "FAIL the workload workflow publishes or logs in; nothing publishes before the #154 gate" >&2
  failures=$((failures + 1))
else
  echo "ok   the workload workflow builds and smokes the image and never publishes"
fi

# One fragment per exposed surface. Ingress, health and backup read these, so a
# duplicate listen port, an unknown key, a relative health path, or a quiesced
# service with no unit must fail here instead of at the first boot.
services_dirs=("$repo_root"/modules/*/usr/share/ultus/services.d)
fragments=()
for dir in "${services_dirs[@]}"; do
  [[ -d $dir ]] || continue
  for fragment in "$dir"/*.conf; do
    [[ -f $fragment ]] && fragments+=("$fragment")
  done
done
fragment_key() { sed -n "s/^$2=//p" "$1"; }
fragment_fail=0
declared_pairs=()
if ((${#fragments[@]} == 0)); then
  echo "FAIL no services.d fragment exists, so ingress and health would name no surface" >&2
  failures=$((failures + 1))
  fragment_fail=1
fi
for fragment in "${fragments[@]}"; do
  file=${fragment#"$repo_root"/}
  for key in name listen_port target_port health_path quiesce; do
    count=$(grep -cE "^${key}=" "$fragment" || true)
    if ((count > 1)); then
      echo "FAIL ${file} declares ${key} more than once" >&2
      fragment_fail=1
    fi
  done
  unknown=$(grep -vE '^[[:space:]]*(#|$)' "$fragment" |
    grep -vE '^(name|listen_port|target_port|health_path|quiesce)=' || true)
  if [[ -n $unknown ]]; then
    echo "FAIL ${file} carries a key the readers ignore:"$'\n'"$unknown" >&2
    fragment_fail=1
  fi
  name=$(fragment_key "$fragment" name)
  listen=$(fragment_key "$fragment" listen_port)
  target=$(fragment_key "$fragment" target_port)
  health=$(fragment_key "$fragment" health_path)
  quiesce=$(fragment_key "$fragment" quiesce)
  if [[ -z $name ]]; then
    echo "FAIL ${file} declares no name, so a failed probe cannot name its unit" >&2
    fragment_fail=1
  fi
  for pair in "listen_port:${listen}" "target_port:${target}"; do
    key=${pair%%:*} value=${pair#*:}
    if [[ ! $value =~ ^[0-9]+$ ]] || ((value < 1 || value > 65535)); then
      echo "FAIL ${file} has no valid ${key} (got: ${value:-nothing})" >&2
      fragment_fail=1
    fi
  done
  if [[ -n $health && $health != /* ]]; then
    echo "FAIL ${file} health_path is not absolute (got: ${health})" >&2
    fragment_fail=1
  fi
  if [[ -n $quiesce && $quiesce != true && $quiesce != false ]]; then
    echo "FAIL ${file} quiesce is neither true nor false (got: ${quiesce})" >&2
    fragment_fail=1
  fi
  if [[ $quiesce == true ]] && ! find "$repo_root/modules" \
      -name "${name}.service" -o -name "${name}.container" | grep -q .; then
    echo "FAIL ${file} quiesces ${name}, but no module ships ${name}.service or ${name}.container" >&2
    fragment_fail=1
  fi
  declared_pairs+=("${listen}:${target}")
done
duplicate_ports=$(for fragment in "${fragments[@]}"; do fragment_key "$fragment" listen_port; done |
  sort | uniq -d | tr '\n' ' ')
if [[ -n ${duplicate_ports// /} ]]; then
  echo "FAIL two fragments share a listen_port: ${duplicate_ports}" >&2
  fragment_fail=1
fi

# Every loopback publish must have a fragment, because the tailnet only reaches
# a port ingress mounts. The tailnet listen port is independent of the loopback
# one, so the shared key is the target. A fragment whose target has no publish
# serves a dead port, so both directions are checked.
declared_targets=()
for pair in "${declared_pairs[@]}"; do
  declared_targets+=("${pair#*:}")
done
published_targets=()
while IFS= read -r pair; do
  published_targets+=("${pair#*:}")
done < <(
  {
    grep -rhoE -- '-p 127\.0\.0\.1:[0-9]+:[0-9]+' "$repo_root/modules" || true
    grep -rhoE '^PublishPort=127\.0\.0\.1:[0-9]+:[0-9]+' "$repo_root/modules" || true
  } | sed -E 's/.*127\.0\.0\.1:[0-9]+://' | sort -u
)
for target in "${published_targets[@]}"; do
  if [[ " ${declared_targets[*]} " != *" $target "* ]]; then
    echo "FAIL loopback target ${target} has no fragment, so the tailnet never reaches it" >&2
    fragment_fail=1
  fi
done
for target in "${declared_targets[@]}"; do
  if [[ " ${published_targets[*]} " != *" $target "* ]]; then
    echo "FAIL a fragment targets ${target}, but nothing publishes that loopback port" >&2
    fragment_fail=1
  fi
done

tailnet_unit=$repo_root/modules/server/usr/lib/systemd/system/ultus-tailnet.service
tailnet_script=$repo_root/modules/server/usr/libexec/ultus/ultus-tailnet
ingress_unit=$repo_root/modules/server/usr/lib/systemd/system/ultus-ingress.service
ingress_script=$repo_root/modules/server/usr/libexec/ultus/ultus-ingress
if ((fragment_fail)); then
  failures=$((failures + 1))
elif grep -qF -- 'tailscale serve ' "$tailnet_script"; then
  echo "FAIL ultus-tailnet still publishes a surface; the join must be join-only" >&2
  failures=$((failures + 1))
elif ! grep -qx 'hostname=ultus-server' "$tailnet_script"; then
  echo "FAIL the tailnet script does not join as ultus-server" >&2
  failures=$((failures + 1))
elif ! grep -qF -- '--hostname="$hostname"' "$tailnet_script"; then
  echo "FAIL the tailnet join does not pass the host name" >&2
  failures=$((failures + 1))
elif ! grep -qF 'RequiresMountsFor=/var/srv' "$tailnet_unit"; then
  echo "FAIL ultus-tailnet.service can run before the data disk is mounted" >&2
  failures=$((failures + 1))
elif ! grep -qx 'Before=ultus-ingress.service' "$tailnet_unit"; then
  echo "FAIL ultus-tailnet.service is not ordered before ultus-ingress.service" >&2
  failures=$((failures + 1))
elif ! grep -qF 'RequiresMountsFor=/var/srv' "$ingress_unit"; then
  echo "FAIL ultus-ingress.service can publish before the data disk is mounted" >&2
  failures=$((failures + 1))
elif ! grep -qx 'RemainAfterExit=yes' "$ingress_unit"; then
  echo "FAIL ultus-ingress.service is not a one-shot state marker" >&2
  failures=$((failures + 1))
elif ! grep -qF 'After=var-srv.mount ultus-tailnet.service' "$ingress_unit"; then
  echo "FAIL ultus-ingress.service can run before the tailnet join" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tailscale serve status --json' "$ingress_script"; then
  echo "FAIL ultus-ingress does not read the live serve table" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tailscale serve reset' "$ingress_script"; then
  echo "FAIL ultus-ingress never resets a removed fragment" >&2
  failures=$((failures + 1))
elif ! check_line=$(grep -n 'tailscale serve status --json' "$ingress_script" | head -1 | cut -d: -f1) ||
     ! reset_line=$(grep -n 'tailscale serve reset' "$ingress_script" | head -1 | cut -d: -f1) ||
     ((check_line > reset_line)); then
  echo "FAIL ultus-ingress resets the serve table before it checks for a hand-added mount" >&2
  failures=$((failures + 1))
elif ! grep -qF 'http://127.0.0.1:${target_for[$listen]}' "$ingress_script"; then
  echo "FAIL ultus-ingress can render a target on a wired interface" >&2
  failures=$((failures + 1))
else
  echo "ok   the fragments parse, the join is join-only, and ingress publishes them after its foreign-mount check"
fi

# Both services are Quadlets, so the definition is image-baked and a service
# change is a host rebuild. A digest pin, a credentials file in the unit
# environment, or a publish on a wired interface is a design violation, not a
# style nit. forgejo-config is the one writer of app.ini, so its mode and
# ownership checks are pinned here too.
services_systemd=$repo_root/modules/services/usr/share/containers/systemd
forgejo_quadlet=$services_systemd/forgejo.container
gitout_quadlet=$services_systemd/gitout.container
gitout_timer=$repo_root/modules/services/usr/lib/systemd/system/gitout.timer
forgejo_config=$repo_root/modules/services/usr/libexec/ultus/forgejo-config
quadlet_fail=0
for quadlet in "$forgejo_quadlet" "$gitout_quadlet"; do
  file=${quadlet#"$repo_root"/}
  if [[ ! -f $quadlet ]]; then
    echo "FAIL ${file} is missing" >&2
    quadlet_fail=1
    continue
  fi
  for key in 'AutoUpdate=registry' 'RequiresMountsFor=/var/srv'; do
    if ! grep -qxF "$key" "$quadlet"; then
      echo "FAIL ${file} does not set ${key}" >&2
      quadlet_fail=1
    fi
  done
  if ! grep -qF 'ultus-data-prepare.service' "$quadlet"; then
    echo "FAIL ${file} can start before ultus-data-prepare.service creates its tree" >&2
    quadlet_fail=1
  fi
  if grep -qE '^EnvironmentFile=' "$quadlet"; then
    echo "FAIL ${file} puts a credentials file in systemd's unit environment" >&2
    quadlet_fail=1
  fi
  if grep -qE '^Image=.*@sha256' "$quadlet"; then
    echo "FAIL ${file} pins an image digest" >&2
    quadlet_fail=1
  fi
  if grep -E '^PublishPort=' "$quadlet" | grep -qvE '^PublishPort=127\.0\.0\.1:'; then
    echo "FAIL ${file} publishes a surface on a wired interface" >&2
    quadlet_fail=1
  fi
done
for pair in 'Image=codeberg.org/forgejo/forgejo:17' \
            'PublishPort=127.0.0.1:3000:3000' \
            'Volume=/var/srv/forgejo:/data:Z' \
            'Environment=USER_UID=1001' \
            'Environment=USER_GID=1001' \
            'ConditionPathExists=/var/srv/forgejo/secrets.env' \
            'ExecStartPre=/usr/libexec/ultus/forgejo-config'; do
  if ! grep -qxF "$pair" "$forgejo_quadlet" 2>/dev/null; then
    echo "FAIL forgejo.container does not carry: ${pair}" >&2
    quadlet_fail=1
  fi
done
for pair in 'Image=docker.io/jakewharton/gitout:latest' \
            'Volume=/var/srv/gitout/repos:/data:Z' \
            'Volume=/var/srv/gitout/config.toml:/config/config.toml:ro,Z' \
            'Environment=PUID=1001' \
            'Environment=PGID=1001' \
            'ConditionPathExists=/var/srv/gitout/config.toml' \
            'Type=oneshot'; do
  if ! grep -qxF "$pair" "$gitout_quadlet" 2>/dev/null; then
    echo "FAIL gitout.container does not carry: ${pair}" >&2
    quadlet_fail=1
  fi
done
if grep -qF '[Install]' "$gitout_quadlet" 2>/dev/null; then
  echo "FAIL gitout.container installs itself, so boot would run the sync" >&2
  quadlet_fail=1
fi
for pair in 'OnCalendar=daily' 'Persistent=true' 'WantedBy=timers.target'; do
  if ! grep -qxF "$pair" "$gitout_timer" 2>/dev/null; then
    echo "FAIL gitout.timer does not carry: ${pair}" >&2
    quadlet_fail=1
  fi
done
if [[ ! -f $forgejo_config ]]; then
  echo "FAIL forgejo-config is missing, so Forgejo would start with no app.ini" >&2
  quadlet_fail=1
elif ! grep -qF "stat -c '%a %U'" "$forgejo_config" ||
     ! grep -qF 'must not contain # or ;' "$forgejo_config" ||
     ! grep -qxF 'chmod 0600 "$tmp"' "$forgejo_config" ||
     ! grep -qxF 'chown 1001:1001 "$tmp"' "$forgejo_config" ||
     ! grep -qF 'install -d -m 0755 -o 1001 -g 1001 "$data/gitea"' "$forgejo_config" ||
     ! grep -qF 'gitea/conf/app.ini' "$forgejo_config"; then
  echo "FAIL forgejo-config does not fail closed, own the tree Forgejo writes, or render the app.ini path" >&2
  quadlet_fail=1
fi
if ((quadlet_fail)); then
  failures=$((failures + 1))
else
  echo "ok   both Quadlets float, publish only on loopback, and forgejo-config fails closed"
fi

# The backup's whole point is the data disk, and /var/srv is a plain directory on
# the OS disk when the mount fails. A backup of that stores an empty tree that
# restores as a wiped box, so the unit must refuse it. The credentials stay out
# of systemd's unit environment: `systemctl show` publishes that to any user.
# Quiesce, probing and draining all read the same fragments, so no central unit
# names a service.
server_units=$repo_root/modules/server/usr/lib/systemd/system
backup_unit=$server_units/ultus-backup.service
backup_script=$repo_root/modules/server/usr/libexec/ultus/ultus-backup
health_script=$repo_root/modules/server/usr/libexec/ultus/ultus-health
prepare_script=$repo_root/modules/server/usr/libexec/ultus/ultus-data-prepare
window_script=$repo_root/modules/server/usr/libexec/ultus/ultus-update-window
fragments_lib=$repo_root/modules/server/usr/libexec/ultus/lib/fragments.sh
dropin=$server_units/bootc-fetch-apply-updates.service.d/download-only.conf
if ! grep -qF 'ConditionPathIsMountPoint=/var/srv' "$backup_unit"; then
  echo "FAIL ultus-backup.service would back up an unmounted /var/srv" >&2
  failures=$((failures + 1))
elif grep -qE '^EnvironmentFile=' "$backup_unit" "$server_units/ultus-backup-forget.service"; then
  echo "FAIL a backup unit puts the repository credentials in systemd's unit environment" >&2
  failures=$((failures + 1))
elif ! grep -qF -- '--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune' "$backup_script"; then
  echo "FAIL ultus-backup does not apply the operator's retention policy" >&2
  failures=$((failures + 1))
elif grep -qE '^Exec(StartPre|StopPost)=' "$backup_unit"; then
  echo "FAIL ultus-backup.service names a service instead of reading the quiesce fragments" >&2
  failures=$((failures + 1))
elif [[ ! -f $fragments_lib ]]; then
  echo "FAIL the shared fragment reader is missing, so each unit would parse the format itself" >&2
  failures=$((failures + 1))
elif ! grep -qF 'lib/fragments.sh' "$backup_script" ||
     ! grep -qF 'trap restore EXIT' "$backup_script" ||
     ! grep -qF '/var/srv/forgejo' "$backup_script" ||
     ! grep -qF '/var/srv/gitout' "$backup_script"; then
  echo "FAIL ultus-backup does not quiesce from the fragments, restore on every exit path, or cover the service trees" >&2
  failures=$((failures + 1))
elif ! grep -qF 'lib/fragments.sh' "$health_script" ||
     grep -qE 'opencode|hermes' "$health_script"; then
  echo "FAIL ultus-health does not probe the surfaces the fragments declare" >&2
  failures=$((failures + 1))
elif grep -qE 'opencode|hermes' "$window_script" ||
     ! grep -qF 'lib/fragments.sh' "$window_script" ||
     ! grep -qF 'systemctl stop "${units[@]}"' "$window_script" ||
     ! grep -qF 'systemctl start "${units[@]}"' "$window_script"; then
  echo "FAIL the update window names a service instead of draining and restarting the quiesced fragments" >&2
  failures=$((failures + 1))
elif ! grep -qF '/var/srv/forgejo' "$prepare_script" ||
     ! grep -qF '/var/srv/gitout' "$prepare_script" ||
     ! grep -qF -- '-o services -g services' "$prepare_script"; then
  echo "FAIL ultus-data-prepare does not create the service trees owned by services" >&2
  failures=$((failures + 1))
elif ! grep -qx 'Environment=RESTIC_CACHE_DIR=/var/lib/ultus/restic-cache' "$backup_unit" ||
     ! grep -qx 'Environment=RESTIC_CACHE_DIR=/var/lib/ultus/restic-cache' "$server_units/ultus-backup-forget.service"; then
  echo "FAIL a restic unit sets no cache directory, so restic exits before it reads the repository" >&2
  failures=$((failures + 1))
elif ! grep -qF 'bootc upgrade --download-only --quiet' "$dropin" ||
     ! grep -qx 'ExecStart=' "$dropin"; then
  echo "FAIL the drop-in does not replace the stock update command with --download-only" >&2
  failures=$((failures + 1))
elif ! grep -qF 'bootc upgrade --from-downloaded --apply' "$window_script"; then
  echo "FAIL the window does not apply the staged deployment" >&2
  failures=$((failures + 1))
else
  echo "ok   the backup, health and window units read the fragments and the prepare unit owns the service trees"
fi

# The NVIDIA variant installs a second manifest (#72). The shared image reads
# only packages-common.txt, so the variant names its own file through
# PACKAGE_MANIFEST_EXTRA. Losing either half of that wiring still builds an
# image: it just ships none of the variant's userspace or akmod packages. The
# akmod build set is named here because the image build compiles the module,
# and the build fails there without a compiler and matching headers.
variant_manifest=$repo_root/manifests/packages-nvidia.txt
variant_containerfile=$repo_root/Containerfile.nvidia
variant_build_deps=(akmod-nvidia akmods kernel-devel-matched gcc make)
missing_deps=()
for dep in "${variant_build_deps[@]}"; do
  grep -qx "$dep" "$variant_manifest" 2>/dev/null || missing_deps+=("$dep")
done
if [[ ! -f $variant_manifest ]]; then
  echo "FAIL manifests/packages-nvidia.txt is missing" >&2
  failures=$((failures + 1))
elif ((${#missing_deps[@]} > 0)); then
  echo "FAIL packages-nvidia.txt no longer names the akmod build set: ${missing_deps[*]}" >&2
  failures=$((failures + 1))
elif ! grep -qE '^[[:space:]]+PACKAGE_MANIFEST_EXTRA=packages-nvidia\.txt([[:space:]]|$)' "$variant_containerfile"; then
  echo "FAIL Containerfile.nvidia does not set PACKAGE_MANIFEST_EXTRA=packages-nvidia.txt, so the variant installs no variant packages" >&2
  failures=$((failures + 1))
elif ! grep -qF 'install_manifest "$extra"' "$repo_root/build/common.sh"; then
  echo "FAIL build/common.sh does not install the caller-named extra manifest" >&2
  failures=$((failures + 1))
elif ! grep -qF 'check-kernel-devel.sh "${kernels[-1]}" "${devels[@]}"' "$repo_root/build/common.sh"; then
  echo "FAIL build/common.sh no longer fails the build when no installed kernel-devel matches the newest kernel" >&2
  failures=$((failures + 1))
elif ! grep -qF 'check-manifest-name.sh "$PACKAGE_MANIFEST_EXTRA"' "$repo_root/build/common.sh"; then
  echo "FAIL build/common.sh does not validate the extra manifest name before installing it" >&2
  failures=$((failures + 1))
elif ! grep -qF 'build-nvidia-modules.sh' "$repo_root/build/common.sh"; then
  echo "FAIL build/common.sh does not compile the akmod during the image build" >&2
  failures=$((failures + 1))
elif ! grep -qF 'rpm -q akmod-nvidia >/dev/null 2>&1' "$repo_root/build/common.sh"; then
  echo "FAIL build/common.sh compiles the akmod without a guard, so the shared image would run it" >&2
  failures=$((failures + 1))
elif grep -qF 'PACKAGE_MANIFEST_EXTRA' "$repo_root/Containerfile"; then
  echo "FAIL Containerfile sets PACKAGE_MANIFEST_EXTRA, so the shared image would install a variant manifest" >&2
  failures=$((failures + 1))
else
  echo "ok   the NVIDIA variant names its own manifest and the shared image does not"
fi

# Each host copies its module trees by name, so a host cannot inherit another
# host's module. build/common.sh copies whatever /ctx/modules/* it finds, so a
# COPY that drifts silently ships the wrong role.
ctx_trees=$(grep -oE '^COPY (build|manifests|overlay) ' "$repo_root/Containerfile")
for cf in "$repo_root"/Containerfile*; do
  [[ -f $cf ]] || continue
  name=${cf##*/}
  trees=$(grep -oE '^COPY (build|manifests|overlay) ' "$cf")
  mapfile -t module_copies < <(grep -E '^COPY modules([ /]|$)' "$cf" || true)
  case $name in
    Containerfile|Containerfile.nvidia) expected='COPY modules/desktop /modules/desktop' ;;
    Containerfile.server) expected='COPY modules/server /modules/server COPY modules/services /modules/services' ;;
    *) expected= ;;
  esac
  copies=$(printf '%s ' "${module_copies[@]:-}")
  if [[ $trees != "$ctx_trees" ]]; then
    echo "FAIL ${name} exposes different build-context trees than Containerfile" >&2
    failures=$((failures + 1))
  elif [[ ${copies% } != "$expected" ]]; then
    echo "FAIL ${name} must contain exactly these module copies: ${expected}" >&2
    failures=$((failures + 1))
  fi
done
echo "ok   every Containerfile copies its module trees by name"

# The service stack owns its account and its enablement. A hook that creates the
# wrong uid leaves every service directory owned by nobody, and an unenabled
# unit never runs.
services_hook=$repo_root/modules/services/usr/libexec/ultus-atomic/build.d/60-services.sh
services_dropin=$repo_root/modules/services/usr/lib/systemd/system/podman-auto-update.service.d/rollback.conf
services_hook_fail=0
if [[ ! -f $services_hook ]]; then
  echo "FAIL ${services_hook#"$repo_root"/} is missing, so the services user is never created" >&2
  services_hook_fail=1
elif ! grep -qF 'useradd -u 1001 -g services' "$services_hook"; then
  echo "FAIL the services hook does not create the services user with uid 1001" >&2
  services_hook_fail=1
elif ! grep -qF -- '-K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0' "$services_hook"; then
  echo "FAIL the services hook gives services a subordinate range it never uses" >&2
  services_hook_fail=1
fi
for unit in gitout.timer ultus-ingress.service podman-auto-update.timer; do
  if ! grep -qF "$unit" "$services_hook"; then
    echo "FAIL the services hook never enables ${unit}" >&2
    services_hook_fail=1
  fi
done
if ! grep -qF '[[ -f /usr/share/containers/systemd/$quadlet ]]' "$services_hook" 2>/dev/null; then
  echo "FAIL the services hook does not assert that a shipped Quadlet exists" >&2
  services_hook_fail=1
fi
if [[ ! -f $services_dropin ]]; then
  echo "FAIL the podman-auto-update rollback drop-in is missing" >&2
  services_hook_fail=1
elif ! grep -qx 'ExecStart=' "$services_dropin" ||
     ! grep -qxF 'ExecStart=/usr/bin/podman auto-update --rollback' "$services_dropin"; then
  echo "FAIL the rollback drop-in does not replace the stock command with --rollback" >&2
  services_hook_fail=1
fi
if ((services_hook_fail)); then
  failures=$((failures + 1))
else
  echo "ok   the services hook creates the account, enables the units and asserts the Quadlets"
fi

# The two helpers the variant path adds are decision functions, so exercise
# them here: a matching devel must pass, a mismatched or absent one must fail
# with its message, a manifest name must become a path under manifests/, and a
# path or an empty name must be refused. A behaviour change reds this block
# without needing an image.
kernel_devel_check=$repo_root/build/check-kernel-devel.sh
manifest_name_check=$repo_root/build/check-manifest-name.sh
variant_kernel=7.3.3-300.fc45.x86_64
helpers_ok=0
if bash "$kernel_devel_check" "$variant_kernel" "$variant_kernel" &&
   bash "$manifest_name_check" packages-nvidia.txt | grep -qx '/ctx/manifests/packages-nvidia.txt'; then
  kd_mismatch=$(bash "$kernel_devel_check" "$variant_kernel" 7.2.11-300.fc45.x86_64 2>&1) || kd_mismatch_status=$?
  kd_empty=$(bash "$kernel_devel_check" "$variant_kernel" 2>&1) || kd_empty_status=$?
  mn_slash=$(bash "$manifest_name_check" ../packages-common.txt 2>&1) || mn_slash_status=$?
  mn_empty=$(bash "$manifest_name_check" '' 2>&1) || mn_empty_status=$?
  if [[ ${kd_mismatch_status:-0} -eq 1 && ${kd_empty_status:-0} -eq 1 ]] &&
     [[ ${mn_slash_status:-0} -eq 1 && ${mn_empty_status:-0} -eq 1 ]] &&
     [[ $kd_mismatch == *"does not match the newest kernel $variant_kernel"* ]] &&
     [[ $kd_empty == *'does not match the newest kernel'* ]] &&
     [[ $mn_slash == *'must be a file name in manifests/: ../packages-common.txt'* ]] &&
     [[ $mn_empty == *'must be a file name in manifests/'* ]]; then
    helpers_ok=1
  fi
fi
if ((helpers_ok == 1)); then
  echo "ok   the variant's manifest-name and kernel-devel helpers accept their inputs and refuse the rest"
else
  echo "FAIL build/check-manifest-name.sh or build/check-kernel-devel.sh lost a green or red path, or its message" >&2
  failures=$((failures + 1))
fi

# The module check is the assertion that the image build produced a driver.
# Exercise its green, missing-module, empty-module, and usage paths against a
# scratch tree, so a behaviour change reds without an image.
modules_check=$repo_root/build/check-nvidia-modules.sh
modules_root=$(mktemp -d)
modules_dir=$modules_root/$variant_kernel/extra/nvidia
mkdir -p "$modules_dir"
for module in nvidia nvidia-uvm nvidia-drm nvidia-modeset nvidia-peermem; do
  printf 'module' > "$modules_dir/$module.ko.xz"
done
modules_ok=0
if bash "$modules_check" "$variant_kernel" "$modules_root"; then
  rm "$modules_dir/nvidia-uvm.ko.xz"
  mod_missing=$(bash "$modules_check" "$variant_kernel" "$modules_root" 2>&1) || mod_missing_status=$?
  : > "$modules_dir/nvidia-uvm.ko.xz"
  mod_empty=$(bash "$modules_check" "$variant_kernel" "$modules_root" 2>&1) || mod_empty_status=$?
  bash "$modules_check" >/dev/null 2>&1 || mod_usage_status=$?
  if [[ ${mod_missing_status:-0} -eq 1 && ${mod_empty_status:-0} -eq 1 && ${mod_usage_status:-0} -eq 2 ]] &&
     [[ $mod_missing == *'nvidia-uvm'* && $mod_missing == *"$variant_kernel"* ]] &&
     [[ $mod_empty == *'nvidia-uvm'* ]]; then
    modules_ok=1
  fi
fi
rm -rf "$modules_root"
if ((modules_ok == 1)); then
  echo "ok   the module check accepts a complete set and reds a missing or empty module"
else
  echo "FAIL build/check-nvidia-modules.sh lost its green, red, or usage path" >&2
  failures=$((failures + 1))
fi

# Secure Boot needs no per-machine enrollment only while the base keeps Fedora's
# signed kernel, and the image job is the only place that can see it (#65). Pin
# the call and the issuer: the old base shipped a signed kernel too, so the
# presence of a signature alone would not have caught the swap.
kernel_check=$repo_root/tests/verify-kernel-signature.sh
if [[ ! -f $repo_root/tests/pe-signature.py ]] ||
   ! grep -qF 'tests/verify-kernel-signature.sh' "$repo_root/tests/verify-image.sh" ||
   ! grep -qF 'exactly one certificate' "$kernel_check" ||
   ! grep -qF 'CN=fedoraca' "$kernel_check" ||
   ! grep -qF 'CN=kernel-signer' "$kernel_check"; then
  echo "FAIL nothing checks that the image's kernel is signed by Fedora, so a base bump could break Secure Boot silently" >&2
  failures=$((failures + 1))
else
  echo "ok   the image job checks that the kernel is signed by Fedora"
fi

# The dotfiles install their npm globals only when npm exists, and TypeScript
# type stripping needs Node 22.18 (#67). Pin both probes and the 22.18 floor, so
# a later edit cannot drop the contract or the packages behind it quietly.
if ! grep -qF 'node --version' "$repo_root/tests/verify-image.sh" ||
   ! grep -qF 'npm --version' "$repo_root/tests/verify-image.sh" ||
   ! grep -qF 'node_minor < 18' "$repo_root/tests/verify-image.sh" ||
   ! grep -qF 'node_major < 22' "$repo_root/tests/verify-image.sh" ||
   ! grep -qx 'nodejs' "$repo_root/manifests/packages-desktop.txt" ||
   ! grep -qx 'nodejs-npm' "$repo_root/manifests/packages-desktop.txt"; then
  echo "FAIL the image does not prove Node 22.18 and npm run, so the dotfiles npm globals could be skipped at first login" >&2
  failures=$((failures + 1))
else
  echo "ok   the image proves Node 22.18 and npm run for the dotfiles npm globals"
fi

# docs/developer-tooling.md states how a new tool is placed (#80). The rule is
# the deliverable, and the order is the rule, so compare the delivery paths in
# the placement table against the expected sequence. Reordering, removing, or
# rewording a path reds here. Then anchor the test that decides the Homebrew
# row, the support-tier boundary that keeps it narrow, and the record it cites.
# The grandfather row is #82: a Fedora-packaged user CLI the dotfiles already
# deliver keeps its Homebrew delivery until the dotfiles move it, and the
# inventory below the split names every `brew` entry so the row cannot go vague.
tooling_doc=$repo_root/docs/developer-tooling.md
tooling_research=$repo_root/docs/research/2026-11-14-package-delivery-layers.md
tooling_inventory=$repo_root/docs/research/2026-11-14-brewfile-inventory-measurement.md
expected_delivery=$'Image\nImage\nA `podman` container\nFlathub\nHomebrew, from the dotfiles `Brewfile`\nGrandfathered: the dotfiles `Brewfile`, until the dotfiles move it\nThat project\'s devcontainer or a Distrobox'
actual_delivery=$(awk -F'|' '
  /^## How a new tool is placed$/ { inside = 1; next }
  inside && /^## / { inside = 0 }
  inside && /^\|/ {
    cell = $3
    gsub(/^[ \t]+|[ \t]+$/, "", cell)
    if (cell == "Delivery" || cell ~ /^-+$/) next
    print cell
  }' "$tooling_doc" 2>/dev/null || true)
if [[ ! -f $tooling_doc ]] ||
   [[ $actual_delivery != "$expected_delivery" ]] ||
   ! grep -qF 'dnf5 repoquery --available <name>' "$tooling_doc" ||
   ! grep -qF 'Homebrew is the fallback, not the default' "$tooling_doc" ||
   ! grep -qF 'https://docs.brew.sh/Support-Tiers' "$tooling_doc" ||
   ! grep -qF 'Ubuntu within its standard support window or a Homebrew-provided Docker image' "$tooling_doc" ||
   ! grep -qF '[the package-delivery research record](research/2026-11-14-package-delivery-layers.md)' "$tooling_doc" ||
   [[ ! -f $tooling_research ]]; then
  echo "FAIL docs/developer-tooling.md changed the ordered delivery paths, the Homebrew boundary, or the research record it cites" >&2
  failures=$((failures + 1))
else
  echo "ok   docs/developer-tooling.md keeps the ordered delivery paths and the Homebrew boundary"
fi

# The inventory is the other half of #82: every `brew` entry in the dotfiles
# Brewfile gets a row, so the page cannot claim completeness it does not have
# (the claim this check replaced), and the Homebrew row names only the tools
# Fedora 45 does not carry. A dropped row, a renamed row, or a widened Homebrew
# row reds here. The expected names are frozen in Brewfile order on purpose: a
# count alone lets a rename through, and the order is the list's own order.
inventory_rows=$(awk -F'|' '
  /^## The inventory the dotfiles install$/ { inside = 1; next }
  inside && /^## / { inside = 0 }
  inside && /^\|/ {
    cell = $2
    gsub(/^[ \t]+|[ \t]+$/, "", cell)
    if (cell == "Tool" || cell ~ /^-+$/) next
    print cell
  }' "$tooling_doc" 2>/dev/null || true)
inventory_names=$(printf '%s\n' "$inventory_rows" | sed -n 's/^`\(.*\)`$/\1/p')
expected_inventory_names=$'atuin\nazure-cli\nbash-preexec\nchezmoi\ndirenv\ndysk\nfd\ngh\ngit-credential-oauth\nglab\ngo\nrclone\nripgrep\nrestic\nshellcheck\nstarship\nstress-ng\ntealdeer\ntelevision\nugrep\nyq\nzoxide\ncharmbracelet/tap/crush'
if [[ $inventory_names != "$expected_inventory_names" ]] ||
   ! grep -qF '[the inventory measurement](research/2026-11-14-brewfile-inventory-measurement.md)' "$tooling_doc" ||
   ! grep -qF '| `fd`, `starship`, `go` (Fedora'"'"'s `golang`) | Homebrew, through the dotfiles `Brewfile` |' "$tooling_doc" ||
   [[ ! -f $tooling_inventory ]]; then
  echo "FAIL docs/developer-tooling.md no longer inventories the 23 Brewfile names in order, widened the Homebrew row, or dropped the measurement record" >&2
  failures=$((failures + 1))
else
  echo "ok   docs/developer-tooling.md inventories all 23 Brewfile names in order and links the measurement"
fi

# The desktop is one module: manifests/packages-desktop.txt plus modules/desktop/.
# A swap replaces those two paths and a headless build deletes them, so pin the
# seam rather than the product. The invariant: the shared build, the shared
# manifest, the image definition and the image verifier name no desktop product;
# only the module, the tests that exercise it and the documents that describe it
# may. The properties below are the ones any desktop must keep, so they survive
# a swap.
desktop_manifest=$repo_root/manifests/packages-desktop.txt
desktop_overlay=$repo_root/modules/desktop
desktop_names='umbriel|noctalia|noctalia-greeter|xdg-desktop-portal-umbriel|niri|ghostty|luciole|dms|dms-greeter|quickshell|matugen|dux-search|dux-calendar|dux-files'
leaks=
if [[ ! -f $desktop_manifest ]] || [[ ! -d $desktop_overlay ]]; then
  echo "FAIL the desktop module needs both manifests/packages-desktop.txt and modules/desktop/" >&2
  failures=$((failures + 1))
elif ! grep -qx 'install_manifest /ctx/manifests/packages-desktop.txt' "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh"; then
  echo "FAIL the desktop build step does not install the desktop manifest" >&2
  failures=$((failures + 1))
else
  # Reachable shared files only. The changelog records history, so it keeps the
  # old names.
  while IFS= read -r shared; do
    if grep -qE "(^|[^[:alnum:]_-])(${desktop_names})([^[:alnum:]_-]|$)" "$shared"; then
      leaks+="${shared#"$repo_root"/}"$'\n'
    fi
  done < <(
    echo "$repo_root/Containerfile"
    echo "$repo_root/manifests/packages-common.txt"
    echo "$repo_root/tests/verify-image.sh"
    find "$repo_root/build" -type f -print
    find "$repo_root/overlay" -type f -print
    find "$repo_root/modules" -path "$desktop_overlay" -prune -o -type f -print
  )
  if [[ -n $leaks ]]; then
    echo "FAIL the shared build names a desktop product outside the module:" >&2
    printf '%s' "$leaks" >&2
    failures=$((failures + 1))
  else
    echo "ok   no desktop product name leaks outside the module"
  fi
fi

# Session wiring keeps its safety contract: no image-owned unit runs as root or
# as the greeter account, every one is ordered into the session, and the unit the
# preset enables installs into a session target. The image provisions no home on
# first login any more: the compositor and the shell read /etc/xdg defaults, so
# there is no setup condition, timeout or completion marker to retry.
module_units=$(find "$desktop_overlay/usr/lib/systemd" -type f -name '*.service' -path '*/user/*' 2>/dev/null || true)
greeter_user=$(sed -n 's/^user[[:space:]]*=[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
  "$desktop_overlay/usr/share/ultus-atomic/greetd/config.toml" | head -1)
if [[ -z $module_units ]]; then
  echo "FAIL the desktop module ships no user unit" >&2
  failures=$((failures + 1))
elif [[ -z $greeter_user ]]; then
  echo "FAIL the greeter configuration names no account" >&2
  failures=$((failures + 1))
else
  unit_failures=0
  for unit in $module_units; do
    for line in 'ConditionUser=!root' "ConditionUser=!${greeter_user}" 'Before='; do
      grep -q "^${line}" "$unit" || {
        echo "FAIL ${unit#"$repo_root"/} does not carry ${line}" >&2
        unit_failures=1
      }
    done
  done
  if grep -l '^ExecCondition=' $module_units >&2; then
    echo "FAIL a desktop user unit still gates first-login setup on a condition" >&2
    unit_failures=1
  fi
  preset=$desktop_overlay/usr/lib/systemd/user-preset/01-ultus-atomic.preset
  enabled_units=$(awk '$1 == "enable" { print $2 }' "$preset" 2>/dev/null || true)
  if [[ -z $enabled_units ]]; then
    echo "FAIL the desktop preset enables no user unit" >&2
    unit_failures=1
  fi
  for unit in $enabled_units; do
    unit_file=$desktop_overlay/usr/lib/systemd/user/$unit
    if [[ ! -f $unit_file ]] || ! grep -q '^WantedBy=.*\.target$' "$unit_file"; then
      echo "FAIL ${unit} is enabled but installs into no session target" >&2
      unit_failures=1
    fi
  done
  if ((unit_failures == 0)); then
    echo "ok   the desktop units refuse root and the greeter, are ordered, and install into a session target"
  else
    failures=$((failures + 1))
  fi
fi

# First-boot provisioning: the image applies a pinned copy of the dotfiles
# Brewfile. The dotfiles repository is private, so the copy is the pin. These
# checks keep the copy, the generated Flatpak declaration and the two units in
# step. The counts are deliberate: a dotfiles refresh edits them.
brewfile=$repo_root/manifests/Brewfile
first_boot_script=$desktop_overlay/usr/libexec/ultus-atomic/first-boot-tools.sh
first_boot_hook=$desktop_overlay/usr/libexec/ultus-atomic/build.d/55-first-boot-tools.sh
flatpak_preinstall_unit=$desktop_overlay/usr/lib/systemd/system/flatpak-preinstall.service
first_boot_unit=$desktop_overlay/usr/lib/systemd/system/ultus-atomic-first-boot-tools.service
provision_failures=0
for required in "$brewfile" "$first_boot_script" "$first_boot_hook" "$flatpak_preinstall_unit" "$first_boot_unit"; do
  if [[ ! -e $required ]]; then
    echo "FAIL first-boot provisioning is missing ${required#"$repo_root"/}" >&2
    provision_failures=1
  fi
done
if ((provision_failures == 0)); then
  count_stanzas() { awk -v re="^$1 " '$0 ~ re { n++ } END { print n + 0 }' "$brewfile"; }
  brew_count=$(count_stanzas brew)
  cask_count=$(count_stanzas cask)
  npm_count=$(count_stanzas npm)
  flatpak_count=$(count_stanzas flatpak)
  if [[ $brew_count != 22 || $cask_count != 2 || $npm_count != 7 || $flatpak_count != 29 ]]; then
    echo "FAIL manifests/Brewfile changed shape: brew=${brew_count} cask=${cask_count} npm=${npm_count} flatpak=${flatpak_count}" >&2
    provision_failures=1
  fi
  grep -qF 'excluded=(org.mozilla.firefox org.chromium.Chromium io.github.block.Goose)' "$first_boot_hook" || {
    echo "FAIL the Flatpak generator does not skip the RPM duplicates and Goose" >&2
    provision_failures=1
  }
  grep -qF 'for name in "${excluded[@]}"' "$first_boot_hook" || {
    echo "FAIL the Flatpak generator does not consult the exclusion list" >&2
    provision_failures=1
  }
  grep -qF 'Branch=stable' "$first_boot_hook" || {
    echo "FAIL the Flatpak generator does not set the stable branch" >&2
    provision_failures=1
  }
  grep -qF 'systemctl enable flatpak-preinstall.service ultus-atomic-first-boot-tools.service' "$first_boot_hook" || {
    echo "FAIL the first-boot hook does not enable both units" >&2
    provision_failures=1
  }
  for probe in 'HOMEBREW_NO_SUDO=1' 'NPM_CONFIG_PREFIX=' 'HOMEBREW_NO_AUTO_UPDATE=1' 'bundle --file=' '--force' 'first-boot-tools.done'; do
    grep -qF -- "$probe" "$first_boot_script" || {
      echo "FAIL the first-boot script dropped ${probe}" >&2
      provision_failures=1
    }
  done
  # brew bundle always writes Brewfile.lock.json and has no --no-lock switch,
  # so the script must not pass one.
  if grep -qF -- '--no-lock' "$first_boot_script"; then
    echo "FAIL the first-boot script passes --no-lock, which brew bundle rejects" >&2
    provision_failures=1
  fi
  # The completion marker must follow the failure guard, so a failed package
  # cannot look like a finished first boot.
  guard_line=$(grep -nF '(( failed == 0 )) ||' "$first_boot_script" | cut -d: -f1)
  marker_line=$(grep -nF 'date -u +%FT%TZ > "$marker"' "$first_boot_script" | cut -d: -f1)
  if [[ -z $guard_line || -z $marker_line || $guard_line -ge $marker_line ]]; then
    echo "FAIL the first-boot script can write its marker without the failure guard" >&2
    provision_failures=1
  fi
  for unit in "$flatpak_preinstall_unit" "$first_boot_unit"; do
    grep -q '^Restart=on-failure' "$unit" || {
      echo "FAIL ${unit#"$repo_root"/} has no retry" >&2
      provision_failures=1
    }
  done
  grep -qF 'ExecStartPre=/usr/bin/curl' "$flatpak_preinstall_unit" || {
    echo "FAIL flatpak-preinstall.service has no connectivity gate" >&2
    provision_failures=1
  }
  grep -qx 'chromium' "$desktop_manifest" || {
    echo "FAIL packages-desktop.txt does not install chromium" >&2
    provision_failures=1
  }
fi
if ((provision_failures == 0)); then
  echo "ok   the pinned Brewfile, the Flatpak declaration and both first-boot units agree"
else
  failures=$((failures + 1))
fi

# The image ships an on-hardware dogfood checker. It must read the same Brewfile
# and exclusion list the first-boot hook applies, and it must stay a real gate
# rather than a stub that always passes. The probes pin the expectation sources
# and the failing exit; the image gate proves the script is present and runnable.
dogfood=$desktop_overlay/usr/bin/ultus-dogfood
if [[ ! -e $dogfood ]]; then
  echo "FAIL the image ships no usr/bin/ultus-dogfood" >&2
  failures=$((failures + 1))
elif [[ ! -x $dogfood ]]; then
  echo "FAIL usr/bin/ultus-dogfood is not executable" >&2
  failures=$((failures + 1))
else
  dogfood_failures=0
  for probe in \
    '/usr/share/ultus-atomic/Brewfile' \
    'flatpak-preinstall.service' \
    'ultus-atomic-first-boot-tools.service' \
    'first-boot-tools.done' \
    'excluded=(org.mozilla.firefox org.chromium.Chromium io.github.block.Goose)' \
    'list --formula' \
    'list --cask' \
    'npm ls -g' \
    'flatpak list' \
    'exit 1'; do
    grep -qF -- "$probe" "$dogfood" || {
      echo "FAIL usr/bin/ultus-dogfood dropped: ${probe}" >&2
      dogfood_failures=1
    }
  done
  if ((dogfood_failures == 0)); then
    echo "ok   ultus-dogfood checks the Brewfile, the Flatpak set, both units and the npm globals"
  else
    failures=$((failures + 1))
  fi
fi

# The greeter reads its last-used session from sync.toml under the greetd
# account. A tmpfiles rule seeds the file at boot, so a fresh install opens the
# compositor session instead of the greeter's first-listed entry. The rule must
# not overwrite an existing file, or a session chosen at the login screen would
# be reverted on the next boot.
seed=$desktop_overlay/usr/share/ultus-atomic/greeter/sync.toml
tmpfiles=$desktop_overlay/etc/tmpfiles.d/ultus-atomic-desktop.conf
fcontext=$desktop_overlay/etc/selinux/targeted/contexts/files/file_contexts.local
desktop_build=$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh
if [[ -e $fcontext ]]; then
  echo "FAIL the desktop module overlays the base file_contexts.local, so the headless gate sees a desktop path" >&2
  failures=$((failures + 1))
elif [[ ! -f $seed ]] || ! grep -qx 'last = "Umbriel"' "$seed"; then
  echo "FAIL the greeter seed names no last session" >&2
  failures=$((failures + 1))
elif ! grep -qE "^C /var/lib/noctalia-greeter/sync.toml 0640 ${greeter_user} ${greeter_user} - " "$tmpfiles"; then
  echo "FAIL the tmpfiles rule does not install the greeter seed as ${greeter_user} without overwriting it" >&2
  failures=$((failures + 1))
elif ! grep -qE '^Z /var/lib/noctalia-greeter ' "$tmpfiles"; then
  echo "FAIL the tmpfiles rule does not relabel the greeter state on boot" >&2
  failures=$((failures + 1))
elif ! grep -qF "fcontext_rule='/var/lib/noctalia-greeter(/.*)?'" "$desktop_build" ||
     ! grep -qF "fcontext_type='system_u:object_r:xdm_var_lib_t:s0'" "$desktop_build"; then
  echo "FAIL the greeter state is not mapped to a type the greeter can write" >&2
  failures=$((failures + 1))
else
  echo "ok   the greeter seed pins the Umbriel session and a writable label for the greetd account"
fi

# greetd's PAM stack stashes the login password for the keyring daemons, but the
# PAM modules live in separate Fedora packages. Listing only gnome-keyring left
# every pam_* line optional and skipped, so oo7 prompted for a new keyring
# password on first login instead of creating one with the account password.
pam_stack=$desktop_overlay/etc/pam.d/greetd
desktop_manifest=$repo_root/manifests/packages-desktop.txt
if ! grep -qx 'gnome-keyring-pam' "$desktop_manifest" ||
   ! grep -qx 'pam_oo7' "$desktop_manifest" ||
   ! grep -qE '^-auth[[:space:]]+optional[[:space:]]+pam_oo7\.so$' "$pam_stack" ||
   ! grep -qE '^-session[[:space:]]+optional[[:space:]]+pam_oo7\.so auto_start$' "$pam_stack" ||
   ! grep -qE '^-auth[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so$' "$pam_stack" ||
   ! grep -qE '^-session[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so auto_start$' "$pam_stack"; then
  echo "FAIL the greetd PAM stack's keyring modules are not both packaged and wired" >&2
  failures=$((failures + 1))
else
  echo "ok   the greetd PAM stack ships and wires the oo7 and gnome-keyring modules"
fi

# Luciole is the default file manager and portal file picker, the Umbriel
# defaults open Ghostty and Luciole, and Noctalia provides the polkit agent. The
# retired Xfce X11 fallback and xfce-polkit stay out of the manifest.
umbriel_defaults=$desktop_overlay/etc/xdg/umbriel/config.toml
noctalia_defaults=$desktop_overlay/etc/xdg/noctalia/10-ultus.toml
niri_portals=$desktop_overlay/etc/xdg-desktop-portal/niri-portals.conf
mimeapps=$desktop_overlay/etc/xdg/mimeapps.list
desktop_failures=0
if ! grep -qx 'luciole' "$desktop_manifest"; then
  echo "FAIL packages-desktop.txt does not install luciole" >&2
  desktop_failures=1
fi
for retired in xfce-polkit xfce4-session xfwm4 xfce4-panel xfce4-screensaver \
  xfce4-power-manager xfce4-notifyd xorg-x11-server-Xorg xinit; do
  if grep -qx "$retired" "$desktop_manifest"; then
    echo "FAIL packages-desktop.txt still installs the retired Xfce or X11 package ${retired}" >&2
    desktop_failures=1
  fi
done
if ! grep -qxF '"Mod+Return" = { action = "spawn ghostty", repeat = false }' "$umbriel_defaults" ||
   ! grep -qxF '"Mod+E" = { action = "spawn luciole", repeat = false }' "$umbriel_defaults"; then
  echo "FAIL the Umbriel defaults do not bind Ghostty and Luciole" >&2
  desktop_failures=1
fi
if ! grep -qx 'polkit_agent = true' "$noctalia_defaults" ||
   ! grep -qx 'polkit_placement = "floating"' "$noctalia_defaults" ||
   ! grep -qx 'polkit_position = "center"' "$noctalia_defaults"; then
  echo "FAIL the Noctalia defaults do not enable the floating centered polkit agent" >&2
  desktop_failures=1
fi
if [[ ! -f $mimeapps ]] ||
   ! grep -qx 'inode/directory=dev.noctalia.luciole.desktop;' "$mimeapps"; then
  echo "FAIL /etc/xdg/mimeapps.list does not make Luciole the default file manager" >&2
  desktop_failures=1
fi
if ! grep -qx 'org.freedesktop.impl.portal.FileChooser=luciole;gtk' "$niri_portals"; then
  echo "FAIL the niri portal override does not prefer Luciole for file picks" >&2
  desktop_failures=1
fi
if ! grep -qF 'FileChooser=luciole;gtk' "$desktop_build" ||
   ! grep -qF 'inode/directory=dev.noctalia.luciole.desktop;' "$desktop_build"; then
  echo "FAIL the desktop build step does not assert the Luciole portal and file-manager defaults" >&2
  desktop_failures=1
fi
if ((desktop_failures == 0)); then
  echo "ok   Luciole is the default file manager and portal picker, Noctalia owns polkit, and Xfce is gone"
else
  failures=$((failures + 1))
fi

# The identity token this branch retired. Every check below reads it from this
# one line, so the token assertion can allow that line and nothing else in this
# file.
legacy_token=dux-atomic

# Bindings travel with the module and name an absolute unit path, so a swap
# cannot leave a link pointing at a name only the old desktop shipped. A target
# that still names the old identity is the failure a rename leaves behind, and
# git grep does not read a symlink's target, so check it here. The image test
# proves each target resolves after installation, including package-owned units
# the module does not ship. A mask under etc/ is not a binding: it names
# /dev/null on purpose, so only the module's usr/ unit tree is walked here.
binding_failures=0
while IFS= read -r link; do
  target=$(readlink "$link")
  case $target in
    /usr/lib/systemd/*) ;;
    *) echo "FAIL ${link#"$repo_root"/} points at '${target}', not an absolute unit path" >&2
       binding_failures=1
       continue ;;
  esac
  if [[ $target == *$legacy_token* ]]; then
    echo "FAIL ${link#"$repo_root"/} still points at '${target}', which names the old identity" >&2
    binding_failures=1
  fi
done < <(find "$desktop_overlay/usr/lib/systemd" -type l)
if ((binding_failures == 0)); then
  echo "ok   every desktop binding names an absolute unit path inside the module's overlay"
else
  failures=$((failures + 1))
fi

# The swap procedure is documentation, so a swap that costs more than the two
# module paths reds here until the document says otherwise.
if [[ ! -f $repo_root/docs/desktop.md ]] ||
   ! grep -qF 'manifests/packages-desktop.txt' "$repo_root/docs/desktop.md" ||
   ! grep -qF 'modules/desktop/' "$repo_root/docs/desktop.md"; then
  echo "FAIL docs/desktop.md is missing or does not name both module paths" >&2
  failures=$((failures + 1))
else
  echo "ok   docs/desktop.md names the two paths a desktop swap replaces"
fi

# The swap deletes the first-login provisioning model. Nothing in the module may
# gate a setup on a condition, write a completion marker, or call a setup helper:
# the compositor and the shell read the image-level defaults under /etc/xdg, so a
# first login has nothing to run and nothing to retry.
provisioning=$(grep -rln 'desktop-setup.done\|needs-setup.sh' "$desktop_overlay" 2>/dev/null || true)
if [[ -n $provisioning ]]; then
  echo "FAIL the module still provisions a user home on first login:" >&2
  printf '%s\n' "$provisioning" >&2
  failures=$((failures + 1))
else
  echo "ok   the module provisions no user home on first login"
fi

# A regression here is silent: waiting on the echoed command instead of the
# printf output lets the probe pass before it runs. The login prompt must also
# not be anchored to end of line: a kernel message can land on the prompt's line
# (#50). Run 43068532421 printed "fedora login: [ 275.126011] clocksource: ..."
# and the old end-anchored pattern missed it, burning the whole login budget.
boot_smoke=$repo_root/tests/vm/boot-smoke.sh
# The serial helpers moved into the shared library, so the assertions that read
# them read the library; the marker greps stay on the script that emits them.
qemu_lib=$repo_root/tests/vm/lib/qemu.sh
common=$repo_root/build/common.sh
if ! grep -qF 'wait_for "DUX_USER:${test_user}"' "$boot_smoke" ||
   ! grep -qF "wait_for 'DUX_PROBE_END:ok'" "$boot_smoke" ||
   ! grep -qF "wait_for 'DUX_DIAG_END:ok'" "$boot_smoke" ||
   ! grep -qF "wait_for '^[A-Za-z0-9._-]+ login: '" "$qemu_lib" ||
   grep -qF "wait_for 'login: *\$'" "$qemu_lib" ||
   ! awk '
      # The operator chose to accept any window of 60s or more (#36), so a
      # later raise does not red the gate. The wait must still be the prompt
      # wait in serial_login and must still fail the login.
      /^serial_login\(\) \{/ { in_fn = 1; next }
      in_fn && /^\}/ { exit }
      in_fn && /if[[:space:]]+![[:space:]]+wait_for[[:space:]]+"\$\{test_user\}@"[[:space:]]+[0-9]+;[[:space:]]*then/ {
        n = $0
        sub(/.*@[}"]/, "", n)
        sub(/; then.*/, "", n)
        wait = (n + 0 >= 60)
      }
      in_fn && /echo "login failed: no shell prompt for \$\{test_user\}" >&2/ { msg = 1 }
      msg && /return 1/ { ret = 1 }
      END { exit !(wait && msg && ret) }
    ' "$qemu_lib" ||
   ! grep -qF 'DUX_NOCTALIA_UNIT' "$boot_smoke" ||
   grep -qE 'wait_for "\$\{test_user\}@" [0-9]+ \|\| true' "$qemu_lib" ||
   grep -qF "wait_for 'DUX_DIAG_END'" "$boot_smoke" ||
   grep -qF "wait_for 'DUX_PROBE_END'" "$boot_smoke"; then
  echo "FAIL boot-smoke waits on an echoed marker instead of printf output" >&2
  failures=$((failures + 1))
elif ! grep -qF -- "--repofrompath 'terra,https://repos.fyralabs.com/terra\$releasever'" "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh" ||
     ! grep -qF 'gpgcheck=1' "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh" ||
     ! grep -qF 'terra_fingerprint=C2AC02124AF114F086592E3C8DDE7D14C1C23D8C' "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh" ||
     ! grep -qF -- 'gpg --homedir "$terra_gnupg"' "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh" ||
     ! grep -qF 'dnf5 remove -y terra-release' "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh" ||
     ! grep -qF 'cannot read ${path}' "$repo_root/build/manifest.sh" ||
     ! grep -qF 'install_manifest "$manifest"' "$common" ||
     ! grep -qF 'install_manifest /ctx/manifests/packages-desktop.txt' "$desktop_overlay/usr/libexec/ultus-atomic/build.d/50-desktop.sh" ||
     ! grep -qF '/usr/libexec/ultus-atomic/build.d/*.sh' "$common" ||
     grep -qF 'packages-common.txt || true' "$common"; then
  echo "FAIL the Terra pin, its key read, the manifest reader or a manifest install does not fail closed" >&2
  failures=$((failures + 1))
else
  echo "ok   the Terra repo pin, its homedir key read and both manifest installs fail closed"
fi

# boot-smoke.sh gained an opt-in POST_LOGIN_CMD hook for automated post-login
# probes such as the dotfiles bootstrap (#70). It must stay off by default, and
# a command that never returns must fail the boot test rather than warn.
if ! grep -qF 'if [[ -n ${POST_LOGIN_CMD:-} ]]; then' "$boot_smoke" ||
   ! grep -qF 'DUX_POST_END:' "$boot_smoke" ||
   ! awk '/post-login command did not finish/ { found = 1; next }
          found { n++ }
          found && n <= 3 && /^[[:space:]]*exit 1$/ { ok = 1 }
          found && n > 3 { found = 0; n = 0 }
          END { exit ok ? 0 : 1 }' "$boot_smoke"; then
  echo "FAIL boot-smoke.sh lost the opt-in POST_LOGIN_CMD hook or its fail-closed timeout" >&2
  failures=$((failures + 1))
else
  echo "ok   boot-smoke.sh keeps the opt-in POST_LOGIN_CMD hook fail-closed"
fi

# #96 runs the dotfiles stage only when DOTFILES_PROOF=1, because it installs
# Homebrew and the whole Brewfile over the network. It must stay off in CI. The
# private dotfiles tree is served from the host, Homebrew is installed with
# --path because the installer ignores the variable, and the block keeps the
# stage and the three probe commands, each bound to its own value wait. The
# probes must come after the stage wait, so a failing stage still prints them.
proof_stage_line=$(grep -n "wait_for 'DUX_DOTFILES_STAGE:\[0-9\]'" "$boot_smoke" | head -1 | cut -d: -f1)
proof_probe_line=$(grep -n 'npm ls -g --depth=0 2>&1 | head -5' "$boot_smoke" | head -1 | cut -d: -f1)
if ! grep -qF 'if [[ ${DOTFILES_PROOF:-0} == 1 ]]; then' "$boot_smoke" ||
   ! grep -qF 'bootstrap.sh" --only 20; printf "DUX_DOTFILES_STAGE:%s' "$boot_smoke" ||
   ! grep -qF "wait_for 'DUX_DOTFILES_STAGE:[0-9]'" "$boot_smoke" ||
   ! grep -qF 'DUX_DOTFILES_COMMIT:' "$boot_smoke" ||
   ! grep -qF 'DUX_DOTFILES_KERNEL:' "$boot_smoke" ||
   ! grep -qF 'DUX_DOTFILES_FETCH:' "$boot_smoke" ||
   ! grep -qF 'npm ls -g --depth=0 2>&1 | head -5' "$boot_smoke" ||
   ! grep -qF 'DUX_DOTFILES_NPM:ok' "$boot_smoke" ||
   ! grep -qF "wait_for 'DUX_DOTFILES_NPM:(ok|missing)'" "$boot_smoke" ||
   ! grep -qF 'brew --version 2>&1 | head -1' "$boot_smoke" ||
   ! grep -qF 'DUX_DOTFILES_BREW:ok' "$boot_smoke" ||
   ! grep -qF "wait_for 'DUX_DOTFILES_BREW:(ok|missing)'" "$boot_smoke" ||
   ! grep -qF 'distrobox list 2>&1 | head -5' "$boot_smoke" ||
   ! grep -qF 'DUX_DOTFILES_DISTROBOX:ok' "$boot_smoke" ||
   ! grep -qF "wait_for 'DUX_DOTFILES_DISTROBOX:(ok|missing)'" "$boot_smoke" ||
   ! grep -qF -- '--path="$HOME/.linuxbrew"' "$boot_smoke" ||
   ! grep -qF 'cmp -s "$dotfiles_tar"' "$boot_smoke" ||
   ! grep -qF 'http://10.0.2.2:' "$boot_smoke" ||
   [[ -z ${proof_stage_line:-} || -z ${proof_probe_line:-} || $proof_probe_line -le $proof_stage_line ]] ||
   grep -qE "wait_for 'DUX_DOTFILES_[A-Z_]+:'" "$boot_smoke" ||
   grep -qF 'DOTFILES_PROOF' "$repo_root/.github/workflows/ci.yml"; then
  echo "FAIL boot-smoke.sh lost the opt-in dotfiles proof, a probe and its value wait, the --path install, the probe-after-stage order, or CI now runs it" >&2
  failures=$((failures + 1))
else
  echo "ok   the dotfiles proof stays opt-in, binds each probe command to a value wait after the stage, and CI never runs it"
fi

# Fixtures pin normalize_log's contract (#162): the marker run 45553885679 split
# is joined with the kernel text gone and no second match, while adjacent guest
# lines and a marker inside a kernel message are not counted. Both matchers must
# call the helper.
server_boot=$repo_root/tests/vm/boot-smoke-server.sh
cond_root=$(mktemp -d)
split_log=$cond_root/console-split.log
adjacent_log=$cond_root/console-adjacent.log
kernel_log=$cond_root/console-kernel.log
printf '%s\n' \
  'ULTUS_NODISK_CON[  204.301924] audit: type=1105 audit(1.2:3): res=success' \
  'TAINER:absent' >"$split_log"
printf '%s\n' 'ULTUS_NODISK_CON' 'TAINER:absent' >"$adjacent_log"
printf '%s\n' '[  204.301924] kernel: ULTUS_NODISK_CONTAINER:absent' >"$kernel_log"
normalized() {
  bash -c 'source "$1"; normalize_log <"$2"' _ "$qemu_lib" "$1"
}
split_out=$(normalized "$split_log")
if [[ $split_out != 'ULTUS_NODISK_CONTAINER:absent' ]] ||
   [[ $(normalized "$split_log" | grep -cF 'ULTUS_NODISK_CONTAINER:absent') != 1 ]] ||
   [[ $(normalized "$adjacent_log") != $'ULTUS_NODISK_CON\nTAINER:absent' ]] ||
   [[ -n $(normalized "$kernel_log") ]] ||
   ! grep -qF 'normalize_log <"$log" | grep -cE' "$qemu_lib" ||
   ! grep -qF '"$log" | normalize_log | grep -cE' "$server_boot"; then
  echo "FAIL console normalization does not rejoin a split marker exactly, or overmatches one" >&2
  failures=$((failures + 1))
else
  echo "ok   a split console marker is joined exactly once, and nothing else is"
fi

# A hosted TCG boot reached the login prompt after 21 minutes in run 43068532421
# (#50), so the login wait must consume BOOT_TIMEOUT and CI must budget for it.
# Lowering either brings back a red release for a slow runner, not a broken image.
ci_workflow=$repo_root/.github/workflows/ci.yml
if ! grep -qF "login: ' \"\$timeout_s\"" "$qemu_lib" ||
   ! awk '
      # Scope to the boot step: a BOOT_TIMEOUT on another job or step must not
      # satisfy this. The env block follows the step name, and the next
      # "- name:" ends the step.
      /^[[:space:]]*- name: Boot smoke test[[:space:]]*$/ { step = 1; next }
      step && /^[[:space:]]*- name: / { step = 0 }
      step && /^[[:space:]]+BOOT_TIMEOUT: / {
        v = $0; gsub(/[^0-9]/, "", v)
        if (v + 0 >= 1800) ok = 1
        step = 0
      }
      END { exit !ok }
    ' "$ci_workflow"; then
  echo "FAIL ci.yml budgets less than 1800s for the hosted boot, or boot-smoke does not spend BOOT_TIMEOUT on the login prompt" >&2
  failures=$((failures + 1))
else
  echo "ok   the hosted boot budget covers a slow TCG login"
fi

# Ubuntu 24.04's QEMU 8.2.2 misdecodes VSIB index 4 under TCG, so llvmpipe's
# AVX2 gather reads the wrong address and the greeter segfaults (run 50184062699).
# The TCG default must keep AVX2 off; a caller can still override QEMU_CPU.
if ! grep -qF "cpu='max,-avx2'" "$qemu_lib" ||
   grep -qE '^[[:space:]]*cpu=max$' "$qemu_lib"; then
  echo "FAIL the TCG default CPU does not disable AVX2" >&2
  failures=$((failures + 1))
else
  echo "ok   the TCG default CPU disables AVX2 for QEMU 8.2.2's gather bug"
fi

# Hosted TCG cannot rely on llvmpipe's first frame, a monitor socket closed
# immediately, or serial commands queued before the previous one finishes: run
# 50681725947 typed the account name as the password, run 50696223773 lost the
# password because QEMU 8.2.2 dropped monitor commands on immediate close and
# dropped leading bytes when prompt matching queued the next serial line early.
# The login stage waits for "greeter initialized", types only the password
# because the greeter preselects the disk's sole account, allows up to 600s for
# logind to show the seat session, holds the monitor socket open after sendkey,
# and waits for a completion marker before the next serial line.
if ! grep -qF 'BOOT_GREETER_READY_WAIT:-600' "$boot_smoke" ||
   ! grep -qF 'greeter initialized' "$boot_smoke" ||
   ! grep -qF 'DUX_GREETER_READY' "$boot_smoke" ||
   ! grep -qF 'if ! vm_type "$test_password" || ! vm_sendkey ret; then' "$boot_smoke" ||
   ! grep -qF '^ *[^ ]+ +$(id -u) +$(id -un) +seat0 +[0-9]+ +user +tty1' "$boot_smoke" ||
   ! grep -qF '(greeter_login_wait < 600 ? greeter_login_wait : 600)' "$boot_smoke" ||
   ! grep -qF 'serial_cmd() {' "$boot_smoke" ||
   ! grep -qF 'probe_until_ok() {' "$boot_smoke" ||
   ! grep -qF "serial_write \"printf '%s%s\\n' DUX_SERIAL_ DONE\"" "$boot_smoke" ||
   ! grep -qF "grep -aFq 'DUX_SERIAL_DONE'" "$boot_smoke" ||
   ! grep -qF 'sleep "${QEMU_MONITOR_DELAY:-0.2}"' "$qemu_lib" ||
   ! grep -qF 'sleep "${QEMU_SERIAL_DELAY:-0.1}"' "$qemu_lib" ||
   grep -qF 'vm_type "$test_user"' "$boot_smoke"; then
  echo "FAIL boot-smoke does not wait for greeter readiness, type only the password, hold the monitor open, wait for serial completion, or poll the seat session for 600s" >&2
  failures=$((failures + 1))
else
  echo "ok   boot-smoke waits for greeter readiness, types only the password, holds the monitor open and waits for serial completion"
fi

# The server boot test proves the role against three disk inputs: a data disk
# labelled ultus-data, no disk, and a disk labelled ultus-data-wrong (#154). A
# missed wiring drops the third stage into a second copy of the no-disk stage,
# which passes while proving nothing, so name each half: the builder flags, the
# CI step that passes the path, and the stage's own premise marker.
if ! grep -qF 'SERVER_DATA_LABEL=ultus-data-wrong' "$ci_workflow" ||
   ! grep -qF 'SERVER_UNLABELLED_DISK' "$ci_workflow" ||
   ! grep -qF 'SERVER_UNLABELLED_DISK' "$server_boot" ||
   ! grep -qF 'SERVER_DATA_LABEL:-ultus-data' "$repo_root/tests/vm/make-disk.sh" ||
   ! grep -qF 'DATA_ONLY:-0' "$repo_root/tests/vm/make-disk.sh" ||
   ! grep -qF 'ULTUS_NOLABEL_PREMISE:seen' "$server_boot"; then
  echo "FAIL the server boot test's unlabelled-disk control is not wired end to end" >&2
  failures=$((failures + 1))
else
  echo "ok   the server boot test reaches an unlabelled data disk and CI builds one"
fi

# The throwaway test disk's account is not the retired Dux identity. All three
# QEMU harnesses default to one account so the docs, CI and local dogfood agree.
account_defaults_ok=1
for qemu_script in "$repo_root/tests/vm/make-disk.sh" "$repo_root/tests/vm/boot-smoke.sh" "$server_boot"; do
  if ! grep -qxF 'test_user=${TEST_USER:-ultus}' "$qemu_script" ||
     ! grep -qxF 'test_password=${TEST_PASSWORD:-ultus-test}' "$qemu_script"; then
    echo "FAIL ${qemu_script#"$repo_root"/} does not default the test account to ultus/ultus-test" >&2
    failures=$((failures + 1))
    account_defaults_ok=0
  fi
done
if ((account_defaults_ok)); then
  echo "ok   the QEMU harnesses default the test account to ultus/ultus-test"
fi

# The serial console is a test-only karg (#39): in the overlay it puts a serial
# getty on hardware with no serial port. make-disk.sh appends it on the test
# disk, through the same [customizations.kernel] line as the device timeout.
overlay=$repo_root/overlay
make_disk=$repo_root/tests/vm/make-disk.sh
if grep -rqF 'console=ttyS0' "$overlay"; then
  echo "FAIL overlay/ ships console=ttyS0; the serial console karg belongs on the test disk only" >&2
  failures=$((failures + 1))
elif ! awk '
      # The karg belongs on the test disk only, so it must sit on the single
      # [customizations.kernel] append line that boot-smoke.sh boots with (#39).
      /append = "/ { n++; if (index($0, "console=ttyS0,115200")) karg = 1 }
      END { exit !(n == 1 && karg) }
    ' "$make_disk"; then
  echo "FAIL tests/vm/make-disk.sh does not append console=ttyS0,115200 as the test disk's single kernel append" >&2
  failures=$((failures + 1))
else
  echo "ok   the serial console karg comes from the test disk only"
fi

# bootc-image-builder defaults the qcow2 root to twice the container image,
# about 11 GiB, which first-boot Flatpaks, Homebrew, npm and browser profiles
# fill until journald and user processes fail. Size the test disk like the
# documented to-disk install, and assert the running root in boot-smoke so a
# dropped or ignored customization reds.
if ! grep -qF "echo '[[customizations.filesystem]]'" "$make_disk" ||
   ! grep -qF "echo 'mountpoint = \"/\"'" "$make_disk" ||
   ! grep -qF "echo 'minsize = \"40 GiB\"'" "$make_disk" ||
   ! grep -qF 'DUX_ROOT_SIZE' "$boot_smoke" ||
   ! grep -qF 'DUX_NIRI_BACKUP DUX_LUCIOLE DUX_ROOT_SIZE' "$boot_smoke"; then
  echo "FAIL the test disk does not size its root for first-boot data and browser profiles" >&2
  failures=$((failures + 1))
else
  echo "ok   the test disk asks for a 40 GiB root and boot-smoke asserts at least 30 GiB"
fi

# The image ships dnf5, and the pinned base's /etc/dnf/dnf.conf carries only a
# comment and [main], so every default the linutil Configure DNF entry sets is
# absent (#111). The overlay replaces that file; the built-image readback proves
# the values dnf5 resolves, so this check keeps the file and that readback.
dnf_conf=$repo_root/overlay/etc/dnf/dnf.conf
# The readback is asserted as one whole line. A fragment is satisfied by a
# comment that mentions the command, or by a renamed call that keeps the
# fragment, so both ends are anchored and nothing else in the script counts.
dnf_readback='dnf_conf=$("$runtime" run --rm "$image" dnf5 --dump-main-config) \'
if [[ ! -f $dnf_conf ]]; then
  echo "FAIL overlay/etc/dnf/dnf.conf is missing; the image ships dnf5 with no configured defaults" >&2
  failures=$((failures + 1))
elif ! awk '
      # Only keys under [main] count: dnf5 ignores a key in another section.
      # Each key appears exactly once, because a repeated key is a reviewable
      # mistake even though dnf5 would silently take the last value.
      /^\[main\]$/ { section = 1; next }
      /^\[/ { section = 0 }
      section && /^(max_parallel_downloads|fastestmirror|defaultyes|gpgcheck)=/ {
        key = $0
        sub(/=.*/, "", key)
        seen[key]++
      }
      END {
        split("max_parallel_downloads fastestmirror defaultyes gpgcheck", want, " ")
        for (i = 1; i <= length(want); i++) if (seen[want[i]] != 1) exit 1
        exit 0
      }
    ' "$dnf_conf"; then
  echo "FAIL overlay/etc/dnf/dnf.conf does not set each of the four defaults exactly once under [main]" >&2
  failures=$((failures + 1))
elif ! grep -qxF "$dnf_readback" "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the dnf.conf values back with dnf5 --dump-main-config" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay ships the dnf.conf defaults and the verifier reads them back"
fi

# A bootc composefs root is read-only, so systemd-remount-fs cannot remount it
# rw and fails on every boot. Anaconda-installed bootc systems hit this even
# when the bootc-installed VM does not, so the image ships a drop-in that skips
# the unit only while / is not writable. A writable-root install still runs it.
remount_dropin=$repo_root/overlay/usr/lib/systemd/system/systemd-remount-fs.service.d/10-composefs-skip.conf
if [[ ! -f $remount_dropin ]]; then
  echo "FAIL the systemd-remount-fs composefs drop-in is missing" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'ConditionPathIsReadWrite=/' "$remount_dropin"; then
  echo "FAIL the systemd-remount-fs drop-in does not skip a read-only /" >&2
  failures=$((failures + 1))
else
  echo "ok   the systemd-remount-fs drop-in skips only a read-only /"
fi

# bootc runs bootupd only at install time and never runs bootupctl update
# afterwards, so the bootupd unit fails on a bootc system without an adopted
# bootloader. Fedora documents masking the unit to disable automatic updates,
# so the image masks it and leaves bootloader updates as a manual step.
bootloader_mask=$repo_root/overlay/etc/systemd/system/bootloader-update.service
if [[ ! -L $bootloader_mask ]]; then
  echo "FAIL bootloader-update.service is not masked in the overlay" >&2
  failures=$((failures + 1))
elif [[ $(readlink "$bootloader_mask") != /dev/null ]]; then
  echo "FAIL bootloader-update.service mask does not point at /dev/null" >&2
  failures=$((failures + 1))
else
  echo "ok   bootloader-update.service is masked so bootupd cannot fail a boot"
fi

# The image enables firewalld and the overlay replaces the public zone with a
# closed baseline: SSH for the operator and DHCPv6 for the network (#116). The
# distribution default also allows mDNS, so a file naming it reds rather than
# restoring the advertisement. The verifier's readback and its expected value are
# both kept whole: a readback whose comparison is deleted would otherwise red
# only in the hosted job, where it cannot red at all.
firewalld_zone=$repo_root/overlay/etc/firewalld/zones/public.xml
firewalld_readback='zone_services=$("$runtime" run --rm "$image" firewall-offline-cmd --zone=public --list-services) \'
firewalld_expect="if [[ \$zone_services != 'dhcpv6-client ssh' ]]; then"
if [[ ! -f $firewalld_zone ]]; then
  echo "FAIL overlay/etc/firewalld/zones/public.xml is missing; the image enables firewalld with no managed zone" >&2
  failures=$((failures + 1))
elif ! grep -qxF '  <service name="ssh"/>' "$firewalld_zone" ||
     ! grep -qxF '  <service name="dhcpv6-client"/>' "$firewalld_zone"; then
  echo "FAIL overlay/etc/firewalld/zones/public.xml does not allow both ssh and dhcpv6-client" >&2
  failures=$((failures + 1))
elif grep -qE '<service name="(mdns|http|https|samba-client|cockpit)"' "$firewalld_zone"; then
  echo "FAIL overlay/etc/firewalld/zones/public.xml opens a service the baseline does not approve" >&2
  failures=$((failures + 1))
elif ! grep -qxF "$firewalld_readback" "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the firewalld zone back with firewall-offline-cmd" >&2
  failures=$((failures + 1))
elif ! grep -qxF "$firewalld_expect" "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh reads the zone back but no longer compares it to 'dhcpv6-client ssh'" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay ships a closed firewalld baseline and the verifier reads it back"
fi

# Name resolution is Quad9 over TLS with DNSSEC, and resolved is the only
# resolver. The verifier reads the merged config back, so a drop-in that a base
# bump overrides in priority still reds. Anchor both the readback and the
# expected server list, because a deleted comparison would only red in the
# hosted image job.
resolved_dropin=$repo_root/overlay/etc/systemd/resolved.conf.d/10-encrypted-dns.conf
resolved_readback='resolved_config=$("$runtime" run --rm "$image" systemd-analyze cat-config systemd/resolved.conf) \'
quad9_dns='9.9.9.9#dns.quad9.net 149.112.112.112#dns.quad9.net 2620:fe::fe#dns.quad9.net 2620:fe::9#dns.quad9.net'
quad9_expect="quad9_dns='${quad9_dns}'"
if [[ ! -f $resolved_dropin ]]; then
  echo "FAIL overlay/etc/systemd/resolved.conf.d/10-encrypted-dns.conf is missing; resolution would be plaintext" >&2
  failures=$((failures + 1))
elif [[ $(sed -n 's/^DNS=//p' "$resolved_dropin") != "$quad9_dns" ]]; then
  echo "FAIL the resolved drop-in does not send every name to the four Quad9 addresses" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'FallbackDNS=' "$resolved_dropin" ||
     ! grep -qxF 'Domains=~.' "$resolved_dropin" ||
     ! grep -qxF 'DNSOverTLS=yes' "$resolved_dropin" ||
     ! grep -qxF 'DNSSEC=yes' "$resolved_dropin" ||
     ! grep -qxF 'LLMNR=no' "$resolved_dropin" ||
     ! grep -qxF 'MulticastDNS=no' "$resolved_dropin"; then
  echo "FAIL the resolved drop-in does not pin strict DoT, DNSSEC, the default route, and silent discovery" >&2
  failures=$((failures + 1))
elif ! grep -qxF "$resolved_readback" "$repo_root/tests/verify-image.sh" ||
     ! grep -qxF "$quad9_expect" "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the merged resolved config back against the Quad9 list" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay pins Quad9 over strict DoT and the verifier reads it back"
fi

# NetworkManager must not manage DNS, so a DHCP lease cannot add a plaintext
# server. `ipv4.ignore-auto-dns` is a per-profile key, not a default: NM warns
# and ignores it in [connection], so the file must not carry it.
nm_dropin=$repo_root/overlay/etc/NetworkManager/conf.d/90-dns-hardening.conf
nm_readback='nm_config=$("$runtime" run --rm "$image" NetworkManager --print-config 2>&1) \'
if [[ ! -f $nm_dropin ]]; then
  echo "FAIL overlay/etc/NetworkManager/conf.d/90-dns-hardening.conf is missing" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'dns=none' "$nm_dropin" ||
     ! grep -qxF 'hostname-mode=none' "$nm_dropin" ||
     ! grep -qxF 'ipv4.dhcp-send-hostname=false' "$nm_dropin" ||
     ! grep -qxF 'ipv6.dhcp-send-hostname=false' "$nm_dropin" ||
     ! grep -qxF 'connection.dns-over-tls=2' "$nm_dropin" ||
     ! grep -qxF 'connection.dnssec=2' "$nm_dropin" ||
     ! grep -qxF 'connection.llmnr=0' "$nm_dropin" ||
     ! grep -qxF 'connection.mdns=0' "$nm_dropin" ||
     ! grep -qxF 'enabled=false' "$nm_dropin"; then
  echo "FAIL the NetworkManager drop-in does not pin DNS ownership, hostname silence, and strict per-link DNS" >&2
  failures=$((failures + 1))
elif grep -q 'ignore-auto-dns' "$nm_dropin"; then
  echo "FAIL the NetworkManager drop-in carries ignore-auto-dns, which NM ignores in [connection]" >&2
  failures=$((failures + 1))
elif ! grep -qxF "$nm_readback" "$repo_root/tests/verify-image.sh" ||
     ! grep -qxF "for want in 'dns=none' 'hostname-mode=none' \\" "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the NetworkManager config back" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay hands DNS to resolved and silences the lease, and the verifier reads it back"
fi

# The image ships no static hostname and an empty machine id. A machine id
# baked at build time would make every host the same node, and a hostname would
# travel in every lease and report. An overlay copy of /etc/hostname cannot
# land either: podman bind-mounts that file for every build step, so the copy
# goes into the mount and never into the layer. A container cannot show the
# hostname, because podman writes its own, so the source trees are asserted
# here and the image gate proves the machine id is empty.
hostname_files=$(find "$repo_root/overlay" "$repo_root/modules" -path '*/etc/hostname' -print 2>/dev/null || true)
if [[ -n $hostname_files ]]; then
  echo "FAIL a source tree ships /etc/hostname, which podman shadows during build:" >&2
  printf '%s\n' "$hostname_files" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'machine_id_probe=$(mktemp)' "$repo_root/tests/verify-image.sh" ||
     ! grep -qF 'cp "$probe:/etc/machine-id"' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer proves the machine-id is empty in the image" >&2
  failures=$((failures + 1))
else
  echo "ok   no source tree ships a hostname, and the verifier proves the machine-id is empty"
fi

# firewalld keeps its pinned defaults, and the backend is nftables, so a base
# bump cannot change rule semantics under the same zone file.
firewalld_conf=$repo_root/overlay/etc/firewalld/firewalld.conf
if [[ ! -f $firewalld_conf ]]; then
  echo "FAIL overlay/etc/firewalld/firewalld.conf is missing; the posture would be inherited" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'DefaultZone=public' "$firewalld_conf" ||
     ! grep -qxF 'FirewallBackend=nftables' "$firewalld_conf" ||
     ! grep -qxF 'IndividualCalls=no' "$firewalld_conf" ||
     ! grep -qxF 'FlushAllOnReload=yes' "$firewalld_conf"; then
  echo "FAIL overlay/etc/firewalld/firewalld.conf does not pin the zone, backend, and reload behaviour" >&2
  failures=$((failures + 1))
elif ! grep -qxF "for want in 'DefaultZone=public' 'FirewallBackend=nftables' \\" "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the pinned firewalld defaults back" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay pins the firewalld defaults and the verifier reads them back"
fi

# Time is NTS-only from two providers. A pool or a DHCP source directory would
# add a plaintext server that an on-path device can steer.
chrony_conf=$repo_root/overlay/etc/chrony.conf
if [[ ! -f $chrony_conf ]]; then
  echo "FAIL overlay/etc/chrony.conf is missing" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'server time.cloudflare.com iburst nts' "$chrony_conf" ||
     ! grep -qxF 'server nts.netnod.se iburst nts' "$chrony_conf" ||
     ! grep -qxF 'ntsdumpdir /var/lib/chrony' "$chrony_conf"; then
  echo "FAIL overlay/etc/chrony.conf does not name both NTS providers and the cookie dump" >&2
  failures=$((failures + 1))
elif grep -qE '^(pool|sourcedir) ' "$chrony_conf"; then
  echo "FAIL overlay/etc/chrony.conf still accepts a plaintext time source" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'chrony_config=$("$runtime" run --rm "$image" chronyd -p -f /etc/chrony.conf) \' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer parses the chrony config in the image" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay ships NTS-only time and the verifier parses it back"
fi

# The LAN advertisement, the weekly Fedora count, and the location service are
# masked. avahi is a base package, so its mask is shared; geoclue arrives with
# the desktop's portal, so its mask travels with that module.
mask_failures=0
for pair in \
  'overlay/etc/systemd/system/avahi-daemon.service' \
  'overlay/etc/systemd/system/avahi-daemon.socket' \
  'overlay/etc/systemd/system/rpm-ostree-countme.timer' \
  'modules/desktop/etc/systemd/system/geoclue.service'; do
  path=$repo_root/$pair
  if [[ ! -L $path || $(readlink "$path") != /dev/null ]]; then
    echo "FAIL ${pair} is not a mask to /dev/null" >&2
    mask_failures=1
  fi
done
if ((mask_failures)); then
  failures=$((failures + 1))
elif ! grep -qxF 'for unit in avahi-daemon.service avahi-daemon.socket rpm-ostree-countme.timer; do' "$repo_root/tests/verify-image.sh" ||
     ! grep -qF 'systemctl is-enabled geoclue.service' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer checks the masked units" >&2
  failures=$((failures + 1))
else
  echo "ok   the overlay masks avahi, the countme timer, and geoclue, and the verifier checks them"
fi

# Every login shell opts the client tools out of analytics.
telemetry_profile=$repo_root/overlay/etc/profile.d/90-no-telemetry.sh
if [[ ! -f $telemetry_profile ]]; then
  echo "FAIL overlay/etc/profile.d/90-no-telemetry.sh is missing" >&2
  failures=$((failures + 1))
elif ! grep -qxF 'export HOMEBREW_NO_ANALYTICS=1' "$telemetry_profile" ||
     ! grep -qxF 'export NPM_CONFIG_UPDATE_NOTIFIER=false' "$telemetry_profile" ||
     ! grep -qxF 'export NPM_CONFIG_FUND=false' "$telemetry_profile" ||
     ! grep -qxF 'export DO_NOT_TRACK=1' "$telemetry_profile"; then
  echo "FAIL the profile drop-in does not opt Homebrew and npm out of analytics" >&2
  failures=$((failures + 1))
elif ! grep -qF 'grep -qxF "$want" /etc/profile.d/90-no-telemetry.sh' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the profile drop-in back" >&2
  failures=$((failures + 1))
else
  echo "ok   the profile drop-in opts Homebrew and npm out, and the verifier reads it back"
fi

# The browsers read one machine policy each. The JSON must parse, and each key
# that stops telemetry, sync, suggestions, and the browser resolver must be
# present, because a malformed file is ignored whole.
firefox_policy=$repo_root/modules/desktop/etc/firefox/policies/policies.json
chromium_policy=$repo_root/modules/desktop/etc/chromium/policies/managed/ultus-telemetry.json
browser_failures=0
for policy in "$firefox_policy" "$chromium_policy"; do
  if [[ ! -f $policy ]]; then
    echo "FAIL ${policy#"$repo_root"/} is missing" >&2
    browser_failures=1
  elif ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$policy" 2>/dev/null; then
    echo "FAIL ${policy#"$repo_root"/} is not valid JSON" >&2
    browser_failures=1
  fi
done
for want in '"DisableTelemetry": true' '"DisableFirefoxStudies": true' \
  '"DisableFirefoxAccounts": true' '"SearchSuggestEnabled": false' \
  '"DNSOverHTTPS"' '"WebSuggestions": false' '"OnlineEnabled": false'; do
  grep -qF "$want" "$firefox_policy" 2>/dev/null || {
    echo "FAIL the Firefox policy does not carry '${want}'" >&2
    browser_failures=1
  }
done
for want in '"MetricsReportingEnabled": false' '"CloudReportingEnabled": false' \
  '"UrlKeyedAnonymizedDataCollectionEnabled": false' \
  '"SearchSuggestEnabled": false' '"SyncDisabled": true' \
  '"DnsOverHttpsMode": "off"'; do
  grep -qF "$want" "$chromium_policy" 2>/dev/null || {
    echo "FAIL the Chromium policy does not carry '${want}'" >&2
    browser_failures=1
  }
done
if ((browser_failures)); then
  failures=$((failures + 1))
elif ! grep -qF 'firefox_policy=/etc/firefox/policies/policies.json' "$repo_root/tests/verify-image.sh" ||
     ! grep -qF 'chromium_policy=/etc/chromium/policies/managed/ultus-telemetry.json' "$repo_root/tests/verify-image.sh"; then
  echo "FAIL tests/verify-image.sh no longer reads the browser policies back" >&2
  failures=$((failures + 1))
else
  echo "ok   the desktop ships valid Firefox and Chromium telemetry policies, and the verifier reads them back"
fi

# job_block <name>: print one job from $workflow, so every job assertion reads
# the block the same way and a renamed job cannot widen one copy silently.
workflow=$repo_root/.github/workflows/ci.yml
job_block() {
  awk -v job="$1" '
    $0 == "  " job ":" { found = 1; next }
    found && /^  [a-z][a-z0-9-]*:/ { exit }
    found { print }
  ' "$workflow"
}
# The module's acceptance criterion is a build without it (#129), so the suite
# carries a job that deletes the module and then reads the image. A job that
# deletes the module and never reads the image proves only that dnf works.
headless_block=$(job_block headless)
if [[ -z $headless_block ]]; then
  echo "FAIL ci.yml has no headless job, so nothing proves the image builds without the desktop module" >&2
  failures=$((failures + 1))
elif ! grep -qF 'needs.changes.outputs.desktop' <<<"$headless_block"; then
  echo "FAIL the headless job is not gated on a desktop path filter" >&2
  failures=$((failures + 1))
elif ! grep -qF 'steps.desktop.outputs.desktop' "$workflow"; then
  echo "FAIL the changes job publishes no desktop output, so the headless job never runs" >&2
  failures=$((failures + 1))
elif ! grep -qF 'rm -rf modules/desktop manifests/packages-desktop.txt' <<<"$headless_block"; then
  echo "FAIL the headless job does not delete both module paths before its build" >&2
  failures=$((failures + 1))
elif ! grep -qF 'mkdir modules/desktop' <<<"$headless_block"; then
  echo "FAIL the headless job removes modules/desktop without recreating its empty build-context directory" >&2
  failures=$((failures + 1))
elif ! grep -qF 'git ls-tree -r --name-only HEAD modules/desktop' <<<"$headless_block"; then
  echo "FAIL the headless job saves no list of the files the module ships" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tests/verify-headless.sh localhost/ultus-atomic:headless' <<<"$headless_block"; then
  echo "FAIL the headless job builds without asserting the image carries no desktop" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tests/verify-image.sh" --headless' "$repo_root/tests/verify-headless.sh"; then
  echo "FAIL the headless verifier does not run the shared image assertions" >&2
  failures=$((failures + 1))
elif ! grep -qF 'path_list=$3' "$repo_root/tests/verify-headless.sh"; then
  echo "FAIL the headless verifier does not read the module path list the job saves" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tests/verify-headless.sh' "$repo_root/tests/lint.sh"; then
  echo "FAIL tests/lint.sh does not lint the headless verifier" >&2
  failures=$((failures + 1))
elif ! git -C "$repo_root" ls-files -s -- tests/verify-headless.sh | grep -q '^100755 '; then
  # The job runs the verifier directly, so a committed 100644 fails the job with
  # exit 126 before it asserts anything.
  echo "FAIL tests/verify-headless.sh is not committed executable, so the headless job cannot run it" >&2
  failures=$((failures + 1))
else
  echo "ok   ci.yml builds headless without the desktop module and asserts the image"
fi
# Assert the NVIDIA CI job and its gating. The variant floats its packages and
# image like every other role, so the job verifies it without a role flag.
image_block=$(job_block image-nvidia)
nvidia_fail=0
grep -qF 'podman build --layers -f Containerfile.nvidia -t localhost/ultus-atomic:nvidia' "$workflow" || nvidia_fail=1
[[ $(grep -cF 'tests/verify-image.sh localhost/ultus-atomic:nvidia' <<<"$image_block") -eq 1 ]] || nvidia_fail=1
grep -qF "if: needs.changes.outputs.nvidia == 'true'" "$workflow" || nvidia_fail=1
grep -qF "^(Containerfile\\.nvidia$|manifests/packages-nvidia\\.txt$|manifests/packages-common\\.txt$|build/|overlay/|tests/verify-image\\.sh$)" "$workflow" || nvidia_fail=1
# The variant manifest check reads the manifest on the runner and passes its
# names to rpm as arguments, so an arch-qualified name resolves and a missing
# one names itself on stderr.
grep -qF 'mapfile -t names < <(grep -Ev' "$workflow" || nvidia_fail=1
grep -qF 'podman run --rm localhost/ultus-atomic:nvidia rpm -q "${names[@]}"' "$workflow" || nvidia_fail=1
if ((nvidia_fail)); then
  echo "FAIL ci.yml does not carry the gated image-nvidia job, its exact filter regex, or the verify invocation" >&2
  failures=$((failures + 1))
elif ! grep -qF 'github.event.before' "$workflow" || ! grep -qF 'if [[ -z "\$before" || "\$before" =~ ^0+$ ]]' "$workflow"; then
  echo "FAIL ci.yml lost the push diff guard: github.event.before or the empty-before fallback is missing" >&2
  failures=$((failures + 1))
else
  echo "ok   ci.yml carries a path-filtered image-nvidia job that verifies the variant and cannot skip it"
fi

# Assert the shared image path filter and gating
image_regex='^(Containerfile$|\.github/workflows/ci\.yml$|build/|overlay/|modules/|manifests/packages-(common|desktop)\.txt$|tests/verify-image\.sh$|tests/verify-kernel-signature\.sh$|tests/vm/|\.trivyignore$)'
if ! grep -qF "if: needs.changes.result != 'success' || needs.changes.outputs.image == 'true'" "$workflow" || \
   ! grep -qF "steps.image.outputs.image" "$workflow" || \
   ! grep -qF "$image_regex" "$workflow"; then
  echo "FAIL ci.yml does not carry the gated image job, its image output, or the exact image filter regex" >&2
  failures=$((failures + 1))
else
  echo "ok   ci.yml carries a path-filtered shared image job with expected output and regex"
fi

# Negative: docs-only paths must not match the image filter
docs_only_list=$'docs/README.md\nCHANGELOG.md\ndocs/ci.md'
if printf '%s\n' "$docs_only_list" | grep -Eq "$image_regex"; then
  echo "FAIL the image filter unexpectedly matches docs-only paths" >&2
  failures=$((failures + 1))
else
  echo "ok   the image filter does not match docs-only paths"
fi

# Positive: ensure every Containerfile COPY source is covered by the regex
# Extract the first non-flag token after COPY (skip tokens beginning with --)
mapfile -t copies < <(awk '/^COPY[[:space:]]+/ { for (i=2;i<=NF;i++) if ($i !~ /^--/) { print $i; break } }' Containerfile || true)
if ((${#copies[@]} == 0)); then
  echo "FAIL could not extract any COPY sources from Containerfile" >&2
  failures=$((failures + 1))
else
  copy_fail=0
  for src in "${copies[@]}"; do
    case "$src" in
      manifests) rep="manifests/packages-common.txt" ;;
      *) rep="$src/somefile" ;;
    esac
    if ! printf '%s\n' "$rep" | grep -Eq "$image_regex"; then
      echo "FAIL image filter does not match Containerfile COPY source (representative: $rep): $src" >&2
      copy_fail=1
    fi
  done
  if ((copy_fail == 0)); then
    echo "ok   every Containerfile COPY source matches the image filter"
  else
    failures=$((failures + 1))
  fi
fi

# A DNS or mirror blip on a hosted runner must not fail a release. Run
# 43033654470 spent 67 minutes in the package install before apt reported
# "Temporary failure resolving", and publish, verify and promote never ran.
# Every job installs through the bounded helper, and no bare apt-get remains.
# apt must also fail over off the mirror that is failing: run 43052107613 spent
# the whole budget on Ign: lines for azure.archive.ubuntu.com and never reached
# archive.ubuntu.com, the second entry in the runner's mirror list. Run
# 44300517908 then failed twice because the list named
# us-east-2.ec2.archive.ubuntu.com while the helper matched only the Azure
# hostname, so the entry is selected by position now (#143).
installer=$repo_root/build/install-packages.sh
mirror_helper=$repo_root/build/apt-mirror.sh
if [[ ! -x $installer ]] ||
   ! grep -qF 'budget=300' "$installer" ||
   ! grep -qF 'deadline=$((SECONDS + budget))' "$installer" ||
   ! grep -qF 'cap=$((deadline - SECONDS))' "$installer" ||
   ! grep -qF 'timeout "$cap" sudo env DEBIAN_FRONTEND=noninteractive' "$installer" ||
   ! grep -qF 'apt-get -o Acquire::Retries=1 -o Acquire::Retries::Delay=false' "$installer" ||
   ! grep -qF 'for attempt in 1 2 3; do' "$installer" ||
   ! grep -qF 'deprioritise_primary_mirror "$mirrors"' "$installer" ||
   ! grep -qF 'apt-mirror.sh' "$installer" ||
   ! grep -qF 'apt_retry install -y "$@"' "$installer" ||
   ! grep -qF 'build/install-packages.sh podman qemu-system-x86 qemu-utils ovmf' "$workflow" ||
   ! grep -qF 'build/install-packages.sh podman skopeo' "$workflow" ||
   ! grep -qF 'build/install-packages.sh skopeo' "$workflow" ||
   grep -qF 'apt-get install' "$workflow"; then
  echo "FAIL ci.yml installs runner packages without the bounded retry helper" >&2
  failures=$((failures + 1))
else
  echo "ok   the runner package installs retry a transient apt failure"
fi

# The hostname was what broke twice, so the helper must keep both halves of the
# positional selection: the pattern that finds the first active URL, and no
# `*.archive.ubuntu.com` in any line that is not a comment. Either one alone
# would let a hostname back in.
if [[ ! -f $mirror_helper ]] ||
  ! grep -qF "grep -nE -m1 '^[[:space:]]*https?://[^[:space:]]+'" "$mirror_helper" ||
  grep -vE '^[[:space:]]*#' "$mirror_helper" | grep -qE '[a-z0-9-]+\.archive\.ubuntu\.com'; then
  echo "FAIL the apt mirror failover does not select the list's first active entry" >&2
  failures=$((failures + 1))
else
  echo "ok   the apt mirror failover selects the list's first active entry, not a hostname"
fi

# A job that runs the helper needs the repository in its workspace. Run
# 43082564852 failed publish with exit 127 because the install step ran with no
# checkout, and promote would have failed the same way one job later (#52).
# The checkout must also come first: a checkout after the install is too late.
if ! awk '
   /^jobs:$/ { injobs = 1; next }
   injobs && /^[^ ]/ { injobs = 0 }
   injobs && /^  [A-Za-z_][A-Za-z0-9_-]*:$/ {
     job = $0
     sub(/^  /, "", job)
     sub(/:$/, "", job)
     checkout = 0
     next
   }
   job != "" && /^[[:space:]]*(- )?uses: actions\/checkout@/ { checkout = 1 }
   job != "" && /build\/install-packages\.sh/ && !checkout {
     bad = bad (bad == "" ? "" : " ") job
   }
   END {
     if (bad != "") {
       printf "jobs run build/install-packages.sh with no checkout before it: %s\n", bad
       exit 1
     }
   }
 ' "$workflow"; then
  echo "FAIL a ci.yml job runs the package installer without a checkout before it" >&2
  failures=$((failures + 1))
else
  echo "ok   every job that runs the package installer checks out the repo first"
fi

if ! grep -qF 'retry cosign sign --yes "$IMAGE@$digest"' "$workflow" ||
   ! grep -qF 'retry cosign attest --yes' "$workflow" ||
   ! grep -qF 'attempt >= max' "$workflow" ||
   ! grep -qE 'max=5 budget=600([^0-9]|$)' "$workflow" ||
   ! grep -qF 'timeout --kill-after=10 "$cap" "$@" && return 0' "$workflow" ||
   ! grep -qE 'cap=\$\(\(remaining < 300 \? remaining : 300\)\)' "$workflow" ||
   ! grep -qF '((remaining > 0)) || break' "$workflow" ||
   ! grep -qF '((remaining > pause)) || break' "$workflow" ||
   ! grep -qF 'attempt=$((attempt + 1))' "$workflow" ||
   ! grep -qF -- '--kill-after=10 180 cosign verify \' "$workflow" ||
   ! grep -qF -- '--kill-after=10 180 cosign verify-attestation' "$workflow" ||
   ! grep -qF '::notice::pushed $IMAGE@$digest' "$workflow" ||
   grep -qF 'until cosign sign' "$workflow"; then
  echo "FAIL ci.yml does not retry sign and attest separately with a capped attempt, a per-command budget, capped verification, and the pushed digest" >&2
  failures=$((failures + 1))
else
  echo "ok   the publish step caps each attempt and each command's retry budget"
fi

# A descendant that outlives `timeout` keeps the step's stdout pipe open, so
# every signing command must write to a file of its own; a pipe-based wrapper
# would reintroduce the stall it is meant to prevent. Verification moved to its
# own job, because its stall survived both a command timeout and a step timeout.
if ! grep -qF 'with_log "$RUNNER_TEMP/sign.log" retry cosign sign' "$workflow" ||
   ! grep -qF 'with_log "$RUNNER_TEMP/attest.log" retry cosign attest' "$workflow"; then
  echo "FAIL ci.yml does not run every signing command with its output in a file" >&2
  failures=$((failures + 1))
else
  echo "ok   every signing command writes to its own log file"
fi

# The failure path must report failure, and the digest notice must come before
# anything that can stall.
if ! awk '/failed after .* attempts in /{found=1} found && /return 1/{ok=1} END{exit !ok}' "$workflow"; then
  echo "FAIL the retry helper does not return 1 after its failure message" >&2
  failures=$((failures + 1))
else
  echo "ok   the retry helper returns failure after reporting it"
fi
notice_line=$(grep -nF '::notice::pushed $IMAGE@$digest' "$workflow" | head -1 | cut -d: -f1)
sign_line=$(grep -nF 'retry cosign sign' "$workflow" | head -1 | cut -d: -f1)
if [[ -z $notice_line || -z $sign_line || $notice_line -ge $sign_line ]]; then
  echo "FAIL ci.yml records the pushed digest after the first command that can stall" >&2
  failures=$((failures + 1))
else
  echo "ok   the pushed digest is recorded before the first command that can stall"
fi

# The signing job runs repository test code on a PR, so it holds no write token
# and pins every action; a floating tag would let that run change under it.
signing_block=$(job_block signing)
if [[ -z $signing_block ]]; then
  echo "FAIL ci.yml has no signing job" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tests/test-signing.sh' <<<"$signing_block"; then
  echo "FAIL the signing job does not run tests/test-signing.sh" >&2
  failures=$((failures + 1))
elif grep -qE '(packages|contents|id-token): write' <<<"$signing_block"; then
  echo "FAIL the signing job asks for a write token" >&2
  failures=$((failures + 1))
elif grep -F 'uses:' <<<"$signing_block" | grep -qvE '@[0-9a-f]{40} '; then
  echo "FAIL the signing job does not pin an action to a commit SHA" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tests/test-signing.sh' "$repo_root/tests/lint.sh"; then
  echo "FAIL tests/lint.sh does not shellcheck tests/test-signing.sh" >&2
  failures=$((failures + 1))
else
  echo "ok   the signing job pins its actions, holds no write token, and is shellchecked"
fi

# A hang must name its own step. Each signing step holds one command and the
# verification job holds its own bound; the logs upload on every outcome,
# because a timed-out step keeps no log of its own.
split_ok=1
for spec in 'Sign the digest:15' 'Attest the SBOM:15'; do
  step=${spec%%:*}
  bound=${spec##*:}
  if ! awk -v step="- name: ${step}" -v bound="timeout-minutes: ${bound}" \
       'index($0, step){found=1; next} found && index($0, bound){ok=1; exit} found && /- name:/{exit} END{exit !ok}' \
       "$workflow"; then
    echo "FAIL ci.yml does not bound '${step}' at ${bound} minutes" >&2
    failures=$((failures + 1))
    split_ok=0
  fi
done
if ((split_ok == 1)); then
  echo "ok   sign and attest each carry their own bound"
fi
if ! awk '/- name: Upload publish logs/{found=1; next} found && /if: always\(\)/{ok=1; exit} found && /- name:/{exit} END{exit !ok}' "$workflow" ||
   ! grep -qF 'path: ${{ runner.temp }}/*.log' "$workflow" ||
   [[ $(grep -cF 'source "$RUNNER_TEMP/helpers.sh"' "$workflow") -lt 3 ]]; then
  echo "FAIL the publish logs do not upload on every outcome, or a signing step does not source the helpers" >&2
  failures=$((failures + 1))
else
  echo "ok   the publish logs upload on every outcome and the signing steps source the helpers"
fi

# Verification reads the registry and the transparency log on its own, and its
# stall outlived both a command timeout and a step timeout, so only a job bound
# ends it. It must hold no OIDC identity, and promotion must wait for it. The
# digest crosses the job boundary as a job output, so a lost output or a renamed
# step id would leave verification with an empty digest.
publish_block=$(job_block publish)
verify_block=$(job_block verify)
promote_block=$(job_block promote)
if [[ -z $publish_block ]] ||
   ! grep -qF 'digest: ${{ steps.push.outputs.digest }}' <<<"$publish_block" ||
   ! grep -qF 'id: push' <<<"$publish_block" ||
   ! grep -qF 'echo "digest=$(cat "$RUNNER_TEMP/digest")" >> "$GITHUB_OUTPUT"' <<<"$publish_block"; then
  echo "FAIL the publish job does not export the pushed digest as a job output" >&2
  failures=$((failures + 1))
elif [[ -z $verify_block ]] ||
   ! grep -qF 'cosign verify' <<<"$verify_block" ||
   ! grep -qF 'cosign verify-attestation' <<<"$verify_block" ||
   ! grep -qF 'timeout-minutes: 20' <<<"$verify_block" ||
   [[ $(grep -cF 'DIGEST: ${{ needs.publish.outputs.digest }}' <<<"$verify_block") -lt 2 ]] ||
   grep -qF 'id-token: write' <<<"$verify_block"; then
  echo "FAIL the verify job is missing, unbounded, does not read the publish digest, or asks for an OIDC identity" >&2
  failures=$((failures + 1))
elif [[ $(grep -cF 'head -c 20000' <<<"$verify_block") -lt 2 ]] ||
     ! grep -qF '>"$RUNNER_TEMP/verify.log" || status=$?' <<<"$verify_block" ||
     ! grep -qF '>"$RUNNER_TEMP/verify-attestation.log" || status=$?' <<<"$verify_block" ||
     ! awk '/- name: Upload verify logs/{found=1; next} found && /if: always\(\)/{ok=1; exit} found && /- name:/{exit} END{exit !ok}' <<<"$verify_block" ||
     ! grep -qE 'name: verify-logs$' <<<"$verify_block"; then
  echo "FAIL the verify job does not keep cosign's payload out of the step log, or does not upload the logs on every outcome" >&2
  failures=$((failures + 1))
elif [[ $(grep -cF -- '- name: Verify the signature' <<<"$verify_block") -ne 1 ]] ||
     [[ $(grep -cF -- '- name: Verify the attestation' <<<"$verify_block") -ne 1 ]] ||
     ! awk '
      BEGIN { want="exit \"$status\"" }
      /^[[:space:]]*- name: Verify (the signature|the attestation|the provenance)$/ {
        if (in_step && last != want) bad=1
        in_step=1; last=""; next
      }
      in_step && /^[[:space:]]*- name:/ {
        if (last != want) bad=1
        in_step=0
      }
      in_step && NF { last=$0; sub(/^[[:space:]]+/, "", last) }
      END {
        if (in_step && last != want) bad=1
        exit bad
      }' <<<"$verify_block"; then
  echo "FAIL ci.yml does not end both verify steps with exit \"\$status\", so a failed cosign check could report green" >&2
  failures=$((failures + 1))
elif [[ -z $promote_block ]] ||
     ! grep -qF 'needs: [publish, verify]' <<<"$promote_block" ||
     ! grep -qF "if: github.event_name == 'schedule' || inputs.promote" <<<"$promote_block"; then
  echo "FAIL promotion is missing, does not run on a green scheduled build, or can run before verification passes" >&2
  failures=$((failures + 1))
else
  echo "ok   verification has its own job bound and promotion waits for it"
fi

# The host image updates by pulling latest, so the weekly rebuild has to publish
# and promote with no operator action. A tag that names only the commit moves
# when an unchanged tree rebuilds, so every build carries the UTC date and the
# run number as well.
if ! grep -qF "cron: '0 3 * * 0'" "$workflow"; then
  echo "FAIL ci.yml has no weekly schedule, so no fresh base reaches the host by itself" >&2
  failures=$((failures + 1))
elif ! grep -qF "github.event_name == 'schedule'" <<<"$publish_block"; then
  echo "FAIL the publish job does not run for a scheduled build, so a weekly rebuild is never published" >&2
  failures=$((failures + 1))
elif ! grep -qF 'tag="sha-${GITHUB_SHA}-$(date -u +%Y%m%d)-${GITHUB_RUN_NUMBER}"' <<<"$publish_block" ||
     ! grep -qF 'podman push --digestfile "$RUNNER_TEMP/digest" "$IMAGE:$tag"' <<<"$publish_block"; then
  echo "FAIL ci.yml does not tag each build with its commit, UTC date, and run number" >&2
  failures=$((failures + 1))
else
  echo "ok   the weekly schedule publishes an immutable dated tag and promotes on green"
fi

# Provenance is a claim about the build, and the SBOM attestation is a claim
# about the contents, so the image needs both. The attestation must name the
# pushed digest; an attestation of the tag would say nothing about the image
# that shipped. Verification reads the registry copy and pins the signer, so an
# attestation from another workflow or repository cannot satisfy it (#5).
attest_line=$(grep -nF '      - name: Attest build provenance' <<<"$publish_block" | head -1 | cut -d: -f1)
push_line=$(grep -nF '      - name: Push the dated tag' <<<"$publish_block" | head -1 | cut -d: -f1)
if [[ -z $attest_line || -z $push_line || $attest_line -le $push_line ]]; then
  echo "FAIL ci.yml attests provenance before it has pushed a digest to attest" >&2
  failures=$((failures + 1))
elif ! grep -qF 'attestations: write' <<<"$publish_block" ||
   ! grep -qF 'uses: actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6 # v4.2.2' <<<"$publish_block" ||
   ! grep -qF 'subject-name: ${{ env.IMAGE }}' <<<"$publish_block" ||
   ! grep -qF 'subject-digest: ${{ steps.push.outputs.digest }}' <<<"$publish_block" ||
   ! grep -qF 'push-to-registry: true' <<<"$publish_block" ||
   ! grep -qF 'create-storage-record: false' <<<"$publish_block"; then
  echo "FAIL ci.yml does not attest build provenance for the pushed digest, or asks for a permission the step does not need" >&2
  failures=$((failures + 1))
elif ! grep -qF 'retry cosign attest --yes --new-bundle-format' <<<"$publish_block" ||
     ! grep -qF -- '--predicate sbom/ultus-atomic.spdx.json --type spdxjson' <<<"$publish_block"; then
  # A legacy tag attachment becomes invisible once any Sigstore bundle
  # references the digest, because cosign then verifies in bundle mode only.
  # Run 43106659542 failed verify that way after the provenance bundle landed.
  echo "FAIL ci.yml attests the SBOM without --new-bundle-format, so the provenance bundle hides it from cosign verify-attestation" >&2
  failures=$((failures + 1))
elif [[ -z $verify_block ]] ||
     ! grep -qF 'gh attestation verify "oci://$IMAGE@$DIGEST"' <<<"$verify_block" ||
     ! grep -qF -- '--bundle-from-oci' <<<"$verify_block" ||
     ! grep -qF -- '--cert-identity "https://github.com/ultus-net/ultus-atomic/.github/workflows/ci.yml@refs/heads/main"' <<<"$verify_block" ||
     ! grep -qF '>"$RUNNER_TEMP/verify-provenance.log" 2>&1 || status=$?' <<<"$verify_block"; then
  echo "FAIL ci.yml does not verify the provenance of the digest it published" >&2
  failures=$((failures + 1))
else
  echo "ok   the pushed digest carries build provenance and verify pins the signer identity"
fi

# Run the helper itself with scaled constants: greps cannot show that a hang is
# cut, and the helper is the only thing that stops a stall eating the job.
retry_root=$(mktemp -d)
sbom_root=
trap 'rm -rf "$cond_root" "$sbom_root" "$retry_root"' EXIT
sed -n '/^          retry() {/,/^          }$/p' "$workflow" | sed 's/^          //' |
  sed 's/max=5 budget=600/max=5 budget=5/; s/remaining < 300 ? remaining : 300/remaining < 2 ? remaining : 2/; s/pause=30/pause=1/' \
    >"$retry_root/retry.sh"
started_at=$SECONDS
if ! bash -c 'source "$1"; retry sleep 60' _ "$retry_root/retry.sh" 2>/dev/null; then
  if ((SECONDS - started_at > 12)); then
    echo "FAIL the retry helper let a hanging command run past its budget" >&2
    failures=$((failures + 1))
  else
    echo "ok   the retry helper cuts a hanging command inside its budget"
  fi
else
  echo "FAIL the retry helper reported success for a hanging command" >&2
  failures=$((failures + 1))
fi
if bash -c 'source "$1"; retry true' _ "$retry_root/retry.sh" 2>/dev/null; then
  echo "ok   the retry helper returns success without retrying"
else
  echo "FAIL the retry helper reported failure for a command that succeeded" >&2
  failures=$((failures + 1))
fi

# with_log must print its command's output and keep its status, or a failed
# sign would read as success and a stall would show nothing. Assert and run the
# extracted helper, not the file, so a duplicate literal elsewhere cannot
# satisfy the check. No fixture can wedge a log read, so a removed `|| true` is
# caught by the grep; the `bash -e` run catches a dropped status capture,
# because errexit would abort before the file is printed.
sed -n '/^          with_log() {/,/^          }$/p' "$workflow" | sed 's/^          //' \
  >"$retry_root/with_log.sh"
if ! grep -qF '"$@" >>"$file" 2>&1 || status=$?' "$retry_root/with_log.sh" ||
   ! grep -qF 'timeout 10 head -c 20000 "$file" || true' "$retry_root/with_log.sh" ||
   ! grep -qF 'echo "[with_log: printed 20000 of ${bytes} bytes from ${file##*/}]"' "$retry_root/with_log.sh" ||
   ! grep -qF 'return "$status"' "$retry_root/with_log.sh"; then
  echo "FAIL with_log does not bound its print, report the cut, or keep its command's status" >&2
  failures=$((failures + 1))
else
  echo "ok   with_log bounds its print, reports the cut, and keeps its command's status"
fi
logged=$(bash -ec 'source "$1"; with_log "$2" bash -c "echo printed; exit 3"' _ \
  "$retry_root/with_log.sh" "$retry_root/out.log" 2>&1) && rc=0 || rc=$?
if ((rc != 3)); then
  echo "FAIL with_log under bash -e did not keep its command's exit status (got $rc, expected 3)" >&2
  failures=$((failures + 1))
elif [[ $logged != *printed* ]]; then
  echo "FAIL with_log did not print its command's output" >&2
  failures=$((failures + 1))
else
  echo "ok   with_log under bash -e prints its command's output and keeps its failure status"
fi

# A command that prints a large single line must have its print trimmed by the
# bounded `head -c 20000`, as cosign verify-attestation does. The file keeps the
# whole output; only the step log is bounded.
cat >"$retry_root/long.sh" <<'SH'
head -c 30000 </dev/zero | tr '\0' A
SH
bash -ec 'source "$1"; with_log "$2" bash "$3"' _ \
  "$retry_root/with_log.sh" "$retry_root/long.log" "$retry_root/long.sh" \
  >"$retry_root/long.out" 2>&1 && rc=0 || rc=$?
if ((rc != 0)); then
  echo "FAIL with_log reported failure for a command that printed one long line" >&2
  failures=$((failures + 1))
elif [[ $(wc -c <"$retry_root/long.log") -ne 30000 ]]; then
  echo "FAIL with_log did not keep the full output in the file" >&2
  failures=$((failures + 1))
elif [[ $(wc -c <"$retry_root/long.out") -gt 21000 ]]; then
  echo "FAIL with_log did not trim its print to 20000 bytes (got $(wc -c <"$retry_root/long.out") bytes)" >&2
  failures=$((failures + 1))
elif ! grep -qF '[with_log: printed 20000 of 30000 bytes from long.log]' "$retry_root/long.out"; then
  echo "FAIL with_log did not report the bytes it dropped" >&2
  failures=$((failures + 1))
else
  echo "ok   with_log trims one long line to 20000 bytes and reports the drop"
fi

cat >"$retry_root/long-fail.sh" <<'SH'
head -c 30000 </dev/zero | tr '\0' A
exit 3
SH
bash -ec 'source "$1"; with_log "$2" bash "$3"' _ \
  "$retry_root/with_log.sh" "$retry_root/long-fail.log" "$retry_root/long-fail.sh" \
  >"$retry_root/long-fail.out" 2>&1 && rc=0 || rc=$?
if ((rc != 3)); then
  echo "FAIL with_log dropped the exit status of a command that printed a long line (got $rc)" >&2
  failures=$((failures + 1))
elif [[ $(wc -c <"$retry_root/long-fail.out") -gt 21000 ]] ||
     ! grep -qF '[with_log: printed 20000 of 30000 bytes from long-fail.log]' "$retry_root/long-fail.out"; then
  echo "FAIL with_log did not trim and report the long output of a failing command" >&2
  failures=$((failures + 1))
else
  echo "ok   with_log trims a long line and keeps the failing command's status"
fi

# Rekor's public instance rejects the full file inventory, so the filter must
# keep dropping files and the relationships that point at them.
sbom_root=$(mktemp -d)
cat >"$sbom_root/in.json" <<'JSON'
{
  "SPDXID": "SPDXRef-DOCUMENT",
  "files": [
    {"fileName": "etc/motd", "SPDXID": "SPDXRef-File-etc-motd"},
    {"fileName": "usr/bin/sh", "SPDXID": "SPDXRef-File-usr-bin-sh"}
  ],
  "packages": [
    {"SPDXID": "SPDXRef-Package-coreutils", "name": "coreutils"},
    {
      "SPDXID": "SPDXRef-Package-bash",
      "name": "bash",
      "filesAnalyzed": true,
      "packageVerificationCode": {"packageVerificationCodeValue": "d6a770ba38583ed4bb4525bd96e50461655d2758"}
    }
  ],
  "relationships": [
    {"spdxElementId": "SPDXRef-Package-coreutils", "relationshipType": "CONTAINS", "relatedSpdxElement": "SPDXRef-File-etc-motd"},
    {"spdxElementId": "SPDXRef-Package-coreutils", "relationshipType": "DEPENDENCY_OF", "relatedSpdxElement": "SPDXRef-Package-bash"},
    {"spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES", "relatedSpdxElement": "SPDXRef-Package-coreutils"}
  ]
}
JSON
if ! command -v jq >/dev/null 2>&1; then
  echo "FAIL jq is missing, so the SBOM filter cannot be checked" >&2
  failures=$((failures + 1))
elif ! jq -c -f "$repo_root/build/sbom-packages-only.jq" \
     "$sbom_root/in.json" >"$sbom_root/out.json"; then
  echo "FAIL build/sbom-packages-only.jq did not run" >&2
  failures=$((failures + 1))
elif [[ $(jq '.files | length' "$sbom_root/out.json") != 0 ]] ||
     [[ $(jq '.relationships | length' "$sbom_root/out.json") != 2 ]] ||
     [[ $(jq '[.packages[] | select(.filesAnalyzed != false or .packageVerificationCode != null)] | length' \
          "$sbom_root/out.json") != 0 ]] ||
     jq -e '.relationships[] | select(.relatedSpdxElement == "SPDXRef-File-etc-motd")' \
       "$sbom_root/out.json" >/dev/null; then
  echo "FAIL the SBOM filter keeps files, their relationships, or a package that still claims analysis" >&2
  failures=$((failures + 1))
elif ! grep -qF 'jq -c -f build/sbom-packages-only.jq' "$workflow" ||
     ! grep -qF '> ultus-atomic.spdx.json' "$workflow" ||
     ! grep -qF 'path: ultus-atomic.spdx.json' "$workflow"; then
  echo "FAIL ci.yml does not filter the SBOM into the uploaded file" >&2
  failures=$((failures + 1))
else
  echo "ok   the SBOM filter drops files and their relationships"
fi

# A report-only scan hides a new finding, and an ignore entry without an expiry
# hides it forever. Both are regressions the run would otherwise not show.
trivyignore=$repo_root/.trivyignore
if [[ ! -f $trivyignore ]]; then
  echo "FAIL .trivyignore is missing" >&2
  failures=$((failures + 1))
else
  trivy_entries=$(grep -cE '^(CVE-[0-9]{4}-[0-9]+|GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}) ' "$trivyignore" || true)
  trivy_bad=$(grep -nEv '^[[:space:]]*(#.*)?$|^(CVE-[0-9]{4}-[0-9]+|GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}) exp:[0-9]{4}-[0-9]{2}-[0-9]{2}$' "$trivyignore" || true)
  if [[ -n $trivy_bad ]]; then
    echo "FAIL .trivyignore has a line that is not a comment or '<advisory-id> exp:<date>':"$'\n'"$trivy_bad" >&2
    failures=$((failures + 1))
  elif ((trivy_entries == 0)); then
    echo "FAIL .trivyignore has no triaged entries" >&2
    failures=$((failures + 1))
  elif ! grep -qF -- '--exit-code 1' "$workflow" ||
       grep -qF 'continue-on-error: true' "$workflow" ||
       ! grep -qF -- '--ignorefile .trivyignore' "$workflow"; then
    echo "FAIL the vulnerability scan does not fail on a new finding or read .trivyignore" >&2
    failures=$((failures + 1))
  elif ! awk '/- name: Upload scan report/{found=1; next} found && /if: always\(\)/{ok=1; exit} found && /- name:/{exit} END{exit !ok}' "$workflow"; then
    echo "FAIL the scan-report upload does not run on failure" >&2
    failures=$((failures + 1))
  else
    echo "ok   the trivy scan is blocking, reads expiring ignores, and keeps the report on failure"
  fi
fi

# Changelog truncation gate: fail if the working tree's CHANGELOG.md has fewer
# lines than the same file on the base branch. Prefer origin/main, fall back to
# main, and emit a clear FAIL if neither resolves.
base_ref=$(git -C "$repo_root" rev-parse --verify origin/main 2>/dev/null || true)
if [[ -z $base_ref ]]; then
  base_ref=$(git -C "$repo_root" rev-parse --verify main 2>/dev/null || true)
fi
if [[ -z $base_ref ]]; then
  echo "FAIL cannot resolve a base ref (origin/main or main); cannot compare CHANGELOG.md" >&2
  failures=$((failures + 1))
else
  # Use a temp file so git show's exit status decides whether the file exists
  # at the base ref. Remove the tempdir on every path.
  tmpd=$(mktemp -d) || tmpd=""
  if [[ -z $tmpd ]]; then
    echo "FAIL cannot create tempdir to compare CHANGELOG.md" >&2
    failures=$((failures + 1))
  else
    if ! git -C "$repo_root" show "${base_ref}:CHANGELOG.md" >"$tmpd/base_changelog" 2>/dev/null; then
      echo "FAIL ${base_ref}:CHANGELOG.md not found; cannot compare changelogs" >&2
      failures=$((failures + 1))
      rm -rf "$tmpd"
    elif [[ ! -f $repo_root/CHANGELOG.md ]]; then
      echo "FAIL CHANGELOG.md is missing from the tree; cannot compare to ${base_ref}" >&2
      failures=$((failures + 1))
      rm -rf "$tmpd"
    else
      base_count=$(wc -l <"$tmpd/base_changelog" || true)
      tree_count=$(wc -l < "$repo_root/CHANGELOG.md" || true)
      rm -rf "$tmpd"
      if [[ $tree_count -lt $base_count ]]; then
        echo "FAIL CHANGELOG.md truncated: ${base_ref} has ${base_count} lines, tree has ${tree_count} lines" >&2
        failures=$((failures + 1))
      else
        echo "ok   CHANGELOG.md is not shorter than ${base_ref} (tree ${tree_count}, base ${base_count})"
      fi
    fi
  fi
fi

# The old repository/image token belongs to the historical record now. A live
# file may still name a historical path, and the upgrade rule must name the /etc
# file it removes, but nothing else may carry the token. git grep reads tracked
# file content only; the binding check above covers symlink targets. The only
# line allowed inside a live script is the definition above, so a stray use in
# this file still reds.
allowed_paths='^(docs/research/|docs/agents/|docs/superpowers/|CHANGELOG\.md:|overlay/usr/lib/tmpfiles\.d/ultus-atomic-upgrade\.conf:|tests/test-static\.sh:[0-9]+:legacy_token=)'
# A live doc cites the approved spec or plan by the filename it was recorded
# under, so that one citation stays.
allowed_citation="docs/superpowers/(specs|plans)/2026-11-09-$legacy_token"
bad=$(git grep -In -F -e "$legacy_token" | grep -Ev "$allowed_paths" | grep -Ev "$allowed_citation" || true)
if [[ -n $bad ]]; then
  echo "FAIL legacy token '${legacy_token}' found outside the historical record:" >&2
  printf "%s\n" "$bad" >&2
  failures=$((failures + 1))
else
  echo "ok   the old token appears only in the historical record and the upgrade rule"
fi

if ((failures > 0)); then
  exit 1
fi
echo "static checks passed"
