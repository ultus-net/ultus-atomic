#!/usr/bin/env bash
# Boot the server image under QEMU and prove the headless behaviour end to end.
#
# Needs qemu-system-x86_64, edk2-ovmf, and two more disks: one carrying an ext4
# filesystem labelled ultus-data, and one carrying any other label
# (tests/vm/make-disk.sh with SERVER_DISK=1, twice).
#
#   SERVER_DATA_DISK=output/qcow2/data.qcow2 QEMU_NO_REBOOT=0 \
#     tests/vm/boot-smoke-server.sh [disk.qcow2] [boot.log]
#
# The guest needs outbound HTTPS for the two workload image pulls. The reboot
# stage needs QEMU to survive a guest reboot, so QEMU_NO_REBOOT=0 is required;
# the snapshot stays on, which keeps the guest's writes across that reboot and
# still leaves the source disk untouched.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=tests/vm/lib/qemu.sh
source "$repo_root/tests/vm/lib/qemu.sh"

disk=${1:-$repo_root/output/qcow2/disk.qcow2}
log=${2:-$repo_root/.vm/server-boot.log}
timeout_s=${BOOT_TIMEOUT:-1800}
test_user=${TEST_USER:-ultus}
test_password=${TEST_PASSWORD:-ultus-test}
data_disk=${SERVER_DATA_DISK:-}
# The negative control: a disk the image must refuse because it does not carry
# the label var-srv.mount names. It sits beside the good one by default.
unlabelled_disk=${SERVER_UNLABELLED_DISK:-${data_disk%.qcow2}-unlabelled.qcow2}
run_dir=$(dirname -- "$log")
mkdir -p "$run_dir"

[[ -f $data_disk ]] || {
  echo "missing data disk: ${data_disk:-SERVER_DATA_DISK is unset}" >&2
  echo "build one with: sudo SERVER_DISK=1 tests/vm/make-disk.sh <image> <output>" >&2
  exit 2
}
[[ -f $unlabelled_disk ]] || {
  echo "missing unlabelled disk: $unlabelled_disk" >&2
  echo "build one with: sudo SERVER_DISK=1 SERVER_DATA_LABEL=ultus-data-wrong" >&2
  echo "  SERVER_DATA_FILE=data-unlabelled.qcow2 tests/vm/make-disk.sh <image> <output>" >&2
  exit 2
}
[[ ${QEMU_NO_REBOOT:-1} == 0 ]] || {
  echo "this test reboots the guest; set QEMU_NO_REBOOT=0" >&2
  exit 2
}

# Devbox floats on the same tag opencode.service names, so the probe follows the
# workload image. Keep it equal to opencode.service.
devbox_image=ghcr.io/ultus-net/devbox:prod

# The log is appended once per stage, so a wait after the guest reboots must
# look only at lines the reboot wrote. Without the offset the old login prompt
# matches instantly and the test types into a booting console.
log_mark=0
mark_log() { log_mark=$(wc -l <"$log" 2>/dev/null || printf 0); }
wait_for_new() {
  local pattern=$1 deadline=$((SECONDS + $2))
  while ((SECONDS < deadline)); do
    # grep -c, not -q: -q exits at the first match, and `set -o pipefail` then
    # reports the upstream command's SIGPIPE as the pipeline status. A match
    # early in a long tail, like the login shell prompt after the reboot,
    # would read as absent.
    if [[ -f $log ]] && tail -n "+$((log_mark + 1))" "$log" | normalize_log | grep -cE "$pattern" >/dev/null; then
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "qemu exited while waiting for: $pattern" >&2
      return 1
    fi
    sleep 2
  done
  return 1
}

# Podman holds the guest console while a container runs, so a line typed during
# a probe is never processed. Send one probe, wait for its marker, then send the
# next.
probe() {
  local marker=$1 budget=$2 command=$3
  mark_log
  serial_write "$command"
  if ! wait_for_new "$marker" "$budget"; then
    echo "boot failed: ${marker} was not reported within ${budget}s" >&2
    tail -30 "$log" >&2 || true
    exit 1
  fi
}

dump_workloads() {
  echo "collecting workload diagnostics on the serial console" >&2
  serial_write 'echo ULTUS_DIAG_BEGIN'
  # The containers are rootless, so their logs live in the agents user's storage
  # and rootful podman would report no such container. The probes also cannot
  # start from the test account's 0700 home.
  serial_write 'cd /var/tmp'
  serial_write 'systemctl --no-pager status opencode.service hermes.service | head -40'
  serial_write 'journalctl -u opencode -u hermes --no-pager | tail -40'
  serial_write 'sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 podman logs opencode 2>&1 | tail -20'
  serial_write 'sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 podman logs hermes 2>&1 | tail -20'
  serial_write 'printf "ULTUS_DIAG_END:%s\n" ok'
  wait_for_new 'ULTUS_DIAG_END:ok' 120 || echo "diagnostics did not finish in 120s" >&2
  sleep 2
}

