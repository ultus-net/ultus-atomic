#!/usr/bin/env bash
# Boot the candidate qcow2 under QEMU, wait for the greeter, then log in.
#
# Needs qemu-system-x86_64 and edk2-ovmf. The test disk appends
# console=ttyS0,115200 through tests/vm/make-disk.sh's kernel customisation, and
# this script keeps that console bidirectional: it captures the log and types
# into it.
#
# virtio-gpu exposes a DRM render node, so the greeter session starts even
# without host GL. That does not prove it painted. Set VIRTIO_GL=1 on a host
# with a GPU to render with GL; the script then also asserts the node. Pixel
# correctness is the graphical dogfood's job, not this script's.
#
# The login stage needs an account. make-disk.sh creates one, and the same
# TEST_USER and TEST_PASSWORD must be exported to this script. Set BOOT_LOGIN=0
# for a disk built with NO_TEST_USER=1.
#
# The login stage drives two logins. It logs in on the serial console, reads the
# greeter account's journal to wait for the graphical greeter's first frame, then
# types the account's password into it over QEMU's monitor, so the Wayland
# session under test is the one greetd started (the greeter preselects the sole
# cached account and focuses its password field). It then asserts the compositor
# and the shell from the account's own user manager.
#
#   tests/vm/boot-smoke.sh [disk.qcow2] [boot.log]

set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=tests/vm/lib/qemu.sh
source "$repo_root/tests/vm/lib/qemu.sh"
disk=${1:-$repo_root/output/qcow2/disk.qcow2}
log=${2:-$repo_root/.vm/boot.log}
timeout_s=${BOOT_TIMEOUT:-300}
grace_s=${BOOT_GRACE:-60}
settle_s=${BOOT_SETTLE:-15}
test_user=${TEST_USER:-ultus}
test_password=${TEST_PASSWORD:-ultus-test}
login=${BOOT_LOGIN:-1}
run_dir=$(dirname -- "$log")
mkdir -p "$run_dir"

# The dotfiles proof fetches the exact commit the stage will run and serves it
# to the guest over QEMU's host loopback. The repository is private, so the
# fetch uses this host's authenticated gh and the guest receives only the
# tarball. Prepare before the boot so a missing tool or access fails fast.
dotfiles_ref=${DOTFILES_REF:-main}
proof_port=${DOTFILES_HTTP_PORT:-8765}
dotfiles_serve=$run_dir/dotfiles-http
dotfiles_sha=
dotfiles_tar=
if [[ ${DOTFILES_PROOF:-0} == 1 ]]; then
  if [[ $login != 1 ]]; then
    echo "DOTFILES_PROOF needs BOOT_LOGIN=1, because the stage runs as the test account" >&2
    exit 2
  fi
  for proof_tool in gh python3 curl; do
    if ! command -v "$proof_tool" >/dev/null 2>&1; then
      echo "DOTFILES_PROOF needs ${proof_tool} on PATH" >&2
      exit 2
    fi
  done
  if ! dotfiles_sha=$(gh api "repos/ultus-net/dotfiles/commits/${dotfiles_ref}" --jq .sha); then
    echo "DOTFILES_PROOF needs an authenticated gh with read access to ultus-net/dotfiles" >&2
    exit 2
  fi
  mkdir -p "$dotfiles_serve"
  dotfiles_tar=$dotfiles_serve/dotfiles.tar.gz
  gh api "repos/ultus-net/dotfiles/tarball/${dotfiles_sha}" >"$dotfiles_tar"
  if [[ ! -s $dotfiles_tar ]]; then
    echo "DOTFILES_PROOF could not fetch the dotfiles tarball at ${dotfiles_sha}" >&2
    exit 2
  fi
fi

vm_start

# Send one shell command and wait for a completion marker before the next line.
# A hosted TCG guest can lag behind the serial console, and matching the prompt
# races the prompt that precedes the command: run 50696223773 queued the next
# line while the previous command still ran and lost leading bytes. Print the
# marker through a split format so the echoed command line cannot match it.
serial_cmd() {
  local before deadline
  before=$(stat -c %s "$log" 2>/dev/null || echo 0)
  serial_write "$1"
  serial_write "printf '%s%s\n' DUX_SERIAL_ DONE"
  deadline=$((SECONDS + ${2:-60}))
  while ((SECONDS < deadline)); do
    if tail -c "+$((before + 1))" "$log" 2>/dev/null | grep -aFq 'DUX_SERIAL_DONE'; then
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    sleep 1
  done
  echo "warning: no command completion after ${2:-60}s for: $1" >&2
  return 0
}

