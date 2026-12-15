#!/bin/sh
# Rebuild /etc/chnv6.ipset from APNIC delegations and CIRA's domestic
# backbone list, then let cn-split-v6.sh rebuild the nftables set.
set -eu
tmp=$(mktemp -d /tmp/chnv6.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

curl -fsSL --max-time 120 https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest -o "$tmp/apnic"
curl -fsSL --max-time 120 https://cira.moedove.com/china_domestic_backbone_v6.txt -o "$tmp/cira"

# A cut-off transfer still passes curl -f, so reject a partial APNIC file
# before deriving the prefix list from it.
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
grep -q '^add chnv6 2408:8000::/' "$tmp/list" \
	|| { echo "CN backbone prefix missing, source list is wrong" >&2; exit 1; }

cp "$tmp/list" /etc/chnv6.ipset
[ -x /etc/cn-split-v6.sh ] && /etc/cn-split-v6.sh
echo "installed $count prefixes"