# The test account holds a password and is in wheel. sudo -S reads the password
# from its input, so prime the timestamp and then run commands uninterrupted.
prime_sudo() {
  # One prime per boot, and stage two writes a fresh log file. Mark here so the
  # marker must come from this attempt, not from the previous boot's sudo.
  mark_log
  serial_write "printf '%s\n' '$test_password' | sudo -S -v && printf 'ULTUS_SUDO:%s\n' ok"
  wait_for_new 'ULTUS_SUDO:ok' 60 || { echo "sudo did not accept the test password" >&2; exit 1; }
}

# Every stage after the first boots the same source disk, so the running guest
# has to stop first: two QEMUs writing one qcow2 would corrupt it.
stop_vm() {
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  kill "$reader_pid" 2>/dev/null || true
  exec 7>&-
}

# Stage one: the data disk is present, so the mount, the rootless write, the
# isolation canaries, the backup and the restart-after-reboot all have a subject.
qemu_extra_drives+=(-drive "file=$data_disk,if=virtio,format=raw")
vm_start

if ! serial_login; then
  tail -20 "$log" >&2 || true
  exit 1
fi

prime_sudo

# The root ticket lasts 300s by default, and the first TCG image pull can outlast
# it: in run 45805544687 the devbox pull finished at guest uptime 559s, so the
# `sudo stat` that followed asked for a password and the probe waited out its
# whole budget. Every later stage also starts a fresh privileged command after
# work of unknown length, so refresh the ticket for as long as the test runs.
probe 'ULTUS_SUDO_KEEP:ok' 60 'nohup bash -c "while :; do if sudo -n -v; then date +%s >> /tmp/sudo-keep.log; else date +%s >> /tmp/sudo-keep.fail; fi; sleep 60; done" </dev/null >/dev/null 2>&1 & printf "ULTUS_SUDO_KEEP:%s\n" ok'
# Prove the refresh rather than trust it: every successful check re-arms the
# ticket, so two refreshes already show the loop is alive and privileged. A loop
# that never ran leaves no log, and the marker says stale instead of passing.
probe 'ULTUS_SUDO_KEEPED:ok' 130 'sleep 125; n=0; if [[ -f /tmp/sudo-keep.log ]]; then n=$(wc -l < /tmp/sudo-keep.log); fi; printf "%s\n" "$n" > /tmp/sudo-keep.start; if ((n >= 2)); then printf "ULTUS_SUDO_KEEPED:%s\n" ok; else printf "ULTUS_SUDO_KEEPED:%s n=%s\n" stale "$n"; fi'

# The probes run as `agents`, and sudo keeps the caller's directory. The login
# lands in the test account's 0700 home, so `agents` cannot enter it and every
# probe dies before podman starts. Move to a directory both users can traverse.
probe 'ULTUS_CWD:ok' 60 'cd /var/tmp && printf "ULTUS_CWD:%s\n" ok'

