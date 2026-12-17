#!/usr/bin/env bash
# Run the built image's own lint and unit verification.
#
#   tests/verify-image.sh [--headless] [--server] [image]

set -euo pipefail

usage="Usage: ${BASH_SOURCE[0]} [--headless] [--server] [image]"

# Parse optional leading flags
headless=0
server=0
while [[ ${1:-} == --* ]]; do
  case "$1" in
    --headless) headless=1; shift ;;
    --server) server=1; shift ;;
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
# executables; the greeter account exists; and every unit the preset enables
# installs into a session target the image carries. Nothing below names the
# shipped desktop, so these assertions survive a swap. A headless image has none
# of it, so --headless skips the block, and so does --server: the server image
# ships no desktop at all.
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

# The greeter runs as an account the image carries, so greetd can drop to it.
greeter_user=$(sed -n 's/^[[:space:]]*user[[:space:]]*=[[:space:]]*//p' /etc/greetd/config.toml | head -1)
greeter_user=${greeter_user//\"/}
id -u "$greeter_user" >/dev/null 2>&1 ||
  fail "FAIL the greeter user '$greeter_user' does not exist"

# greetd's PAM stack stashes the login password for oo7 and gnome-keyring only
# when the PAM modules ship. Without them the optional lines are skipped and
# Secret Service prompts for a new keyring password on first login.
for pam_mod in pam_oo7.so pam_gnome_keyring.so; do
  [[ -f /usr/lib64/security/$pam_mod ]] ||
    fail "FAIL the greetd PAM stack references $pam_mod but the image does not ship it"
done

# Every unit the image's own preset enables installs into a session target the
# image carries, and the preset's enable link is really there. The image no
# longer provisions a home on first login, so a login starts the session instead
# of waiting on a setup step that could hang.
for unit in "${preset_units[@]}"; do
  target=$(sed -n 's/^WantedBy=//p' /usr/lib/systemd/user/"$unit" | head -1)
  [[ -n $target ]] || fail "FAIL $unit installs into no target"
  [[ -f /usr/lib/systemd/user/$target ]] ||
    fail "FAIL $unit installs into $target, which the image does not carry"
  [[ -L /etc/systemd/user/$target.wants/$unit || -L /usr/lib/systemd/user/$target.wants/$unit ]] ||
    fail "FAIL the preset enables $unit but no $target.wants link exists"
done
# An image-owned tmpfiles C rule seeds a target only when that target is
# missing. A baked target with different content would win on first boot and
# leave the seed unused, so any baked target must equal its source. This holds
# without naming the desktop, so a swap keeps the check.
while IFS= read -r -d '' rule; do
  rpm -qf "$rule" >/dev/null 2>&1 && continue
  while read -r type target mode user group age source; do
    [[ $type == C && -n ${source:-} && $source != - ]] || continue
    [[ -e $target ]] || continue
    cmp -s "$source" "$target" ||
      fail "FAIL the baked $target differs from its $rule seed source $source"
  done < <(awk '$1 == "C"' "$rule")
done < <(find /etc/tmpfiles.d /usr/lib/tmpfiles.d -type f -print0 2>/dev/null)
IN_IMAGE
echo "ok   the desktop contract holds: image units verify, bindings resolve, the greeter and a session start, the preset lands in a session target"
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
  # Earlier images wrote exactly five entries under /etc: the motd file of the
  # previous name, its two user-unit links, and the two links the retired
  # desktop preset made.
  if (( ${#legacy[@]} != 5 )); then echo "expected-5-removals-found-${#legacy[@]}"; exit 0; fi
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
# The host must not carry a build identity. systemd generates /etc/machine-id
# on first boot, and a baked value would make every host the same node. The
# image must also ship no static hostname, which would travel in every lease
# and report. A container cannot show the hostname: podman writes its own
# /etc/hostname into every container it creates, and podman 4.9 puts it in the
# created container's storage, so `podman cp` reads that copy rather than the
# image's. `tests/test-static.sh` asserts that no source tree ships one, and
# this gate proves the machine id is empty.
probe=$("$runtime" create "$image") \
  || { echo "FAIL podman cannot create a probe container" >&2; exit 1; }
machine_id_probe=$(mktemp)
cleanup_probe() {
  "$runtime" rm -f "$probe" >/dev/null 2>&1 || true
  rm -f "$machine_id_probe"
}
trap cleanup_probe EXIT
if ! "$runtime" cp "$probe:/etc/machine-id" "$machine_id_probe" >/dev/null 2>&1; then
  echo "FAIL the image has no /etc/machine-id" >&2
  exit 1
fi
machine_id_bytes=$(wc -c < "$machine_id_probe")
cleanup_probe
trap - EXIT
if ((machine_id_bytes != 0)); then
  echo "FAIL /etc/machine-id is ${machine_id_bytes} bytes; it must be empty" >&2
  exit 1
fi
echo "ok   /etc/machine-id is empty, so no build identity ships"
# A DHCP lease must not introduce a server beside Quad9; DNS is resolved's only
# responsibility. Read the merged config, not only the drop-in, because resolved
# takes the last assignment of each key.
resolved_config=$("$runtime" run --rm "$image" systemd-analyze cat-config systemd/resolved.conf) \
  || { echo "FAIL systemd-analyze cannot read the merged resolved config" >&2; exit 1; }
resolved_key() {
  printf '%s\n' "$resolved_config" |
    awk -v key="$1" '
      { line = $0; sub(/^[[:space:]]+/, "", line) }
      line ~ "^" key "=" { value = line; sub(/^[^=]*=/, "", value) }
      END { print value }
    '
}
quad9_dns='9.9.9.9#dns.quad9.net 149.112.112.112#dns.quad9.net 2620:fe::fe#dns.quad9.net 2620:fe::9#dns.quad9.net'
resolved_want=(
  "DNS=$quad9_dns"
  'FallbackDNS='
  'Domains=~.'
  'DNSOverTLS=yes'
  'DNSSEC=yes'
  'LLMNR=no'
  'MulticastDNS=no'
)
for want in "${resolved_want[@]}"; do
  key=${want%%=*}
  value=${want#*=}
  if [[ $(resolved_key "$key") != "$value" ]]; then
    echo "FAIL the merged resolved config has ${key}='$(resolved_key "$key")', expected '${value}'" >&2
    exit 1
  fi
done
if [[ $("$runtime" run --rm "$image" systemctl is-enabled systemd-resolved 2>&1) != enabled ]]; then
  echo "FAIL systemd-resolved is not enabled in the image" >&2
  exit 1
fi
resolv_link=$("$runtime" run --rm "$image" readlink /etc/resolv.conf 2>/dev/null) || true
if [[ $resolv_link != *systemd/resolve/stub-resolv.conf ]]; then
  echo "FAIL /etc/resolv.conf does not point at the resolved stub (${resolv_link:-not a symlink})" >&2
  exit 1
fi
echo "ok   resolved is enabled, serves the stub, and sends every name to Quad9 over TLS with DNSSEC"
# NetworkManager must not manage DNS at all, must not send a hostname, and must
# not probe a connectivity URL. Take stderr too: an unknown key in the drop-in is
# a warning, and a warning means the line did nothing.
nm_config=$("$runtime" run --rm "$image" NetworkManager --print-config 2>&1) \
  || { echo "FAIL NetworkManager cannot print its configuration" >&2; exit 1; }
for want in 'dns=none' 'hostname-mode=none' \
  'ipv4.dhcp-send-hostname=false' 'ipv6.dhcp-send-hostname=false' \
  'connection.dns-over-tls=2' 'connection.dnssec=2' \
  'connection.llmnr=0' 'connection.mdns=0' \
  'enabled=false'; do
  if ! grep -qxF "$want" <<<"$nm_config"; then
    echo "FAIL NetworkManager does not resolve '${want}'" >&2
    exit 1
  fi
done
if grep -q 'WARNING: unknown key' <<<"$nm_config"; then
  echo "FAIL a NetworkManager drop-in carries a key NetworkManager ignores:" >&2
  grep 'WARNING: unknown key' <<<"$nm_config" >&2
  exit 1
fi
echo "ok   NetworkManager leaves DNS to resolved, sends no hostname, and runs no connectivity probe"
# The firewalld defaults are pinned rather than inherited, and the backend is
# nftables, so a base bump cannot change rule semantics.
for want in 'DefaultZone=public' 'FirewallBackend=nftables' \
  'IndividualCalls=no' 'FlushAllOnReload=yes'; do
  if ! "$runtime" run --rm "$image" grep -qxF "$want" /etc/firewalld/firewalld.conf; then
    echo "FAIL /etc/firewalld/firewalld.conf does not carry '${want}'" >&2
    exit 1
  fi
done
default_zone=$("$runtime" run --rm "$image" firewall-offline-cmd --get-default-zone) \
  || { echo "FAIL firewall-offline-cmd cannot read the default zone" >&2; exit 1; }
if [[ $default_zone != public ]]; then
  echo "FAIL the firewalld default zone is '${default_zone}', expected public" >&2
  exit 1
fi
echo "ok   firewalld pins the public default zone on nftables and flushes on reload"
# Plaintext time is gone: the parsed chrony config carries both NTS servers and
# no pool or DHCP source. chronyd -p exits non-zero on a syntax error.
chrony_config=$("$runtime" run --rm "$image" chronyd -p -f /etc/chrony.conf) \
  || { echo "FAIL chronyd cannot parse /etc/chrony.conf" >&2; exit 1; }
for want in 'server time.cloudflare.com iburst nts' 'server nts.netnod.se iburst nts'; do
  if ! grep -qxF "$want" <<<"$chrony_config"; then
    echo "FAIL the parsed chrony config does not carry '${want}'" >&2
    exit 1
  fi
done
if grep -qE '^(pool|sourcedir) ' <<<"$chrony_config"; then
  echo "FAIL the parsed chrony config still accepts a plaintext source:" >&2
  grep -E '^(pool|sourcedir) ' <<<"$chrony_config" >&2
  exit 1
fi
echo "ok   chrony uses two NTS providers and accepts no plaintext time source"
# The LAN advertisement and the weekly Fedora count are masked in every role.
for unit in avahi-daemon.service avahi-daemon.socket rpm-ostree-countme.timer; do
  state=$("$runtime" run --rm "$image" systemctl is-enabled "$unit" 2>&1 || true)
  if [[ $state != masked ]]; then
    echo "FAIL ${unit} is '${state}', expected masked" >&2
    exit 1
  fi
done
echo "ok   avahi and the rpm-ostree countme timer are masked"
# Every login shell opts the client tools out of analytics.
for want in 'export HOMEBREW_NO_ANALYTICS=1' 'export NPM_CONFIG_UPDATE_NOTIFIER=false' \
  'export NPM_CONFIG_FUND=false' 'export DO_NOT_TRACK=1'; do
  if ! "$runtime" run --rm "$image" grep -qxF "$want" /etc/profile.d/90-no-telemetry.sh; then
    echo "FAIL /etc/profile.d/90-no-telemetry.sh does not carry '${want}'" >&2
    exit 1
  fi
done
echo "ok   the profile drop-in opts Homebrew and npm out of analytics"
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
# xdg-desktop-portal reads /etc before /usr/share, so the module's overrides
# decide the file picker and default file manager. Compare the image copies with
# the tree copies rather than naming the desktop's products here; the build step
# asserts the values the module chose. A headless image has none of these files
# and the server image ships no file that could carry them.
if ((!headless && !server)); then
  for rel in etc/xdg-desktop-portal/niri-portals.conf etc/xdg/mimeapps.list; do
    if ! "$runtime" run --rm "$image" cat "/$rel" |
         cmp -s - "$repo_root/modules/desktop/$rel"; then
      echo "FAIL /${rel} does not match the module copy" >&2
      exit 1
    fi
  done
  # Location is the one portal surface that reaches a third party. The package
  # stays because the portal depends on it; the unit is masked, so activation
  # fails instead of starting a location service.
  state=$("$runtime" run --rm "$image" systemctl is-enabled geoclue.service 2>&1 || true)
  if [[ $state != masked ]]; then
    echo "FAIL geoclue.service is '${state}', expected masked" >&2
    exit 1
  fi
  # The browsers read one machine policy each. Assert the keys that stop
  # telemetry, sync, suggestions, and the browser's own resolver.
  firefox_policy=/etc/firefox/policies/policies.json
  for want in '"DisableTelemetry": true' '"DisableFirefoxStudies": true' \
    '"DisableFirefoxAccounts": true' '"SearchSuggestEnabled": false' \
    '"DNSOverHTTPS"' '"WebSuggestions": false' '"OnlineEnabled": false'; do
    if ! "$runtime" run --rm "$image" grep -qF "$want" "$firefox_policy"; then
      echo "FAIL ${firefox_policy} does not carry '${want}'" >&2
      exit 1
    fi
  done
  chromium_policy=/etc/chromium/policies/managed/ultus-telemetry.json
  for want in '"MetricsReportingEnabled": false' '"CloudReportingEnabled": false' \
    '"UrlKeyedAnonymizedDataCollectionEnabled": false' \
    '"SearchSuggestEnabled": false' '"SyncDisabled": true' \
    '"DnsOverHttpsMode": "off"'; do
    if ! "$runtime" run --rm "$image" grep -qF "$want" "$chromium_policy"; then
      echo "FAIL ${chromium_policy} does not carry '${want}'" >&2
      exit 1
    fi
  done
  echo "ok   the desktop masks geoclue and disables browser telemetry, sync, suggestions, and DoH"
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
  # a preset is a server that boots without its role. A Quadlet-generated unit
  # cannot be enabled here, so its file is asserted below instead.
  server_units='ultus-data-prepare.service ultus-network.service ultus-tailnet.service
    ultus-ingress.service
    opencode-env.service hermes-env.service opencode.service hermes.service
    ultus-health.timer ultus-backup.timer ultus-backup-forget.timer
    ultus-update-window.timer gitout.timer'
  for unit in $server_units; do
    "$runtime" run --rm "$image" systemctl is-enabled "$unit" | grep -qx enabled \
      || { echo "FAIL ${unit} is not enabled in the server image" >&2; exit 1; }
  done
  echo "ok   every server unit is enabled"

  # The service stack writes as uid 1001 in the rootful store, so the account
  # carries that id and no subordinate range. The Quadlets and fragments are the
  # files the generator and the central units read.
  "$runtime" run --rm "$image" bash -lc '
    getent passwd services | grep -q ":1001:1001:" &&
    ! grep -q "^services:" /etc/subuid &&
    test -f /usr/share/containers/systemd/forgejo.container &&
    test -f /usr/share/containers/systemd/gitout.container &&
    test -f /usr/share/ultus/services.d/forgejo.conf &&
    test -f /usr/share/ultus/services.d/opencode-api.conf &&
    test -x /usr/libexec/ultus/forgejo-config &&
    test -f /usr/libexec/ultus/lib/fragments.sh &&
    grep -qx "ExecStart=/usr/bin/podman auto-update --rollback" \
      /usr/lib/systemd/system/podman-auto-update.service.d/rollback.conf
  ' || { echo "FAIL the server image lacks the services account or the service stack files" >&2; exit 1; }
  echo "ok   the service stack, its account and its fragments are installed"

  "$runtime" run --rm "$image" bash -lc \
    'systemd-analyze verify /usr/lib/systemd/system/ultus-*.service \
       /usr/lib/systemd/system/ultus-*.timer /usr/lib/systemd/system/opencode.service \
       /usr/lib/systemd/system/hermes.service /usr/lib/systemd/system/gitout.timer' \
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
