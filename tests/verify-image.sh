#!/usr/bin/env bash
# Run the built image's own lint and unit verification, then compare the
# installed third-party packages against the lock for its role.
#
#   tests/verify-image.sh [--no-package-lock] [--headless] [--server] [--nvidia] [--package-lock <lock>] [image]

set -euo pipefail

usage="Usage: ${BASH_SOURCE[0]} [--no-package-lock] [--headless] [--server] [--nvidia] [--package-lock <lock>] [image]"

# Parse optional leading flags
no_lock=0
headless=0
server=0
nvidia=0
lock_path=
while [[ ${1:-} == --* ]]; do
  case "$1" in
    --no-package-lock) no_lock=1; shift ;;
    --headless) headless=1; shift ;;
    --server) server=1; shift ;;
    --nvidia) nvidia=1; shift ;;
    # An explicit lock path wins over both role defaults, so a role can be
    # verified against a lock outside manifests/ without editing the script.
    --package-lock)
      [[ -n ${2:-} ]] || { echo "$usage" >&2; exit 2; }
      lock_path=$2; shift 2 ;;
    --*) echo "$usage" >&2; exit 2 ;;
  esac
done

image=${1:-localhost/ultus-atomic:dev}
runtime=${CONTAINER_RUNTIME:-podman}
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

"$runtime" run --rm "$image" bootc container lint
# The image's zstd CLI and libzstd must stay on one version. A 32-bit
# dependency can upgrade libzstd alone, and zstd's runtime check then refuses
# every call. dracut's lsinitrd reads the initramfs with zstd, so that
# mismatch broke the disk build (#173).
zstd_versions=$("$runtime" run --rm "$image" sh -c \
  'rpm -q --qf "%{NAME} %{VERSION}\n" zstd.x86_64 libzstd.x86_64') \
  || { echo "FAIL zstd or libzstd is not installed in the image" >&2; exit 1; }
zstd_version=$(awk '$1 == "zstd" { print $2 }' <<<"$zstd_versions")
libzstd_version=$(awk '$1 == "libzstd" { print $2 }' <<<"$zstd_versions")
if [[ -z $zstd_version || $zstd_version != "$libzstd_version" ]]; then
  echo "FAIL zstd ${zstd_version:-missing} and libzstd ${libzstd_version:-missing} versions differ" >&2
  exit 1
fi
"$runtime" run --rm "$image" zstd --version >/dev/null \
  || { echo "FAIL zstd ${zstd_version} does not run against libzstd ${libzstd_version}" >&2; exit 1; }
echo "ok   zstd and libzstd are both ${zstd_version}, and zstd runs"
# The desktop contract, expressed in terms any desktop satisfies: every unit the
# image ships outside a package, and every unit its own preset enables, verifies;
# every binding resolves; the greeter command and a session entry name
# executables; and first-login setup is gated, ordered, bounded and marks
# completion. Nothing below names the shipped desktop, so these assertions
# survive a swap. A headless image has none of it, so --headless skips the block,
# and so does --server: the server image ships no desktop at all.
if ((!headless && !server)); then
"$runtime" run --rm -i "$image" bash -s <<'IN_IMAGE'
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }

