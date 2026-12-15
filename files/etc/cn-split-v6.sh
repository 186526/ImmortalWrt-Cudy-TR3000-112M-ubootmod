#!/bin/sh
set -u
LAN_PFX=2602:2a3:12:dead::/64
LAN_DEV=br-lan
IPSET=chnv6
POLICY_DIR=/etc/cn-split-v6
NATIVE_MARK=0x80
TABLE_BASE=100
RULE_BASE=500
DN42_IF=DN42_WG
DN42_ENDPOINT=2602:2a3:1:cafe:be24:11ff:fe99:4b57
DN42_V6=fd00::/8
TAILSCALE_V6=fd7a:115c:a1e0::/48
NF_TABLE=cn_split_v6
WORK=
log() { logger -t cn-split-v6 "$*"; }
fail() { log "ERROR: $*"; printf '%s\n' "$*" >&2; exit 1; }
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }

discover_pd() {
	set +u
	. /usr/share/libubox/jshn.sh
	json_load "$(ubus call network.interface dump)" || return 1
	json_select interface
	json_get_keys interfaces
	for entry in $interfaces; do
		json_select "$entry"
		json_get_var device l3_device
		json_get_var up up
		if [ "$up" = 1 ] && [ -n "$device" ] && json_select ipv6-prefix 2>/dev/null; then
			json_get_keys prefixes
			for item in $prefixes; do
				json_select "$item"
				json_get_var address address
				json_get_var mask mask
				json_get_var preferred preferred
				if [ "${preferred:-0}" -gt 0 ] && [ "$mask" -ge 48 ] && [ "$mask" -lt 64 ]; then
					WAN_DEV=$device
					prefix=$(awk -v address="$address" -v mask="$mask" 'BEGIN {
						split(address, parts, ":"); base=("0x" parts[4])+0;
						printf "%s:%s:%s:%x::/64", parts[1],parts[2],parts[3],base+2^(64-mask)-1
					}')
					if ip -6 route show "$prefix" | grep -q "dev $LAN_DEV "; then
						return 1
					fi
					set -u
					return 0
				fi
				json_select ..
			done
			json_select ..
		fi
		json_select ..
	done
	return 1
}

ensure_rule() {
	local priority="$1" mark="$2" table="$3"
	ip -6 rule show | grep -q "^$priority:.*fwmark $mark lookup" && return 0
	ip -6 rule show | grep -q "^$priority:" && fail "priority $priority occupied; review existing policy"
	ip -6 rule add priority "$priority" fwmark "$mark" table "$table" || fail "policy rule $priority installation failed"
}

# The two tc egress programs rewrite the source address of ICMPv6 errors:
# icmp_err_src.o on the tunnel, so the hops an inbound path goes through see
# the line's gateway, and icmp_err_line_src.o on the bridge ports, so a LAN
# host's traceroute sees the gateway of the line its own traffic uses.  The
# gateway table of the second one is compiled from lines.conf by
# tools/build-bpf.sh; a lines.conf edited in the panel needs a rebuild on the
# build host, which check_gw_table reports.
install_prog() {
	local dev="$1" file="$2"
	if [ "$reload" = 0 ] && tc filter show dev "$dev" egress 2>/dev/null | grep -q 'pref 10 bpf'; then
		return 0
	fi
	tc qdisc show dev "$dev" 2>/dev/null | grep -q clsact || tc qdisc add dev "$dev" clsact 2>/dev/null
	tc filter del dev "$dev" egress pref 10 2>/dev/null
	tc filter add dev "$dev" egress pref 10 bpf da obj "$file" sec classifier 2>/dev/null \
		|| log "tc program install on $dev failed"
}
load_tc_programs() {
	local tunnel=$POLICY_DIR/icmp_err_src.o lan=$POLICY_DIR/icmp_err_line_src.o
	local stamp=/var/run/cn-split-v6.bpf
	local dev iface seen
	reload=0
	[ -r "$tunnel" ] && [ -r "$lan" ] || return 0
	if ! lsmod 2>/dev/null | grep -q '^cls_bpf '; then
		modprobe cls_bpf 2>/dev/null \
			|| insmod "/lib/modules/$(uname -r)/cls_bpf.ko" 2>/dev/null || {
				log 'cls_bpf missing; ICMPv6 errors keep their own source address'
				return 0
			}
	fi
	[ -e "$stamp" ] || reload=1
	[ "$tunnel" -nt "$stamp" ] && reload=1
	[ "$lan" -nt "$stamp" ] && reload=1
	# Every split line shares the tunnel, so it is loaded once.
	seen=
	while IFS='|' read -r id label iface npt mark table; do
		[ -n "$iface" ] && [ "$iface" != "$WAN_DEV" ] || continue
		case " $seen " in *" $iface "*) continue ;; esac
		seen="$seen $iface"
		[ -e "/sys/class/net/$iface" ] && install_prog "$iface" "$tunnel"
	done < "$WORK/lines"
	# The bridge ports keep the Ethernet header the LAN program skips.
	for dev in "$LAN_DEV" $(ls /sys/class/net/"$LAN_DEV"/brif 2>/dev/null); do
		[ -e "/sys/class/net/$dev" ] && install_prog "$dev" "$lan"
	done
	touch "$stamp"
}
check_gw_table() {
	local sum=$POLICY_DIR/gw_switch.sum cur
	[ -r "$sum" ] || return 0
	cur=$(awk -F'|' -v lan="$LAN_PFX" '
		$1 !~ /^[[:space:]]*#/ && NF >= 6 {
			npt = $4
			if (npt == "lan") npt = lan
			if (npt == "pd") next
			sub(/\/[0-9]+$/, "", npt)
			printf "%s|%s\n", $5, npt
		}' "$POLICY_DIR/lines.conf" | sort)
	[ "$cur" = "$(sort "$sum")" ] && return 0
	log 'lines.conf differs from the built tc gateway table; run tools/build-bpf.sh on the build host'
}

