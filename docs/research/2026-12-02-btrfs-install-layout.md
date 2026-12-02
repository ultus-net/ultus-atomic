# btrfs install layout, measured on the 2026-11-09 qcow2 (issue #68)

Status: evidence record, not a decision. Cutoff 2026-12-02. This record answers
the four preconditions in `docs/research/2026-11-14-btrfs-home-layout-decision.md`
from one bootable disk, records the install-path change that option A needs, and
ships no btrbk configuration, no timer, and no install command that names a home
subvolume. The layout change itself is proposed in `docs/install.md` and must be
validated by one `bootc install to-disk` on a real target before any btrbk
configuration lands.

## What this disk is, and what it is not

| Fact | Value | Source |
| --- | --- | --- |
| Path | `/home/csh/Projects/dux-atomic/output/qcow2/disk.qcow2` | `ls -l` |
| Owner, mode | `root:root`, `-rw-r--r--` | `ls -l` |
| Size | 3,678,994,432 bytes; virtual size 14.5 GiB | `qemu-img info` |
| Built | 2026-11-09 22:02 | file mtime |
| Builder | bootc-image-builder, `--type qcow2 --rootfs btrfs` | `tests/vm/make-disk.sh:117` |
| Source image | `localhost/dux-atomic:dev`, digest `sha256:e262b9d11bc06677cb8313d73ab0480189eeb84e5489f286e3b34ac98fb5ef1d` | `output/manifest-qcow2.json` |
| Boot entry | `rootflags=subvol=/root`, `ostree=/ostree/boot.1/default/ec28984b…/0` | `(hd0,gpt3)/loader/entries/ostree-1.conf` |

Two limitations apply to every answer below.

- **This is a bootc-image-builder qcow2, not a `bootc install to-disk`.** BIB
  runs `org.osbuild.bootc.install-to-filesystem` against a root subvolume it
  creates itself (`output/manifest-qcow2.json:150` through `:178`, `:336`). The
  published install path in `docs/install.md` runs `bootc install to-disk`, which
  partitions the disk itself. The filesystem layout below is what the install
  machinery produced on a btrfs disk; the to-disk run must still confirm it.
- **The disk is from 2026-11-09.** The base has since been re-pinned
  (`Containerfile:27`, `9c71e5850c7c`). bootc 1.17.1 is the install engine in
  both, and the layout is an ostree/composefs property rather than a package
  property, but the age is recorded rather than hidden.

The recorded boot logs in `.vm/` are **not** from this disk. They carry
`root=UUID=f9a3eae9-…` and `boot=UUID=89ada50d-…`; this disk's BLS entry carries
`root=UUID=63816c06-…` and `boot=UUID=db6e9e80-…`. They answer no question about
this disk and are not used below.

The disk also ships **no test account**. `output/manifest-qcow2.json` has no
user-customisation stage, and a serial login as `dux` fails with
`Login incorrect`. A root shell was obtained instead by stopping GRUB on the
serial console and booting the same kernel with `selinux=0 init=/bin/bash`.
Every measurement below was taken in that shell, on the same disk, with the same
btrfs mounts, under QEMU `-snapshot` so the qcow2 was never written. The account
absence does not affect a filesystem measurement.

Boot invocation, for reproduction (OVMF variables are a writable copy, the disk
is opened with `-snapshot`):

```
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 -snapshot \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive if=pflash,format=raw,file=/tmp/opencode/vars.fd \
  -drive file=/home/csh/Projects/dux-atomic/output/qcow2/disk.qcow2,if=virtio,format=qcow2 \
  -nic user,model=virtio-net-pci -display none \
  -serial pipe:/tmp/opencode/btrfs-root2/serial -monitor none
```

At the `grub>` prompt, the BLS entry was reproduced by hand with `init=/bin/bash`
appended. `selinux=0` avoids unlabelled-file noise in a throwaway overlay.

## `/` is composefs, so the decision record's commands fail as written

The image uses the composefs backend. `/` is not a btrfs filesystem; the btrfs
root subvolume is mounted at `/sysroot`:

```
$ findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS /sysroot
/sysroot
      /dev/vda4[/root]
                    btrfs ro,relatime,discard=async,space_cache=v2,subvolid=256,subvol=/root

$ findmnt -R /sysroot
TARGET SOURCE FSTYPE OPTIONS
/sysroot
|      /dev/vda4[/root]
|             btrfs  ro,relatime,discard=async,space_cache=v2,subvolid=256,subvol=/root
`-/sysroot/ostree/deploy/default/var
       /dev/vda4[/root/ostree/deploy/default/var]
              btrfs  rw,relatime,discard=async,space_cache=v2,subvolid=256,subvol=/root
```

The two commands the decision record names against `/` therefore error:

```
$ btrfs subvolume show /
ERROR: not a btrfs filesystem: /
$ btrfs subvolume list /
ERROR: not a btrfs filesystem: /
ERROR: can't access '/'
```

The meaningful target is `/sysroot`. This is also why the drill's literal
`btrfs subvolume snapshot / …` cannot run; the equivalent below snapshots
`/sysroot`.

## The four measurements

### 1. Is `/` a subvolume, and what is it called

No. `/` is composefs. The btrfs root subvolume is named `root`:

```
$ btrfs subvolume show /sysroot
root
	Name: 			root
	UUID: 			6139ae34-47c0-b44e-bc0f-e35e5490cf6b
	Parent UUID: 		-
	Received UUID: 		-
	Creation time: 		2026-11-09 08:52:17 +0000
	Subvolume ID: 		256
	Generation: 		49
	Gen at creation: 	9
	Parent ID: 		5
	Top level ID: 		5
	Flags: 			-
	Send transid: 		0
	Send time: 		2026-11-09 08:52:17 +0000
	Receive transid: 	0
	Receive time: 		-
	Snapshot(s):
	Quota group:		n/a
```

### 2. Which subvolumes did the installer create

Exactly one, `root`. There is no `var` subvolume and no `home` subvolume:

```
$ btrfs subvolume list /sysroot
ID 256 gen 49 top level 5 path root
```

The block device is a single btrfs filesystem labelled `root`:

```
$ lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS
NAME    SIZE TYPE FSTYPE MOUNTPOINTS
sr0    1024M rom
vda    14.5G disk
|-vda1    1M part
|-vda2  501M part
|-vda3    1G part
`-vda4   13G part        /sysroot/ostree/deploy/default/var
                         /sysroot
                         /etc

$ blkid /dev/vda4
/dev/vda4: LABEL="root" UUID="63816c06-7ded-45dd-89c1-808faba8599a" UUID_SUB="444af222-34f4-495f-a27f-0821114e6256" BLOCK_SIZE="4096" TYPE="btrfs" PARTUUID="8361a69b-1972-42bb-9e92-a465d288ec00"
```

`lsblk -f` in the `init=/bin/bash` shell leaves `FSTYPE` blank because no udev
database is populated; `blkid` probes the device directly and reports `btrfs`.
The partition sizes are `1M`, `501M`, `1G`, `13G`: BIOS boot, ESP, a separate
`/boot`, and root. `/boot` is separate here because BIB always writes it; bootc's
`to-disk` manual documents `/boot` only under LUKS.

### 3. Is home a directory in root or a mount of its own

A directory in the root subvolume, not a mount and not a separate filesystem. A
booted system mounts the deployment var directory at `/var` from the same `root`
subvolume; the measured physical path is `/sysroot/ostree/deploy/default/var`:

```
$ findmnt -no TARGET,SOURCE,FSTYPE /var
                     (exit 1: /var is not a separate mount here)

$ ls -ld /sysroot/var /sysroot/var/home \
    /sysroot/ostree/deploy/default/var /sysroot/ostree/deploy/default/var/home
ls: cannot access '/sysroot/var': No such file or directory
ls: cannot access '/sysroot/var/home': No such file or directory
ls: cannot access '/sysroot/ostree/deploy/default/var/home': No such file or directory
drwxr-xr-x. 1 root root 46 Nov  9 08:59 /sysroot/ostree/deploy/default/var
```