# A file in the preset or unit directories that no package owns is the image's
# own, which is the product-neutral way to find the desktop's wiring.
image_own() {
  local dir=$1 file
  for file in "$dir"/*; do
    [[ -f $file ]] || continue
    rpm -qf "$file" >/dev/null 2>&1 || echo "$file"
  done
}

mapfile -t own_presets < <(image_own /usr/lib/systemd/user-preset)
((${#own_presets[@]} > 0)) || fail "FAIL the image ships no user preset of its own"
mapfile -t preset_units < <(awk '$1 == "enable" { print $2 }' "${own_presets[@]}")
((${#preset_units[@]} > 0)) || fail "FAIL the image's own user preset enables no unit"
for unit in "${preset_units[@]}"; do
  [[ -f /usr/lib/systemd/user/$unit ]] || fail "FAIL the preset enables $unit, which the image does not ship"
done

# Every unit the image ships outside a package must verify, and so must every
# unit its own preset enables. This covers the module's units by ownership
# rather than by name, so a swapped desktop is verified without the verifier
# naming it.
mapfile -t own_system_units < <(image_own /usr/lib/systemd/system)
mapfile -t own_user_units < <(image_own /usr/lib/systemd/user)
verify_units=("${own_system_units[@]}" "${own_user_units[@]}" "${preset_units[@]/#//usr/lib/systemd/user/}")
((${#verify_units[@]} > 0)) || fail "FAIL the image ships no unit of its own"
systemd-analyze verify "${verify_units[@]}" ||
  fail "FAIL a unit the image ships or enables does not verify"

# Every binding in the image resolves, so no session starts against a missing
# unit.
bad=
while IFS= read -r -d '' link; do
  target=$(readlink "$link")
  [[ -e $target ]] || bad+="$link -> $target"$'\n'
done < <(find /usr/lib/systemd/system /usr/lib/systemd/user -type l \
  \( -path '*/.wants/*' -o -path '*/.requires/*' \) -print0)
[[ -z $bad ]] || fail "FAIL bindings point at missing units:"$'\n'"$bad"

# The greeter is configured and its command resolves.
[[ -f /etc/greetd/config.toml ]] || fail "FAIL the image ships no greeter configuration"
greeter_cmd=$(sed -n 's/^[[:space:]]*command[[:space:]]*=[[:space:]]*//p' /etc/greetd/config.toml | head -1)
greeter_cmd=${greeter_cmd//\"/}
greeter_cmd=${greeter_cmd%% *}
[[ -n $greeter_cmd ]] || fail "FAIL the greeter configuration names no command"
command -v "$greeter_cmd" >/dev/null || fail "FAIL the greeter command '$greeter_cmd' does not resolve"

# A session entry exists and names an executable, so the greeter can start one.
session=
for dir in /usr/share/wayland-sessions /usr/share/xsessions; do
  for entry in "$dir"/*.desktop; do
    [[ -f $entry ]] || continue
    session_cmd=$(sed -n 's/^Exec=//p' "$entry" | head -1)
    session_cmd=${session_cmd%% *}
    if [[ -n $session_cmd ]] && command -v "$session_cmd" >/dev/null 2>&1; then
      session=$entry
    fi
  done
done
[[ -n $session ]] || fail "FAIL no session entry names an executable"

# First-login setup is gated on a condition script, ordered, bounded and marks
# completion, so a crash retries and a hang cannot hold the session open.
setup_unit=
for unit in "${own_user_units[@]}"; do
  grep -q '^ExecCondition=' "$unit" && setup_unit=$unit
done
[[ -n $setup_unit ]] || fail "FAIL no user unit gates first-login setup on a condition"
condition=$(sed -n 's/^ExecCondition=//p' "$setup_unit" | head -1)
[[ -x $condition ]] || fail "FAIL the first-login condition $condition is not executable"
grep -q '^Before=graphical-session-pre.target' "$setup_unit" ||
  fail "FAIL the first-login unit is not ordered before the session"
grep -q '^TimeoutStartSec=' "$setup_unit" || fail "FAIL the first-login unit has no start timeout"
grep -q '^ExecStartPost=' "$setup_unit" || fail "FAIL the first-login unit writes no completion marker"
IN_IMAGE
echo "ok   the desktop contract holds: image units verify, bindings resolve, the greeter and a session start, first-login is bounded"
fi

# The first-boot provisioning is wired: the image carries the pinned Brewfile,
# declares the Flathub apps without the two RPM duplicates or Goose, and both
# units are enabled. The desktop contract above already verifies the units.
if ((!headless && !server)); then
  "$runtime" run --rm "$image" test -f /usr/share/ultus-atomic/Brewfile ||
    { echo "FAIL the image does not carry /usr/share/ultus-atomic/Brewfile" >&2; exit 1; }
  "$runtime" run --rm "$image" test -x /usr/bin/ultus-dogfood ||
    { echo "FAIL the image does not ship an executable /usr/bin/ultus-dogfood" >&2; exit 1; }
  preinstall_count=$("$runtime" run --rm "$image" sh -c \
    'cat /usr/share/flatpak/preinstall.d/*.preinstall' | grep -c '^\[Flatpak Preinstall ')
  if [[ $preinstall_count != 26 ]]; then
    echo "FAIL the image declares ${preinstall_count} Flatpaks, expected 26" >&2
    exit 1
  fi
  for app in org.mozilla.firefox org.chromium.Chromium io.github.block.Goose; do
    if "$runtime" run --rm "$image" grep -qF "$app" \
        /usr/share/flatpak/preinstall.d/50-ultus-atomic.preinstall; then
      echo "FAIL the Flatpak declaration includes ${app}" >&2
      exit 1
    fi
  done
  for unit in flatpak-preinstall.service ultus-atomic-first-boot-tools.service; do
    "$runtime" run --rm "$image" systemctl is-enabled "$unit" | grep -qx enabled ||
      { echo "FAIL ${unit} is not enabled in the desktop image" >&2; exit 1; }
  done
  echo "ok   the first-boot provisioning is wired: ${preinstall_count} Flatpaks declared, both units enabled"
fi

# Every path the module ships must be present in the image, so the relocated
# overlay is proven to land where systemd and the session look. The paths come
# from the tree, not from a list of product names, so a swapped desktop is
# covered by the same assertion.
module_overlay=$repo_root/modules/desktop
if ((!headless && !server)) && [[ -d $module_overlay ]]; then
  mapfile -t module_paths < <(cd "$module_overlay" && find . \( -type f -o -type l \) -printf '/%P\n' | sort)
  ((${#module_paths[@]} > 0)) || { echo "FAIL modules/desktop/ is empty" >&2; exit 1; }
  missing=$(printf '%s\n' "${module_paths[@]}" |
    "$runtime" run --rm -i "$image" bash -c 'while read -r path; do [[ -e $path ]] || echo "$path"; done')
  if [[ -n $missing ]]; then
    echo "FAIL the desktop module ships paths the image does not carry:"$'\n'"$missing" >&2
    exit 1
  fi
  echo "ok   every path in modules/desktop/ is present in the image (${#module_paths[@]} paths)"
fi
# An upgrade preserves /etc, so the rule that removes the previous identity's
# motd file and its stale user-unit links has to travel in the image itself. The
# shared overlay ships it to both variants. Compare the image copy to the tracked
# rule so a build that drops or rewrites it reds here.
upgrade_rule=/usr/lib/tmpfiles.d/ultus-atomic-upgrade.conf
upgrade_want=$(grep -v '^#' "$repo_root/overlay$upgrade_rule")
upgrade_got=$("$runtime" run --rm "$image" grep -v '^#' "$upgrade_rule" 2>/dev/null)
if [[ -z $upgrade_got || $upgrade_got != "$upgrade_want" ]]; then
  echo "FAIL the image does not carry the tracked ${upgrade_rule} rule" >&2
  exit 1
fi
echo "ok   the image carries the overlay rule that cleans the previous identity's /etc entries"
# Prove what the rule does on a throwaway root, for both kinds of entry the
# previous identity left behind: a regular file and a symlink. The probe reads
# the removals from the rule itself, so it cannot drift from it. A real in-place
# upgrade needs a VM, so this pins the rule's effect in every image build.
upgrade_probe=$("$runtime" run --rm "$image" bash -c '
  set -eu
  rule=/usr/lib/tmpfiles.d/ultus-atomic-upgrade.conf
  mapfile -t legacy < <(sed -n "s/^r \\([^ ]*\\) .*/\\1/p" "$rule")
  # The previous identity wrote exactly three entries under /etc: its motd file
  # and the two user-unit links its preset made.
  if (( ${#legacy[@]} != 3 )); then echo "expected-3-removals-found-${#legacy[@]}"; exit 0; fi
  status=ok
  for kind in file link; do
    root=/tmp/tmpfiles-probe-$kind
    mkdir -p "$root/usr/lib/tmpfiles.d"
    cp "$rule" "$root$rule"
    for path in "${legacy[@]}"; do
      mkdir -p "$root$(dirname "$path")"
      if [[ $kind == file ]]; then
        : > "$root$path"
      else
        ln -s /usr/lib/systemd/user/gone.service "$root$path"
      fi
    done
    : > "$root/etc/motd.d/ultus-atomic"
    systemd-tmpfiles --remove --root="$root" >/dev/null
    for path in "${legacy[@]}"; do
      if [[ -e $root$path || -L $root$path ]]; then status="kept-$kind-$path"; fi
    done
    if [[ ! -e $root/etc/motd.d/ultus-atomic ]]; then status=current-motd-removed; fi
  done
  echo "$status"
') || { echo "FAIL the upgrade rule probe did not run in the image" >&2; exit 1; }
if [[ $upgrade_probe != ok ]]; then
  echo "FAIL the upgrade rule left the wrong state: ${upgrade_probe}" >&2
  exit 1
fi
echo "ok   the upgrade rule removes the previous identity's /etc entries, file and symlink, and keeps the current motd"
# The probe proves the rule's effect on a root. This proves the boot path that
# applies it: the unit must be wanted by sysinit.target, ordered before it, and
# invoke systemd-tmpfiles with --remove, which is what reaches a preserved /etc.
upgrade_boot=$("$runtime" run --rm "$image" bash -c '
  set -eu
  unit=/usr/lib/systemd/system/systemd-tmpfiles-setup.service
  want=/usr/lib/systemd/system/sysinit.target.wants/systemd-tmpfiles-setup.service
  if [[ ! -e $want ]]; then echo not-wanted-by-sysinit; exit 0; fi
  if ! grep -qxF "ExecStart=systemd-tmpfiles --create --remove --boot --exclude-prefix=/dev" "$unit"; then
    echo no-remove-boot-run
    exit 0
  fi
  if ! grep -qxF "Before=sysinit.target" "$unit"; then echo no-sysinit-ordering; exit 0; fi
  echo ok
') || { echo "FAIL the upgrade rule's boot path did not run in the image" >&2; exit 1; }
if [[ $upgrade_boot != ok ]]; then
  echo "FAIL the upgrade rule's boot path is not wired: ${upgrade_boot}" >&2
  exit 1
fi
echo "ok   systemd-tmpfiles-setup.service is wanted by sysinit.target and runs systemd-tmpfiles --remove --boot"
# The pinned base's /etc/dnf/dnf.conf carries only a comment and [main], and the
# overlay replaces it with the linutil Configure DNF defaults (#111). Ask dnf5
# for the values it resolves, so a file that parses but is not read still reds.
dnf_conf=$("$runtime" run --rm "$image" dnf5 --dump-main-config) \
  || { echo "FAIL dnf5 cannot dump the main configuration in the image" >&2; exit 1; }
for want in 'max_parallel_downloads = 10' 'fastestmirror = 1' 'defaultyes = 1' 'gpgcheck = 1'; do
  if ! grep -qxF "$want" <<<"$dnf_conf"; then
    echo "FAIL dnf5 does not resolve '${want}' from overlay/etc/dnf/dnf.conf" >&2
    exit 1
  fi
done
echo "ok   dnf5 resolves the four overlay defaults (#111)"
# firewalld is enabled in the image and the overlay replaces the public zone with
# a closed baseline (#116). Assert the file parses and that the effective service
# set is exactly that baseline, so a distro default change or an added service
# reds here instead of widening the image silently.
"$runtime" run --rm "$image" firewall-offline-cmd --check-config \
  || { echo "FAIL the firewalld configuration does not parse in the image" >&2; exit 1; }
zone_services=$("$runtime" run --rm "$image" firewall-offline-cmd --zone=public --list-services) \
  || { echo "FAIL firewall-offline-cmd cannot list the public zone services" >&2; exit 1; }
if [[ $zone_services != 'dhcpv6-client ssh' ]]; then
  echo "FAIL the public zone allows '${zone_services}', expected 'dhcpv6-client ssh'" >&2
  exit 1
fi
echo "ok   the public zone allows exactly dhcpv6-client and ssh (#116)"
# Every name in every manifest has to resolve in the built image. Query them in
# one call, so a silently dropped name fails here rather than at the first
# login, and a new manifest entry is covered without touching this script. Some
# entries are provides rather than package names (xinit), so query by
# whatprovides.
manifests=("$repo_root/manifests/packages-common.txt")
desktop_manifest=$repo_root/manifests/packages-desktop.txt
# A headless build installs the shared set only, and the server image asserts
# the desktop set is absent, so neither reads the module's manifest here.
[[ -f $desktop_manifest && $headless -eq 0 && $server -eq 0 ]] && manifests+=("$desktop_manifest")
packages=$(grep -hEv '^[[:space:]]*(#.*)?$' "${manifests[@]}")
# shellcheck disable=SC2086 # Word splitting is intended: the manifest is one name per line.
if ! "$runtime" run --rm "$image" rpm -q --whatprovides $packages >/dev/null; then
  "$runtime" run --rm "$image" rpm -q --whatprovides $packages >&2 || true
  echo "FAIL a name from a manifest does not resolve in the image" >&2
  exit 1
fi
# The Fedora base enables sshd.service, and this image documents that a fresh
# install has no console or SSH login. A base bump must not restore it.
state=$("$runtime" run --rm "$image" systemctl is-enabled sshd.service 2>&1 || true)
if [[ $state != disabled ]]; then
  echo "FAIL sshd.service is '${state}', expected disabled" >&2
  exit 1
fi
# bootc runs bootupd only at install time and never runs bootupctl update after,
# so the base's enabled unit fails on a first boot. The overlay masks it.
state=$("$runtime" run --rm "$image" systemctl is-enabled bootloader-update.service 2>&1 || true)
if [[ $state != masked ]]; then
  echo "FAIL bootloader-update.service is '${state}', expected masked" >&2
  exit 1
fi
# The spec bakes Tailscale into every role, so the daemon is enabled in every
# image. The package is in the shared manifest and the block above resolves it.
# Enabling the unit joins no tailnet (#151).
state=$("$runtime" run --rm "$image" systemctl is-enabled tailscaled.service 2>&1 || true)
if [[ $state != enabled ]]; then
  echo "FAIL tailscaled.service is '${state}', expected enabled" >&2
  exit 1
fi
# tailscaled keeps its node key and state under /var/lib/tailscale, and the
# package creates that directory empty. A state file in the image would make
# every host boot as the same tailnet node, so assert the directory is empty
# rather than absent (#151).
state_files=$("$runtime" run --rm "$image" ls -A /var/lib/tailscale 2>/dev/null || true)
if [[ -n $state_files ]]; then
  echo "FAIL the image ships tailscaled state: ${state_files}" >&2
  exit 1
fi
# Secure Boot needs no per-machine enrollment only while the base keeps Fedora's
# kernel and modules. The signature is the whole difference between that base
# and a base that ships its own signed kernel, so check the issuer here (#65).
# The repository mounts at /opt because /mnt is a symlink in this base and an
# older crun cannot create a bind mount over it (run 43174150389).
"$runtime" run --rm -v "$repo_root:/opt:ro" "$image" \
  bash /opt/tests/verify-kernel-signature.sh
# xdg-desktop-portal reads /etc before /usr/share, so the override is what
# routes FileChooser to gtk instead of nautilus, which this image does not ship.
# The override is a module file, so a headless image has none and the server
# image ships no file that could carry it.
if ((!headless && !server)); then
  "$runtime" run --rm "$image" grep -qx \
    'org.freedesktop.impl.portal.FileChooser=gtk;' \
    /etc/xdg-desktop-portal/niri-portals.conf \
    || { echo "FAIL the file-chooser portal override is missing or wrong" >&2; exit 1; }
fi
# Steam pulls the 32-bit graphics stack through its own dependencies, so this
# driver is not a manifest name and needs its own assertion. The dotfiles
# bootstrap installs its npm globals only when npm exists, and it needs Node's
# TypeScript type stripping, on by default from 22.18. Fedora splits npm into
# its own package, so both the runtime and npm are checked (#67).
if ((!headless && !server)); then
  "$runtime" run --rm "$image" rpm -q mesa-vulkan-drivers.i686 \
    || { echo "FAIL the 32-bit mesa Vulkan driver is not installed" >&2; exit 1; }
  node_version=$("$runtime" run --rm "$image" node --version) \
    || { echo "FAIL node is not runnable in the image" >&2; exit 1; }
  node_semver=${node_version#v}
  node_major=${node_semver%%.*}
  node_minor=${node_semver#*.}
  node_minor=${node_minor%%.*}
  if (( node_major < 22 || (node_major == 22 && node_minor < 18) )); then
    echo "FAIL node ${node_version} predates the 22.18 the dotfiles require" >&2
    exit 1
  fi
  "$runtime" run --rm "$image" npm --version >/dev/null \
    || { echo "FAIL npm is not runnable in the image" >&2; exit 1; }
fi
# The server image carries the base plus packages-server.txt and one module.
# Anything from the desktop manifest in it means the split failed, not that the
# verifier is strict.
if ((server)); then
  desktop_list=$(grep -Ev '^[[:space:]]*(#.*)?$' "$repo_root/manifests/packages-desktop.txt")
  # Query each name separately and use its status, so rpm's missing-provider
  # diagnostics cannot look like installed packages. --whatprovides covers
  # virtual names such as xinit.
  present=$("$runtime" run --rm -i "$image" bash -c '
    while IFS= read -r name; do
      if rpm -q --whatprovides "$name" >/dev/null 2>&1; then
        printf "%s\n" "$name"
      fi
    done
  ' <<<"$desktop_list")
  if [[ -n $present ]]; then
    echo "FAIL the server image installs desktop packages:"$'\n'"$present" >&2
    exit 1
  fi
  "$runtime" run --rm "$image" test -f /usr/lib/systemd/system/var-srv.mount \
    || { echo "FAIL var-srv.mount is missing" >&2; exit 1; }
  "$runtime" run --rm "$image" systemd-analyze verify /usr/lib/systemd/system/var-srv.mount \
    || { echo "FAIL var-srv.mount does not verify" >&2; exit 1; }
  echo "ok   var-srv.mount passes systemd-analyze verify"
  "$runtime" run --rm "$image" systemctl is-enabled var-srv.mount | grep -qx enabled \
    || { echo "FAIL var-srv.mount is not enabled" >&2; exit 1; }
  "$runtime" run --rm "$image" rpm -q tailscale restic >/dev/null \
    || { echo "FAIL the server image lacks tailscale or restic" >&2; exit 1; }
  if "$runtime" run --rm "$image" test -e /etc/flatpak/remotes.d/flathub.flatpakrepo; then
    echo "FAIL the server image seeds the Flathub remote" >&2
    exit 1
  fi
  echo "ok   the server image carries no desktop package and has an enabled data-disk mount unit"

  # The rootless workloads need the account, both subordinate ranges and the
  # linger flag; without any one of the three rootless podman cannot map a uid.
  "$runtime" run --rm "$image" bash -lc '
    getent passwd agents | grep -q ":1000:1000:" &&
    grep -qx "agents:100000:65536" /etc/subuid &&
    grep -qx "agents:100000:65536" /etc/subgid &&
    test -f /var/lib/systemd/linger/agents
  ' || { echo "FAIL the server image lacks the agents user, ranges, or linger flag" >&2; exit 1; }

  # Every unit this part ships must be installed and enabled. A unit disabled by
  # a preset is a server that boots without its role.
  server_units='ultus-data-prepare.service ultus-network.service ultus-tailnet.service
    opencode-env.service hermes-env.service opencode.service hermes.service
    ultus-health.timer ultus-backup.timer ultus-backup-forget.timer
    ultus-update-window.timer'
  for unit in $server_units; do
    "$runtime" run --rm "$image" systemctl is-enabled "$unit" | grep -qx enabled \
      || { echo "FAIL ${unit} is not enabled in the server image" >&2; exit 1; }
  done
  echo "ok   every server unit is enabled"

  "$runtime" run --rm "$image" bash -lc \
    'systemd-analyze verify /usr/lib/systemd/system/ultus-*.service \
       /usr/lib/systemd/system/ultus-*.timer /usr/lib/systemd/system/opencode.service \
       /usr/lib/systemd/system/hermes.service' \
    || { echo "FAIL a server unit does not pass systemd-analyze verify" >&2; exit 1; }
  echo "ok   every server unit passes systemd-analyze verify"

  # The drop-in does not rewrite the vendored unit, so read the drop-in itself.
  if ! "$runtime" run --rm "$image" grep -qx \
      'ExecStart=/usr/bin/bootc upgrade --download-only --quiet' \
      /usr/lib/systemd/system/bootc-fetch-apply-updates.service.d/download-only.conf; then
    echo "FAIL the download-only drop-in is missing or names the wrong command" >&2
    exit 1
  fi
  echo "ok   the stock update only downloads; the window applies"

  # LLMNR and mDNS answer on every interface, and the boot test walks the live
  # listener list. Read the merged config, not only the drop-in: a later file
  # with a higher priority could turn discovery back on, and resolved reads the
  # last assignment of each key.
  if ! "$runtime" run --rm "$image" bash -lc '
      merged=$(systemd-analyze cat-config systemd/resolved.conf) || exit 1
      llmnr=$(printf "%s\n" "$merged" | grep -E "^[[:space:]]*LLMNR=" | tail -1)
      mdns=$(printf "%s\n" "$merged" | grep -E "^[[:space:]]*MulticastDNS=" | tail -1)
      [[ ${llmnr// /} == "LLMNR=no" && ${mdns// /} == "MulticastDNS=no" ]]
    '; then
    echo "FAIL the effective resolved config still enables LLMNR or mDNS" >&2
    exit 1
  fi
  echo "ok   the server answers no LLMNR or mDNS on the LAN"
fi
# The lock records every package whose origin repository is not a Fedora
# repository. The comparison reports provenance rather than gating it: the build
# installs from live repositories, so a Fedora updates bump or a third-party
# move must not hold a pull request, and exact NEVRA equality belongs on the
# publish path (#153, #171). Unpinnable git snapshots stay out of the lock; the
# generator names each one on stderr and the VM boot test covers a broken one.
if (( no_lock == 1 )); then
  echo "ok   package lock comparison skipped (--no-package-lock)"
else
  # The lock is role-dependent: the shared image records the desktop's
  # third-party set, the server image the server's, and the NVIDIA variant its
  # own. An explicit --package-lock path wins over every role default.
  lock=$repo_root/manifests/packages-common.lock
  ((server)) && lock=$repo_root/manifests/packages-server.lock
  ((nvidia)) && lock=$repo_root/manifests/packages-nvidia.lock
  [[ -n $lock_path ]] && lock=$lock_path
  expected=$(grep -vE '^(#|$)' "$lock" || true)
  if [[ -z $expected ]]; then
    echo "FAIL the package lock has no third-party lines to compare" >&2
    exit 1
  fi
  # A nonzero status here means the generator or the image is broken, not that the
  # lock drifted, so keep the two diagnoses apart. The comparison lives in
  # build/compare-lock.sh so tests/test-lock-drift.sh can exercise it with no
  # image: its status 2 is the failed measurement, its status 1 is a package that
  # appeared, disappeared or changed origin repository.
  if ! raw=$(CONTAINER_RUNTIME=$runtime "$repo_root/build/package-lock.sh" "$image"); then
    echo "FAIL the lock measurement failed; the generator or the image is broken" >&2
    exit 1
  fi
  compare_status=0
  compare_detail=$("$repo_root/build/compare-lock.sh" "$lock" <(printf '%s\n' "$raw") 2>&1) || compare_status=$?
  if ((compare_status == 1)); then
    # The lock records provenance; it does not pin what a build installs. Blocking
    # here held every open pull request when a third-party package moved, so the
    # difference is reported; exact equality belongs on the publish path (#153).
    printf '%s\n' "$compare_detail"
    echo "WARN the third-party lock set changed; #153 tracks the exact equality check on the publish path"
  elif ((compare_status != 0)); then
    echo "FAIL the lock measurement failed; the generator or the image is broken" >&2
    exit 1
  elif [[ -n $compare_detail ]]; then
    # A rebuild is a warning, and the operator should see it in the job log.
    printf '%s\n' "$compare_detail"
    echo "ok   the third-party lock set matches; the recorded builds are older than the image"
  else
    echo "ok   the third-party lock set and its recorded builds match the image"
  fi
fi
