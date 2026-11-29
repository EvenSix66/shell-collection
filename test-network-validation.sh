#!/usr/bin/env bash
set -euo pipefail
source ./linux-network-manager.sh
for value in 1 22 65535 00080; do port_check "$value" || exit 1; done
for value in 0 65536 -1 abc '22;id' ''; do
    if port_check "$value"; then printf 'Invalid port accepted: %s\n' "$value"; exit 1; fi
done
for value in 127.0.0.1 192.168.1.2 255.255.255.255; do ipv4_check "$value" || exit 1; done
for value in 256.1.1.1 1.2.3 1.2.3.4.5 '1.2.3.4;id' ''; do
    if ipv4_check "$value"; then printf 'Invalid IP accepted: %s\n' "$value"; exit 1; fi
done
printf 'Input validation checks passed.\n'
