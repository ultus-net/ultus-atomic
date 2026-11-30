#!/usr/bin/env bash
# Prove the OpenCode workload image builds into something the server can run.
#
# The image is a workload, not the OS: nothing else in the gate starts it, and
# a Containerfile that builds but cannot serve would only surface on hardware.
# This starts the same command `opencode.service` runs and probes the API the
# shipped healthcheck probes.
set -euo pipefail

image=${1:?usage: workload-image-smoke.sh <image>}
runtime=${CONTAINER_RUNTIME:-podman}

fail() {
  echo "FAIL $*" >&2
  exit 1
}

# The image entrypoint is `opencode`, so the uid probe needs its own entrypoint.
uid=$("$runtime" run --rm --entrypoint /usr/bin/id "$image" -u)
[[ $uid == 1000 ]] || fail "the image runs as uid ${uid}, but the unit uses --userns=keep-id with uid 1000"

version=$("$runtime" run --rm "$image" --version)
[[ -n $version ]] || fail "opencode --version printed nothing"
echo "ok   image runs as uid 1000 and reports ${version}"

name="workload-smoke-$$"
port=14096
"$runtime" run -d --rm --name "$name" -p "127.0.0.1:${port}:4096" "$image" \
  serve --hostname 0.0.0.0 --port 4096 >/dev/null
cleanup() { "$runtime" rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT

code=
for _ in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${port}/api/info" || true)
  case "$code" in
    401|200) break ;;
  esac
  sleep 1
done
case "$code" in
  401|200) echo "ok   the server answered /api/info with ${code}" ;;
  *) fail "the server answered ${code:-nothing} on /api/info; the workload cannot serve" ;;
esac

"$runtime" exec "$name" devbox-health \
  || fail "the shipped healthcheck disagrees with the running server"
echo "ok   the shipped healthcheck passes against the running server"