`/var/home` does not exist because no account was ever created; `useradd -m`
creates it at first boot. The path it would create is the deployment var's
`home`, `/sysroot/ostree/deploy/default/var/home`, in subvolume `root`. The home
subvolume option A creates is nested under that deployed var path.
The base image
ships `/home -> var/home` and no `/var/home`, measured in the pinned base:

```
$ podman run --rm --entrypoint /bin/sh 884f73567683 -c 'ls -ld /home /var/home /var'
ls: cannot access '/var/home': No such file or directory
lrwxrwxrwx 2 root root    8 Jan  1  1970 /home -> var/home
drwxr-xr-x 1 root root 4096 Nov 30 23:59 /var
```

So `/home -> var/home` resolves inside the root subvolume, and a home snapshot
today would be a snapshot of `root` (option B), not of a home subvolume.

### 4. Does a snapshot restore one deleted file

Yes, on the root subvolume. The drill ran on the path a first account would use,
`/sysroot/ostree/deploy/default/var/home`. The top level was mounted at
`/run/top` (`/mnt` is a symlink to `var/mnt` in this image, so it is not a usable
mount point):

```
$ mount -t btrfs -o subvolid=5 /dev/vda4 /run/top
$ findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS /run/top
/run/top
        /dev/vda4
                 btrfs rw,relatime,discard=async,space_cache=v2,subvolid=5,subvol=/
```

The file was created before the snapshot, so the snapshot could restore it:

```
$ mkdir -p /sysroot/ostree/deploy/default/var/home
$ echo "btrfs drill 2026-12-02" > /sysroot/ostree/deploy/default/var/home/drill.txt
$ sha256sum /sysroot/ostree/deploy/default/var/home/drill.txt
a9c7967fe81fe6b4ddd9e0a470d0a47ce9b49d9ac1cbec2183abeff999eb509a  /sysroot/ostree/deploy/default/var/home/drill.txt

$ btrfs subvolume snapshot /sysroot /run/top/root-snap
Create snapshot of '/sysroot' in '/run/top/root-snap'
$ test -f /run/top/root-snap/ostree/deploy/default/var/home/drill.txt; echo "snapfile-rc=$?"
snapfile-rc=0
$ sha256sum /run/top/root-snap/ostree/deploy/default/var/home/drill.txt
a9c7967fe81fe6b4ddd9e0a470d0a47ce9b49d9ac1cbec2183abeff999eb509a  /run/top/root-snap/ostree/deploy/default/var/home/drill.txt

$ f=/sysroot/ostree/deploy/default/var/home/drill.txt
$ python3 -c "import os,sys; os.unlink(sys.argv[1])" "$f"
unlink-rc=0
$ ls -l "$f"
ls: cannot access '/sysroot/ostree/deploy/default/var/home/drill.txt': No such file or directory

$ cp /run/top/root-snap/ostree/deploy/default/var/home/drill.txt \
     /sysroot/ostree/deploy/default/var/home/drill.txt
restore-rc=0
$ sha256sum /sysroot/ostree/deploy/default/var/home/drill.txt
a9c7967fe81fe6b4ddd9e0a470d0a47ce9b49d9ac1cbec2183abeff999eb509a  /sysroot/ostree/deploy/default/var/home/drill.txt
```

The restore is byte-identical. The drill also proves the second half of question
3: the root snapshot **contains** the home path, so home is inside the root
subvolume today. After option A the root snapshot must not contain it.

Limitation: this drill proves a root-subvolume snapshot restores a file that
existed before the snapshot. It does not prove that a nested `home` subvolume is
**excluded** from a root snapshot. That exclusion is standard btrfs behaviour,
because a snapshot does not descend into a nested subvolume, and it remains to be
measured after the install change creates the home subvolume.

## Answers to the precondition table

| Question | Answer | Evidence |
| --- | --- | --- |
| Is `/` a subvolume, and what is it called | `/` is composefs. The btrfs root subvolume is `root`, ID 256, mounted at `/sysroot` | `btrfs subvolume show /sysroot` |
| Which subvolumes did the installer create | One: `root`. No `var`, no `home` | `btrfs subvolume list /sysroot` |
| Is home a directory in root or its own mount | A directory in `root`, at `ostree/deploy/default/var/home`; not a mount and not a subvolume | `findmnt -R /sysroot`, `ls -ld`, drill |
| Does a snapshot restore one deleted file | Yes, sha256 unchanged | drill above |

