#!/bin/sh
# Build a sysupgrade -f config tarball from the template files in this repo.
# Real credentials (PPPoE, WireGuard private keys, WiFi PSK, SSH authorized
# keys) are read from the running router over SSH and never stored here.
# The generated tarball contains secrets: keep it out of git and delete it
# after flashing.
#
#   ./scripts/make-config-tarball.sh [root@192.168.2.1] [output.tar.gz]
set -eu
host=${1:-root@192.168.2.1}
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
out=${2:-$root/dist/config.tar.gz}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
mkdir -p "$(dirname "$out")" "$work/stage/etc/config" "$work/stage/etc/dropbear"

ssh_q() { ssh -o BatchMode=yes "$host" "$1"; }
uci_get() {
	ssh_q "uci -q get '$1'"
}

pppoe_user=$(uci_get network.wan.username)
pppoe_pass=$(uci_get network.wan.password)
wg_home1=$(uci_get network.WG_HOME1.private_key)
wg_sunoaki=$(uci_get network.WG_SUNOAKI.private_key)
wg_hk=$(uci_get network.WG_HK_MGMT.private_key)
wg_dn42=$(uci_get network.DN42_WG.private_key)

wifi_pairs=$(ssh_q '
	for s in $(uci show wireless 2>/dev/null | sed -n "s/^wireless\.\([^.]*\)=wifi-iface$/\1/p"); do
		ssid=$(uci -q get "wireless.$s.ssid")
		key=$(uci -q get "wireless.$s.key")
		printf "%s\t%s\n" "$ssid" "$key"
	done
')
wifi_2g=$(printf '%s\n' "$wifi_pairs" | awk -F'\t' '$1 == "Sunoaki" { print $2; exit }')
wifi_5g=$(printf '%s\n' "$wifi_pairs" | awk -F'\t' '$1 == "Sunoaki 5Ghz" { print $2; exit }')

for name in pppoe_user pppoe_pass wg_home1 wg_sunoaki wg_hk wg_dn42 wifi_2g wifi_5g; do
	eval "val=\${$name}"
	[ -n "$val" ] || { echo "missing value for $name from $host" >&2; exit 1; }
done

cp "$root/files/etc/config/network" "$work/stage/etc/config/network"
cp "$root/files/etc/config/wireless" "$work/stage/etc/config/wireless"
ssh_q 'cat /etc/dropbear/authorized_keys' > "$work/stage/etc/dropbear/authorized_keys"

PPPOE_USERNAME=$pppoe_user \
PPPOE_PASSWORD=$pppoe_pass \
WG_HOME1_PRIVATE_KEY=$wg_home1 \
WG_SUNOAKI_PRIVATE_KEY=$wg_sunoaki \
WG_HK_MGMT_PRIVATE_KEY=$wg_hk \
WG_DN42_PRIVATE_KEY=$wg_dn42 \
WIFI_2G_PSK=$wifi_2g \
WIFI_5G_PSK=$wifi_5g \
python3 - "$work/stage/etc/config/network" "$work/stage/etc/config/wireless" <<'PY'
import os, sys
mapping = {
    '@@PPPOE_USERNAME@@': 'PPPOE_USERNAME',
    '@@PPPOE_PASSWORD@@': 'PPPOE_PASSWORD',
    '@@WG_HOME1_PRIVATE_KEY@@': 'WG_HOME1_PRIVATE_KEY',
    '@@WG_SUNOAKI_PRIVATE_KEY@@': 'WG_SUNOAKI_PRIVATE_KEY',
    '@@WG_HK_MGMT_PRIVATE_KEY@@': 'WG_HK_MGMT_PRIVATE_KEY',
    '@@DN42_WG_PRIVATE_KEY@@': 'WG_DN42_PRIVATE_KEY',
    '@@WIFI_2G_PSK@@': 'WIFI_2G_PSK',
    '@@WIFI_5G_PSK@@': 'WIFI_5G_PSK',
}
for path in sys.argv[1:]:
    text = open(path).read()
    for token, env in mapping.items():
        text = text.replace(token, os.environ[env])
    if '@@' in text:
        sys.exit(f'unresolved placeholder in {path}')
    open(path, 'w').write(text)
PY
chmod 600 "$work/stage/etc/config/network" "$work/stage/etc/config/wireless" "$work/stage/etc/dropbear/authorized_keys"

tar -C "$work/stage" -czf "$out" etc
chmod 600 "$out"
echo "wrote $out (contains secrets; delete after flashing)"
