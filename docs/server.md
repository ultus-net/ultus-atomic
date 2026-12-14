# Headless server

The server image carries the same Fedora bootc base as the desktop, adds `manifests/packages-server.txt`, and ships `modules/server/` and `modules/services/` in place of `modules/desktop/`. It has no desktop, no greeter and no Flathub remote. The box it targets is an HP EliteDesk 800 G4 Mini with one drive: the OS partitions, plus one ext4 partition labelled `ultus-data` that mounts at `/var/srv`.

The agents run in rootless containers as the `agents` user (uid and gid 1000), never on the host. `podman` is the only runtime they use, and the host's own tooling is not on their mounts.

The service stack runs as system Quadlets in the rootful store as the `services` user (uid 1001), which only root administers. It is a separate account so a compromised service does not share the agents' mounts.

## What owns what

| Layer | Owner |
| --- | --- |
| OS, units, image | the image build, from `modules/server/` and `modules/services/` |
| The data partition | the operator, once: create, format ext4, label `ultus-data` |
| The subtree under `/var/srv` | `ultus-data-prepare.service`, at every boot |
| The secrets | the operator, in `/var/srv/ultus/secrets.env` and `/var/srv/forgejo/secrets.env` |

Nothing in the image formats, partitions or relabels a device. If the partition is absent, `var-srv.mount` fails, `ultus-data-prepare.service` is skipped, and every workload stays down. That is deliberate: the fallback would put agent state on the OS disk, which `/proc` reports as a normal directory and which a backup would then store as an empty tree.

## First boot