The decision record's fallback clause applies: the install path still creates no
home subvolume, so option A needs the install change below before btrbk ships.

## The install-path change for option A

### What bootc 1.17.1 supports

Measured against the pinned base
(`registry.fedoraproject.org/fedora-bootc@sha256:9c71e5850c7c`), which is the
pinned `Containerfile:27` base and reports `bootc 1.17.1`.

- `bootc install to-disk --help` lists `--filesystem`, `--root-size`,
  `--block-setup`, `--run-repart`, and no subvolume, mount, or layout option.
  `--filesystem btrfs` chooses the root filesystem type only. `--run-repart`
  makes the installer use the image's `repart.d` definitions; it defines
  partitions, not subvolumes.
- `bootc install to-filesystem --help`: "Install to an externally created
  filesystem structure … The root filesystem alongside any necessary platform
  partitions (such as the EFI system partition) are prepared and mounted by an
  external tool or script. The root filesystem is currently expected to be empty
  by default."
- `bootc-install-config(5)` v1.17.1 defines one toplevel table, `install`, with
  `block`, `filesystem.root.type`, `kargs`, `stateroot`, `root-mount-spec`, and
  `boot-mount-spec`. There is no subvolume or extra-mount field.
- The pinned base ships an empty `/usr/lib/bootc/install` and no `/usr/lib/repart.d`.
  `bootc install print-configuration` returns only filesystem, block, kargs,
  mount-spec and stateroot fields.

So no declarative bootc mechanism creates a home subvolume: not an install TOML
fragment, not `repart.d`, and not `to-disk`. `repart.d` can define the partition,
never the subvolume inside it. The supported point for a layout decision is the
external preparer that `to-filesystem` expects.

### The chosen change: a nested `home` subvolume at the deployment var path

The smallest change that keeps the measured layout, `/home -> var/home`
resolving, and no new mount unit is to create the home subvolume **inside** the
root subvolume at the path the booted `/var` binds:

```
<root subvolume>/ostree/deploy/default/var/home
```

A nested subvolume is reachable at the same path without an fstab entry or a
`.mount` unit, and standard btrfs behaviour excludes a nested subvolume from a
snapshot of `root`. That is option A exactly: the root subvolume stops carrying
home, and btrbk later names the deployed var directory as its `volume` and
`subvolume home`, with no separate `/var` mount implied.

Because `bootc install to-disk` returns with the target unmounted and offers no
hook, the subvolume is created by one post-install step, before the first boot.
The concrete `docs/install.md` change is the subsection added by this pull
request:

```bash
# after bootc install to-disk returns, before the first boot
lsblk -f                      # find the btrfs partition, labelled root
sudo mkdir -p /run/ultus-target
sudo mount -o subvol=root /dev/nvme0n1p4 /run/ultus-target
sudo mkdir -p /run/ultus-target/ostree/deploy/default/var
sudo btrfs subvolume create /run/ultus-target/ostree/deploy/default/var/home
sudo umount /run/ultus-target
```

`/dev/nvme0n1p4` is the root partition on the measured layout; the device name is
machine-specific and `lsblk -f` names it. A `to-disk` install has no separate
`/boot`, so its root partition number is lower than the BIB disk's four.
`default` is bootc's default stateroot.
The live environment needs `btrfs-progs`; the published image ships it
(`docs/install.md:8`), and the same command can run inside that image with
`--privileged` and `/dev` passed through if the live host lacks it.

Validation after the first boot, one command:

```bash
sudo btrfs subvolume list /sysroot
```

Expected: `root` plus a path ending in
`ostree/deploy/default/var/home`. `findmnt -no TARGET,SOURCE /var/home` must
print nothing (exit 1), and `btrfs subvolume show /sysroot/ostree/deploy/default/var/home`
must report the subvolume. If `to-disk` on hardware produces a different
deployment path, read `findmnt -R /sysroot` and create the subvolume at the path
`/var` binds; the decision stands.

