# Dotfiles bootstrap proof (2026-12-01, issue #96)

Status: run record. The dotfiles stage ran on a built image as the unprivileged
test account. It exited 1 at one Brewfile entry. The failure, its output, and
the dotfiles fix are below. This replaces the 2026-11-14 hand-off, which had no
run to report.

## Image under test

The run used the published artifact, not a local build, so the disk proves the
image the repository publishes from `main`.

| Fact | Value |
| --- | --- |
| Published image | `ghcr.io/ultus-net/ultus-atomic@sha256:dd539c25ac1af2fec0b0c53e06775db5477ed381741419c18bad31c66538f96f` |
| Push tag | `sha-c48ca32963145df815b6a090c4dd0a3f071cd158` |
| Source commit | `main` at `c48ca32963145df815b6a090c4dd0a3f071cd158` |
| Base version | `45.20261130.0` |
| ostree commit | `71e66bb567935d55d966a5c0c9324d6f539b2ffd13512d2358b65a4eb19975f0` |
| Kernel label | `7.3.6-300.fc45.x86_64` |
| Guest `uname -r` | `7.3.6-300.fc45.x86_64` |
| Dotfiles commit | `51a2bd36cb4094aa44d684081aa7d289f8e17166` (`main`) |
| Disk | `output/dotfiles-proof/qcow2/disk.qcow2`, 11.7 GiB virtual |

The disk build writes loop devices, so it runs as root:

```
sudo podman pull ghcr.io/ultus-net/ultus-atomic@sha256:dd539c25ac1af2fec0b0c53e06775db5477ed381741419c18bad31c66538f96f
sudo tests/vm/make-disk.sh ghcr.io/ultus-net/ultus-atomic@sha256:dd539c25ac1af2fec0b0c53e06775db5477ed381741419c18bad31c66538f96f output/dotfiles-proof
cp output/dotfiles-proof/qcow2/disk.qcow2 .vm/dotfiles-proof.qcow2
```

The copy is needed because the builder leaves the qcow2 owned by root.
`QEMU_SNAPSHOT=1` is the harness default, so the guest's writes are discarded.

## How the run was driven

```
DOTFILES_PROOF=1 BOOT_TIMEOUT=1800 DOTFILES_TIMEOUT=5400 \
  tests/vm/boot-smoke.sh .vm/dotfiles-proof.qcow2 .vm/dotfiles-proof.log
```

`DOTFILES_PROOF=1` is opt-in and never wired into CI. The block logs in as the
test account `dux`, then:

1. Installs Homebrew with
   `NONINTERACTIVE=1 /bin/bash -c "$(curl ...)" - --path="$HOME/.linuxbrew"`.
   The installer clears `HOMEBREW_PREFIX`, so the variable alone is ignored and
   `--path` is what selects the user-writable prefix.
2. Puts `brew` on PATH with `eval "$($HOME/.linuxbrew/bin/brew shellenv)"`.
3. Fetches the dotfiles commit. The repository is private, so the host resolves
   the commit with `gh` and serves its tarball on `127.0.0.1:8765`; the guest
   fetches it from QEMU's host alias `10.0.2.2`. No credential enters the guest
   or the serial log.
4. Runs `bash "$HOME/Projects/dotfiles/install/bootstrap.sh" --only 20`.
5. Prints the output and a marker for `npm ls -g --depth=0`,
   `brew --version`, and `distrobox list`.

A failure prints the transcript from `DUX_DOTFILES_BEGIN` and the path to the
full log.

## Result

Every row below comes from the same boot. The stage row is the dotfiles stage's
exit status. The three probe rows are separate commands the harness runs after
the stage wait, so they are captured even though the stage exited 1; they are
not stage output.

| Marker | Output |
| --- | --- |
| `DUX_DOTFILES_BREW_INSTALL` | `0` |
| `DUX_DOTFILES_BREW_PATH` | `ok` |
| `DUX_DOTFILES_FETCH` | `0` |
| `DUX_DOTFILES_COMMIT` | `51a2bd36cb4094aa44d684081aa7d289f8e17166` |
| `DUX_DOTFILES_KERNEL` | `7.3.6-300.fc45.x86_64` |
| `DUX_DOTFILES_STAGE` | `1` |
| `npm ls -g --depth=0` | `/usr/local/lib`, `└── (empty)`; marker `missing` |
| `brew --version` | `Homebrew 7.0.18`; marker `ok` |
| `distrobox list` | table header, no containers; marker `ok` |