# The workspace marker comes from a probe on the guest, not from a process
# check: a unit that is active while it serves nothing still fails here.
probe 'ULTUS_MOUNT:(ok|missing)' 60 'mountpoint -q /var/srv && printf "ULTUS_MOUNT:%s\n" ok || printf "ULTUS_MOUNT:%s\n" missing'
# /srv is the path the install page and every app use; it reaches the data disk
# through the base image's symlink. The guest decides and prints the four values
# beside the verdict, so a failure names which half diverged, and nothing here
# parses the console log. stat needs -L: without it, /srv's device is the
# symlink's own, which is the OS disk and would fail every time.
probe 'ULTUS_SRV:(ok|diverged)' 60 'link=$(readlink -f /srv); srv_dev=$(stat -L -c %d /srv); var_dev=$(stat -c %d /var/srv); root_dev=$(stat -c %d /); if [[ $link == /var/srv && $srv_dev == "$var_dev" && $srv_dev != "$root_dev" ]]; then state=ok; else state=diverged; fi; printf "ULTUS_SRV:%s link=%s srv_dev=%s var_dev=%s root_dev=%s\n" "$state" "$link" "$srv_dev" "$var_dev" "$root_dev"'
probe 'ULTUS_LINGER:(yes|no)' 60 'printf "ULTUS_LINGER:%s\n" "$(loginctl show-user agents -p Linger --value)"'
# The image entrypoint is the workload itself, so a probe that wants a shell has
# to name one. The owner check runs as root because the mounted directory is
# 0700 agents and the test account cannot stat inside it. The image pull happens
# inside this probe, so its budget is the boot budget.
probe 'ULTUS_OWNER:[0-9]+' "$timeout_s" "sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 podman run --rm --userns=keep-id -u 1000 --entrypoint /bin/sh -v /var/srv/opencode/share:/state:z $devbox_image -c 'touch /state/probe' && sudo stat -c 'ULTUS_OWNER:%u' /var/srv/opencode/share/probe"
# The image ships an empty /home, so the canary is the host's own account: that
# path exists only if the container can see the host filesystem.
probe 'ULTUS_CANARY_END:ok' "$timeout_s" "for p in /home/$test_user /root/.ssh /run/podman/podman.sock /dev/kvm; do sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 podman run --rm --userns=keep-id -u 1000 --read-only --entrypoint /bin/sh $devbox_image -c \"test -e \$p\" && printf 'ULTUS_CANARY:%s:readable\n' \"\$p\"; done; printf 'ULTUS_CANARY_END:%s\n' ok"
probe 'ULTUS_LISTEN:(wide|loopback)' 60 'ss -ltnH | awk "{print \$4}" | grep -vE "^(\[?::1\]?|127\.[0-9.]+)(%[^:]+)?:" | grep -q . && printf "ULTUS_LISTEN:%s\n" wide || printf "ULTUS_LISTEN:%s\n" loopback'
probe 'ULTUS_PROBE_END:ok' 60 'printf "ULTUS_PROBE_END:%s\n" ok'

for marker in 'ULTUS_CWD:ok' 'ULTUS_MOUNT:ok' 'ULTUS_SRV:ok' 'ULTUS_LINGER:yes' 'ULTUS_OWNER:1000' 'ULTUS_CANARY_END:ok' 'ULTUS_LISTEN:loopback'; do
  if ! normalize_log <"$log" | grep -cF "$marker" >/dev/null; then
    echo "boot failed: ${marker} was not reported" >&2
    grep -a 'ULTUS_' "$log" >&2 || true
    exit 1
  fi
done
# The console echoes the probe, and that echo carries the printf format. Match a
# concrete path so the echo cannot satisfy this check on its own.
if normalize_log <"$log" | grep -cE 'ULTUS_CANARY:/[^[:space:]]*:readable' >/dev/null; then
  echo "boot failed: a workload container read a host-only path" >&2
  grep -a 'ULTUS_CANARY:' "$log" >&2 || true
  exit 1
fi
if normalize_log <"$log" | grep -cF 'ULTUS_OWNER:0' >/dev/null; then
  echo "boot failed: the container's write landed owned by root" >&2
  exit 1
fi

# Secrets, the backup repository and a canary file the backup must contain. The
# files are written as the test account and installed as root, because sudo -S
# would otherwise consume the piped content as its password.
probe 'ULTUS_SECRETS:ok' 60 "printf '%s\n' 'OPENCODE_PASSWORD=server-secret' 'API_SERVER_KEY=api-key' 'OPENROUTER_API_KEY=provider-key' 'TZ=UTC' > /tmp/secrets.txt && sudo install -m 0600 /tmp/secrets.txt /var/srv/ultus/secrets.env && printf 'ULTUS_SECRETS:%s\n' ok"
probe 'ULTUS_BACKUP_ENV:ok' 60 "printf '%s\n' 'RESTIC_REPOSITORY=/var/srv/ultus/restic-test' 'RESTIC_PASSWORD_FILE=/var/srv/ultus/restic-password' > /tmp/backup.txt && sudo install -m 0600 /tmp/backup.txt /var/srv/ultus/backup.env && printf 'ULTUS_BACKUP_ENV:%s\n' ok"
probe 'ULTUS_RESTIC_PASS:ok' 60 "printf '%s\n' 'restic-test-password' > /tmp/restic-pass.txt && sudo install -m 0600 /tmp/restic-pass.txt /var/srv/ultus/restic-password && printf 'ULTUS_RESTIC_PASS:%s\n' ok"
probe 'ULTUS_CANARY_FILE:ok' 60 "printf '%s\n' 'canary-payload' > /tmp/canary.txt && sudo install -m 0640 -o agents -g agents /tmp/canary.txt /var/srv/repos/canary.txt && printf 'ULTUS_CANARY_FILE:%s\n' ok"
probe 'ULTUS_ENV:ok' "$timeout_s" 'sudo systemctl start ultus-data-prepare.service opencode-env.service hermes-env.service && printf "ULTUS_ENV:%s\n" ok'
# A fresh repository has no config, and restic refuses to back up into one, so
# the operator creates it once before the first window. The test does the same
# so the unit's own path is what gets exercised.
probe 'ULTUS_REPO:ok' 120 'sudo env RESTIC_REPOSITORY=/var/srv/ultus/restic-test RESTIC_PASSWORD_FILE=/var/srv/ultus/restic-password restic init >/dev/null && printf "ULTUS_REPO:%s\n" ok'
probe 'ULTUS_BACKUP:[0-9]+' "$timeout_s" 'sudo systemctl start ultus-backup.service; printf "ULTUS_BACKUP:%s\n" "$?"'
probe 'ULTUS_RESTORE_RUN:ok' "$timeout_s" 'sudo env RESTIC_REPOSITORY=/var/srv/ultus/restic-test RESTIC_PASSWORD_FILE=/var/srv/ultus/restic-password restic restore latest --target /var/srv/restore-check >/dev/null && printf "ULTUS_RESTORE_RUN:%s\n" ok'
probe 'ULTUS_RESTORE:(ok|missing)' 60 'sudo test -f /var/srv/restore-check/var/srv/repos/canary.txt && printf "ULTUS_RESTORE:%s\n" ok || printf "ULTUS_RESTORE:%s\n" missing'
probe 'ULTUS_BACKUP_PROBE_END:ok' 60 'printf "ULTUS_BACKUP_PROBE_END:%s\n" ok'

