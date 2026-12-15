#!/bin/sh
# Verify a downloaded build: manifest packages, kernel modules, sysctl files.
# Usage: sh verify-artifacts.sh <dir-with-bin/targets/mediatek/filogic>
set -eu
BASE="$1"
FF="$BASE/bin/targets/mediatek/filogic"
[ -d "$FF" ] || { echo "no filogic dir under $BASE" >&2; exit 1; }

manifest=$(ls "$FF"/*.manifest | head -1)
echo "manifest: $manifest"
for pkg in kmod-sched kmod-sched-core kmod-sched-bpf kmod-tcp-bbr kmod-zram kmod-lib-lzo zram-swap; do
	grep -qE "^${pkg} - " "$manifest" \
		&& echo "  ok   $pkg" \
		|| { echo "  MISS $pkg"; exit 1; }
done

work=$(mktemp -d /tmp/verify.XXXXXX)
trap 'rm -rf "$work"' EXIT
image=$(ls "$FF"/*squashfs-sysupgrade.bin | head -1)
tar -xf "$image" -C "$work"
unsquashfs -q -ignore-errors -d "$work/rootfs" "$work"/sysupgrade-*/root >/dev/null 2>&1 || true
rootfs="$work/rootfs"
moddir=$(ls -d "$rootfs"/lib/modules/*/ | head -1)
echo "modules: $moddir"

for mod in sch_fq tcp_bbr zram zsmalloc nft_ct nft_nat nft_masq nft_reject_ipv6; do
	[ -f "$moddir/$mod.ko" ] \
		&& echo "  ok   $mod.ko" \
		|| { echo "  MISS $mod.ko"; exit 1; }
done
for mod in lzo.ko lzo-rle.ko lzo_compress.ko lzo_decompress.ko; do
	grep -qx "$mod" "$moddir/modules.builtin" \
		&& echo "  ok   builtin $mod" \
		|| { echo "  MISS builtin $mod"; exit 1; }
done

for f in etc/sysctl.d/11-cn-sysctl.conf etc/sysctl.d/12-tcp-bbr.conf \
         etc/sysctl.d/99-local-tcp.conf etc/cn-split-v6.sh etc/chnv6.ipset \
         etc/nftables.d/10-cn-edge.nft; do
	[ -f "$rootfs/$f" ] && echo "  ok   $f" || { echo "  MISS $f"; exit 1; }
done

# A key this kernel lacks makes BusyBox sysctl stop at that line, so every line
# of a file we ship must apply.  Upstream files (kmod-nf-conntrack's
# 11-nf-conntrack.conf) may end with a key 6.6 dropped; -e skips it.
for f in etc/sysctl.d/11-cn-sysctl.conf etc/sysctl.d/99-local-tcp.conf; do
	bad=$(grep -hoE '^[a-z0-9_.]+' "$rootfs/$f" | sort -u \
		| grep -E 'net\.bridge\.|nf_conntrack_helper$' || true)
	if [ -n "$bad" ]; then
		echo "$f has keys this kernel lacks:"; printf '  %s\n' $bad; exit 1
	fi
	echo "  ok   $f has only keys this kernel provides"
done

[ -L "$rootfs/etc/rc.d/S15zram" ] && echo "  ok   zram enabled at boot" \
	|| { echo "  MISS zram boot link"; exit 1; }

grep -q "zram_size_mb '128'" "$rootfs/etc/config/system" \
	&& echo "  ok   zram_size_mb 128" || { echo "  MISS zram_size_mb"; exit 1; }

echo "artifacts verified"