The boot's own assertions passed first: `login ok: dux authenticated on the
console and owns a session`.

The three probe outputs, as the guest printed them:

```
$ npm ls -g --depth=0
/usr/local/lib
└── (empty)

$ brew --version
Homebrew 7.0.18

$ distrobox list
ID           | NAME                 | STATUS             | IMAGE
```

`distrobox list` printed its header and no container rows. The full transcript,
including the kernel log line that interleaved with it, is in
`.vm/dotfiles-proof.log`; the file is gitignored, so the excerpts here are the
record.

## The failure

The stage stops in its brew/tap step. The exact transcript:

```
[install] ── stage 20-tools ──
[install] applying brew/tap stanzas
Tapping charmbracelet/tap
Tapping valkyrie00/bbrew
Installing atuin
...
Installing azure-cli
Warning: 'azure-cli' formula is unreadable: No available formula with the name "azure-cli". Did you mean azure-dev or vue-cli?
Warning: No available formula with the name "azure-cli". Did you mean azure-dev or vue-cli?
It was migrated from homebrew/core to homebrew/cask.
You can access it again by running:
  brew tap homebrew/cask
And then you can install it by running:
  brew install --cask azure-cli
Installing azure-cli has failed!
Installing fd
Installing tealdeer
Installing television
Installing yq
`brew bundle` failed! 1 Brewfile dependency failed to install
DUX_DOTFILES_STAGE:1
```

- Failing command: `brew bundle --file=-` at `install/20-tools.sh:27`, fed by
  `grep -E '^(tap|brew|cask) ' "$BREWFILE"`.
- Offending line: `packages/Brewfile:6`, `brew "azure-cli"`.
- Output: Homebrew core no longer has an `azure-cli` formula and points at the
  cask. `brew bundle` continues through the remaining entries and then exits 1,
  so the stage aborts before its flatpak and npm loops.

## The dotfiles fix

Change `packages/Brewfile:6` from `brew "azure-cli"` to `cask "azure-cli"`.

The cask is Linux-capable: `Casks/a/azure-cli.rb` declares
`os macos: "macos", linux: "linux"`, carries an `x86_64_linux` sha256, installs
`binary "bin/az"`, and depends on the `python@3.14` formula. Stage 20 already
routes `cask` lines through `brew bundle`, so the Brewfile line is the whole
change. It belongs in the dotfiles repository, not this one.

### The next failure behind it

The stage never reached its npm loop in this run, so the npm failure is
predicted, not observed. The evidence is the probe: `npm ls -g --depth=0`
prints `/usr/local/lib` and no packages. That prefix is root-owned, and
`install/20-tools.sh:66` runs `npm install --global` as `dux`, so the first
package should fail with `EACCES`.

The dotfiles fix is to give npm a user prefix before the loop, for example
`npm config set prefix "$HOME/.local"`, and to put `$HOME/.local/bin` on PATH
in the dotfiles shell configuration. The probe then reads the same prefix in a
fresh shell because the setting lives in `~/.npmrc`.

## What the harness now asserts

- The block runs only with `DOTFILES_PROOF=1`; `.github/workflows/ci.yml` never
  sets it.
- Before the guest starts, the host fetches the served tarball back and compares
  it byte for byte with the prepared file, so a listener that answers with a
  truncated body fails the run.
- It fails unless Homebrew exits 0, `brew` is on PATH, the dotfiles fetch exits
  0, stage 20 exits 0, `npm ls -g` lists `opencode-ai`, `brew --version`
  answers, and `distrobox list` answers.
- The three probes run after the stage wait, not inside the stage, so a failing
  stage still prints all three. The failing run above carries them.
- Every wait matches a printed value, never the echoed command text.
- `tests/test-static.sh` keeps the block opt-in, keeps the `--path` install,
  the host alias, the commit and kernel markers, the tarball comparison, the
  value waits, and each probe command with its own value pattern, requires the
  probes after the stage wait, and reds if CI starts running it.
- Only the dotfiles tarball crosses into the guest. The guest fetches it over
  HTTP from `10.0.2.2`; the host's `gh` token stays on the host.

## What this record does not prove

- A green stage 20. It stops at `azure-cli`.
- The flatpak and npm loops, which the stage never reached.
- That a fresh user can fetch the private dotfiles without a host credential.
  The harness resolves and serves the commit with the operator's `gh` auth. A
  real first login needs the dotfiles public, a credential, or a pre-seeded
  checkout; that is an onboarding decision, not stage 20.