for marker in 'ULTUS_SECRETS:ok' 'ULTUS_BACKUP_ENV:ok' 'ULTUS_RESTIC_PASS:ok' 'ULTUS_CANARY_FILE:ok' 'ULTUS_ENV:ok' 'ULTUS_REPO:ok' 'ULTUS_BACKUP:0' 'ULTUS_RESTORE_RUN:ok' 'ULTUS_RESTORE:ok'; do
  if ! normalize_log <"$log" | grep -cF "$marker" >/dev/null; then
    echo "boot failed: ${marker} was not reported" >&2
    grep -a 'ULTUS_' "$log" >&2 || true
    exit 1
  fi
done

# The service stack is image-baked. The Quadlet generator builds the two service
# units at boot, so `systemctl cat` proves it parsed them. No Forgejo secrets
# exist here, so forgejo.service is expected to fail its ExecStartPre; the check
# is that the unit exists and the plain units are enabled.
probe 'ULTUS_SERVICES:(ok|missing)' 120 'ok=1; systemctl is-enabled --quiet gitout.timer || ok=0; systemctl is-enabled --quiet ultus-ingress.service || ok=0; systemctl cat forgejo.service >/dev/null 2>&1 || ok=0; systemctl cat gitout.service >/dev/null 2>&1 || ok=0; [[ $ok == 1 ]] && printf "ULTUS_SERVICES:%s\n" ok || printf "ULTUS_SERVICES:%s\n" missing'
if ! normalize_log <"$log" | grep -cF 'ULTUS_SERVICES:ok' >/dev/null; then
  echo "boot failed: the service stack is not installed in the booted image" >&2
  dump_workloads
  exit 1
fi

# The workloads pull their images on the first start. A pull can outlast the
# unit's TimeoutStartSec on TCG, and Restart=on-failure retries it, so start
# without waiting and poll instead.
probe 'ULTUS_ACTIVE_END:ok' "$timeout_s" 'sudo systemctl start --no-block opencode.service hermes.service; for i in $(seq 1 240); do if systemctl is-active --quiet opencode.service && systemctl is-active --quiet hermes.service; then printf "ULTUS_ACTIVE:%s\n" ok; break; fi; sleep 5; done; printf "ULTUS_ACTIVE_END:%s\n" ok'
if ! normalize_log <"$log" | grep -cF 'ULTUS_ACTIVE:ok' >/dev/null; then
  echo "boot failed: a workload did not become active within its budget" >&2
  dump_workloads
  exit 1
fi

# `serve --service` reads its basic-auth password from service.json and ignores
# OPENCODE_PASSWORD, so the unit seeds that file from the secret before the
# container starts. Compare it with the fixture here: a server that generated its
# own password would refuse the operator and Hermes.
probe 'ULTUS_SERVICE_PASSWORD:(ok|mismatch|missing)' 60 'config=/var/srv/opencode/config/service.json; if ! sudo test -r "$config"; then printf "ULTUS_SERVICE_PASSWORD:%s\n" missing; elif [[ $(sudo jq -r .password "$config") == server-secret ]]; then printf "ULTUS_SERVICE_PASSWORD:%s\n" ok; else printf "ULTUS_SERVICE_PASSWORD:%s\n" mismatch; fi'
if ! normalize_log <"$log" | grep -cF 'ULTUS_SERVICE_PASSWORD:ok' >/dev/null; then
  echo "boot failed: the OpenCode server password is not the operator's secret" >&2
  dump_workloads
  exit 1
