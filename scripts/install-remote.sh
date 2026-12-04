#!/usr/bin/env bash
# Installs the Linux gctd as a systemd user service on a remote host.
# The unit survives logout (linger) and restarts on failure.
#
# Usage: scripts/install-remote.sh <host> [port]
#   host:  ssh target (must already have ~/gct-remote/bin + lib;
#          see scripts/build-remote.sh)
#   port:  UDP port gctnet serves on (default 7420; the relay takes 7422)
#
# A token is made on first install (`gctd token rotate`) and kept by the
# daemon in a 0600 file; later runs leave it alone. Not in the unit: a
# unit file is world-readable.
#
# After: declare it in ~/.config/gct/config.toml and hit reload-config.
set -euo pipefail

HOST="${1:?usage: install-remote.sh <host> [port]}"
PORT="${2:-7420}"
GCTD='LD_LIBRARY_PATH=$HOME/gct-remote/lib $HOME/gct-remote/bin/gctd'

ssh "$HOST" "mkdir -p ~/.config/systemd/user && cat > ~/.config/systemd/user/gctd.service <<EOF
[Unit]
Description=Grand Central Terminal daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=LD_LIBRARY_PATH=%h/gct-remote/lib
ExecStart=%h/gct-remote/bin/gctd --port=$PORT
Restart=on-failure
RestartSec=2

[Install]
WantedBy=default.target
EOF
loginctl enable-linger 2>/dev/null || true
systemctl --user daemon-reload
systemctl --user enable --now gctd.service
sleep 1
systemctl --user is-active gctd.service"

# First install only: an existing token may already be in someone's config.
TOKEN=$(ssh "$HOST" "t=\$($GCTD token 2>/dev/null); case \"\$t\" in '(none'*) $GCTD token rotate 2>/dev/null;; *) echo \"\$t\";; esac")
TICKET=$(ssh "$HOST" "$GCTD ticket 2>/dev/null")

echo "gctd active on $HOST, udp $PORT"
echo
echo '[host.<name>]'
echo "ticket = \"$TICKET\""
echo "token = \"$TOKEN\""
