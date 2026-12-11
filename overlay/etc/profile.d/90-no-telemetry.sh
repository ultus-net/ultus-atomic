# shellcheck shell=sh
# Opt every client tool that phones home out of its analytics. A login shell
# reads this file for every account. The browser policies cover the GUI
# clients, and docs/network.md describes the posture end to end.
export HOMEBREW_NO_ANALYTICS=1
export NPM_CONFIG_UPDATE_NOTIFIER=false
export NPM_CONFIG_FUND=false
export DO_NOT_TRACK=1
