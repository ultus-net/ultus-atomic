# Install

The published image installs to a physical disk with `bootc install to-disk` from a Fedora live environment. That path needs no install media artifact, which matters because this repo builds only a qcow2 for the VM test (`tests/vm/make-disk.sh:81`). Read the gates before wiping either target: neither machine gets an encrypted root by policy (#54), the laptop's Secure Boot state is unrecorded, and the desktop needs the NVIDIA variant tracked in [#94](https://github.com/ultus-net/ultus-atomic/issues/94), with MOK enrollment in [#95](https://github.com/ultus-net/ultus-atomic/issues/95).

## What the image provides

- x86_64 UEFI boot through Fedora's `shim-x64` and `grub2-efi-x64`. The image carries no 32-bit UEFI loader (`shim-ia32`, `grub2-efi-ia32` are absent), which matters only on 32-bit UEFI firmware.
- `bootc` 1.17.1, `podman`, `cryptsetup`, `btrfs-progs`, and systemd 262.
- No login account and no password. Root is locked (`root:*` in `/etc/shadow`) and `sshd` is disabled, so a fresh install has no console or SSH login.
- No NVIDIA kernel driver. `nvidia-gpu-firmware` ships, which is firmware data rather than a driver, and `nvidia-container-toolkit` is not installed.
- Anonymous pull from GHCR, so no registry login is needed.

## Install media

Three paths exist. Use `bootc install to-disk`, from GHCR or from a side-loaded archive, and treat the ISO path as legacy: it has no artifact here and is unconfirmed. The published path needs podman and network access to GHCR, and the side-load path needs podman and the archive.

### Recommended: to-disk from a live environment

Identify the target disk first. `lsblk` prints the device names, and the install erases the whole device.

```bash
lsblk
```

Run the installer from the image itself. Upstream requires `bootc install` to run inside the image being installed, with podman storage and device access passed in.

```bash
sudo podman run --rm --privileged --pid=host --ipc=host \
  -v /var/lib/containers:/var/lib/containers \
  -v /dev:/dev \
  --security-opt label=type:unconfined_t \
  ghcr.io/ultus-net/ultus-atomic:latest \
  bootc install to-disk --wipe --filesystem btrfs \
  --target-imgref ghcr.io/ultus-net/ultus-atomic:latest \
  /dev/nvme0n1
```

The image carries no `/usr/lib/bootc/install` fragment, so nothing pins the filesystem type; the page passes `--filesystem btrfs` explicitly to match the filesystem `tests/vm/make-disk.sh` builds and the repo's btrfs expectation. `--wipe` erases the device. `--target-imgref` sets the reference day-2 updates fetch, so installing `:latest` keeps updates on the promoted channel. Only the device name is machine specific.

`--source-imgref` is the flag for an installer that already runs inside a chroot from the image. Upstream still requires the image's chroot, so this page does not run `bootc install` directly on the live host.

The install writes no account. Do not reboot into the greeter yet; create the first account as described below.

### The home subvolume

The layout was measured on the 2026-11-09 bootc-image-builder qcow2, not on a `to-disk` install: the installer created one btrfs subvolume, `root`, and home lives inside it, so a home snapshot would copy the whole root filesystem. bootc 1.17.1 has no install-config or `repart.d` field for a subvolume, so the change below is a proposed post-install step for a `to-disk` install, and it still needs one hardware validation. The evidence is in [the install-layout record](research/2026-12-02-btrfs-install-layout.md) (#68).

```bash
root_part=$(lsblk -rno PATH,FSTYPE,LABEL | awk '$2=="btrfs" && $3=="root" {print $1; exit}')
test -n "$root_part" || { echo "no btrfs partition labelled root" >&2; exit 1; }
sudo mkdir -p /run/ultus-target
sudo mount -o subvol=root "$root_part" /run/ultus-target
sudo mkdir -p /run/ultus-target/ostree/deploy/default/var
sudo btrfs subvolume create /run/ultus-target/ostree/deploy/default/var/home
sudo umount /run/ultus-target
```

The root filesystem is the btrfs partition labelled `root`; the `lsblk` line finds it, and the mount uses the existing `root` subvolume. The path is the deployment var directory, `/sysroot/ostree/deploy/default/var`. A booted system mounts that directory at `/var` from the same `root` subvolume, so `/var` is not a separate filesystem. The home subvolume is nested under the deployed var path, and `/home -> var/home` resolves into it with no mount unit. A snapshot of `root` does not descend into a nested subvolume, which is the isolation the btrbk design asks for.

Run these on the live host; it needs `btrfs-progs`, so install it there if missing. Do not run these disk-mutating commands in a privileged container.

Validate on the first boot. `btrfs` commands that name the root filesystem target `/sysroot`, because `/` is composefs; the home subvolume is also reachable at `/var/home`.

```bash
sudo btrfs subvolume list /sysroot
findmnt -no TARGET,SOURCE /var/home
sudo btrfs subvolume show /var/home
ls -ld /var /home /var/home
```

The list must name `root` and a path ending in `ostree/deploy/default/var/home`. `findmnt` prints nothing and exits 1, because the home subvolume is not a separate mount. `btrfs subvolume show /var/home` must report the `home` subvolume. `ls -ld` must print `/home -> var/home` and a directory for `/var/home`. The install step applies to the side-load path below as well, since it also runs `to-disk`.

### An unpublished image (side-load)

Publication is gated until the vertical slice passes (#154), so the first EliteDesk image cannot come from GHCR. Side-load it instead: build the server image on the workstation, carry the archive to the live environment, load it into rootful podman storage, and install from that copy while recording the future GHCR reference as the update target.

Build and save the image on the workstation:

```bash
podman build --layers -t localhost/ultus-atomic-server:side-load -f Containerfile.server .
podman save --format oci-archive \
  -o ultus-atomic-server.tar localhost/ultus-atomic-server:side-load
```

Copy the archive to the live environment on removable media, then load it as root. The installer reads rootful storage, so a rootless load is invisible to it. Compare the digest with `podman image inspect` on the workstation before installing, because the tag names the file rather than the content.

```bash
sudo podman load -i ultus-atomic-server.tar
sudo podman image inspect --format '{{.Digest}}' localhost/ultus-atomic-server:side-load
```

Identify the target disk, then install from the loaded image:

```bash
lsblk
sudo podman run --rm --privileged --pid=host --ipc=host \
  -v /var/lib/containers:/var/lib/containers \
  -v /dev:/dev \
  --security-opt label=type:unconfined_t \
  localhost/ultus-atomic-server:side-load \
  bootc install to-disk --wipe --filesystem btrfs \
  --root-size 40G \
  --target-imgref ghcr.io/ultus-net/ultus-atomic-server:latest \
  /dev/nvme0n1
```

`--root-size 40G` sizes the OS and leaves the rest of the drive unallocated for the data partition. `--target-imgref` is the reference day-2 updates use. bootc 1.17.1 runs no fetch check unless you pass `--run-fetch-check`, so the install succeeds while that reference still returns 404. Until #153 publishes the package, `sudo bootc upgrade --check` fails against the target, and the first `sudo bootc switch --apply ghcr.io/ultus-net/ultus-atomic-server:latest` after publication replaces the side-loaded deployment.

The install leaves the remainder of the drive free. One partition there carries the data:

```bash
sudo sgdisk --new=0:0:0 --typecode=0:8300 /dev/nvme0n1
lsblk /dev/nvme0n1
sudo mke2fs -t ext4 -L ultus-data /dev/nvme0n1p3
```

bootc's partition count is an implementation detail, so read `lsblk` and pass the new device to `mke2fs`.

This path is a one-time bootstrap, never an update channel. An `oci-archive` carries no signature, so the digest comparison is the only provenance it gives, and the install creates no account, so the first-account step below still applies. Record `bootc status` after the first boot: it names the side-loaded digest and the `--target-imgref` reference, which is the evidence the install used the archive rather than a registry pull.

### Alternative: an installer ISO

`bootc-image-builder` accepts `--type anaconda-iso`, which runs the Anaconda installer and can create the first account during the install. The other legacy type, `iso`, writes no account. Both are on their way out: upstream plans to remove the Anaconda ISO in favour of `bootc-installer`, which the pinned builder already lists, and the standalone `bootc-image-builder` is being folded into the unified `image-builder` CLI.

Universal Blue builds this artefact for its own images, so its [`disk_config/iso-gnome.toml`](https://github.com/ublue-os/image-template/blob/main/disk_config/iso-gnome.toml) is the worked example. It enables Anaconda's Storage and Runtime modules, disables the rest, and runs a kickstart `%post` that switches the installed system to the registry reference, so day-2 updates follow the tag instead of the ISO's embedded copy. Two details differ here. Their kickstart passes `bootc switch --mutate-in-place`, which this image's bootc 1.17.1 does not accept; the equivalent is `bootc switch --transport registry <ref>`. Their GNOME module list disables `Users`, which suits an image that already ships an account but not this one; keep `Users` enabled.

An ISO built from this tree booted on 2026-12-04 under QEMU UEFI and reached the interactive Anaconda language screen with `graphical` as the only kickstart entry, so the window and the first-account prompt work. The image still ships neither `anaconda` nor `dracut-live`; the builder supplies them. Treat the path as legacy rather than unconfirmed.

The generated `/osbuild-base.ks` carries a `%post --erroronfail` that runs `bootc switch --mutate-in-place --transport registry <embedded ref>`. This image's bootc 1.17.1 fails that line with `error: Switching: No such file or directory (os error 2)`, and `--erroronfail` aborts the install. The 2026-12-04 build replaced that one line with `true` in place before writing the USB. A builder that stops emitting the post removes the patch. The installed system therefore keeps the ISO's embedded OCI reference, and [After first boot](#after-first-boot) needs the explicit `bootc switch --apply <registry ref>`.

```bash
mkdir -p output
sudo podman run --rm --privileged \
  --security-opt label=type:unconfined_t \
  -v "$PWD/output:/output" \
  -v /var/lib/containers/storage:/var/lib/containers/storage \
  quay.io/centos-bootc/bootc-image-builder@sha256:a0ee98db5bfb8337e45efb92f0c5d1a19179c85ce80a3360abc628fd1a17cc5c \
  build ghcr.io/ultus-net/ultus-atomic:latest \
  --type anaconda-iso --rootfs btrfs --output /output
```

The build writes an installer ISO under `output`, and Anaconda can create the first account and set up LUKS during the install. Without a kickstart `%post`, the installed system keeps the ISO's embedded reference rather than the registry tag, so day-2 updates need that switch line.

A local `output/iso/build-iso.sh` helper builds this ISO from `output/iso/ultus-atomic-iso.tar`, which is saved by hand with `podman save`. Re-save that archive after every image rebuild. A save that runs before the rebuild, or a skipped save, ships the previous image under the current tag. The built ISO then looks new while the installed system keeps the old behaviour. Before building, confirm the archive's OCI config digest equals `podman image inspect --format '{{.Id}}' localhost/ultus-atomic:iso`. The helper refuses to build when the two differ.

An Anaconda-installed bootc system fails `systemd-remount-fs.service` on every boot; the upstream ISO guide records that warning. The image ships `overlay/usr/lib/systemd/system/systemd-remount-fs.service.d/10-composefs-skip.conf`, which skips the unit only while `/` is read-only, so rebuild from this tree before installing. A running system can add the same drop-in under `/etc/systemd/system/systemd-remount-fs.service.d/` and run `systemctl daemon-reload`.

An Anaconda-installed bootc system also fails `bootloader-update.service`. bootc runs bootupd only at install time and never runs `bootupctl update` afterwards, so the unit has no adopted bootloader to update. The image ships `overlay/etc/systemd/system/bootloader-update.service` as a mask pointing at `/dev/null`, which is the Fedora-documented way to disable automatic bootloader updates. Until an automatic path is proven, update the bootloader manually with `sudo bootupctl update`. A running system can add the same mask under `/etc/systemd/system/` and run `systemctl daemon-reload`.

## The first account

The image ships no account and no password, and `sshd` is disabled, so there is no SSH or root console to log in to. The supported way to create the first account is a one-time boot with `systemd.debug_shell` on the kernel command line. It starts `debug-shell.service` and a root shell on tty9.

At the GRUB menu, edit the boot entry and append `systemd.debug_shell` to the `linux` line, then boot. Switch to tty9 with Ctrl+Alt+F9 and run:

```bash
useradd -m -G wheel operator
passwd operator
```

`useradd -m` creates the home directory. `-G wheel` makes the account an administrator, because the image's `/etc/sudoers` grants `wheel` full sudo. The account stays locked until `passwd` sets a password. Reboot without the kernel argument, and the greeter lists the account.

This is the console path in [First login](first-login.md), with the root access made explicit. A bare `useradd -m` cannot run from a greeter with no users, because root is locked and `sshd` is disabled.

Install-time provisioning needs a builder-produced artifact. A legacy `bootc-image-builder` config can carry `[[customizations.user]]` with `name`, `groups`, `key`, and `password`, so a disk image or ISO can create the account before first boot. This repo uses that only for the VM test account.

## LUKS

No target is installed with an encrypted root. That is the recorded policy, not an omission: the decision, what it accepts, and the upstream reasons a LUKS install is not a small change are in [Disk encryption and Secure Boot policy](research/2026-11-12-luks-secureboot-policy.md) (#54). `cryptsetup` ships, but no encrypted install has been tested here.

## Secure Boot

Secure Boot needs no per-machine enrollment on this image. The chain is Fedora's end to end: `shim-x64` and `grub2-efi-x64` are Fedora-signed, and the pinned base keeps Fedora's kernel, whose signature is issued by `CN=fedoraca, OU=Fedora Secure Boot CA 20200709` with subject `CN=kernel-signer`. In-tree modules are signed by `Fedora kernel signing key`, so they load from the kernel's builtin keyring. Verified on the built image on 2026-11-12: the kernel's PE certificate table holds that PKCS#7 signature, and `modinfo -F signer` reports the Fedora key for `nf_tables.ko.xz` and `nouveau.ko.xz`.

No boot with Secure Boot enabled has been recorded on either target. Record `mokutil --sb-state` per machine before the install, then record the boot result after it. The desktop has Secure Boot disabled today (`docs/superpowers/specs/2026-11-09-dux-atomic-design.md:73`); enabling it should need no enrollment step, but that is unproven until one boot is recorded.

Fedora's shim is signed through Microsoft's third-party UEFI CA, so the firmware must trust that CA. Most machines ship with it enabled. Some Lenovo ThinkPad models ship with it off, and there the firmware setting has to be turned on once; that is a trust setting in firmware, not a key enrolled in the MOK list, and it survives upgrades without repeating. A Secure Boot violation at first boot on those machines points at this setting before anything else.

### Order on a fresh target

No target has run this order yet. It exists so the first install produces the evidence, and each step records what it observed.

1. Record the firmware state from the live environment with `mokutil --sb-state`, and keep the output beside the install result.
2. Turn Secure Boot off, run the install above, and boot through to the account you create.
3. Record `bootc status` and the digest the target booted.
4. Enable Secure Boot in firmware, boot again, and record the result.

Installing with Secure Boot off first separates a firmware refusal, which stops the boot before the kernel loads, from a defect in the image, which shows up after it. The disk does not depend on the answer: the install writes no key, so the same image boots either way.

The desktop's NVIDIA modules are unsigned, so that machine needs Secure Boot off or a locally signed module, which [#95](https://github.com/ultus-net/ultus-atomic/issues/95) covers. The `image` job checks the kernel's signature on every build (`tests/verify-kernel-signature.sh`), so a base that stopped shipping Fedora's kernel would red CI rather than fail at first boot. The evidence, the base swap that removed the old enrollment path, and the remaining check are in [Disk encryption and Secure Boot policy](research/2026-11-12-luks-secureboot-policy.md) (#54).

## The desktop

The generic image does not drive the desktop's monitors. Both active displays are on the RTX 3070 (`docs/superpowers/specs/2026-11-09-dux-atomic-design.md:73`), and the image has no NVIDIA kernel driver. Arch cannot switch to bootc in place (`docs/superpowers/specs/2026-11-09-dux-atomic-design.md:81`), so the desktop needs a fresh atomic install of an NVIDIA variant that does not exist yet. Do not install the generic image on the desktop. [#94](https://github.com/ultus-net/ultus-atomic/issues/94) builds and publishes the variant.

## After first boot

`bootc status` names the booted image and digest. `bootc upgrade --check` confirms the update reference resolves before you rely on it.

```bash
bootc status
sudo bootc upgrade --check
```

A fresh install has one deployment, so `bootc rollback` has nothing to switch to. After an upgrade lands, rollback reorders the deployments and returns to the previous one. `/etc` reverts to that deployment's state. Without `--apply`, the command only changes the bootloader ordering.

```bash
sudo bootc rollback --apply
```

## Upgrading an existing machine to the new image identity

If you already run the image under its previous name, switch once to the renamed reference:

```bash
sudo bootc switch --apply ghcr.io/ultus-net/ultus-atomic:latest
```

A switch changes the booted image, not the files under `/etc`, because an upgrade preserves that tree. The new image ships `/usr/lib/tmpfiles.d/ultus-atomic-upgrade.conf`, which removes the five entries earlier images wrote there: the previous name's message-of-the-day file and its two user-unit links, and the two user-unit links the retired desktop preset made in `graphical-session-pre.target.wants/`, all of which would dangle once their units are gone. `systemd-tmpfiles-setup.service` runs `systemd-tmpfiles --create --remove --boot` before `sysinit.target` on every boot, so the rule takes effect on the first boot of the new image and stays harmless after it. The image's own preset owns the current user units.

The desktop no longer provisions a home on first login: Umbriel and Noctalia read the image defaults under `/etc/xdg`, so the swap writes nothing new and leaves whatever an account already wrote. A leftover completion marker or DMS state under `~/.local/state` is inert, and the user can delete it.

## Sources

- `lsblk`: https://man7.org/linux/man-pages/man8/lsblk.8.html
- The `podman run` install invocation, its `--privileged`, `--pid=host`, `--ipc=host`, `-v`, and `--security-opt` flags, and `--source-imgref`: https://bootc.dev/bootc/bootc-installation.7.html
- `bootc install to-disk`, its device argument, `--wipe`, `--filesystem`, `--target-imgref`, and `--block-setup`: https://bootc.dev/bootc/man/bootc-install-to-disk.8.html
- The optional `filesystem.root.type` setting in `/usr/lib/bootc/install` fragments, and that a base image may provide a default: https://bootc.dev/bootc/man/bootc-install-config.5.html
- `mkdir -p`: https://man7.org/linux/man-pages/man1/mkdir.1.html
- `bootc-image-builder` `--type`, `--rootfs`, `--output`, the positional image, the podman flags, and `/config.toml`: https://github.com/osbuild/image-builder/blob/main/doc/20-advanced/20-bootc/50-migration.md
- `iso` and `anaconda-iso` are legacy types: https://github.com/osbuild/image-builder/blob/main/doc/20-advanced/20-bootc/20-legacy-isos.md
- The `anaconda-iso` removal plan: https://osbuild.org/docs/bootc/deprecation-notice/
- `[[customizations.user]]` and its `name`, `groups`, `key`, and `password` fields: https://osbuild.org/docs/user-guide/blueprint-reference/
- Bootc-specific blueprint and `config.toml` discovery: https://github.com/osbuild/image-builder/blob/main/doc/20-advanced/20-bootc/05-sources-of-configuration.md
- `systemd.debug_shell`, `debug-shell.service`, and tty9: https://man7.org/linux/man-pages/man8/systemd-debug-generator.8.html
- `useradd -m` and `-G wheel`: https://man7.org/linux/man-pages/man8/useradd.8.html
- `passwd`: https://man7.org/linux/man-pages/man1/passwd.1.html
- The independent LUKS recommendation and the `--block-setup tpm2-luks` warning: https://bootc.dev/bootc/bootc-filesystem-encryption.7.html
- `bootc status`: https://bootc.dev/bootc/man/bootc-status.8.html
- `bootc upgrade --check`: https://bootc.dev/bootc/man/bootc-upgrade.8.html
- `bootc rollback --apply`: https://bootc.dev/bootc/man/bootc-rollback.8.html
- `podman save --format oci-archive` and `podman load -i`: https://docs.podman.io/en/latest/markdown/podman-save.1.html
- `sgdisk --new` and `--typecode`: https://man7.org/linux/man-pages/man8/sgdisk.8.html
- `mke2fs -t` and `-L`: https://man7.org/linux/man-pages/man8/mke2fs.8.html
- `run_fetch_check` defaults to false in bootc 1.17.1: https://github.com/bootc-dev/bootc/blob/v1.17.1/crates/lib/src/install.rs
