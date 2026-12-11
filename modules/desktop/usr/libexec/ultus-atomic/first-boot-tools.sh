#!/bin/bash
# Apply the vendored Brewfile for the first regular account on first boot.
# Homebrew is per-user, so this runs as root and drops to that account. Every
# step is idempotent, and the marker makes the work run once.
set -euo pipefail

readonly brewfile=/usr/share/ultus-atomic/Brewfile
readonly marker=/var/lib/ultus-atomic/first-boot-tools.done
readonly prefix=/home/linuxbrew/.linuxbrew
readonly brew=$prefix/bin/brew

log() { printf 'ultus-first-boot: %s\n' "$*"; }

# The first human account: an ordinary uid, a real shell, and an existing home.
user='' home=''
while IFS=: read -r name _ uid _ _ home_dir login_shell; do
  (( uid >= 1000 && uid < 60000 )) || continue
  case "$login_shell" in ''|*/nologin|*/false) continue ;; esac
  [[ -d $home_dir ]] || continue
  user=$name home=$home_dir
  break
done < /etc/passwd

if [[ -z $user ]]; then
  log "no regular account yet; the unit retries on the next boot"
  exit 0
fi

group=$(id -gn "$user")
run_as() {
  runuser -u "$user" -- env HOME="$home" USER="$user" LOGNAME="$user" "$@"
}

if [[ ! -x $brew ]]; then
  log "installing Homebrew for $user in $prefix"
  install -d -o "$user" -g "$group" /home/linuxbrew
  if ! run_as env NONINTERACTIVE=1 HOMEBREW_NO_SUDO=1 HOMEBREW_NO_ANALYTICS=1 bash -c '
    set -euo pipefail
    script=$(mktemp)
    trap "rm -f \"$script\"" EXIT
    curl --retry 3 -fsSLo "$script" https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh
    [[ -s $script ]] || { echo "the Homebrew installer download is empty" >&2; exit 1; }
    bash "$script" --path=/home/linuxbrew/.linuxbrew
  '; then
    log "Homebrew install failed; the unit retries"
    exit 1
  fi
fi

[[ -x $brew ]] || { log "Homebrew install did not produce $brew"; exit 1; }

failed=0
# /usr/share is read-only, so the bundle reads a filtered copy in a scratch
# directory the account owns. `brew bundle` writes its lockfile beside that copy.
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
chown "$user:$group" "$workdir"
stanzas=$workdir/Brewfile

# `brew bundle` always writes Brewfile.lock.json next to the file it reads, so
# the copy lives in a scratch directory the account owns.
log "applying the brew and tap stanzas"
grep -E '^(tap|brew) ' "$brewfile" > "$stanzas"
chown "$user:$group" "$stanzas"
if ! run_as env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 \
    HOMEBREW_NO_INSTALL_CLEANUP=1 "$brew" bundle --file="$stanzas"; then
  log "brew bundle reported a formula failure"
  failed=1
fi

# Homebrew's Linux cask support is narrower than macOS, so a cask failure must
# not block the formulae that already installed or the next boot.
log "applying the cask stanzas"
grep -E '^cask ' "$brewfile" > "$stanzas"
chown "$user:$group" "$stanzas"
if ! run_as env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 \
    HOMEBREW_NO_INSTALL_CLEANUP=1 "$brew" bundle --file="$stanzas"; then
  log "brew bundle reported a cask failure; the formulae stay installed"
fi

# /usr/local is read-only on bootc, so the npm globals go under the account.
# The corepack package declares its own pnpm and yarn shims, so a later pnpm
# install hits EEXIST; --force lets the explicit package replace the shim.
log "installing the npm globals under $home/.local"
while IFS= read -r pkg; do
  [[ -n $pkg ]] || continue
  if run_as env NPM_CONFIG_PREFIX="$home/.local" npm ls -g --depth=0 "$pkg" >/dev/null 2>&1; then
    log "npm ok: $pkg"
  elif ! run_as env NPM_CONFIG_PREFIX="$home/.local" npm install --global \
      --force --no-fund --no-audit "$pkg"; then
    log "npm failed: $pkg"
    failed=1
  fi
done < <(sed -nE 's/^npm "([^"]+)"$/\1/p' "$brewfile")

(( failed == 0 )) || { log "one or more packages failed; the unit retries"; exit 1; }

install -d "$(dirname "$marker")"
date -u +%FT%TZ > "$marker"
log "first-boot tools complete"