# Lines: id|label|iface|npt(pd|lan|<prefix>)|mark|table
load_lines() {
	if [ -s "$POLICY_DIR/lines.conf" ]; then
		awk -F'|' '$1 !~ /^[[:space:]]*#/ && NF >= 6 {
			m = $5; t = $6
			if (m !~ /^0x[0-9a-f]+$/ || t !~ /^[0-9]+$/) exit 1
			printf "%s|%s|%s|%s|%s|%s\n", $1, $2, $3, $4, m, t
		}' "$POLICY_DIR/lines.conf" > "$WORK/lines" || fail 'invalid lines.conf'
	fi
	if [ ! -s "$WORK/lines" ]; then
		echo 'unicom|China Unicom (AS4837) CN|pppoe-wan|pd|0x64|100' > "$WORK/lines"
		echo 'tyo|Sunoaki Network (AS47778) JP, Tokyo|WG_SUNOAKI|lan|0x40|101' >> "$WORK/lines"
	fi
}
resolve_npt() {
	case "$1" in
		pd) printf '%s' "$prefix" ;;
		lan) printf '%s' "$LAN_PFX" ;;
		*) printf '%s' "$1" ;;
	esac
}
# Gateway address of a literal prefix: 2602:2a3:7:dead::/64 -> 2602:2a3:7:dead::1
gateway_addr() {
	case "$1" in
		*::/*) printf '%s1' "${1%/*}" ;;
		*) return 1 ;;
	esac
}
line_field() { awk -F'|' -v id="$1" -v f="$2" '$1 == id { print $f; exit }' "$WORK/lines"; }

# The DN42 gateway is reached through WG_SUNOAKI, where the kernel picks
# 2602:2a3:1:dd::1 as the source for that destination; Sunoaki routes that
# address globally but not back into this tunnel, so the handshake reply never
# arrives.  Pin the LAN prefix address this router already holds on the tunnel.
# The delegated /64 also needs a main-table route: cn2_policy_out marks the
# packet after routing has already chosen WG_SUNOAKI for it.
install_dn42_underlay() {
	local src npt
	[ -e "/sys/class/net/$DN42_IF" ] || return 0
	npt=$(resolve_npt "$(line_field dn42 4)")
	if [ -n "$npt" ] && [ "$npt" != "$LAN_PFX" ]; then
		ip -6 route replace "$npt" dev "$DN42_IF" || log 'DN42 prefix route failed'
	fi
	[ -e /sys/class/net/WG_SUNOAKI ] || { log 'WG_SUNOAKI missing; DN42 endpoint route skipped'; return 0; }
	src=$(printf '%s1' "${LAN_PFX%/*}")
	ip -6 route replace "$DN42_ENDPOINT/128" dev WG_SUNOAKI src "$src" \
		|| log 'DN42 endpoint route failed'
}

load_hosts() {
	ip -6 neigh show dev "$LAN_DEV" 2>/dev/null \
		| awk '$2 == "lladdr" && $4 != "FAILED" && $5 != "FAILED" && $1 !~ /^fe80:/ { print tolower($3) "|" $1 }' \
		| sort > "$WORK/hosts" || fail 'neighbour lookup failed'
}
load_assign() {
	: > "$WORK/assign"
	[ -s "$POLICY_DIR/assign.conf" ] || return 0
	awk -F'|' '
		$1 !~ /^[[:space:]]*#/ && NF == 3 {
			mac = tolower($1)
			if (mac != "*" && mac !~ /^([0-9a-f][0-9a-f]:){5}[0-9a-f][0-9a-f]$/) exit 1
			print mac "|" $2 "|" $3
		}' "$POLICY_DIR/assign.conf" > "$WORK/assign" || fail 'invalid assign.conf'
}
# Custom prefixes are a shared list; a host only gets a rule for prefixes it
# has its own assign row for, other destinations follow the cn/default rules.
load_prefixes() {
	: > "$WORK/prefixes"
	[ -s "$POLICY_DIR/prefixes.conf" ] || return 0
	awk -F'|' '$1 !~ /^[[:space:]]*#/ && $1 != "" { print $1 }' "$POLICY_DIR/prefixes.conf" \
		| awk '
			$1 ~ /^[0-9a-fA-F:]+(\/[0-9]{1,3})?$/ {
				n = split($1, a, "/")
				printf "%03d|%s\n", (n > 1 ? a[2] : 128), $1
			}' | sort -r \
		| cut -d'|' -f2- > "$WORK/prefixes" || fail 'invalid prefixes.conf'
}
assign_line() {
	awk -F'|' -v m="$1" -v s="$2" '$1 == m && $2 == s { print $3; exit }' "$WORK/assign"
}

# Outbound policy: per-host destination -> line. Unmarked packets only, so
# established flows keep the egress recorded by connmark/restore-mark.
# mark_return() sets the packet mark and the connmark, then returns; without
# the explicit return the trailing default rule overwrites the mark.
# The mark is stored in conntrack as well: an ICMPv6 error the router sends back
# is matched to the flow it quotes, and cn2_out copies that connmark into the
# packet mark so the egress program can name the line's gateway.
mark_mask_not() { printf '0x%x' $((0xffffffff ^ $1)); }
mark_return() {
	local match=$1 mark=$2 cond
	cond=${match:+$match }
	printf '\t\t%smeta mark set %s\n' "$cond" "$mark"
	printf '\t\t%sct mark set ct mark & %s | %s\n' "$cond" "$(mark_mask_not "$mark")" "$mark"
	printf '\t\t%sreturn\n' "$cond"
}
# DN42 sits inside fd00::/8.  Tailscale's own ULA is a subset of it and its
# socket mark (0x80000) has an empty low byte, so the chain entry cannot filter
# it; name it here instead.  A lines.conf without a dn42 row makes this a no-op.
emit_dn42_policy() {
	local mark
	mark=$(line_field dn42 5)
	[ -n "$mark" ] || return 0
	printf '\t\tip6 daddr %s return\n' "$TAILSCALE_V6"
	mark_return "ip6 daddr $DN42_V6" "$mark"
}
emit_policy() {
	local mac addr lid mark global_cn global_any cprefix
	printf '\t\tmeta mark & 0xff != 0 return\n'
	global_cn=$(assign_line '*' cn)
	global_any=$(assign_line '*' default)
	# Per-host custom prefixes keep their priority over every default.
	while IFS='|' read -r mac addr; do
		[ -n "$addr" ] || continue
		while IFS= read -r cprefix; do
			[ -n "$cprefix" ] || continue
			lid=$(assign_line "$mac" "$cprefix")
			[ -n "$lid" ] || continue
			mark=$(line_field "$lid" 5)
			[ -n "$mark" ] || continue
			mark_return "ip6 saddr $addr ip6 daddr $cprefix" "$mark"
		done < "$WORK/prefixes"
	done < "$WORK/hosts"
	# DN42 must come before the per-host default, which has no destination
	# condition and would otherwise claim every DN42 flow for its own line.
	emit_dn42_policy
	while IFS='|' read -r mac addr; do
		[ -n "$addr" ] || continue
		lid=$(assign_line "$mac" cn)
		[ -n "$lid" ] || lid="$global_cn"
		mark=$(line_field "$lid" 5)
		[ -n "$mark" ] && mark_return "ip6 saddr $addr ip6 daddr @$IPSET" "$mark"
		lid=$(assign_line "$mac" default)
		[ -n "$lid" ] || lid="$global_any"
		mark=$(line_field "$lid" 5)
		[ -n "$mark" ] && mark_return "ip6 saddr $addr" "$mark"
	done < "$WORK/hosts"
	mark=$(line_field "$global_cn" 5)
	[ -n "$mark" ] && mark_return "ip6 daddr @$IPSET" "$mark"
	mark=$(line_field "$global_any" 5)
	[ -n "$mark" ] && mark_return "" "$mark"
}
# Locally generated traffic keeps its existing routing: only CN destinations
# are pinned to the CN line here, everything else follows the main table.
emit_policy_out() {
	local mark
	printf '\t\tmeta mark & 0xff != 0 return\n'
	mark=$(line_field "$(assign_line '*' cn)" 5)
	emit_dn42_policy
	[ -n "$mark" ] && mark_return "ip6 daddr @$IPSET" "$mark"
}

# The block is committed before the route loop, so any failure after it
# leaves cn2_block rejecting all CN traffic.  Check every condition the route
# loop can fail on while the running rules are still untouched.
preflight() {
	local id label iface npt mark table idx=0
	while IFS='|' read -r id label iface npt mark table; do
		[ -n "$table" ] || continue
		[ -e "/sys/class/net/$iface" ] || fail "line $id: interface $iface missing"
		if ip -6 rule show | grep -q "^$((RULE_BASE + idx)):"; then
			ip -6 rule show | grep -q "^$((RULE_BASE + idx)):.*fwmark $mark lookup" \
				|| fail "line $id: priority $((RULE_BASE + idx)) occupied"
		fi
		idx=$((idx + 1))
	done < "$WORK/lines"
}

emit_set() {
	printf '\tset %s {\n\t\ttype ipv6_addr\n\t\tflags interval\n\t\tauto-merge\n\t\telements = {\n' "$IPSET"
	awk 'BEGIN { first = 1 }
		{ if (!first) printf ",\n"; printf "\t\t\t%s", $0; first = 0 }
		END { printf "\n" }' "$WORK/chnv6"
	printf '\t\t}\n\t}\n'
}

# nft only accepts a constant right operand in "|", so the connmark/packet-mark
# round trip is written as one rule per mark instead of masking in ct mark.
emit_mark_list() {
	{ awk -F'|' '{ print $5 }' "$WORK/lines"; printf '%s\n' "$NATIVE_MARK"; } | sort -u
}
# Copy the connmark's line byte into the packet mark for established flows.
emit_pre_restore() {
	local mark
	for mark in $(emit_mark_list); do
		printf '\t\tct state established,related ct mark & 0xff == %s meta mark set meta mark & 0xffffff00 | %s\n' \
			"$mark" "$mark"
	done
}
# Record the packet mark in the connmark so reply traffic keeps the line.  Only
# the marks configured in lines.conf are recognised: nft needs a constant right
# operand in "|", so there is one rule per mark instead of a masked copy.
emit_post_restore() {
	local mark
	for mark in $(emit_mark_list); do
		printf '\t\tmeta mark & 0xff == %s ct mark set ct mark & 0xffffff00 | %s\n' "$mark" "$mark"
	done
}

# Build the complete nft ruleset.  $1 is 1 while the safety block rejects CN
# destinations, 0 once routing and policy rules are in place.
build_table() {
	local blocked="$1" out="$2" id label iface npt mark table gw resolved
	{
		printf 'table ip6 %s {\n' "$NF_TABLE"
		emit_set

		printf '\tchain cn2_pre {\n\t\ttype filter hook prerouting priority -150; policy accept;\n'
		if [ "$active" = 1 ]; then
			emit_pre_restore
			while IFS='|' read -r id label iface npt mark table; do
				resolved=$(resolve_npt "$npt")
				[ -n "$resolved" ] || continue
				if [ "$resolved" = "$LAN_PFX" ]; then
					printf '\t\tiifname "%s" ct state new ct mark set ct mark & 0xffffff7f | %s\n' "$iface" "$NATIVE_MARK"
				else
					printf '\t\tiifname "%s" ip6 daddr %s ct state new ct mark set ct mark & %s | %s\n' \
						"$iface" "$resolved" "$(mark_mask_not "$mark")" "$mark"
					printf '\t\tiifname "%s" ip6 daddr %s meta mark set %s\n' "$iface" "$resolved" "$mark"
				fi
			done < "$WORK/lines"
			printf '\t\tiifname "%s" ct mark & 0x80 == 0x80 return\n' "$LAN_DEV"
			printf '\t\tiifname "%s" jump cn2_policy\n' "$LAN_DEV"
		fi
		printf '\t}\n'

		printf '\tchain cn2_policy {\n'
		[ "$active" = 1 ] && emit_policy
		printf '\t}\n'

		printf '\tchain cn2_out {\n\t\ttype route hook output priority -150; policy accept;\n'
		if [ "$active" = 1 ]; then
			printf '\t\tct mark & 0x80 == 0x80 return\n'
			printf '\t\tjump cn2_policy_out\n'
			while IFS='|' read -r id label iface npt mark table; do
				[ "$(resolve_npt "$npt")" != "$prefix" ] || continue
				printf '\t\tmeta l4proto ipv6-icmp ct mark & 0xff == %s meta mark set %s\n' "$mark" "$mark"
			done < "$WORK/lines"
		fi
		printf '\t}\n'

		printf '\tchain cn2_policy_out {\n'
		[ "$active" = 1 ] && emit_policy_out
		printf '\t}\n'

		printf '\tchain cn2_nat_pre {\n\t\ttype nat hook prerouting priority -110; policy accept;\n'
		if [ "$active" = 1 ]; then
			while IFS='|' read -r id label iface npt mark table; do
				gw=$(gateway_addr "$npt" || true)
				[ -n "$gw" ] && printf '\t\tip6 daddr %s return\n' "$gw"
				resolved=$(resolve_npt "$npt")
				[ -n "$resolved" ] || continue
				[ "$resolved" = "$LAN_PFX" ] && continue
				printf '\t\tiifname "%s" ip6 daddr %s dnat ip6 prefix to %s\n' "$iface" "$resolved" "$LAN_PFX"
			done < "$WORK/lines"
		fi
		printf '\t}\n'

		printf '\tchain cn2_nat_post {\n\t\ttype nat hook postrouting priority 90; policy accept;\n'
		if [ "$active" = 1 ]; then
			while IFS='|' read -r id label iface npt mark table; do
				resolved=$(resolve_npt "$npt")
				[ -n "$resolved" ] || continue
				[ "$resolved" = "$LAN_PFX" ] && continue
				printf '\t\tip6 saddr %s oifname "%s" meta mark %s snat ip6 prefix to %s\n' \
					"$LAN_PFX" "$iface" "$mark" "$resolved"
			done < "$WORK/lines"
		fi
		printf '\t}\n'

		printf '\tchain cn2_forward {\n\t\ttype filter hook forward priority -10; policy accept;\n'
		printf '\t\tjump cn2_block\n'
		if [ "$active" = 1 ]; then
			printf '\t\toifname "%s" ip6 saddr %s ip6 daddr @%s accept\n' "$WAN_DEV" "$LAN_PFX" "$IPSET"
			printf '\t\tiifname "%s" ip6 daddr %s accept\n' "$WAN_DEV" "$LAN_PFX"
		fi
		printf '\t}\n'

		printf '\tchain cn2_output {\n\t\ttype filter hook output priority -10; policy accept;\n'
		printf '\t\tjump cn2_block\n'
		printf '\t}\n'

		printf '\tchain cn2_block {\n'
		if [ "$blocked" = 1 ]; then
			printf '\t\tip6 daddr @%s reject with icmpv6 type admin-prohibited\n' "$IPSET"
		fi
		printf '\t}\n'

		printf '\tchain cn2_post {\n\t\ttype filter hook postrouting priority -150; policy accept;\n'
		if [ "$active" = 1 ]; then
			emit_post_restore
		fi
		printf '\t}\n'

		printf '}\n'
	} > "$out"
}

# nft rejects "delete table" when the table is absent, so only prepend the
# delete when there is an existing table to replace.
replace_table() {
	local src="$1" full="$WORK/table.full"
	: > "$full"
	if nft list table ip6 "$NF_TABLE" >/dev/null 2>&1; then
		printf 'delete table ip6 %s\n' "$NF_TABLE" >> "$full"
	fi
	cat "$src" >> "$full"
	nft -c -f "$full" 2>"$WORK/nft.err" \
		|| fail "validation failed: $src: $(cat "$WORK/nft.err")"
	nft -f "$full" 2>"$WORK/nft.err" \
		|| fail "commit failed: $src: $(cat "$WORK/nft.err")"
}

write_state() {
	{
		printf 'prefix=%s\n' "${prefix:-}"
		printf 'gateway=%s\n' "${gateway:-}"
		printf 'active=%s\n' "$active"
		printf 'lan=%s\n' "$LAN_PFX"
		while IFS='|' read -r id label iface npt mark table; do
			printf 'line_%s=%s\n' "$id" "$(resolve_npt "$npt")"
			gw=$(gateway_addr "$npt" || true)
			[ -n "$gw" ] && printf 'gwa_%s=%s|%s\n' "$id" "$iface" "$gw"
		done < "$WORK/lines"
	} > "$WORK/state" && mv "$WORK/state" /var/run/cn-split-v6.state
}

main() {
	trap cleanup EXIT
	trap 'exit 1' HUP INT TERM
	exec 9>/var/lock/cn-split-v6.lock || exit 1
	flock -n 9 || exit 0
	WORK=$(mktemp -d /tmp/cn-split-v6.XXXXXX) || fail 'mktemp failed'

	[ -s /etc/chnv6.ipset ] || fail 'chnv6 snapshot missing'
	awk 'NF != 3 || $1 != "add" || $2 != "chnv6" || $3 !~ /^[0-9a-fA-F:]+\/[0-9]{1,3}$/ { exit 1 }' \
		/etc/chnv6.ipset || fail 'invalid chnv6 snapshot'
	awk '{ print $3 }' /etc/chnv6.ipset > "$WORK/chnv6" || fail 'chnv6 snapshot unreadable'

	prefix=
	gateway=
	active=0
	if discover_pd; then
		gateway=$(ip -6 route show default dev "$WAN_DEV" | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')
		active=1
	fi

	load_lines
	load_hosts
	load_assign
	load_prefixes
	install_dn42_underlay

	[ -r /var/run/cn-split-v6.state ] && cp /var/run/cn-split-v6.state "$WORK/state.old"
	write_state

	preflight
	build_table 1 "$WORK/table.blocked"
	replace_table "$WORK/table.blocked"
	# Stateless NOTRACK breaks conntrack for NETMAP; drop the old table.
	nft list tables 2>/dev/null | grep -qx 'table ip6 cn_split_v6_notrack' \
		&& nft delete table ip6 cn_split_v6_notrack

	if [ "$active" = 1 ]; then
		idx=0
		while IFS='|' read -r id label iface npt mark table; do
			[ -n "$table" ] || continue
			ip -6 route replace "$LAN_PFX" dev "$LAN_DEV" table "$table" || fail "LAN route in table $table failed"
			linegw=$(ip -6 route show default dev "$iface" | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')
			if [ -n "$linegw" ]; then
				ip -6 route replace default via "$linegw" dev "$iface" table "$table" || fail "default route in table $table failed"
			else
				ip -6 route replace default dev "$iface" table "$table" || fail "default route in table $table failed"
			fi
			ensure_rule $((RULE_BASE + idx)) "$mark" "$table"
			gw=$(gateway_addr "$npt" || true)
			if [ -n "$gw" ]; then
				ip -6 addr replace "$gw/128" dev "$iface" || fail "gateway $gw on $iface failed"
				printf '%s|%s\n' "$iface" "$gw" >> "$WORK/gw.cur"
			fi
			idx=$((idx + 1))
		done < "$WORK/lines"
		if [ -r "$WORK/state.old" ]; then
			while IFS='=' read -r key val; do
				case "$key" in
					gwa_*)
						grep -qxF -- "$val" "$WORK/gw.cur" 2>/dev/null && continue
						oiface=${val%%|*}
						oaddr=${val#*|}
						ip -6 addr del "$oaddr/128" dev "$oiface" 2>/dev/null || true
						;;
				esac
			done < "$WORK/state.old"
		fi
		# 0x8 belonged to the previous single-line inbound mark
		ip -6 rule show | grep -q '^490:.*fwmark 0x8/' && ip -6 rule del priority 490 fwmark 0x8/0x8 2>/dev/null
		build_table 0 "$WORK/table.final"
		replace_table "$WORK/table.final"
		load_tc_programs
		check_gw_table
		log "active: $prefix via $gateway; lines $(cut -d'|' -f1 "$WORK/lines" | tr '\n' ',' ) hosts $(wc -l < "$WORK/hosts")"
	else
		# Keep the table/default for Tailscale; CN traffic is blocked before routing.
		log 'no preferred native leg; owned translation/marking cleared, CN blocked'
	fi
}

main "$@"
