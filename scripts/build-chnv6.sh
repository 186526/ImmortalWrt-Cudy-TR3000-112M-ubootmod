#!/bin/sh
# Generate the CN IPv6 prefix snapshot that /etc/cn-split-v6.sh loads.
#
# The image build needs /etc/chnv6.ipset present, otherwise the first run of
# cn-split-v6.sh aborts with "chnv6 snapshot missing" and no split routing is
# installed. The on-device /etc/update-chnv6.sh does the same merge at runtime;
# this script produces the same file during the build.
#
#   ./scripts/build-chnv6.sh [output-file]
#
# Sources: APNIC delegations registered to CN and CIRA's domestic backbone
# announcement list. Both are validated before the file is written.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
out=${1:-$root/files/etc/chnv6.ipset}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

curl -fsSL --max-time 120 https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest -o "$tmp/apnic"
curl -fsSL --max-time 120 https://cira.moedove.com/china_domestic_backbone_v6.txt -o "$tmp/cira"

# A cut-off transfer still passes curl -f, so check the APNIC file looks whole
# before deriving anything from it.
[ "$(wc -c < "$tmp/apnic")" -ge 4000000 ] \
	|| { echo "APNIC delegation file looks truncated" >&2; exit 1; }
tail -n 1 "$tmp/apnic" | grep -q '|allocated$' \
	|| { echo "APNIC delegation file does not end on a record" >&2; exit 1; }

awk -F'|' '$2 == "CN" && $3 == "ipv6" && $4 ~ /^[0-9a-fA-F:]+$/ && $5 ~ /^[0-9]+$/ {
		printf "add chnv6 %s/%s\n", $4, $5
	}' "$tmp/apnic" > "$tmp/list"
awk '
	{
		sub(/#.*/, "")
		gsub(/[[:space:]]/, "")
		if ($0 ~ /^[0-9a-fA-F:]+\/[0-9]+$/) print "add chnv6 " $0
	}' "$tmp/cira" >> "$tmp/list"

awk 'NF != 3 || $1 != "add" || $2 != "chnv6" || $3 !~ /^[0-9a-fA-F:]+\/[0-9]{1,3}$/ { exit 1 }' "$tmp/list" \
	|| { echo "invalid chnv6 list" >&2; exit 1; }
count=$(wc -l < "$tmp/list")
[ "$count" -ge 100 ] || { echo "refusing short list: $count prefixes" >&2; exit 1; }
# Sanity check: China Unicom's backbone block must be present. APNIC splits it
# into several delegations whose sizes change over time, so match the block
# rather than one exact prefix length.
grep -q '^add chnv6 2408:8000::/' "$tmp/list" \
	|| { echo "CN backbone prefix missing, source list is wrong" >&2; exit 1; }

mkdir -p "$(dirname "$out")"
cp "$tmp/list" "$out"
echo "wrote $out ($count prefixes)"
