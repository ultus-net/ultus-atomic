# Floating images and Quadlet services

Status: draft for approval
Date: 2026-12-10
Relates: #194 (runner deferral), #139 (hardware UAT)
Supersedes: the pinning and workload-update parts of the 2026-11-20 headless server design

## Intent

The EliteDesk runs one bootc image that carries the agent workloads and a service stack defined as Podman Quadlets. Every image reference is a tag. Services update by pulling a newer image, and the host image rebuilds weekly from the newest Fedora base. The operator maintains hardware and secrets, not version numbers.

Each service carries its runtime and dependencies inside its own container image. The host image provides Podman, systemd, the overlay, restic, and the declarative definitions. It installs no service package. The OS stays thin: the base carries the runtime, a role module carries that host's definitions, and each container carries its service's dependencies.

Three design tests decide every trade-off below. They are the intent this spec is held to.

| Test | Means | Fails when |
| --- | --- | --- |
| Slim | the host image installs no service package, and its dependencies live in the container | a module installs a runtime |
| Floating | no image is pinned anywhere, and a version moves by pull, not by edit | a digest or a lock survives |
| Modular and disposable | a component is added or removed without editing another component's definition | a central unit names a specific service |

## Why now

The tree pins the base by digest, records a digest per agent workload, keeps three package locks, runs a repin workflow, and carries a digest-move service. Each one is work the operator does not want, and each one blocks the auto-update model. A service stack added on top would inherit all of it. Removing the pin machinery first makes the services ordinary tag-and-pull workloads.

## Goals

