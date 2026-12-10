#!/usr/bin/env bash
# Prove the host-side digest update path against stub commands, with no host
# service manager and no registry.
#
# Every case runs the shipped script inside the pinned base image, with
# `podman`, `runuser`, `systemctl`, `curl` and `sleep` shadowed by stubs on
# PATH. That is the only seam: production code has no test switch.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
script=$repo_root/modules/server/usr/libexec/ultus/ultus-workload-update

runtime=${CONTAINER_RUNTIME:-}
if [[ -z $runtime ]]; then
  for candidate in podman docker; do
    if command -v "$candidate" >/dev/null 2>&1; then
      runtime=$candidate
      break
    fi
  done
fi
[[ -n $runtime ]] || { echo "need podman or docker" >&2; exit 2; }

# The same floating base the image builds on.
if [[ -z ${TEST_IMAGE:-} ]]; then
  base_count=$(grep -cE '^FROM registry\.fedoraproject\.org/fedora-bootc:latest$' "$repo_root/Containerfile")
  if ((base_count != 1)); then
    echo "FAIL expected exactly one floating base line in Containerfile, found ${base_count}" >&2
    exit 1
  fi
  TEST_IMAGE=$(grep -E '^FROM registry\.fedoraproject\.org/fedora-bootc:latest$' "$repo_root/Containerfile" | sed 's/^FROM //')
fi
image=$TEST_IMAGE

fail() {
  echo "FAIL $*" >&2
  exit 1
}

open_ref=ghcr.io/ultus-net/devbox@sha256:8649976df3ebbd38f8b6b323b2a8522cb7de6021e969f836ed57c0cf4ab5e81a
hermes_ref=docker.io/nousresearch/hermes-agent@sha256:41468459379a943cf0a25a55589e230d244bd9f95b83cff5eca789470c892fac
old_ref=ghcr.io/ultus-net/devbox@sha256:0000000000000000000000000000000000000000000000000000000000000000

stubs=$(mktemp -d)
trap 'rm -rf "$stubs"' EXIT

cat >"$stubs/podman" <<'STUB'
#!/bin/sh
printf 'podman %s\n' "$*" >>"${STUB_LOG:?}"
case $1 in
  pull) exit "${STUB_PULL_RC:-0}" ;;
  image)
    if [ -n "${STUB_INSPECT_DIGEST:-}" ]; then
      printf '%s\n' "$STUB_INSPECT_DIGEST"
    else
      last=
      for arg in "$@"; do last=$arg; done
      printf '%s\n' "${last##*@}"
    fi
    exit "${STUB_INSPECT_RC:-0}" ;;
esac
exit 0
STUB

cat >"$stubs/runuser" <<'STUB'
#!/bin/sh
printf 'runuser %s\n' "$*" >>"${STUB_LOG:?}"
shift 2                # -u agents
[ "$1" = -- ] && shift # the command separator
exec "$@"
STUB

cat >"$stubs/systemctl" <<'STUB'
#!/bin/sh
printf 'systemctl %s\n' "$*" >>"${STUB_LOG:?}"
exit "${STUB_RESTART_RC:-0}"
STUB

cat >"$stubs/curl" <<'STUB'
#!/bin/sh
printf 'curl %s\n' "$*" >>"${STUB_LOG:?}"
printf '%s' "${STUB_HTTP_CODE:-401}"
exit "${STUB_CURL_RC:-0}"
STUB

cat >"$stubs/sleep" <<'STUB'
#!/bin/sh
printf 'sleep %s\n' "$*" >>"${STUB_LOG:?}"
exit 0
STUB

