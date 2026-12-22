#!/bin/bash
# Run once on System 2, with sudo. NetworkManager saves this and applies it
# on every boot. The device tree MAC stays 02:0a:35:10:90:83 on both boards.
set -euo pipefail
MAC=02:0a:35:10:90:84
IF=eth0
KEEP=eth0

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run with sudo." >&2
  exit 1
fi

nmcli connection modify "$KEEP" \
  connection.interface-name "$IF" \
  connection.autoconnect yes \
  802-3-ethernet.mac-address 02:0a:35:10:90:83 \
  802-3-ethernet.cloned-mac-address "$MAC" \
  ipv4.method manual \
  ipv4.addresses 10.0.0.2/24 \
  ipv4.gateway "" \
  ipv4.never-default yes

# Any other profile bound to eth0 can come up first and keep the device-tree MAC.
while read -r name; do
  [[ -z "$name" || "$name" == "$KEEP" ]] && continue
  iface=$(nmcli -g connection.interface-name connection show "$name")
  if [[ "$iface" == "$IF" ]]; then
    nmcli connection modify "$name" connection.autoconnect no
    echo "autoconnect off: $name"
  fi
done < <(nmcli -g NAME connection show)

nmcli connection up "$KEEP"
ip -br link show "$IF"
ip -br addr show "$IF"
