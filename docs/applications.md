# Applications

The image ships the applications that need the operating system: Firefox, Chromium, Steam and its graphics stack. The rest of the dotfiles `Brewfile` (Homebrew formulae, npm globals, and Flathub apps) is applied by first-boot units from a pinned copy, so a fresh install does not wait for the operator to run the [dotfiles repository](https://github.com/ultus-net/dotfiles) bootstrap. The image keeps the copy at `manifests/Brewfile`; the dotfiles repository stays the source. Terminal, developer, and sysadmin tools follow a separate split, recorded in [Developer and sysadmin tooling](developer-tooling.md).

## Delivery split

| App | Source | Reason |
| --- | --- | --- |
| Firefox | Image, `firefox` RPM | A fresh install must open a browser before the dotfiles bootstrap runs; Zen stays the optional Flathub browser |
| Chromium | Image, `chromium` RPM | A second browser with no Flathub bootstrap. The first-boot Flatpak set skips the duplicate `org.chromium.Chromium` |
| Steam | Image, `steam` RPM | Needs the 32-bit graphics stack and the device rules the OS owns |
| Lutris | Image, pending the gaming dogfood | Runs the same Wine, DXVK, and Vulkan stack as Steam, so it will ship beside it once the dogfood lands. It is not in `manifests/packages-desktop.txt` yet |
| Zed | Flathub at first login | Editor releases move faster than the image |
| Bitwarden | Flathub at first login | Desktop vault and browser integration belong to the user session |
| Obsidian | Flathub at first login | Notes and plugins are user-owned data |
| Zen Browser | Flathub at first login | Browser cadence is far faster than the image |
| Discord | Flathub at first login | Proprietary chat client with no OS integration |
| Spotify | Flathub at first login | Proprietary media client with no OS integration |

## First-boot provisioning

`manifests/Brewfile` is a pinned copy of the dotfiles `packages/Brewfile` at commit `5780ad15`. The desktop build turns its `flatpak` stanzas into `/usr/share/flatpak/preinstall.d/50-ultus-atomic.preinstall`, which `flatpak-preinstall.service` applies on every boot and syncs to the declared set. The same build ships the Brewfile at `/usr/share/ultus-atomic/Brewfile`; `ultus-atomic-first-boot-tools.service` runs once, as the first regular account, and installs Homebrew, the brew/tap/cask stanzas, and the npm globals.

The first boot needs network access and a regular account. Three Flatpaks are skipped: `org.mozilla.firefox` and `org.chromium.Chromium` because the image ships the RPMs, and `io.github.block.Goose` because it installs from a URL-less bundle remote the image cannot add. Both units retry a failure every five minutes. The Flatpak unit first probes the Flathub summary, because `network-online.target` on a first boot can be reached before Flathub is; an offline boot then fails the probe and retries instead of reporting success having installed nothing. The tools unit writes `/var/lib/ultus-atomic/first-boot-tools.done` on success, so a later boot does not repeat the work. Delete that marker and reboot to apply a new Brewfile.

Homebrew remains the fallback layer, not a supported tier on Fedora. Its Linux cask support is narrower than macOS, so a cask failure is logged and does not block the formulae that already installed. [Developer and sysadmin tooling](developer-tooling.md) records the boundary.

## Steam licence

Steam is proprietary. The Steam spec in RPM Fusion permits redistribution of the Linux client, so the image may ship the RPM; redistribution does not relicense it, and the client stays under Valve's terms. `steam-1.0.0.87-4.fc45` comes from RPM Fusion nonfree, so the permission travels with the package the image installs. Fedora's own repositories do not carry the client. Until #112 the image took that package from negativo17's `fedora-multimedia`, whose rebuild of the same spec carried the same permission.

## Measured cost

`dnf5 install --assumeno steam` on the pinned base with RPM Fusion free and nonfree enabled resolves 462 packages, 190 of them i686, for 393 MiB of inbound packages and about 1 GiB of extra disk, with one replacement of `dbus-libs`, so the install is not purely additive. Steam needs a 32-bit userspace, which Fedora 45 ships, and Fedora publishes `mesa-vulkan-drivers` for both i686 and x86_64, so the 32-bit Vulkan driver tracks the 64-bit one. The figure replaces the pre-migration one, which was measured against a repository the image no longer enables and a base state the RPM Fusion transaction does not reproduce. `tests/verify-image.sh` asserts that every package the gaming group names is installed in the built image: `steam`, `gamescope`, `mangohud`, `steam-devices`, and `mesa-vulkan-drivers.i686`.

Lutris is still pending the gaming dogfood and is not in the manifest. The NVIDIA variant is a separate change.