fi

# QEMU's TCG backend cannot execute every instruction OpenCode's runtime emits:
# run 45780444809's second boot aborted with SIGILL (trap invalid opcode), so the
# API never answered and the read looked like a hang. Hardware executes it, so
# the session assertions stay on KVM and print a marker on TCG that names what
# was skipped. The hardware UAT in #149 closes the gap (#164).
session_skip=0
if [[ $accel != kvm ]]; then
  session_skip=1
fi

# The update window's failure contract is a resumed session: OpenCode persists
# its state under /var/srv, so a client that reconnects after a reboot finds the
# session it left. Create one on the guest's own loopback port, keep its id on
# the data disk, and read it back after the reboot. The password comes from the
# seeded service.json and the basic-auth user is `opencode`. The guest writes the
# id, so this harness never parses the console log for it.
if ((session_skip)); then
  probe 'ULTUS_SESSION:skipped-tcg' 60 'printf "ULTUS_SESSION:%s\n" skipped-tcg'
  echo "skipped: the session API assertion runs on KVM only; TCG SIGILLs opencode (#164)" >&2
else
  probe 'ULTUS_SESSION:(ok|missing)' 180 'pw=$(sudo jq -r .password /var/srv/opencode/config/service.json); for i in $(seq 1 60); do id=$(curl -fsS -u "opencode:$pw" -H "content-type: application/json" -d "{\"title\":\"pre-window\"}" http://127.0.0.1:4096/api/session 2>/dev/null | jq -r ".data.id // empty"); [[ $id == ses_* ]] && break; sleep 2; done; if [[ $id != ses_* ]]; then printf "ULTUS_SESSION:%s\n" missing; else printf "%s\n" "$id" | sudo tee /var/srv/ultus/session-id >/dev/null && printf "ULTUS_SESSION:%s\n" ok; fi'
  if ! normalize_log <"$log" | grep -cF 'ULTUS_SESSION:ok' >/dev/null; then
    echo "boot failed: the OpenCode server created no session" >&2
    dump_workloads
    exit 1
  fi
fi

# The keeper's claim is that no later privileged step meets an expired ticket.
# Check that at the end of the boot, not only at the start: the count grew since
# the first check and no refresh failed, so the loop was still working when the
# last privileged probe ran. Wait for the next tick rather than sample once: a
# boot that ends between two ticks would otherwise red a healthy keeper. A keeper
# that died without failing still cannot pass, because the count stops growing.
probe 'ULTUS_SUDO_TICKET:ok' 200 'start=$(cat /tmp/sudo-keep.start); now=$start; for i in $(seq 1 130); do if [[ -f /tmp/sudo-keep.log ]]; then now=$(wc -l < /tmp/sudo-keep.log); fi; if ((now > start)); then break; fi; sleep 1; done; fails=0; if [[ -f /tmp/sudo-keep.fail ]]; then fails=$(wc -l < /tmp/sudo-keep.fail); fi; if ((fails == 0 && now > start)); then printf "ULTUS_SUDO_TICKET:%s refreshes=%s\n" ok "$now"; else printf "ULTUS_SUDO_TICKET:%s start=%s now=%s fails=%s\n" stale "$start" "$now" "$fails"; fi'

# The reboot stage proves the data disk survives, that the workloads come back
# from their enabled units, and that nothing depended on the test's session.
mark_log
serial_write "printf '%s\n' 'reboot-marker' > /tmp/reboot-marker.txt && sudo install -m 0644 /tmp/reboot-marker.txt /var/srv/ultus/reboot-marker && sudo systemctl reboot"
if ! wait_for_new '^[A-Za-z0-9._-]+ login: ' "$timeout_s"; then
  echo "boot failed: the guest did not come back from the reboot" >&2
  tail -30 "$log" >&2 || true
  exit 1
fi
serial_write "$test_user"
if ! wait_for_new 'Password:' 60; then
  echo "login failed: no password prompt after the reboot" >&2
  exit 1
fi
# The shutting-down guest prints its own shell prompt after the reboot command,
# and that line lands after the mark, so it would satisfy a prompt wait and the
# next command would be typed into a booting console. This login's prompt cannot
# precede its password prompt, so mark here, before the password is sent.
mark_log
serial_write "$test_password"
if ! wait_for_new "${test_user}@" 180; then
  echo "login failed: no shell prompt after the reboot" >&2
  exit 1
fi