The image ships no account and no password, and `sshd` is disabled, so the first account comes from a one-time boot with `systemd.debug_shell` on the kernel command line. [Install](install.md#the-first-account) carries the exact GRUB edit and the `useradd` line.

Then confirm the data disk before anything else:

```bash
findmnt /var/srv
ls -l /srv
systemctl status var-srv.mount ultus-data-prepare.service
```

`findmnt` prints the partition's source and `ultus-data`. `/srv` is the base image's symlink to `/var/srv`, so an app that writes to `/srv` lands on the data disk; `ls -l /srv` should print `var/srv`. `ultus-data-prepare.service` creates `/var/srv/ultus` as `0700 root:root`, `/var/srv/{opencode,hermes,repos}` as `0750 agents:agents`, one state directory per workload as `0700 agents:agents`, and `/var/srv/{forgejo,gitout,gitout/repos}` as `0700 services:services`. A unit that is `inactive (dead)` with result `condition failed` means the mount is absent, not that the unit is broken.

`var-srv.mount` names `LABEL=ultus-data`, so a partition formatted without that label is never mounted and the workloads stay down. That is the intended outcome: the alternative is agent state on the OS disk, which the backup would then store as an empty tree.

## The secrets file

Write `/var/srv/ultus/secrets.env` as root, mode `0600`, owned `root:root`. The file is data: `ultus-env` parses it and never sources it, so a value cannot execute anything. Quotes around a value are optional and are stripped when present.

| Key | Read by | Meaning |
| --- | --- | --- |
| `OPENCODE_PASSWORD` | both | The password `opencode serve` requires. Required. |
| `API_SERVER_KEY` | Hermes | Hermes' own API key. Required. |
| `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GOOGLE_API_KEY` | Hermes | Model provider keys. At least one is required. |
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME`, `..._PASSWORD`, `..._SECRET` | Hermes | Dashboard login. Optional. |
| `TELEGRAM_BOT_TOKEN`, `DISCORD_BOT_TOKEN` | Hermes | Chat gateway. Optional. |
| `TZ` | both | Container timezone. Optional. |

`opencode.service` runs `serve --service`, which reads its basic-auth password from `service.json` rather than the environment. The unit seeds `/var/srv/opencode/config/service.json` from `OPENCODE_PASSWORD` before the container starts. The file is on the data disk, so the password survives a reboot and a deployment rollback, and Hermes receives the same value. A missing or unreadable file fails the unit rather than leaving the server on a generated password no operator knows.

Each workload gets its own file and no other workload's keys:

```bash
systemctl restart opencode-env.service hermes-env.service
ls -l /run/ultus
```

`/run/ultus/<workload>.env` is mode `0600`, owned `agents:agents`, and lives on tmpfs, so it is regenerated at every boot and never reaches the data disk or the backup. The file is replaced atomically, so a workload never reads a half-written copy.

A missing required key stops the unit with the key's name in the journal:

```bash
journalctl -u opencode-env.service
```

The workload unit requires its env unit, so a workload does not start with a partial environment.

## The tailnet

The box joins the tailnet as `ultus-server`, and `ultus-ingress.service` publishes every surface its fragments declare over HTTPS. Nothing else is reachable: no container port binds a wired interface, and `sshd` is disabled.

| URL | Serves |
| --- | --- |
| `https://ultus-server.<tailnet>.ts.net` | OpenCode on `127.0.0.1:4096` |
| `https://ultus-server.<tailnet>.ts.net:3000` | Forgejo on `127.0.0.1:3000` |
| `https://ultus-server.<tailnet>.ts.net:8443` | The Hermes dashboard on `127.0.0.1:9119` |
| `https://ultus-server.<tailnet>.ts.net:10000` | The Hermes API server on `127.0.0.1:8642` |

Write the join key to `/var/srv/ultus/tailscale-authkey`, mode `0600` owned `root:root`, before the first boot, or write it and run `systemctl restart ultus-tailnet.service` afterwards. The script joins once, deletes the key whatever the outcome, and turns on Tailscale SSH, which authenticates by tailnet identity and needs no `authorized_keys`. An already-joined node skips the join. The unit is join-only and publishes nothing.

```bash
systemctl status ultus-tailnet.service ultus-ingress.service
tailscale serve status
tailscale status
```

Each surface is one fragment under `modules/*/usr/share/ultus/services.d/`:

```ini
name=forgejo
listen_port=3000
target_port=3000
health_path=/api/healthz
quiesce=true
```

`ultus-ingress.service` runs after the join. It refuses to continue when `tailscale serve status` lists a port no fragment declares, so a hand-added mount stops the unit instead of being silently dropped. It then resets the table and adds one `tailscale serve --bg --https=<listen_port> http://127.0.0.1:<target_port>` mount per fragment, so a removed fragment stops being served. A new surface is one fragment plus the unit's loopback publish; no central unit changes.

## Workloads

| Unit | Sees | Publishes on loopback | Image default |
| --- | --- | --- | --- |
| `opencode.service` | `/var/srv/repos`, `/var/srv/opencode/{share,config,state}` | `4096` | `ghcr.io/ultus-net/devbox:prod` |
| `hermes.service` | `/var/srv/hermes/data` | `8642`, `9119` | `docker.io/nousresearch/hermes-agent:latest` |

Both run as `agents` with `--userns=keep-id`, a read-only root filesystem, `--cap-drop=all`, `no-new-privileges`, and one loopback publish per port. The tailnet is the only route in, so a `0.0.0.0` publish is a second door that no test permits. The same rule covers the base OS: `resolved.conf.d/10-no-lan-discovery.conf` sets `LLMNR=no` and `MulticastDNS=no`, because both answer on every interface and neither appears in a unit scan.

The OpenCode image is defined in `containers/opencode/`, and both units name a floating tag: `:prod` for `opencode.service`, which is the tag the registry promotes, and `:latest` for the upstream Hermes image. `tests/test-static.sh` fails on any digest in a workload unit or the workload Containerfile, so the images float with everything else. The image the units run today is the last build of `ghcr.io/ultus-net/devbox`; the image built here takes over when publication is decided (#185).

Each image reference is a build-time default in its unit, and the unit reads `/var/srv/ultus/workloads.env` after the derived env file, so an override there wins. That file is on the data disk, and only root can write it.

### Updating a workload

The units carry `--label io.containers.autoupdate=registry`, which opts each container into `podman auto-update`. `podman-auto-update.timer` is enabled in the image, and its drop-in passes `--rollback`, so a container that fails on the new image restarts the previous one. #197 moves the agent workloads onto Quadlets. Today an update by hand is a pull as the `agents` user followed by a restart:

```bash
sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 \
  podman pull ghcr.io/ultus-net/devbox:prod
sudo systemctl restart opencode.service
```

`/var/srv/ultus/workloads.env` is the operator escape hatch. It is read after the derived env file, so an entry there wins over the unit default:

```bash
sudoedit /var/srv/ultus/workloads.env
sudo systemctl restart opencode.service
```

Point `OPENCODE_IMAGE` or `HERMES_IMAGE` at a digest there to hold a workload on one image. Remove the line to let the tag float again. The file is on the data disk, and only root can write it.

Until a workload image is published, the tag can only resolve to an image a registry already serves. Publication waits on #153, behind the #154 gate, so the update path is host-only until then.

```bash
systemctl status ultus-network.service opencode.service hermes.service forgejo.service gitout.timer
sudo -u agents env XDG_RUNTIME_DIR=/run/user/1000 podman ps --format '{{.Names}} {{.Status}}'
sudo podman ps --format '{{.Names}} {{.Status}}'
```

A new mount, device or capability in either unit is a change to `tests/test-server-isolation.sh` in the same commit. The test parses the shipped units, first against a fixture that carries every rejected spelling, and then against the real ones, so a parser that stops matching fails rather than passing quietly.

## Service stack

`modules/services` ships the service stack as Podman Quadlets under `usr/share/containers/systemd/`. The host image installs no service package: each container image carries its own runtime, and the module carries the definitions, the `services` account and the fragments.

| Service | Units | Sees | Image |
| --- | --- | --- | --- |
| Forgejo | `forgejo.container` | `/var/srv/forgejo` | `codeberg.org/forgejo/forgejo:17` |
| gitout | `gitout.container`, `gitout.timer` | `/var/srv/gitout` | `docker.io/jakewharton/gitout:latest` |

Both are system Quadlets in the rootful Podman store, so only root administers the store. The containers write as uid 1001 through `USER_UID`/`USER_GID` and `PUID`/`PGID`, which is the `services` account, and `ultus-data-prepare` creates their trees owned `services:services`. Both carry `AutoUpdate=registry`, so the daily timer pulls a new image and restarts the service.

Forgejo floats on the major tag. The registry publishes no `latest` tag, and upstream documents the major tag for automatic minor upgrades with a manual step for a major; the nightly backup and the restore drill are the recovery path for that major.

`forgejo-config` runs as `ExecStartPre` and is the one writer of `/var/srv/forgejo/gitea/conf/app.ini`, mode `0600` owned `1001:1001`. It reads `/var/srv/forgejo/secrets.env`, refuses a file that is not mode `0600` owned root, refuses an unknown key, and refuses a value containing `#` or `;` because `app.ini` reads both as a comment start. The unit skips its start while the secrets file is absent, so the first boot does not retry a renderer that cannot run. The four required keys are `FORGEJO_ROOT_URL`, `FORGEJO_SECRET_KEY`, `FORGEJO_INTERNAL_TOKEN` and `FORGEJO_JWT_SECRET`. No unit carries `EnvironmentFile=`, because systemd publishes a unit's environment through `systemctl show`.

Write the file as root before the first start:

```bash
sudo install -m 0600 /dev/null /var/srv/forgejo/secrets.env
sudo tee /var/srv/forgejo/secrets.env >/dev/null <<EOF
FORGEJO_ROOT_URL=https://ultus-server.<tailnet>.ts.net:3000/
FORGEJO_SECRET_KEY=$(openssl rand -hex 32)
FORGEJO_INTERNAL_TOKEN=$(openssl rand -hex 32)
FORGEJO_JWT_SECRET=$(openssl rand -hex 32)
EOF
sudo systemctl start forgejo.service
```

Create the first admin once, after the forge answers:

```bash
sudo podman exec -it -u git forgejo forgejo admin user create \
  --config /data/gitea/conf/app.ini \
  --admin --username operator --email operator@example.com --random-password
```

The command prints the generated password once. Copy it before the terminal scrolls.

Public registration and anonymous browsing are off in the rendered `app.ini`.

gitout reads `/var/srv/gitout/config.toml`, mode `0600` owned `services`, and mounts it read-only. The GitHub token lives in that file because gitout has no token environment variable. `ConditionPathExists=` keeps a timer run from starting when the file is missing, because Podman would otherwise create a directory at the bind source.

```toml
version = 0

[github]
user = "ultus-net"
token = "<token>"

[github.clone]
starred = true
```

`gitout.timer` is the only trigger; the Quadlet has no `[Install]` section, so boot does not run a sync. The backup covers both trees and the config, because a restored host needs the token back.

## Health

`ultus-health.timer` probes every fragment that sets `health_path` every minute. A unit that is active but not answering is restarted:

| Probe | Healthy answers |
| --- | --- |
| `http://127.0.0.1:4096/api/info` | `200`, or `401` for a server asking for credentials |
| `http://127.0.0.1:8642/health` | `200`, or `401` for a server asking for credentials |
| `http://127.0.0.1:3000/api/healthz` | `200`, or `401` for a server asking for credentials |

A restart is logged rather than silent:

```bash
journalctl -t ultus-health
systemctl list-timers 'ultus-*'
```

The probe runs only against a unit systemd already reports active. A unit that crashed or is stopped is left to its own `Restart=on-failure`, so the timer does not resurrect a workload the operator stopped on purpose.

## Backup

The nightly backup runs at 02:30 with every service a fragment marks `quiesce=true` stopped, so restic reads a quiescent tree.

| Unit | When | Does |
| --- | --- | --- |
| `ultus-backup.timer` | daily 02:30 | Stops each quiesced unit, runs `restic backup`, restarts each from an `EXIT` trap |
| `ultus-backup-forget.timer` | Sunday 03:30 | Applies `--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune` |

Both timers are `Persistent=true`, so a window missed while the box was off runs on the next boot. The backup covers `/var/srv/ultus`, `/var/srv/opencode`, `/var/srv/hermes`, `/var/srv/repos`, `/var/srv/forgejo` and `/var/srv/gitout`. The secrets files are inside the backup on purpose: the repository is the only way to rebuild after a disk failure. `ultus-backup.service` names no service; the fragments do, and the trap restarts every stopped unit on a failed backup as well as a finished one.

Credentials live in `/var/srv/ultus/backup.env`, mode `0600` owned `root:root`. The units carry no `EnvironmentFile=`, because systemd publishes a unit's environment to any user through `systemctl show`. `ultus-backup` parses the file itself, exports only the `RESTIC_`, `AWS_` and `B2_` key prefixes, and checks the mode before it reads. Both units do set `RESTIC_CACHE_DIR=/var/lib/ultus/restic-cache`, because restic 0.19 derives a cache path from `HOME` and a unit has none; `StateDirectory=` creates it.

| Key | Required | Meaning |
| --- | --- | --- |
| `RESTIC_REPOSITORY` | yes | The repository URL |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | for S3 | Repository credentials |
| `B2_ACCOUNT_ID`, `B2_ACCOUNT_KEY` | for B2 | Repository credentials |
| `RESTIC_PASSWORD_FILE` | no | Defaults to `/var/srv/ultus/restic-password` |

A run by hand takes the same path:

```bash
sudo /usr/libexec/ultus/ultus-backup
sudo /usr/libexec/ultus/ultus-backup forget
```

An empty repository is not a backup target: restic refuses to write into one until it has a config. Create the repository once, before the first window, with the same two variables the units read:

```bash
sudo RESTIC_REPOSITORY=<url> RESTIC_PASSWORD_FILE=/var/srv/ultus/restic-password restic init
```

Until that runs, every window fails and the timer retries it the next day. That is deliberate: a unit that silently created a repository could point at the wrong bucket and look healthy.

Retention is automatic. `--keep-*` bounds what `forget` can delete, and `ultus-backup-forget.timer` prunes only weekly, so a wrong policy surfaces in `restic snapshots` before a month of history is gone. To take retention back into your hands, disable the timer:

```bash
sudo systemctl disable --now ultus-backup-forget.timer
```

Restore is a fresh install followed by restic: reinstall from the ISO, create the `ultus-data` partition, then restore into the mounted disk:

```bash
sudo mount /dev/disk/by-label/ultus-data /var/srv
sudo restic restore latest --target / --include /var/srv
sudo systemctl reboot
```

## Updates

The image uses bootc's own update timer, with one change: the stock unit applies and reboots at boot plus one hour. A drop-in replaces that command with `bootc upgrade --download-only --quiet`, so `bootc-fetch-apply-updates.timer` only downloads. Nothing applies outside a window.

`ultus-update-window.timer` runs at 04:00 and is the only thing that applies:

1. It reads `bootc status --format=json` for a staged deployment. With none, it exits and clears its marker.
2. It records the first time it saw the staged deployment in `/var/lib/ultus/staged-since`, and logs a warning once that deployment has waited 14 days.
3. It stops every service a fragment marks `quiesce=true`, then runs `bootc upgrade --from-downloaded --apply`.
4. On a failed apply it restarts the drained services and does not reboot. On success it reboots into the new deployment.

To opt out, disable the timer; the stock `bootc-fetch-apply-updates.timer` keeps downloading but nothing applies:

```bash
sudo systemctl disable --now ultus-update-window.timer
```

```bash
systemctl list-timers 'ultus-*' bootc-fetch-apply-updates.timer
journalctl -t ultus-update-window
```

## Recovery

`/etc` and the OS come from the image, so a broken host is rebuilt rather than repaired: reinstall, then restore the data disk from the backup. For a bad upgrade on a host that still boots, revert the deployment:

```bash
sudo bootc rollback --apply
```

[Install](install.md#after-first-boot) carries the upgrade and rollback detail, and `docs/known-gaps.md` records what is still unproven.
