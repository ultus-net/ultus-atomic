# Network and privacy posture

This page describes what the host itself chooses to send. It covers name
resolution, time, LAN discovery, the firewall, browser telemetry, and the
identifiers baked into the image. The perimeter firewall is a separate layer:
where this page says a flow leaves the host, OPNsense decides whether it may.

## Name resolution

`systemd-resolved` is the only resolver. Every name goes to Quad9 over TLS with
DNSSEC validation, and a broken signature or a blocked port 853 stops
resolution instead of falling back to plaintext.

| File | Effect |
| --- | --- |
| `overlay/etc/systemd/resolved.conf.d/10-encrypted-dns.conf` | Quad9 addresses with `#dns.quad9.net` for certificate checks, empty `FallbackDNS`, `Domains=~.`, `DNSOverTLS=yes`, `DNSSEC=yes`, no LLMNR, no mDNS |
| `overlay/etc/NetworkManager/conf.d/90-dns-hardening.conf` | `dns=none` (NetworkManager manages no DNS and never pushes a lease server), `hostname-mode=none`, no hostname in the lease, no connectivity probe |

The `[connection]` defaults in the NetworkManager file (`connection.dns-over-tls=2`,
`connection.dnssec=2`, `connection.llmnr=0`, `connection.mdns=0`) take effect only
if a later change hands DNS back to NetworkManager. They keep any per-link server
on TLS with DNSSEC. `ipv4.ignore-auto-dns` is deliberately absent: NetworkManager
warns and ignores it in `[connection]`, so `dns=none` is what keeps the lease out.

The image ships no `/etc/hostname` and an empty `/etc/machine-id`. An overlay
copy of the hostname cannot land, because podman bind-mounts `/etc/hostname` for
every build step, so the copy goes into the mount and never into the layer. The
posture is the same as an empty file: `hostname-mode=none` leaves the name alone,
and `systemd` generates a machine id on first boot. `tests/test-static.sh` fails
if any source tree ships a hostname, and `tests/verify-image.sh` reads the
created container's storage to prove the machine id is empty. A container cannot
prove the hostname itself: podman writes its own `/etc/hostname` into every
container, and podman 4.9 writes it into a created container's storage, so a read
returns that copy instead of the image's.

### Override one network

A network that blocks port 853, or a captive portal, needs a site override. `/etc`
survives upgrades, so the file below persists until it is removed.

```bash
sudo tee /etc/systemd/resolved.conf.d/20-site.conf >/dev/null <<'EOF'
[Resolve]
DNS=192.168.1.1
DNSOverTLS=no
EOF
sudo systemctl restart systemd-resolved
```

Set `DNSOverTLS=opportunistic` instead of `no` to try TLS and fall back. To use
OPNsense as the resolver so its Unbound blocklists apply, point `DNS=` at the
OPNsense address and let OPNsense do DoT upstream. That is plaintext on the LAN
and never leaves the box.

## Time

`/etc/chrony.conf` uses NTS only, from `time.cloudflare.com` and
`nts.netnod.se`. There is no pool line and no `sourcedir /run/chrony-dhcp`, so a
lease cannot add a plaintext time source. `ntsdumpdir` keeps the NTS cookies
across a restart. Check the sources with `chronyc -N sources`.

## LAN discovery and location

| Unit | State | Why |
| --- | --- | --- |
| `avahi-daemon.service`, `avahi-daemon.socket` | Masked | mDNS advertised the host on every interface. The firewall already dropped the service; the daemon no longer runs |
| `geoclue.service` | Masked | Location is the one portal surface that reaches a third party. The package stays because `xdg-desktop-portal` requires it |
| `rpm-ostree-countme.timer` | Masked | It phoned Fedora weekly with an aggregate count |

The masks live under `etc/systemd/system` as symlinks to `/dev/null`. To reverse
one, remove the link and start the unit.

## Firewall

`firewalld` runs with the nftables backend and pins its defaults in
`overlay/etc/firewalld/firewalld.conf`: `DefaultZone=public`,
`FirewallBackend=nftables`, `IndividualCalls=no`, `FlushAllOnReload=yes`.
`overlay/etc/firewalld/zones/public.xml` admits `ssh` and `dhcpv6-client` only,
and `sshd.service` stays disabled, so the SSH allowance is for a host that turns
it on later. There is no egress filter: the host may open any outbound flow, and
OPNsense is the policy point. A host-side egress allowlist was considered and
dropped, because a port list cannot tell a model API from an exfiltration
endpoint and it breaks unknown flows on the workstation.

## Browsers

The image installs neither browser, so the two files below are inert until a
browser package exists. Firefox and Chromium read them as machine policy from
the image's `/etc`, and a fresh account inherits the policy with no per-user
step.

| File | Disables |
| --- | --- |
| `modules/desktop/etc/firefox/policies/policies.json` | Telemetry, studies, Pocket, Firefox accounts and sync, search suggestions, Firefox Suggest, network prediction, captive-portal checks, first-run and update pages, recommendation messages, sponsored and remote new-tab content, and Firefox's own DoH (`network.trr.mode=5`) |
| `modules/desktop/etc/chromium/policies/managed/ultus-telemetry.json` | Metrics and cloud reporting, URL-keyed data, search suggestions, sync and sign-in, prediction, DoH and the built-in DNS client, DNS interception probes, alternate error pages, the spelling service, Safe Browsing surveys, feedback, promotions, and Cast discovery |

A Flatpak browser runs in its own sandbox and does not mount this `/etc`. Expose
the policy with `flatpak override --filesystem=/etc/firefox:ro
org.mozilla.firefox` and confirm the result in `about:policies`. A browser
installed into the image reads the file with no extra step. `chrome://policy`
shows the same for Chromium.

Safe Browsing itself stays on. It sends URL hashes to Google, which is a real
outbound flow; it is kept because it is a protection, not a report. Set
`SafeBrowsingEnabled` to `false` in the Chromium file, or
`browser.safebrowsing.malware.enabled` in a Firefox `Preferences` block, to
disable it too.

## Client tools

`overlay/etc/profile.d/90-no-telemetry.sh` exports `HOMEBREW_NO_ANALYTICS=1`,
`NPM_CONFIG_UPDATE_NOTIFIER=false`, `NPM_CONFIG_FUND=false`, and `DO_NOT_TRACK=1`
for every login shell. Flatpak ships no analytics, so it needs no opt-out.

## What this cannot hide

- The perimeter still sees destination IP addresses and the TLS SNI name. Only a
  VPN or a proxy changes that, and neither ships here.
- A workload can POST data over 443 to any host. No egress rule, and no port
  allowlist, closes that; a destination policy or a proxy would.
- Strict DoT bypasses OPNsense's Unbound blocklists, because the host never asks
  OPNsense for a name. Use the resolver override above if those lists matter more
  than on-host encryption.

## Verifying the posture

```bash
resolvectl status                          # Quad9, +DNSOverTLS, +DNSSEC, no LLMNR
systemd-analyze cat-config systemd/resolved.conf
NetworkManager --print-config | grep -E 'dns=|hostname-mode'
firewall-cmd --get-active-zones && firewall-cmd --list-all
chronyc -N sources
systemctl is-enabled avahi-daemon.service geoclue.service rpm-ostree-countme.timer
```

`tests/verify-image.sh` asserts the merged resolver config, the NetworkManager
values, the firewalld defaults, the parsed chrony config, the masks, the profile
drop-in, the empty machine id, and the browser policies against the built image.