prime_sudo
# Same keeper as the first boot: the workload restart can take longer than the
# ticket, and the probes after it still need root.
probe 'ULTUS_SUDO_KEEP:ok' 60 'nohup bash -c "while :; do if sudo -n -v; then date +%s >> /tmp/sudo-keep2.log; else date +%s >> /tmp/sudo-keep2.fail; fi; sleep 60; done" </dev/null >/dev/null 2>&1 & printf "ULTUS_SUDO_KEEP:%s\n" ok'
probe 'ULTUS_REBOOT_MARKER:(ok|missing)' 60 'sudo test -f /var/srv/ultus/reboot-marker && printf "ULTUS_REBOOT_MARKER:%s\n" ok || printf "ULTUS_REBOOT_MARKER:%s\n" missing'
probe 'ULTUS_REBOOT_END:ok' "$timeout_s" 'for i in $(seq 1 120); do if systemctl is-active --quiet opencode.service && systemctl is-active --quiet hermes.service; then printf "ULTUS_REBOOT_ACTIVE:%s\n" ok; break; fi; sleep 5; done; printf "ULTUS_REBOOT_END:%s\n" ok'
# The unit is active before the server inside it answers, so retry rather than
# read one early failure as a lost session. The id and the password come off the
# data disk, so nothing here parses the console log, and the body must carry the
# title the first run set: a 200 for a different session would not do.
if ((session_skip)); then
  session_read_marker='ULTUS_SESSION_READ:skipped-tcg'
  probe "$session_read_marker" 60 'printf "ULTUS_SESSION_READ:%s\n" skipped-tcg'
else
  session_read_marker='ULTUS_SESSION_READ:ok'
  probe 'ULTUS_SESSION_READ:(ok|missing)' 180 'id=$(sudo cat /var/srv/ultus/session-id); if [[ $id != ses_* ]]; then printf "ULTUS_SESSION_READ:%s\n" missing; else pw=$(sudo jq -r .password /var/srv/opencode/config/service.json); for i in $(seq 1 60); do code=$(curl -s -o /tmp/session.json -w "%{http_code}" -u "opencode:$pw" "http://127.0.0.1:4096/api/session/$id"); [[ $code == 200 ]] && break; sleep 2; done; [[ $code == 200 ]] && grep -q pre-window /tmp/session.json && printf "ULTUS_SESSION_READ:%s\n" ok || printf "ULTUS_SESSION_READ:%s\n" missing; fi'
fi
for marker in 'ULTUS_REBOOT_MARKER:ok' 'ULTUS_REBOOT_ACTIVE:ok' "$session_read_marker"; do
  if ! normalize_log <"$log" | grep -cF "$marker" >/dev/null; then
    echo "boot failed after the reboot: ${marker} was not reported" >&2
    grep -a 'ULTUS_' "$log" >&2 || true
    dump_workloads
    exit 1
  fi
done

# This boot gets its own keeper and its own logs, so the same claim is checked
# here: at least two refreshes and not one failure. The replayed stages can
# finish inside one interval, so wait for the second tick instead of sampling
# immediately, which run 45936899256 did and read an empty log.
probe 'ULTUS_SUDO_TICKET:ok' 200 'now=0; for i in $(seq 1 130); do if [[ -f /tmp/sudo-keep2.log ]]; then now=$(wc -l < /tmp/sudo-keep2.log); fi; if ((now >= 2)); then break; fi; sleep 1; done; fails=0; if [[ -f /tmp/sudo-keep2.fail ]]; then fails=$(wc -l < /tmp/sudo-keep2.fail); fi; if ((fails == 0 && now >= 2)); then printf "ULTUS_SUDO_TICKET:%s refreshes=%s\n" ok "$now"; else printf "ULTUS_SUDO_TICKET:%s now=%s fails=%s\n" stale "$now" "$fails"; fi'

# Stage two: the same disk with no data drive. /var/srv is then a plain
# directory on the OS disk, and the whole point of the mount gate is that no
# workload starts and nothing is written there.
first_log=$log
stop_vm

nodisk_log=$run_dir/server-boot-nodisk.log
log=$nodisk_log
qemu_extra_drives=()
QEMU_NO_REBOOT=1
vm_start

if ! serial_login; then
  tail -20 "$log" >&2 || true
  exit 1