chmod 0755 "$stubs"/*

run_case() {
  local setup=$1 args=$2
  shift 2
  local body
  body=$(
    cat <<CASE
set -u
install -d -m 0700 /var/srv/ultus
$setup
rc=0
/ultus-workload-update $args || rc=\$?
printf 'rc=%s\n' "\$rc"
printf '%s\n' '--log--'
cat /tmp/stub.log 2>/dev/null || true
printf '%s\n' '--env--'
if [ -f /var/srv/ultus/workloads.env ]; then
  stat -c '%a %U' /var/srv/ultus/workloads.env
  cat /var/srv/ultus/workloads.env
else
  printf '%s\n' absent
fi
CASE
  )
  "$runtime" run --rm \
    --mount "type=bind,src=${script},dst=/ultus-workload-update,ro" \
    --mount "type=bind,src=${stubs},dst=/stubs,ro" \
    --tmpfs /var/srv \
    --env PATH=/stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    --env STUB_LOG=/tmp/stub.log \
    "$@" \
    --entrypoint bash "$image" -c "$body" 2>&1
}

write_record() {
  printf '%s; chmod 600 /var/srv/ultus/workloads.digest' "$1"
}

write_env() {
  printf '%s; chmod 600 /var/srv/ultus/workloads.env' "$1"
}

# A missing record must stop before anything is pulled.
out=$(run_case "" opencode)
grep -qx 'rc=1' <<<"$out" || fail "a missing record did not fail: $out"
grep -qF 'is missing' <<<"$out" || fail "a missing record failed without naming it: $out"
if grep -q 'podman pull' <<<"$out"; then fail "a missing record still reached the pull: $out"; fi
grep -qx 'absent' <<<"$out" || fail "a missing record still wrote the override: $out"
echo "ok   a missing digest record fails closed"

# A tag is not a pin, so it is refused with the same silence.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ghcr.io/ultus-net/devbox:latest' > /var/srv/ultus/workloads.digest")" opencode)
grep -qx 'rc=1' <<<"$out" || fail "a tag in the record did not fail: $out"
grep -qF 'a tag can move under the unit' <<<"$out" || fail "a tag failed without saying why: $out"
if grep -q 'podman pull' <<<"$out"; then fail "a tag in the record still reached the pull: $out"; fi
echo "ok   a tag in the record fails closed"

# The record holds the desired state for every workload, so a loose mode is a
# file any local user could rewrite.
out=$(run_case "printf '%s\n' 'opencode ${open_ref}' > /var/srv/ultus/workloads.digest; chmod 0644 /var/srv/ultus/workloads.digest" opencode)
grep -qx 'rc=1' <<<"$out" || fail "a world-readable record did not fail: $out"
grep -qF 'must be mode 0600 owned by root' <<<"$out" || fail "a loose record failed without naming the mode: $out"
if grep -q 'podman pull' <<<"$out"; then fail "a loose record still reached the pull: $out"; fi
echo "ok   a record that is not 0600 root fails closed"

# A pull the registry refuses leaves the running image alone.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ${open_ref}' > /var/srv/ultus/workloads.digest")" opencode --env STUB_PULL_RC=125)
grep -qx 'rc=1' <<<"$out" || fail "a failed pull did not fail: $out"
grep -qF 'did not pull' <<<"$out" || fail "a failed pull failed without naming it: $out"
if grep -q 'systemctl restart' <<<"$out"; then fail "a failed pull still restarted the unit: $out"; fi
grep -qx 'absent' <<<"$out" || fail "a failed pull still wrote the override: $out"
echo "ok   a failed pull leaves the workload on its image"

# A registry that serves a different manifest than the record names is the same
# failure, caught before the override moves.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ${open_ref}' > /var/srv/ultus/workloads.digest")" opencode \
  --env "STUB_INSPECT_DIGEST=${old_ref##*@}")
grep -qx 'rc=1' <<<"$out" || fail "a manifest mismatch did not fail: $out"
grep -qF 'nothing was changed' <<<"$out" || fail "a manifest mismatch failed without saying nothing changed: $out"
if grep -q 'systemctl restart' <<<"$out"; then fail "a manifest mismatch still restarted the unit: $out"; fi
grep -qx 'absent' <<<"$out" || fail "a manifest mismatch still wrote the override: $out"
echo "ok   a manifest that disagrees with the record fails closed"

# The happy path: pull as agents, verify, replace the override, restart, probe.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ${open_ref}' > /var/srv/ultus/workloads.digest")" opencode)
grep -qx 'rc=0' <<<"$out" || fail "a valid move did not succeed: $out"
grep -qF "podman pull --quiet ${open_ref}" <<<"$out" || fail "the move did not pull the recorded digest: $out"
grep -qF 'runuser -u agents' <<<"$out" || fail "the pull did not run as agents: $out"
grep -qF 'systemctl restart opencode.service' <<<"$out" || fail "the move did not restart the unit: $out"
grep -qx '600 root' <<<"$out" || fail "the override is not 0600 root: $out"
grep -qx "OPENCODE_IMAGE=${open_ref}" <<<"$out" || fail "the override does not name the new digest: $out"
pull_line=$(grep -n 'podman pull' <<<"$out" | head -1 | cut -d: -f1)
restart_line=$(grep -n 'systemctl restart' <<<"$out" | head -1 | cut -d: -f1)
((pull_line < restart_line)) || fail "the unit restarted before the image was pulled: $out"
echo "ok   a valid record moves the workload, in pull-then-restart order"

# Re-running the same record is a no-op, not a needless restart of a working
# server.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ${open_ref}' > /var/srv/ultus/workloads.digest"); $(write_env "printf '%s\n' 'OPENCODE_IMAGE=${open_ref}' > /var/srv/ultus/workloads.env")" opencode)
grep -qx 'rc=0' <<<"$out" || fail "an unchanged record did not succeed: $out"
grep -qF 'already runs' <<<"$out" || fail "an unchanged record was not reported as unchanged: $out"
if grep -q 'podman pull' <<<"$out"; then fail "an unchanged record pulled anyway: $out"; fi
if grep -q 'systemctl restart' <<<"$out"; then fail "an unchanged record restarted a working unit: $out"; fi
echo "ok   an unchanged record is a no-op"

# An image that starts but never answers is rolled back to the previous
# reference, so a bad digest cannot leave the workload down.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ${open_ref}' > /var/srv/ultus/workloads.digest"); $(write_env "printf '%s\n' 'OPENCODE_IMAGE=${old_ref}' > /var/srv/ultus/workloads.env")" opencode \
  --env "STUB_INSPECT_DIGEST=${open_ref##*@}" --env STUB_HTTP_CODE=500)
grep -qx 'rc=1' <<<"$out" || fail "an unhealthy start did not fail: $out"
grep -qF 'did not answer' <<<"$out" || fail "an unhealthy start failed without naming it: $out"
grep -qx "OPENCODE_IMAGE=${old_ref}" <<<"$out" || fail "the override was not restored to the previous digest: $out"
# Count only the stub's own log lines, which are unprefixed, so the assertion
# does not depend on whether the script's shell trace is on.
restarts=$(grep -c '^systemctl restart opencode.service$' <<<"$out" || true)
((restarts == 2)) || fail "the unit was not restarted on the restored image: $out"
echo "ok   an unhealthy start restores the previous digest and restarts on it"

# Both workloads move in one run, and each keeps its own key.
out=$(run_case "$(write_record "printf '%s\n' 'opencode ${open_ref}' 'hermes ${hermes_ref}' > /var/srv/ultus/workloads.digest")" "")
grep -qx 'rc=0' <<<"$out" || fail "a two-workload move did not succeed: $out"
grep -qF "podman pull --quiet ${open_ref}" <<<"$out" || fail "the run skipped the OpenCode pull: $out"
grep -qF "podman pull --quiet ${hermes_ref}" <<<"$out" || fail "the run skipped the Hermes pull: $out"
grep -qx "OPENCODE_IMAGE=${open_ref}" <<<"$out" || fail "the run lost the OpenCode key: $out"
grep -qx "HERMES_IMAGE=${hermes_ref}" <<<"$out" || fail "the run lost the Hermes key: $out"
echo "ok   one run moves both workloads and keeps both keys"