### The alternative: `to-filesystem` with a pre-created layout

`bootc install to-filesystem` accepts a root the caller has prepared. The preparer
partitions the target, formats the root partition as btrfs, creates and mounts a
`root` subvolume, and mounts the ESP under the target; then it runs the
installer. `bootc-install-to-filesystem(8)` is the reference for the flags, and
the partition and format steps belong to the live environment, not to this
image. The home subvolume is still created after the deployment exists, by the
same post-install step above. `to-filesystem` does not mount a subvolume the
image does not mount: `bootc-installation(7)` records for the related
`to-existing-root` mode that "previous mount points or subvolumes will not be
automatically mounted in the new system, e.g. a btrfs subvolume for /home will
not be automatically mounted", and that the image must define the mount. The
nested variant avoids that by not being a separate mount.

If a **separate** top-level `home` subvolume were preferred instead, the image
would have to ship a mount unit, for example:

```ini
# /usr/lib/systemd/system/var-home.mount  (alternative, not shipped here)
[Unit]
Description=Home subvolume
[Mount]
What=/dev/disk/by-label/root
Where=/var/home
Type=btrfs
Options=subvol=home,discard=async
```

That fragment is recorded as the alternative only. It needs the root filesystem
label verified on the first hardware install, and it is strictly more moving
parts than the nested subvolume. No overlay fragment is required for the chosen
nested variant: the base image already ships `/home -> var/home`, and the
subvolume is created at install time.

### What the first hardware validation must record

1. `sudo btrfs subvolume list /sysroot` after the install: `root` and the
   `…/var/home` subvolume.
2. `findmnt -no TARGET,SOURCE /var/home` and
   `sudo btrfs subvolume show /sysroot/ostree/deploy/default/var/home`.
3. `useradd -m` a first account, then `ls -ld /var/home/<user>`: the home
   directory must be inside the home subvolume.
4. A root snapshot must **not** contain `/var/home/<user>`, and a home snapshot
   must. That is the property btrbk relies on.

## What this record does not do

- No `btrbk.conf` ships, no timer is enabled, and no configuration names a home
  subvolume. The image still ships no btrbk (`docs/known-gaps.md`).
- No `bootc install to-disk` ran on hardware or in a VM, so the to-disk layout and
  the post-install step are unvalidated. The measured disk is BIB's
  `to-filesystem` pipeline.
- No normal login boot ran on this disk: it has no account. The measurements ran
  in a root shell from the same kernel and the same btrfs mounts.
- The 2026-11-09 disk predates the current base pin; the install machinery is
  bootc 1.17.1 in both, but the exact BIB version is not recorded.

## Sources

| Source | URL or path | Fetched | Used as |
| --- | --- | --- | --- |
| `output/manifest-qcow2.json` | this repository, built 2026-11-09 | 2026-12-02 | BIB pipeline: one `root` subvolume, then `install-to-filesystem` |
| BLS entry | `(hd0,gpt3)/loader/entries/ostree-1.conf` on the disk | 2026-12-02 | `rootflags=subvol=/root`, UUIDs, ostree deployment |
| `bootc-install-to-disk(8)`, v1.17.1 | pinned base man page | 2026-12-02 | No subvolume option; `--run-repart` is partition-level |
| `bootc-install-to-filesystem(8)`, v1.17.1 | pinned base man page | 2026-12-02 | External preparer owns the layout |
| `bootc-install-config(5)`, v1.17.1 | pinned base man page | 2026-12-02 | Only `filesystem.root.type`; no subvolume field |
| `bootc-installation(7)`, v1.17.1 | pinned base man page | 2026-12-02 | Subvolumes are not mounted automatically |
| `bootc install print-configuration` | pinned base, v1.17.1 | 2026-12-02 | Merged config has no subvolume or mount field |
| Pinned base | `registry.fedoraproject.org/fedora-bootc@sha256:9c71e5850c7c` | 2026-12-02 | Ran the help, man pages, and `/home` check |
| `docs/research/2026-11-14-btrfs-home-layout-decision.md` | this repository | 2026-12-02 | The four preconditions and option A |