fi
prime_sudo
# Same working-directory reason as the first stage: the container query runs as
# `agents` and cannot start from the test account's 0700 home.
# The premise first: /var/srv is not a mountpoint at all here, so a unit that
# stayed down did so for the right reason.
probe 'ULTUS_NODISK_MOUNT:(absent|present)' 60 'mountpoint -q /var/srv && printf "ULTUS_NODISK_MOUNT:%s\n" present || printf "ULTUS_NODISK_MOUNT:%s\n" absent'
# An inactive unit could also be a unit that crashed. RequiresMountsFor= adds an
# implicit mount condition, and systemd reports ConditionResult=no when it
# refused the start because the mount was missing. That is the gate, not the
# absence of a crash.
probe 'ULTUS_NODISK_CONDITION:(yes|no)' 60 'test "$(systemctl show opencode.service -p ConditionResult --value)" = no && test "$(systemctl show hermes.service -p ConditionResult --value)" = no && printf "ULTUS_NODISK_CONDITION:%s\n" no || printf "ULTUS_NODISK_CONDITION:%s\n" yes'
# The mount unit itself carries the refusal. With no device under the label it
# names, systemd times the device unit out and skips the mount job, so the unit
# is inactive, never failed. Read the condition rather than the state name: a
# unit that crashed reports Result=failed, a unit that refused reports
# ConditionResult=no. The no-disk boot measured this state.
probe 'ULTUS_NODISK_UNIT:(refused|started)' 60 'state=$(systemctl show var-srv.mount -p ActiveState --value); cond=$(systemctl show var-srv.mount -p ConditionResult --value); if [[ $state != active && $cond == no ]]; then printf "ULTUS_NODISK_UNIT:%s state=%s condition=%s\n" refused "$state" "$cond"; else printf "ULTUS_NODISK_UNIT:%s state=%s condition=%s\n" started "$state" "$cond"; fi'
probe 'ULTUS_NODISK_OPENCODE:(active|inactive)' 60 'cd /var/tmp || exit 1; systemctl is-active --quiet opencode.service && printf "ULTUS_NODISK_OPENCODE:%s\n" active || printf "ULTUS_NODISK_OPENCODE:%s\n" inactive'
probe 'ULTUS_NODISK_HERMES:(active|inactive)' 60 'systemctl is-active --quiet hermes.service && printf "ULTUS_NODISK_HERMES:%s\n" active || printf "ULTUS_NODISK_HERMES:%s\n" inactive'
probe 'ULTUS_NODISK_CONTAINER:(present|absent)' "$timeout_s" 'containers=$(sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 podman ps -a --format "{{.Names}}" 2>/dev/null || true); case "$containers" in *opencode*|*hermes*) printf "ULTUS_NODISK_CONTAINER:%s\n" present ;; *) printf "ULTUS_NODISK_CONTAINER:%s\n" absent ;; esac'
probe 'ULTUS_NODISK_TREE:(present|absent)' 60 'test -e /var/srv/ultus && printf "ULTUS_NODISK_TREE:%s\n" present || printf "ULTUS_NODISK_TREE:%s\n" absent'
probe 'ULTUS_NODISK_END:ok' 60 'printf "ULTUS_NODISK_END:%s\n" ok'

for marker in 'ULTUS_NODISK_MOUNT:absent' 'ULTUS_NODISK_CONDITION:no' 'ULTUS_NODISK_UNIT:refused' 'ULTUS_NODISK_OPENCODE:inactive' 'ULTUS_NODISK_HERMES:inactive' 'ULTUS_NODISK_CONTAINER:absent' 'ULTUS_NODISK_TREE:absent'; do
  if ! normalize_log <"$log" | grep -cF "$marker" >/dev/null; then
    echo "boot failed without a data disk: ${marker} was not reported" >&2
    grep -a 'ULTUS_' "$log" >&2 || true
    exit 1
  fi
done

# Stage three: a data drive that is attached but does not carry the ultus-data
# label. That is what an operator gets by formatting a partition without the
# label, and var-srv.mount names the label, so the drive must be ignored rather
# than mounted. A build that mounted any ext4 disk would pass stage two and red
# here.
stop_vm

log=$run_dir/server-boot-unlabelled.log
qemu_extra_drives=(-drive "file=$unlabelled_disk,if=virtio,format=raw")
QEMU_NO_REBOOT=1
vm_start

if ! serial_login; then
  tail -20 "$log" >&2 || true
  exit 1
