#!/bin/bash
# Build-time desktop step. The shared build runs every script under
# /usr/libexec/ultus-atomic/build.d/ in name order, so the desktop's repositories,
# packages, presets and checks travel with the desktop and the shared build
# names none of them. A variant replaces this file with the rest of
# modules/desktop/.
set -ouex pipefail

# The desktop installs user applications from Flathub; the server has no Flatpak
install -d /etc/flatpak/remotes.d
curl --retry 3 -fsSLo /etc/flatpak/remotes.d/flathub.flatpakrepo \
  https://dl.flathub.org/repo/flathub.flatpakrepo

# Umbriel, its portal, the Noctalia greeter and Luciole are Terra packages;
# Noctalia and niri are Fedora packages. Terra's release package is the only thing that
# carries the release key and the repository definition, so bootstrap it with
# --nogpgcheck for that one transaction. Every package after it is verified
# against the key through the repository's own gpgcheck, which is asserted
# below. The definition is deleted again after the install, because the
# packages are baked into the layer and no host should keep a third-party
# repository enabled.
dnf5 install -y --nogpgcheck \
  --repofrompath 'terra,https://repos.fyralabs.com/terra$releasever' \
  terra-release terra-gpg-keys

check_root=
desktop_cleanup() {
  [[ -z ${check_root:-} ]] || rm -rf "$check_root"
  dnf5 remove -y terra-release >/dev/null || true
}
trap desktop_cleanup EXIT

source /ctx/build/manifest.sh

# RPM Fusion's ffmpeg-libs replaces Fedora's free codec libraries, and dnf5
# erases the free set only when the transaction allows it. The NVIDIA variant
# installs the free set first, so install ffmpeg here in its own transaction.
dnf5 install -y --allowerasing ffmpeg

# Assert the mechanism before the packages that depend on it, because
# --nogpgcheck covered the bootstrap transaction alone.
terra_repo=/usr/share/dnf5/repos.d/terra.repo
test -f "$terra_repo" || {
  echo "the Terra repository definition did not install" >&2
  exit 1
}
grep -qx 'gpgcheck=1' "$terra_repo" || {
  echo "the Terra repository does not verify package signatures" >&2
  exit 1
}
install_manifest /ctx/manifests/packages-desktop.txt

# greetd's packaged default runs agreety, which cannot reach a Wayland session.
# Overwrite the packaged config after the install, because the module tree lands
# before the packages and rpm would otherwise keep a stale copy beside it.
install -D -m 0644 /usr/share/ultus-atomic/greetd/config.toml \
  /etc/greetd/config.toml

# Delete the repository definition now, and assert that no definition survives
# and that its release key does.
dnf5 remove -y terra-release >/dev/null
terra_leak=$(grep -rls fyralabs /etc/yum.repos.d /usr/share/dnf5/repos.d 2>/dev/null || true)
[[ -z $terra_leak ]] || {
  echo "a Terra repository is still defined:"$'\n'"$terra_leak" >&2
  exit 1
}
terra_key=/etc/pki/rpm-gpg/RPM-GPG-KEY-terra$(rpm -E %fedora)
test -f "$terra_key" || {
  echo "the Terra release key is missing; rollback signatures have no trust root" >&2
  exit 1
}
# The bootstrap transaction is unverified, so pin the key it installs. A key
# swapped under the repository would satisfy gpgcheck while signing packages
# this image never chose. The base image has no home directory for root, and
# gpg refuses to start without a writable homedir, so hand it a throwaway one.
terra_gnupg=$(mktemp -d)
terra_fingerprint=C2AC02124AF114F086592E3C8DDE7D14C1C23D8C
terra_key_fingerprint=$(gpg --homedir "$terra_gnupg" --batch --show-keys --with-colons "$terra_key" 2>/dev/null |
  awk -F: '/^fpr:/ {print $10; exit}')
rm -rf "$terra_gnupg"
[[ $terra_key_fingerprint == "$terra_fingerprint" ]] || {
  echo "the Terra release key is ${terra_key_fingerprint:-unreadable}, not ${terra_fingerprint}" >&2
  exit 1
}

# Noctalia is a user unit bound to the compositor session. The preset enables it
# for every account, so a login starts the shell with no write to the user's
# home. niri stays a selectable backup session; nothing binds a shell to it.
systemctl --global preset noctalia.service
test -L /etc/systemd/user/umbriel-session.target.wants/noctalia.service || {
  echo "the shell is not bound to the compositor session" >&2
  exit 1
}
for unit in /usr/lib/systemd/user/noctalia.service \
  /usr/lib/systemd/user/umbriel.service \
  /usr/lib/systemd/user/umbriel-session.target; do
  test -f "$unit" || {
    echo "missing ${unit}; the session wiring would dangle" >&2
    exit 1
  }
done
for binary in /usr/bin/noctalia /usr/bin/umbriel /usr/bin/start-umbriel \
  /usr/bin/noctalia-greeter-session /usr/bin/luciole; do
  test -x "$binary" || {
    echo "missing ${binary}; the desktop cannot start" >&2
    exit 1
  }
done
test -f /usr/share/wayland-sessions/umbriel.desktop || {
  echo "Umbriel ships no session entry; the greeter cannot select it" >&2
  exit 1
}
test -f /usr/share/applications/dev.noctalia.luciole.desktop || {
  echo "Luciole ships no desktop entry; it cannot be the default file manager" >&2
  exit 1
}
test -f /usr/share/xdg-desktop-portal/portals/luciole.portal || {
  echo "Luciole ships no portal backend; the file picker cannot use it" >&2
  exit 1
}
for portals in /usr/share/xdg-desktop-portal/umbriel-portals.conf \
  /etc/xdg-desktop-portal/niri-portals.conf; do
  grep -qx 'org.freedesktop.impl.portal.FileChooser=luciole;gtk' "$portals" || {
    echo "${portals} does not prefer Luciole for file picks" >&2
    exit 1
  }