1. Every image reference is a tag. The base is `registry.fedoraproject.org/fedora-bootc:latest`. Service and workload images use their upstream tags.
2. The pin machinery is deleted: base pin assertions, the repin workflow, the Dependabot base entry, the package locks and their scripts, the workload digest records, the digest-move service and its test, and the publish NEVRA gate.
3. A weekly scheduled build rebuilds from `:latest`, runs the existing gates, and promotes automatically when they pass.
4. `modules/services` ships Forgejo and gitout as Quadlets, with no host packages.
5. The overlay join and the per-service fragments are separate, so an overlay change touches the join and a service change touches one fragment file.
6. The nightly backup covers the service data and stops Forgejo for a consistent snapshot.
7. The EliteDesk hardware run covers both services (#139).

## Non-goals

- The Forgejo runner. Deferred to #194.
- Caddy, OpenCloud, zot, and the OPNsense VM.
- A desktop or workstation image change.
- A move to Headscale or NetBird.
- A shipped container signing policy (#4).
- The GitHub Actions SHA pins. They stay pinned, because a moved action is a supply-chain risk, not an image version. The linter *images* in `tests/lint.sh` are image versions and float by tag with everything else.

## Anti-goals

- A digest reappears in a Containerfile, a Quadlet, or a unit.
- A service receives a host container socket.
- A service binds a wired interface.
- A scheduled build promotes without the signature and attestation jobs.
- `modules/services` installs a package.
- The agent isolation test changes. It keeps parsing the explicit units; #197 moves it to the generated Quadlets.

## Constraints

- The base stays on `registry.fedoraproject.org`, not quay. The repo records (`Containerfile:25-26`) that quay drops the previous daily digest, so a floating tag there would break a same-day rebuild. This is a repo assumption carried from that comment, not a fact re-verified here.
- A Quadlet-generated service cannot be `systemctl enable`d. The generator applies `[Install]` at boot (Podman `podman-systemd.unit.5`).
- `AutoUpdate=registry` requires a fully qualified image reference.
- `Type=oneshot` belongs under `[Service]`. A timer-driven oneshot must not set `RemainAfterExit=yes`, or the timer cannot start it again.
- Root-only credentials are not passed with `EnvironmentFile=`. systemd exposes a unit's environment through `systemctl show` (`docs/server.md:163`). A helper reads the file, checks its mode, and hands the service only the keys it needs, as `ultus-backup` and `opencode-service-config` already do.
- The service stack shares the server image but not the `agents` user or its store.
- One image per host, built by `Containerfile.server`. It copies `modules/server` and `modules/services`; the desktop `Containerfile` is unchanged and copies neither.

## Decisions the operator made

1. Quadlets are the unit of homelabbing, for the pattern and for these services.
2. Services use `AutoUpdate=registry`.
3. Ingress is tailnet-native now, with the join and the per-service fragments split so Caddy can replace the readers later.
4. The Forgejo runner waits (#194).
5. v1 is Forgejo and gitout.
6. The nightly backup stops Forgejo.
7. The service stack is a new `modules/services`, copied by `Containerfile.server`.
8. Everything floats. No digest pins and no package-lock gate.
9. A scheduled build promotes itself when the gates pass.

## Approaches considered

### Base updates

- Pinned digest plus a weekly repin PR. Rejected: it is the maintenance the operator is removing.
- Float `:latest` and rebuild weekly. Chosen.

### Service updates

- Pin each service and move it with an image rebuild. Rejected for the same reason.
- `AutoUpdate=registry` on every Quadlet. Chosen. `podman-auto-update.timer` pulls and restarts daily, and `--rollback` restarts the previous image when the new one fails.
- Split stateful and stateless. Rejected: two policies to remember.

### Ingress

- `tailscale serve` with one port per service. Chosen.
- Caddy on the LAN. Rejected for v1: a second door and a certificate story.
- Caddy behind `tailscale serve`. Rejected: a tailnet has one DNS name per node, so Caddy can only route by path, and path routing breaks apps with absolute URLs.
- The join and the per-service fragments are split either way.

### Repo fit

- Extend `modules/server`. Rejected: mixes agent hardening with service definitions.
- A separate service image. Rejected: the EliteDesk boots one image.
- A separate repository. Rejected: duplicates the base, CI, and signing.
- New `modules/services`, copied by `Containerfile.server`. Chosen.

### Platform

- ONCE. Rejected as a platform: it installs Docker, writes host units, and owns `/etc`. Its app contract informed the health and backup design.

## Design

### Segmentation

Three layers, each with one job:

| Layer | Carries | Does not carry |
| --- | --- | --- |
| Base image | kernel, systemd, Podman, Tailscale, restic | service runtimes |
| Role module | units, Quadlets, build hooks, per-service fragments | packages |
| Container image | the service and its dependencies | host access |

A service runs as the `services` user and sees only the data trees its unit mounts. The agent workloads keep the `agents` user and their own trees. Neither user can read the other's data. The host image is thin because every service dependency is behind a container boundary.

Disposability is at the data boundary, and the definition is image-baked. Adding or removing a service edits `modules/services`, rebuilds `Containerfile.server`, and reboots the host. The state on `/var/srv` survives that, and the restore drill proves a wiped tree comes back. So a component is disposable in the sense that its data is replaceable and the host is rebuilt from the image, never repaired in place. Changing what a service *is* is a host rebuild by design, not a live operation.

### Image model

All three Containerfiles change their base line to:

```dockerfile
FROM registry.fedoraproject.org/fedora-bootc:latest
```

`Containerfile.server` copies both role modules:

```dockerfile
COPY modules/server /modules/server
COPY modules/services /modules/services
```

The build hook runs both `build.d` scripts in name order.

`tests/test-static.sh` changes from a tag+digest assertion to a repository+tag assertion. Three edits cover it:

- The primary-Containerfile check (`tests/test-static.sh:17-27`) matches `^FROM registry\.fedoraproject\.org/fedora-bootc:latest$` instead of the tag+digest form.
- The sibling-Containerfile loop (`tests/test-static.sh:28-47`) applies the same tag form to every `Containerfile*`.
- The shared-base check (`tests/test-static.sh:56-62`) compares the shared base *tag*, not a shared digest.

The gate still fails on any `@sha256` in a Containerfile or a unit, and on a base that is not `registry.fedoraproject.org/fedora-bootc:latest`. The server-manifest checks (`tests/test-static.sh:85-99`: no desktop package shared, `tailscale` in common, `restic` in the server set) are unchanged.

These files are deleted:

- `manifests/packages-common.lock`, `manifests/packages-server.lock`, `manifests/packages-nvidia.lock`
- `build/package-lock.sh`, `build/compare-lock.sh`, `build/lock-filter.awk`
- `tests/test-lock-drift.sh`, `tests/test-lock-exact.sh`
- `containers/opencode/digest`, `containers/hermes/digest`
- `modules/server/usr/libexec/ultus/ultus-workload-update`
- `modules/server/usr/lib/systemd/system/ultus-workload-update.service`
- `tests/test-workload-update.sh`
- `.github/workflows/repin-base.yml`
- The base entry in `.github/dependabot.yml`

`justfile` loses `lock` and `lock-nvidia`. `tests/lint.sh` loses the deleted scripts and tests.

The agent units keep their explicit `podman run` form, because the isolation test parses what will run. They change in two ways:

- The image default becomes a tag, and `EnvironmentFile=-/var/srv/ultus/workloads.env` stays as the operator escape hatch.
- Each `podman run` gains `--label io.containers.autoupdate=registry`, which is the explicit-unit equivalent of the Quadlet field.

The two container models are interim. The agent units move to Quadlets in #197, which also moves the isolation assertions onto the generated units. That migration is not part of this spec, because it would mix a hardening change with the float refactor.

`podman-auto-update.timer` becomes a shipped, asserted unit. A drop-in adds `--rollback` to `podman-auto-update.service`.

The OpenCode workload image publishes `:latest` on a green main build. Without that, `AutoUpdate=registry` would pull a stale image forever.

### CI and promotion

`ci.yml` gains a weekly schedule:

```yaml
on:
  schedule:
    - cron: '0 3 * * 0'
```

`publish` also runs for `schedule`, and it tags each build with the commit, the date, and the run number, so a second build of the same commit never moves a tag:

```text
sha-<commit>-<YYYYMMDD>-<run_number>
```

The NEVRA step is removed. The signature, SBOM, and provenance steps stay.

`promote` runs after `verify` when the event is `schedule`, so a weekly build that passes every gate moves `latest` by itself. A push run keeps manual promotion.

The host already consumes the promoted image. `bootc-fetch-apply-updates.service.d/download-only.conf` downloads `latest` and `ultus-update-window.service` applies it inside the maintenance window, so a green weekly promote reaches the host with no operator action. This spec changes nothing there; the weekly schedule makes that existing path fire with a fresh base.

The `changes` job already treats a non-push, non-PR event as a full match, so the scheduled run rebuilds every image.

### Service module

```text
modules/services/
  usr/libexec/ultus-atomic/build.d/60-services.sh
  usr/libexec/ultus/forgejo-config
  usr/libexec/ultus/ultus-ingress
  usr/lib/systemd/system/ultus-ingress.service
  usr/lib/systemd/system/gitout.timer
  usr/share/containers/systemd/forgejo.container
  usr/share/containers/systemd/gitout.container
  usr/share/ultus/services.d/forgejo.conf
```

The module ships no package. Forgejo's database and web server, and gitout's runtime, live in their images.

`60-services.sh`, the module's build hook, enables `gitout.timer` and `ultus-ingress.service`, asserts both, and asserts the two `.container` files exist. It also enables and asserts `podman-auto-update.timer`. These are additions the rollout makes, not checks that exist in the tree today.

### Per-service fragments

A service that exposes a port or a probe ships one fragment, `usr/share/ultus/services.d/<name>.conf`. Three central units read it, so none names a service directly. This is the modular-disposable test in practice: adding a service adds one file, and removing it removes one.

```text
name=forgejo
listen_port=3000
target_port=3000
health_path=/api/healthz
quiesce=true
```

`ultus-tailnet` stays join-only: it joins the tailnet, turns on Tailscale SSH, and does not publish surfaces. A new `ultus-ingress.service` runs after it, reads every fragment, rejects a duplicate `listen_port`, and applies one mount per fragment:

```text
tailscale serve --bg --https=<listen_port> http://127.0.0.1:<target_port>
```

`ultus-health` probes `http://127.0.0.1:<target_port><health_path>` for every fragment that sets a `health_path`, and accepts `200` or `401`. That matches the current probe, which treats a credential prompt as healthy. `ultus-backup` stops every unit whose fragment sets `quiesce=true` and restarts each on exit. A service with no port and no probe needs no fragment; gitout is one.

Before the reset, `ultus-ingress.service` refuses to continue when `tailscale serve status` lists a `listen_port` no fragment declares, so an operator's hand-added mount is never silently dropped. The fragments are then the single writer of the table. It runs `tailscale serve reset` first, so a removed fragment stops being served. `RemainAfterExit=yes` is correct here, because the unit is a one-shot state marker and no timer drives it.

The existing agent surfaces move to fragments under `modules/server/usr/share/ultus/services.d/`. Forgejo adds its own under `modules/services`. A static test parses every fragment and fails on a non-loopback target, a duplicate `listen_port`, a `quiesce=true` for a service with no unit, or a running service with a port but no fragment.

### Forgejo

```ini
[Unit]
Description=Forgejo
After=network-online.target
Wants=network-online.target
RequiresMountsFor=/var/srv

[Container]
Image=codeberg.org/forgejo/forgejo:latest
ContainerName=forgejo
PublishPort=127.0.0.1:3000:3000
Volume=/var/srv/forgejo:/data:Z
Environment=USER_UID=1001
Environment=USER_GID=1001
AutoUpdate=registry

[Service]
ExecStartPre=/usr/libexec/ultus/forgejo-config
Restart=on-failure
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
```

`forgejo-config` reads `/var/srv/forgejo/secrets.env`, mode 0600 owned by root, and writes `/var/srv/forgejo/gitea/conf/app.ini`, mode 0600 owned by uid 1001. The image reads that path by default. The renderer fails closed on a missing or loose file.

The secrets file carries the server secret, the internal token, the JWT secret, and the first admin credentials. The first admin is created once, by hand:

```bash
sudo podman exec -u git forgejo \
  forgejo admin user create --admin --username operator --email operator@example.com
```

Health is a host-side probe in `ultus-health`, not a container healthcheck, because the image may not carry a probe binary. `ultus-health` reads `health_path` from the Forgejo fragment and accepts `200` from `http://127.0.0.1:3000/api/healthz`.

`:latest` means a Forgejo major arrives on a weekly promote, and a major can migrate the schema. The nightly backup and the restore drill are the recovery path. This spec accepts that risk rather than holding the tag to a major, because the intent is floating by design.

### gitout

```ini
[Unit]
Description=Back up GitHub starred repositories
After=network-online.target
Wants=network-online.target

[Container]
Image=docker.io/jakewharton/gitout:latest
ContainerName=gitout
Volume=/var/srv/gitout/repos:/data:Z
Volume=/var/srv/gitout/config.toml:/config/config.toml:ro,Z
Environment=PUID=1001
Environment=PGID=1001
AutoUpdate=registry

[Service]
Type=oneshot
```

The Quadlet has no `[Install]` section, so boot does not run it. The timer is the only trigger:

```ini
[Unit]
Description=Daily GitHub starred repository backup

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
```

`Type=oneshot` sits under `[Service]`. `RemainAfterExit` is absent, so the timer can start the unit again the next day. An update-triggered run is an extra idempotent sync, which is harmless.

The config is `/var/srv/gitout/config.toml`, mode 0600 owned by uid 1001:

```toml
version = 0

[github]
user = "ultus-net"
token = "<token>"

[github.clone]
starred = true
```

The token lives in this file. gitout has no token environment variable, so an `EnvironmentFile=` would not keep it out of the config. The file is a secret on the data disk and is included in the backup.

### Users, storage, and secrets

The service stack gets its own system user, `services`, uid and gid 1001, with no login. It is separate from `agents`, so a service cannot read the agent state, and an agent cannot read the service data.

The Quadlets are system Quadlets, so Podman storage is root-owned. The container process runs as uid 1001 through `USER_UID`/`PUID` and `[Service] User=services`. This avoids a rootless store and linger, at the cost of a root-owned store that only root can administer.

`ultus-data-prepare` creates:

- `/var/srv/forgejo`, mode 0700, owned `services:services`
- `/var/srv/gitout`, mode 0700, owned `services:services`

It refuses to create them when `/var/srv` is not a mount, as it does today.

The secrets live on the data disk:

- `/var/srv/forgejo/secrets.env`, mode 0600, root. Read by `forgejo-config`.
- `/var/srv/gitout/config.toml`, mode 0600, `services`. Mounted read-only.

Both are inside the backup on purpose. A restored host needs them to come back.

### Backup

`ultus-backup` reads the `services.d/*.conf` fragments and stops every unit whose fragment sets `quiesce=true` before the restic read, restarting each on every exit path. Forgejo sets `quiesce=true`; gitout is a one-shot and sets none. `ultus-backup.service` therefore names no service.

`ultus-backup` also adds `/var/srv/forgejo` and `/var/srv/gitout` to the restic paths. The retention policy is unchanged.

### Hardware test

#139 gains a service stage on the EliteDesk:

1. Boot the server image with the data disk.
2. Assert `forgejo.service` is active and `http://127.0.0.1:3000/api/healthz` returns `200`.
3. Assert `gitout.timer` is enabled.
4. Run `systemctl start gitout.service` with a fixture config and assert a bare repository appears under `/var/srv/gitout/repos`.
5. Run `ultus-backup`, assert the snapshot contains both trees, and assert Forgejo was stopped during the run and started after it.
6. Wipe `/var/srv/forgejo`, restore from restic, start Forgejo, and assert the repository is served again.

The runner stays absent. #194 owns it.

## Rollout

1. **Float the base.** Change the three Containerfiles, replace the pin assertion in `tests/test-static.sh`, delete `repin-base.yml` and the Dependabot base entry. Update README, `docs/build.md`, `docs/ci.md`, `docs/known-gaps.md`, and CHANGELOG.
2. **Float the workloads.** Change the unit defaults to tags, add the auto-update labels, delete the digest records, the digest-move service and test, the package locks and lock scripts, the publish NEVRA gate, and the lock targets. Update README, `docs/server.md`, `docs/build.md`, and CHANGELOG.
3. **Schedule and promote.** Add the weekly cron, dated tags, auto-promote on green, and publication of the OpenCode workload image. Update `docs/ci.md` and CHANGELOG.
4. **Add the service module.** Forgejo, gitout, the per-service fragments, the data prepare change, the backup change, and the hardware test. Update `docs/server.md` and CHANGELOG.
5. **Update the overview.** README status table and `docs/known-gaps.md`.

Each PR carries one logical change and links its work item.

## Open items for the builder

- Confirm the Forgejo image's config path (`/data/gitea/conf/app.ini`) and `USER_UID`/`USER_GID` behavior at the tag in use.
- Decide the `app.ini` template keys and the exact first-admin command.
- Confirm that the podman package enables `podman-auto-update.timer`, or enable it in `60-services.sh`.
- Add the `podman-auto-update.service` drop-in with `--rollback`.
- Confirm the gitout config schema at the tag in use (`version = 0`, `[github]`, `[github.clone]`).
- Decide the gitout disk budget. Starred repositories can be large, and restic will carry them.
- Confirm that `AutoUpdate=registry` on a timer-driven oneshot does not start it outside the timer in the shipped Podman version.
- Replace the hardcoded `probe` lines in `ultus-health` and the `forgejo.service` `ExecStartPre` in `ultus-backup` with the fragment readers.
- Implement the foreign-mount guard in `ultus-ingress.service`, and confirm `tailscale serve status` is parseable for it.
- Add the fragment test that covers ingress, health, and backup readers.
- Float the linter image tags in `tests/lint.sh` and drop their digests.
- Update `tests/lint.sh` for the deleted and added scripts.
