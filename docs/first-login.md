# First login

The image provisions no user home. Umbriel and Noctalia read the image-level
defaults under `/etc/xdg`, so a login writes nothing to the account and has no
setup step to run, time out, or retry.

## The session chain

| Step | What starts it | What it does |
|---|---|---|
| greetd | `greetd.service` | runs `noctalia-greeter-session` on VT1 as the `greetd` system account |
| greeter | the greeting client | lists the Wayland sessions and authenticates the account |
| session entry | the greeter's choice | runs `Exec=start-umbriel` from `/usr/share/wayland-sessions/umbriel.desktop` |
| compositor | `start-umbriel` | imports the session environment into the user manager and starts `umbriel.service` |
| shell | `umbriel-session.target` | pulls in `noctalia.service` from the global user preset |

`start-umbriel` starts the compositor through the user's systemd manager, so the
compositor and the shell are units the operator can inspect with
`systemctl --user` rather than children of the greeter. `noctalia.service` is
enabled for every account by
`modules/desktop/usr/lib/systemd/user-preset/01-ultus-atomic.preset`. Both units
refuse root and the `greetd` account, so the shell never starts inside the
greeter session.

niri stays a selectable Wayland session as the escape hatch. The preset binds
Noctalia to the Umbriel session only, so niri starts without the shell. niri is
the compositor fallback, not a second configured desktop. The Xfce X11 fallback
is gone.

## The look

`/etc/xdg/umbriel/config.toml` and `/etc/xdg/noctalia/10-ultus.toml` carry the
image defaults. Both programs read `$XDG_CONFIG_HOME` first and then every
`$XDG_CONFIG_DIRS` entry, so a user's own configuration wins without the image
ever writing into the account. `Mod+Return` opens Ghostty and `Mod+E` opens
Luciole.

Luciole is the default file manager: `/etc/xdg/mimeapps.list` maps
`inode/directory` to it, and the portal configuration prefers Luciole for file
picks. Noctalia runs the polkit agent with its prompt floating at the centre of
the screen; the image no longer ships `xfce-polkit`.

## The greeter

greetd runs `noctalia-greeter-session` as the `greetd` account, which the greetd
package already creates. The build adds that account to the `video`, `render`,
and `input` groups, because the greeter is a Wayland compositor that needs the
render node and the input devices.

The greeter records the last-used session in
`/var/lib/noctalia-greeter/sync.toml`. The module ships
`/usr/share/ultus-atomic/greeter/sync.toml`, and the build also writes it over
the template the greeter package bakes at that path, so a fresh install opens
the Umbriel session. A tmpfiles rule installs the same seed as `greetd:greetd`
when the file is missing, so a reset `/var` is seeded too. The rule only creates
a missing file, so a session chosen at the login screen survives the next boot.
The build also appends a local SELinux rule mapping `/var/lib/noctalia-greeter`
to `xdm_var_lib_t`, because the greeter runs as `xdm_t` and the base policy has
no rule for that path; without the map, SELinux denies the greeter's rewrite and
a chosen session cannot be saved. The rule goes into the base image's
`file_contexts.local` rather than the module tree, so the headless image keeps
the untouched base file.

The seed's failure contract is retry on the next boot, because tmpfiles is
idempotent and the rule runs before greetd. A failed greeter start is visible in
`systemctl status greetd` and in the greeter's journal.

## The keyring

`/etc/pam.d/greetd` carries optional lines for `pam_oo7` and
`pam_gnome_keyring`, and the image installs both modules (`pam_oo7` and
`gnome-keyring-pam`). At login PAM stashes the account password and starts the
keyring daemons with it, so the first login creates the Login keyring with that
same password and later logins unlock it. No keyring setup dialog appears. If
the unlock fails, the keyring daemon's journal line is the evidence and the
next login retries with the password PAM received.

A real install creates the operator account itself, either in the installer or
with `useradd -m`. The image never ships a login account or a password.