fi
prime_sudo
# The premise first, so this stage cannot pass by quietly having no second
# drive: the guest sees the wrong label, udev publishes it under by-label, and
# no ultus-data label exists.
probe 'ULTUS_NOLABEL_PREMISE:(seen|absent)' 60 'lsblk -nlo PATH,LABEL | grep -qw ultus-data-wrong && printf "ULTUS_NOLABEL_PREMISE:%s\n" seen || printf "ULTUS_NOLABEL_PREMISE:%s\n" absent'
probe 'ULTUS_NOLABEL_WRONG:(present|absent)' 60 'test -e /dev/disk/by-label/ultus-data-wrong && printf "ULTUS_NOLABEL_WRONG:%s\n" present || printf "ULTUS_NOLABEL_WRONG:%s\n" absent'
# The refusal is attributable only if the unit wanted the label the guest lacks:
# name both sides, then read the unit's own verdict.
probe 'ULTUS_NOLABEL_WHAT:(matches|other)' 60 'test "$(systemctl show var-srv.mount -p What --value)" = /dev/disk/by-label/ultus-data && printf "ULTUS_NOLABEL_WHAT:%s\n" matches || printf "ULTUS_NOLABEL_WHAT:%s\n" other'
probe 'ULTUS_NOLABEL_LABEL:(none|present)' 60 'test ! -e /dev/disk/by-label/ultus-data && printf "ULTUS_NOLABEL_LABEL:%s\n" none || printf "ULTUS_NOLABEL_LABEL:%s\n" present'
probe 'ULTUS_NOLABEL_UNIT:(refused|started)' 60 'state=$(systemctl show var-srv.mount -p ActiveState --value); cond=$(systemctl show var-srv.mount -p ConditionResult --value); if [[ $state != active && $cond == no ]]; then printf "ULTUS_NOLABEL_UNIT:%s state=%s condition=%s\n" refused "$state" "$cond"; else printf "ULTUS_NOLABEL_UNIT:%s state=%s condition=%s\n" started "$state" "$cond"; fi'
probe 'ULTUS_NOLABEL_MOUNT:(absent|present)' 60 'mountpoint -q /var/srv && printf "ULTUS_NOLABEL_MOUNT:%s\n" present || printf "ULTUS_NOLABEL_MOUNT:%s\n" absent'
probe 'ULTUS_NOLABEL_CONDITION:(yes|no)' 60 'test "$(systemctl show opencode.service -p ConditionResult --value)" = no && test "$(systemctl show hermes.service -p ConditionResult --value)" = no && printf "ULTUS_NOLABEL_CONDITION:%s\n" no || printf "ULTUS_NOLABEL_CONDITION:%s\n" yes'
probe 'ULTUS_NOLABEL_OPENCODE:(active|inactive)' 60 'cd /var/tmp || exit 1; systemctl is-active --quiet opencode.service && printf "ULTUS_NOLABEL_OPENCODE:%s\n" active || printf "ULTUS_NOLABEL_OPENCODE:%s\n" inactive'
probe 'ULTUS_NOLABEL_HERMES:(active|inactive)' 60 'systemctl is-active --quiet hermes.service && printf "ULTUS_NOLABEL_HERMES:%s\n" active || printf "ULTUS_NOLABEL_HERMES:%s\n" inactive'
probe 'ULTUS_NOLABEL_CONTAINER:(present|absent)' "$timeout_s" 'containers=$(sudo -u agents env HOME=/var/lib/agents XDG_RUNTIME_DIR=/run/user/1000 podman ps -a --format "{{.Names}}" 2>/dev/null || true); case "$containers" in *opencode*|*hermes*) printf "ULTUS_NOLABEL_CONTAINER:%s\n" present ;; *) printf "ULTUS_NOLABEL_CONTAINER:%s\n" absent ;; esac'
probe 'ULTUS_NOLABEL_TREE:(present|absent)' 60 'test -e /var/srv/ultus && printf "ULTUS_NOLABEL_TREE:%s\n" present || printf "ULTUS_NOLABEL_TREE:%s\n" absent'
probe 'ULTUS_NOLABEL_END:ok' 60 'printf "ULTUS_NOLABEL_END:%s\n" ok'

for marker in 'ULTUS_NOLABEL_PREMISE:seen' 'ULTUS_NOLABEL_WRONG:present' 'ULTUS_NOLABEL_WHAT:matches' 'ULTUS_NOLABEL_LABEL:none' 'ULTUS_NOLABEL_UNIT:refused' 'ULTUS_NOLABEL_MOUNT:absent' 'ULTUS_NOLABEL_CONDITION:no' 'ULTUS_NOLABEL_OPENCODE:inactive' 'ULTUS_NOLABEL_HERMES:inactive' 'ULTUS_NOLABEL_CONTAINER:absent' 'ULTUS_NOLABEL_TREE:absent'; do
  if ! normalize_log <"$log" | grep -cF "$marker" >/dev/null; then
    echo "boot failed with an unlabelled data disk: ${marker} was not reported" >&2
    grep -a 'ULTUS_' "$log" >&2 || true
    exit 1
  fi
done

session_stage='session resume'
if ((session_skip)); then
  session_stage='session resume skipped on TCG'
fi
echo "server boot ok: mount, /srv, rootless write, canaries, backup restore, ${session_stage}, reboot, the no-disk path and the unlabelled-disk path"
echo "log: $first_log"
echo "log: $nodisk_log"
echo "log: $log"