done
grep -qx 'inode/directory=dev.noctalia.luciole.desktop;' \
  /etc/xdg/mimeapps.list || {
  echo "Luciole is not the default file manager for directories" >&2
  exit 1
}

# The image owns the session look and the greeter default as image-level
# defaults, so no unit writes into a home directory. Both formats validate
# against the shipped binaries before the layer is committed.
umbriel config validate -c /etc/xdg/umbriel/config.toml >/dev/null || {
  echo "the shipped Umbriel defaults do not validate" >&2
  exit 1
}
noctalia config validate /etc/xdg/noctalia >/dev/null || {
  echo "the shipped Noctalia defaults do not validate" >&2
  exit 1
}
noctalia-greeter sessions | grep -qx 'Umbriel' || {
  echo "the greeter does not list the Umbriel session" >&2
  exit 1
}
# The greeter package's post-install writes a template sync.toml with no last
# session, and its tmpfiles C rule only fills a missing file. The template would
# shadow the Umbriel seed on first boot, and the sessions list opens with Niri,
# so write the image's seed over the template. A session chosen at the login
# screen still persists, because the C rule never overwrites it.
install -o greetd -g greetd -m 0640 \
  /usr/share/ultus-atomic/greeter/sync.toml \
  /var/lib/noctalia-greeter/sync.toml
grep -qx 'last = "Umbriel"' /var/lib/noctalia-greeter/sync.toml || {
  echo "the image does not seed the Umbriel session" >&2
  exit 1
}
# The greeter runs as xdm_t, and the base policy has no rule for this path, so
# the file fell back to var_lib_t and the greeter could not rewrite it. The base
# ships an empty file_contexts.local, so append the rule instead of overlaying
# that path: a headless build must keep the untouched base file.
fcontext=/etc/selinux/targeted/contexts/files/file_contexts.local
fcontext_rule='/var/lib/noctalia-greeter(/.*)?'
fcontext_type='system_u:object_r:xdm_var_lib_t:s0'
install -d "$(dirname "$fcontext")"
grep -qE "^${fcontext_rule}[[:space:]]+${fcontext_type}$" "$fcontext" 2>/dev/null ||
  printf '%s\t%s\n' "$fcontext_rule" "$fcontext_type" >> "$fcontext"
# Assert the image's fcontext.local maps the path to a type that domain can write.
greeter_label=$(matchpathcon -n /var/lib/noctalia-greeter/sync.toml 2>/dev/null || true)
[[ $greeter_label == *xdm_var_lib_t* ]] || {
  echo "the greeter state is ${greeter_label:-unlabeled}, not xdm_var_lib_t" >&2
  exit 1
}
grep -qx 'command = "noctalia-greeter-session"' /etc/greetd/config.toml || {
  echo "the greeter configuration does not run noctalia-greeter-session" >&2
  exit 1
}
# greetd's own system account runs the greeter, so the shipped PAM stack and the
# state directory below must name the same account.
grep -qx 'user = "greetd"' /etc/greetd/config.toml || {
  echo "the greeter configuration does not run as the greetd account" >&2
  exit 1
}

# The greeter compositor needs the video, render, and input device groups.
# shadow-utils reads only /etc/group, so copy the vendor groups from
# /usr/lib/group into /etc/group first. usermod exits 0 for a group it cannot
# find, so assert the membership afterwards.
for group in video render input; do
  grep -q "^${group}:" /etc/group || grep "^${group}:" /usr/lib/group >> /etc/group
done
usermod -aG video,render,input greetd
for group in video render input; do
  id -nG greetd | tr ' ' '\n' | grep -qx "$group" || {
    echo "the greeter account is not in the ${group} group" >&2
    exit 1
  }
done

# Check the seed rule in a scratch root, so the image keeps no runtime /var
# content. The passwd, group and seed copies let tmpfiles resolve owner names and
# the copy source, both of which it reads inside the scratch root.
check_root=$(mktemp -d)
mkdir -p "$check_root/etc"
cp /etc/passwd /etc/group "$check_root/etc/"
install -D -m 0644 /usr/share/ultus-atomic/greeter/sync.toml \
  "$check_root/usr/share/ultus-atomic/greeter/sync.toml"
systemd-tmpfiles --create --root="$check_root" \
  /etc/tmpfiles.d/ultus-atomic-desktop.conf || {
  echo "the greeter seed rule failed" >&2
  exit 1
}
seed=$check_root/var/lib/noctalia-greeter/sync.toml
test -f "$seed" || {
  echo "the greeter session seed was not created" >&2
  exit 1
}
grep -qx 'last = "Umbriel"' "$seed" || {
  echo "the greeter session seed does not name the Umbriel session" >&2
  exit 1
}
test "$(stat -c %U:%G "$check_root/var/lib/noctalia-greeter")" = "greetd:greetd" || {
  echo "the greeter state directory is not owned by the greeter account" >&2
  exit 1
}
rm -rf "$check_root"
check_root=

# Enable the greeter. The module's configuration is already installed over the
# packaged default, and the enable helper needs a live user. The exit trap then
# deletes the Terra definition.
systemctl enable greetd