# Poll a serial probe until it prints marker:ok. Under TCG the user units start
# after logind creates the seat session, and llvmpipe can delay the shell's
# first frame, so one probe taken at session creation races the units.
probe_until_ok() {
  local marker=$1 command=$2 deadline=$3
  while ((SECONDS < deadline)); do
    serial_cmd "$command" 60 || return 1
    if wait_for "${marker}:ok" 5; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# A hosted TCG boot can stop printing to the serial console while the system
# keeps working. The log line is the fast signal; the live session is the
# primary signal and logind reports it after login. These probes run once a
# shell exists; make-disk puts the test account in systemd-journal so the
# journal commands answer.
dump_greeter_diagnostics() {
  echo "collecting greeter diagnostics on the serial console" >&2
  serial_write 'echo DUX_DIAG_BEGIN'
  serial_cmd "ps -eo user,pid,ppid,stat,wchan:20,comm | grep -E 'greetd|noctalia|umbriel|niri' | head -20"
  serial_cmd 'systemctl --no-pager status greetd | head -15'
  serial_cmd 'journalctl -b -u greetd --no-pager 2>&1 | tail -20'
  serial_cmd 'journalctl -b -u systemd-logind --no-pager 2>&1 | tail -20'
  serial_cmd 'loginctl list-sessions --no-legend'
  serial_cmd "loginctl show-user ${test_user} -p Linger -p State -p Sessions"
  serial_cmd 'ps -eo pid,ppid,user,sid,tty,comm --forest | head -25'
  serial_cmd 'ls -l /dev/dri'
  serial_cmd 'systemctl --failed --no-pager'
  serial_write 'printf "DUX_DIAG_END:%s\n" ok'
  wait_for 'DUX_DIAG_END:ok' 60 || echo "diagnostics did not finish in 60s" >&2
  # The reader writes console output to the log asynchronously, and the failure
  # path exits and kills QEMU. Let the last bytes reach the file first.
  sleep 2
}

# The console session line is the fast signal. A hosted TCG boot can stop
# printing while the session is live, so with BOOT_LOGIN=1 a missing line is a
# warning and the logind probe after login decides. Without login there is no
# probe, so the line is required.
if ! wait_for 'Started .*greetd\.service' "$grace_s"; then
  echo "boot failed: greetd did not start in ${grace_s}s" >&2
  exit 1
fi

greeter_logged=0
greeter_wait=$timeout_s
if [[ $login == 1 ]]; then
  greeter_wait=${BOOT_GREETER_GRACE:-60}
fi
if wait_for 'Session c[0-9]+ of User greetd' "$greeter_wait"; then
  greeter_logged=1
elif [[ $login != 1 ]]; then
  echo "boot failed: no greeter session started" >&2
  exit 1
else
  echo "warning: the greeter session line did not reach the console; checking logind after login" >&2
fi

target_seen=0
if wait_for 'Reached target .*graphical\.target' 60; then
  target_seen=1
elif [[ $greeter_logged == 1 ]]; then
  echo "warning: graphical.target not reported; the greeter session is live" >&2
else
  echo "warning: graphical.target not reported; the greeter session is checked after login" >&2
fi

sleep "$settle_s"
if ! kill -0 "$pid" 2>/dev/null; then
  echo "boot failed: qemu exited during the ${settle_s}s settle period" >&2
  tail -40 "$log" >&2 || true
  exit 1
fi
if [[ $greeter_logged == 1 ]] && grep -qE 'Stopped .*session-c[0-9]+\.scope' "$log"; then
  echo "boot failed: the greeter session stopped within ${settle_s}s" >&2
  tail -40 "$log" >&2 || true
  exit 1
fi

if [[ $login == 1 ]]; then
  if ! serial_login; then
    tail -20 "$log" >&2 || true
    exit 1
  fi

  # Under TCG, llvmpipe's first frame can take minutes: the greeter's window
  # does not exist until "greeter initialized" reaches the journal, and keys
  # sent before then are dropped. Run 50681725947 had a healthy greeter process
  # but typed into an empty seat and never saw a session. The console shell
  # reads the greeter's unit logs because make-disk adds the test account to
  # systemd-journal. Wait for the readiness line before typing credentials.
  greeter_ready_wait=${BOOT_GREETER_READY_WAIT:-600}
  ready_probe='printf "DUX_GREETER_READY:%s\n" "$(journalctl -b _UID=$(id -u greetd) --no-pager 2>/dev/null | grep -q "greeter initialized" && echo ok || echo wait)"'
  ready_ok=0
  ready_deadline=$((SECONDS + greeter_ready_wait))
  while ((SECONDS < ready_deadline)); do
    serial_write "$ready_probe"
    if wait_for 'DUX_GREETER_READY:ok' 10; then
      ready_ok=1
      break
    fi
  done
  if ((ready_ok == 0)); then
    echo "boot failed: the greeter did not finish initializing in ${greeter_ready_wait}s" >&2
    dump_greeter_diagnostics
    exit 1
  fi

  # Log in at the graphical greeter. noctalia-greeter shows one cached account
  # and focuses its password field, so the test disk's single account is already
  # selected; typing the account name would submit it as the password and fail
  # PAM with a 5-byte token. Type only the password. A login through the greeter
  # is the only way to prove the session entry, greetd, the compositor and the
  # shell work together.
  greeter_login_wait=${BOOT_GREETER_LOGIN_WAIT:-$timeout_s}
  if ! vm_type "$test_password" || ! vm_sendkey ret; then
    echo "boot failed: the QEMU monitor could not type into the greeter" >&2
    dump_greeter_diagnostics
    exit 1
  fi

  # The greeter session's proof is logind, not a console message: this base does
  # not print logind's "New session" line to the serial console. Poll for the
  # test account's session on the greeter's seat and VT after the password was
  # typed. Columns are id, uid, user, seat, leader, class, tty, idle, since, so
  # the leader and class sit between the seat and the tty; loginctl right-aligns
  # the session id, so allow leading spaces. Software GL under TCG can take
  # minutes to process the queued keys and start the session.
  graphical_probe='printf "DUX_GRAPHICAL_SESSION:%s\n" "$(loginctl list-sessions --no-legend | grep -qE "^ *[^ ]+ +$(id -u) +$(id -un) +seat0 +[0-9]+ +user +tty1( |$)" && echo ok || echo missing)"'
  graphical_ok=0
  poll_deadline=$((SECONDS + (greeter_login_wait < 600 ? greeter_login_wait : 600)))
  while ((SECONDS < poll_deadline)); do
    serial_write "$graphical_probe"
    if wait_for 'DUX_GRAPHICAL_SESSION:ok' 5; then
      graphical_ok=1
      break
    fi
  done
  if ((graphical_ok == 0)); then
    echo "boot failed: the greeter did not start a session for ${test_user}" >&2
    grep -a 'DUX_GRAPHICAL_SESSION:' "$log" >&2 || true
    dump_greeter_diagnostics
    exit 1
  fi

  serial_cmd 'printf "DUX_USER:%s\n" "$(id -un)"'
  serial_cmd 'loginctl list-sessions --no-legend | grep -q "$(id -un)" && printf "DUX_SESSION:%s\n" ok || printf "DUX_SESSION:%s\n" missing'
  serial_cmd 'test -e /dev/dri/renderD128 && printf "DUX_RENDER:%s\n" ok || printf "DUX_RENDER:%s\n" none'
  serial_cmd 'echo "DUX_GREETER_GROUPS:$(id -nG greetd | tr " " ",")"'
  # The state directory is 0750 greetd, so the test account can read the
  # directory's own context but cannot look up the seed inside it. The tmpfiles
  # Z rule relabels the whole tree from the same fcontext.local rule the build
  # asserts for sync.toml, so the directory context proves the relabel ran.
  serial_cmd 'printf "DUX_GREETER_LABEL:%s\n" "$(stat -c %C /var/lib/noctalia-greeter 2>/dev/null)"'
  serial_cmd 'echo "DUX_KARGS:$(ls /usr/lib/bootc/kargs.d/ | tr "\n" ",")"'
  # bootc-image-builder defaults the root to twice the container image, about
  # 11 GiB, and first-boot data fills that. Require the 40 GiB test-disk root.
  serial_cmd 'printf "DUX_ROOT_SIZE:%s\n" "$([ "$(df -B1 --output=size /var 2>/dev/null | tail -1)" -ge 32212254720 ] && echo ok || echo small)"'
  serial_cmd 'echo "DUX_DEPLOYMENT:$(ostree admin status 2>/dev/null | head -2 | tr "\n" " ")"'
  # The graphical login and this console login share one user manager, so the
  # compositor's and the shell's units answer here. The seat0/tty1 probe above
  # proved the greeter took the keyboard, authenticated, and put the session on
  # its own VT rather than this serial console. Poll until both units and
  # processes are up, because llvmpipe's first frame under TCG can delay the
  # shell after logind has already created the session. niri stays selectable as
  # the backup session.
  units_deadline=$((SECONDS + timeout_s))
  probe_until_ok DUX_UMBRIEL_UNIT \
    'printf "DUX_UMBRIEL_UNIT:%s\n" "$(systemctl --user is-active umbriel.service 2>/dev/null | grep -qx active && echo ok || echo missing)"' \
    "$units_deadline" || true
  probe_until_ok DUX_NOCTALIA_UNIT \
    'printf "DUX_NOCTALIA_UNIT:%s\n" "$(systemctl --user is-active noctalia.service 2>/dev/null | grep -qx active && echo ok || echo missing)"' \
    "$units_deadline" || true
  probe_until_ok DUX_UMBRIEL_PROC \
    'printf "DUX_UMBRIEL_PROC:%s\n" "$(pgrep -x umbriel >/dev/null && echo ok || echo missing)"' \
    "$units_deadline" || true
  probe_until_ok DUX_NOCTALIA_PROC \
    'printf "DUX_NOCTALIA_PROC:%s\n" "$(pgrep -x noctalia >/dev/null && echo ok || echo missing)"' \
    "$units_deadline" || true
  serial_cmd 'printf "DUX_NIRI_BACKUP:%s\n" "$(test -f /usr/share/wayland-sessions/niri.desktop && echo ok || echo missing)"'
  serial_cmd 'printf "DUX_LUCIOLE:%s\n" "$(test -x /usr/bin/luciole && grep -qxF "inode/directory=dev.noctalia.luciole.desktop;" /etc/xdg/mimeapps.list && echo ok || echo missing)"'
  serial_cmd 'printf "DUX_PROBE_END:%s\n" ok'

  if ! wait_for "DUX_USER:${test_user}" 20; then
    echo "login failed: ${test_user} did not reach a shell" >&2
    tail -20 "$log" >&2 || true
    exit 1
  fi
  if ! wait_for 'DUX_PROBE_END:ok' 90; then
    echo "login failed: the session probe did not finish" >&2
    exit 1
  fi

  # Optional: run a single post-login command as the logged-in user and emit
  # markers for the run. Intended for automated post-login probes such as the
  # dotfiles bootstrap stage (#70). Guard is off by default; set POST_LOGIN_CMD
  # to the literal command to run, with no shell wrapping. The caller reads the
  # exit status from the DUX_POST_END marker in the log.
  if [[ -n ${POST_LOGIN_CMD:-} ]]; then
    serial_write 'printf "DUX_POST_BEGIN\n"'
    serial_write "$POST_LOGIN_CMD"
    # The login shell runs this line after the command, so $? is that command's
    # status, not printf's.
    serial_write 'printf "DUX_POST_END:%s\n" "$?"'
    if ! wait_for 'DUX_POST_END:' 300; then
      echo "post-login command did not finish within 300s" >&2
      tail -20 "$log" >&2 || true
      exit 1
    fi
  fi
  # The command text holds "DUX_SESSION:%s", so only real output matches the
  # literal marker.
  if ! grep -q 'DUX_SESSION:ok' "$log"; then
    echo "login failed: loginctl does not list ${test_user}" >&2
    exit 1
  fi
  # greetd ends its own greeter session once the login succeeds, so the greeter
  # is asserted at boot (the session-c1 scope line) and the post-login proof of
  # the greeter path is the seat0/tty1 user session in DUX_GRAPHICAL_SESSION.
  for marker in DUX_UMBRIEL_UNIT DUX_NOCTALIA_UNIT DUX_UMBRIEL_PROC DUX_NOCTALIA_PROC DUX_GRAPHICAL_SESSION DUX_NIRI_BACKUP DUX_LUCIOLE DUX_ROOT_SIZE; do
    if ! grep -q "${marker}:ok" "$log"; then
      echo "session check failed: ${marker} is not ok" >&2
      grep -a "${marker}:" "$log" >&2 || true
      exit 1
    fi
  done
  if [[ ${VIRTIO_GL:-0} == 1 ]] && ! grep -q 'DUX_RENDER:ok' "$log"; then
    echo "render failed: no /dev/dri/renderD128 under virtio-vga-gl" >&2
    exit 1
  fi
  greeter_groups=$(grep -a -m1 -E 'DUX_GREETER_GROUPS:[a-z]' "$log" || true)
  for group in video render input; do
    if [[ $greeter_groups != *"$group"* ]]; then
      echo "boot failed: greeter is not in the ${group} group on the running system" >&2
      echo "$greeter_groups" >&2
      exit 1
    fi
  done
  # The greeter runs as xdm_t and rewrites sync.toml when the session changes.
  # The image must label the file xdm_var_lib_t, or SELinux denies the unlink.
  if ! grep -aqE 'DUX_GREETER_LABEL:.*xdm_var_lib_t' "$log"; then
    echo "boot failed: the greeter seed is not labeled xdm_var_lib_t" >&2
    grep -a 'DUX_GREETER_LABEL:' "$log" >&2 || true
    exit 1
  fi
  echo "login ok: ${test_user} logged in at the greeter in ${test_user}'s Wayland session"

  # Optional: prove the dotfiles bootstrap on this image (#96). Off by default
  # and never wired into CI, because it installs Homebrew and the full Brewfile
  # over the network and can run for an hour. The transcript this writes is the
  # evidence for the issue.
  if [[ ${DOTFILES_PROOF:-0} == 1 ]]; then
    dotfiles_budget=${DOTFILES_TIMEOUT:-3600}
    brew_install_budget=${DOTFILES_BREW_TIMEOUT:-900}
    serial_write 'printf "DUX_DOTFILES_BEGIN\n"'
    # Start the file server before the slow Homebrew step and wait until it
    # answers, so the guest never races the listener.
    python3 -m http.server "$proof_port" --bind 127.0.0.1 --directory "$dotfiles_serve" >"$run_dir/dotfiles-http.log" 2>&1 &
    http_pid=$!
    qemu_extra_pids+=("$http_pid")
    proof_listening=0
    for _ in {1..25}; do
      if curl -fsS "http://127.0.0.1:${proof_port}/dotfiles.tar.gz" -o "$run_dir/dotfiles-fetch-check.tar.gz" 2>/dev/null &&
         cmp -s "$dotfiles_tar" "$run_dir/dotfiles-fetch-check.tar.gz"; then
        proof_listening=1
        break
      fi
      sleep 0.2
    done
    if [[ $proof_listening != 1 ]] || ! kill -0 "$http_pid" 2>/dev/null; then
      echo "dotfiles proof failed: the host file server did not start on port ${proof_port}" >&2
      cat "$run_dir/dotfiles-http.log" >&2 || true
      exit 1
    fi
    # The installer clears HOMEBREW_PREFIX and parses --path, so the variable
    # alone is ignored. A user-writable prefix keeps the stage runnable as the
    # unprivileged test account.
    serial_write 'NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" - --path="$HOME/.linuxbrew"; printf "DUX_DOTFILES_BREW_INSTALL:%s\n" "$?"'
    # Match a printed value, never the echoed command text: the console echoes
    # the line back, and a pattern ending in ":" would match that echo before
    # the installer ran.
    if ! wait_for 'DUX_DOTFILES_BREW_INSTALL:[0-9]' "$brew_install_budget"; then
      echo "dotfiles proof failed: Homebrew did not finish installing in ${brew_install_budget}s" >&2
      tail -20 "$log" >&2 || true
      exit 1
    fi
    serial_write 'eval "$("$HOME/.linuxbrew/bin/brew" shellenv)"; printf "DUX_DOTFILES_BREW_PATH:%s\n" "$(command -v brew >/dev/null && echo ok || echo missing)"'
    if ! wait_for 'DUX_DOTFILES_BREW_PATH:(ok|missing)' 60; then
      echo "dotfiles proof failed: brew is not on PATH after the install" >&2
      exit 1
    fi
    # The repository is private, so the guest cannot clone it without a
    # credential. The host serves the prepared commit. 10.0.2.2 is QEMU's alias
    # for the host loopback, and no secret enters the guest.
    fetch_cmd='mkdir -p "$HOME/Projects/dotfiles"; curl -fsSL http://10.0.2.2:'
    fetch_cmd+="${proof_port}/dotfiles.tar.gz"
    fetch_cmd+=' | tar -xz --strip-components=1 -C "$HOME/Projects/dotfiles"; printf "DUX_DOTFILES_FETCH:%s\n" "$?"'
    serial_write "$fetch_cmd"
    if ! wait_for 'DUX_DOTFILES_FETCH:[0-9]' 120; then
      echo "dotfiles proof failed: the guest did not fetch the tarball in 120s" >&2
      tail -5 "$run_dir/dotfiles-http.log" >&2 || true
      exit 1
    fi
    serial_write "printf 'DUX_DOTFILES_COMMIT:%s\\n' ${dotfiles_sha}"
    serial_write 'printf "DUX_DOTFILES_KERNEL:%s\n" "$(uname -r)"'
    serial_write 'bash "$HOME/Projects/dotfiles/install/bootstrap.sh" --only 20; printf "DUX_DOTFILES_STAGE:%s\n" "$?"'
    if ! wait_for 'DUX_DOTFILES_STAGE:[0-9]' "$dotfiles_budget"; then
      echo "dotfiles proof failed: stage 20 did not finish in ${dotfiles_budget}s" >&2
      tail -20 "$log" >&2 || true
      exit 1
    fi
    # The three claims the issue names, each printed before its marker so the
    # transcript carries the output and not only the verdict. Each probe waits
    # on its own value, so a hung probe fails by name instead of at the end.
    serial_write 'npm ls -g --depth=0 2>&1 | head -5; printf "DUX_DOTFILES_NPM:%s\n" "$(npm ls -g --depth=0 2>/dev/null | grep -q opencode-ai && echo ok || echo missing)"'
    if ! wait_for 'DUX_DOTFILES_NPM:(ok|missing)' 120; then
      echo "dotfiles proof failed: the npm probe did not answer in 120s" >&2
      exit 1
    fi
    serial_write 'brew --version 2>&1 | head -1; printf "DUX_DOTFILES_BREW:%s\n" "$(brew --version >/dev/null 2>&1 && echo ok || echo missing)"'
    if ! wait_for 'DUX_DOTFILES_BREW:(ok|missing)' 120; then
      echo "dotfiles proof failed: the brew probe did not answer in 120s" >&2
      exit 1
    fi
    serial_write 'distrobox list 2>&1 | head -5; printf "DUX_DOTFILES_DISTROBOX:%s\n" "$(distrobox list >/dev/null 2>&1 && echo ok || echo missing)"'
    if ! wait_for 'DUX_DOTFILES_DISTROBOX:(ok|missing)' 120; then
      echo "dotfiles proof failed: the distrobox probe did not answer in 120s" >&2
      exit 1
    fi
    serial_write 'printf "DUX_DOTFILES_END:%s\n" ok'
    if ! wait_for 'DUX_DOTFILES_END:ok' 180; then
      echo "dotfiles proof failed: the three probes did not finish in 180s" >&2
      tail -20 "$log" >&2 || true
      exit 1
    fi
    dotfiles_stage=$(grep -a -m1 -oE 'DUX_DOTFILES_STAGE:[0-9]+' "$log" | cut -d: -f2 || true)
    dotfiles_kernel=$(grep -a -m1 -oE 'DUX_DOTFILES_KERNEL:[^[:space:]]+' "$log" | cut -d: -f2 || true)
    proof_failures=()
    if [[ ${dotfiles_stage:-1} != 0 ]]; then
      proof_failures+=("stage 20 exited ${dotfiles_stage:-unknown}")
    fi
    for marker in 'DUX_DOTFILES_BREW_INSTALL:0' 'DUX_DOTFILES_BREW_PATH:ok' 'DUX_DOTFILES_FETCH:0' 'DUX_DOTFILES_NPM:ok' 'DUX_DOTFILES_BREW:ok' 'DUX_DOTFILES_DISTROBOX:ok'; do
      if ! grep -qF "$marker" "$log"; then
        proof_failures+=("${marker} is missing")
      fi
    done
    if ((${#proof_failures[@]})); then
      for failure in "${proof_failures[@]}"; do
        echo "dotfiles proof failed: ${failure}" >&2
      done
      echo "dotfiles proof: transcript from DUX_DOTFILES_BEGIN" >&2
      sed -n '/DUX_DOTFILES_BEGIN/,$p' "$log" | tail -60 >&2 || true
      echo "dotfiles proof: full transcript at $log" >&2
      echo "dotfiles fix: repair the failing command in https://github.com/ultus-net/dotfiles, then re-run this proof" >&2
      exit 1
    fi
    echo "dotfiles proof ok: ${dotfiles_sha} on kernel ${dotfiles_kernel:-unknown}, stage 20 exit ${dotfiles_stage}"
  fi
fi

if [[ $target_seen == 1 ]]; then
  echo "boot ok: graphical target, greetd, and a live greeter session are up"
else
  echo "boot ok: greetd and a live greeter session are up; graphical.target was not reported"
fi
echo "log: $log"
