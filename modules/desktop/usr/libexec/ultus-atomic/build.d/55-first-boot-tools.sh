#!/bin/bash
# First-boot provisioning: ship the pinned Brewfile, declare the Flathub apps
# the image installs at first boot, and enable both units. The dotfiles
# repository is private, so the copy in manifests/ is the pin; this step is the
# one place that turns it into image content.
set -ouex pipefail

brewfile=/ctx/manifests/Brewfile
preinstall=/usr/share/flatpak/preinstall.d/50-ultus-atomic.preinstall
tools=/usr/share/ultus-atomic/Brewfile

install -Dm0644 "$brewfile" "$tools"
install -d "$(dirname "$preinstall")"
: > "$preinstall"

# Firefox and Chromium ship as RPMs, and Goose installs from a URL-less bundle
# remote the image cannot add. One list keeps the generator and its test in step.
excluded=(org.mozilla.firefox org.chromium.Chromium io.github.block.Goose)
while IFS= read -r line; do
  app=$(sed -nE 's/^flatpak "([^"]+)".*/\1/p' <<<"$line")
  [[ -n $app ]] || continue
  skip=''
  for name in "${excluded[@]}"; do
    if [[ $app == "$name" ]]; then
      skip=1
      break
    fi
  done
  [[ -z $skip ]] || continue
  printf '[Flatpak Preinstall %s]\nBranch=stable\n\n' "$app" >> "$preinstall"
done < <(grep -E '^flatpak ' "$brewfile")

test -s "$preinstall" || {
  echo "no Flatpaks were declared from ${brewfile}" >&2
  exit 1
}
systemctl enable flatpak-preinstall.service ultus-atomic-first-boot-tools.service
