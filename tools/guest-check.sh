#!/bin/sh
# Boot the built image's rootfs on the ImmortalWrt armsr/armv8 kernel and run
# its own cn-split-v6.sh inside a chroot, then dump the DN42 rules.
#
# The image kernel is mt7981-only: it has no virtio, no pl011 and no AHCI, so it
# cannot boot on QEMU's virt machine.  The armsr kernel comes from the same
# 24.10.7 tree with the same GCC 13.3 and musl, reports the same 6.6.159
# vermagic, and carries the virtio drivers this test needs.
#
# Usage: sh tools/guest-check.sh <path-to-squashfs-sysupgrade.bin> <workdir>
#
# Needs: qemu-system-aarch64, unsquashfs, mkfs.ext4, python3 with pexpect, curl.
set -eu
IMAGE=${1:?usage: guest-check.sh <sysupgrade.bin> <workdir>}
WORK=${2:?usage: guest-check.sh <sysupgrade.bin> <workdir>}
REL=https://downloads.immortalwrt.org/releases/24.10.7/targets/armsr/armv8
mkdir -p "$WORK"
cd "$WORK"

fetch() {
	[ -f "$2" ] || curl -fsSL --retry 3 --max-time 300 -o "$2" "$1"
}
fetch "$REL/immortalwrt-24.10.7-armsr-armv8-generic-kernel.bin" kernel.bin
fetch "$REL/immortalwrt-24.10.7-armsr-armv8-rootfs.cpio.gz" rootfs.cpio.gz

[ -f root.squashfs ] || {
	mkdir -p unpack
	tar -xf "$IMAGE" -C unpack
	mv unpack/sysupgrade-*/root root.squashfs
}
[ -f sys.img ] || {
	rm -rf armsr && mkdir armsr && gunzip -c rootfs.cpio.gz > r.cpio
	(cd armsr && cpio -idm --quiet < ../r.cpio)
	mkdir -p shim
	printf '#!/bin/sh\ncase "$1" in call) cat <<JSON\n%s\nJSON\n;; *) exit 0;; esac\n' \
		'{"interface":[{"interface":"wan","up":true,"l3_device":"pppoe-wan","ipv6-prefix":[{"address":"2408:8252:810:a400::","mask":56,"preferred":3600}]},{"interface":"lan","up":true,"l3_device":"br-lan"}]}' > shim/ubus
	chmod 755 shim/ubus
	truncate -s 1G sys.img
	mkfs.ext4 -q -F -d armsr sys.img
	debugfs -w -R "mkdir /vm_shim" sys.img >/dev/null 2>&1 || true
	debugfs -w -R "write shim/ubus /vm_shim/ubus" sys.img >/dev/null 2>&1 || true
}
[ -f part.img ] || {
	truncate -s 256M part.img
	mkfs.ext4 -q -F part.img
	debugfs -w -R "write root.squashfs /root.squashfs" part.img >/dev/null 2>&1
}

cat > run.py <<'PY'
import pexpect, sys
c = pexpect.spawn(
    "qemu-system-aarch64 -M virt -cpu cortex-a53 -smp 2 -m 1024 -nographic "
    "-kernel kernel.bin "
    "-drive file=sys.img,if=none,id=d0,format=raw -device virtio-blk-pci,drive=d0 "
    "-drive file=part.img,if=none,id=d1,format=raw -device virtio-blk-pci,drive=d1 "
    "-netdev user,id=n0 -device virtio-net-pci,netdev=n0 "
    "-append 'console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw' -no-reboot",
    timeout=60, encoding='utf-8', codec_errors='replace')
c.logfile = open('/tmp/guest-check.log', 'w')
c.expect("Please press Enter to activate this console", timeout=300)
c.sendline("")
c.expect("# ", timeout=120)
def run(cmd, wait=300):
    c.sendline(cmd); c.expect("# ", timeout=wait)
run("mkdir -p /tmp/img /tmp/up /tmp/rw; mount -t ext4 /dev/vdb /tmp/img")
run("mount -t tmpfs tmpfs /tmp/up; mkdir -p /tmp/up/u /tmp/up/w")
run("mount -t squashfs -o loop /tmp/img/root.squashfs /tmp/rw")
run("mount -t overlay overlay -o lowerdir=/tmp/rw,upperdir=/tmp/up/u,workdir=/tmp/up/w /tmp/rw")
run("mkdir -p /tmp/rw/var/lock /tmp/rw/var/run /tmp/rw/tmp /tmp/rw/run /tmp/rw/proc /tmp/rw/sys /tmp/rw/dev")
run("mount --bind /proc /tmp/rw/proc; mount --bind /sys /tmp/rw/sys; mount --bind /dev /tmp/rw/dev")
run("cp /vm_shim/ubus /tmp/rw/usr/bin/ubus; chmod 755 /tmp/rw/usr/bin/ubus")
for m in ("nf_tables nf_conntrack nf_defrag_ipv6 nf_defrag_ipv4 nft_ct nft_chain_nat "
          "nf_nat nft_nat nft_meta nft_masq nft_redir nft_reject nft_reject_ipv6 "
          "nft_reject_inet nf_reject_ipv6 macvlan").split():
    run("modprobe %s 2>/dev/null; true" % m, wait=60)
run("ip link add link eth0 name DN42_WG type macvlan mode bridge; ip link set DN42_WG up; ip link set eth0 up")
# The virt machine has one NIC.  Give the script the three device names it
# expects as macvlans over it, so its route code has somewhere to point.
run("ip link add link eth0 name pppoe-wan type macvlan mode bridge; ip link set pppoe-wan up")
# netifd's br-lan has no member port here and stays operstate down; replace it.
run("i=0; while [ ! -e /sys/class/net/br-lan ] && [ $i -lt 60 ]; do sleep 1; i=$((i+1)); done; "
    "ip link set br-lan down 2>/dev/null; ip link del br-lan 2>/dev/null; "
    "ip link add link eth0 name br-lan type macvlan mode bridge; ip link set br-lan up; "
    "ip -br link show br-lan", wait=180)
run("ip -6 addr add 2602:2a3:12:dead::1/64 dev br-lan")
run("echo 'unicom|China Unicom (AS4837) CN|eth0|2602:2a3:99:dead::/64|0x64|100' > /tmp/rw/etc/cn-split-v6/lines.conf")
run("echo 'tyo|Sunoaki Network (AS47778) JP, Tokyo|eth0|lan|0x40|101' >> /tmp/rw/etc/cn-split-v6/lines.conf")
run("echo 'dn42|DN42 Network (fd68:91ed:19ac::/48)|DN42_WG|fd68:91ed:19ac:b1ae::/64|0x4a|103' >> /tmp/rw/etc/cn-split-v6/lines.conf")
run("cat /tmp/rw/etc/cn-split-v6/lines.conf")
run("chroot /tmp/rw /bin/sh /etc/cn-split-v6.sh; echo SCRIPT_RC=$?", wait=600)
run("chroot /tmp/rw /usr/sbin/nft list tables")
run("chroot /tmp/rw /usr/sbin/nft list chain ip6 cn_split_v6 cn2_policy | grep fd00")
run("chroot /tmp/rw /usr/sbin/nft list chain ip6 cn_split_v6 cn2_nat_pre | grep fd68")
run("chroot /tmp/rw /usr/sbin/nft list chain ip6 cn_split_v6 cn2_nat_post | grep fd68")
run("chroot /tmp/rw /usr/sbin/nft list chain ip6 cn_split_v6 cn2_post | grep -c 'ct mark set'")
c.sendline("exit")
PY

python3 run.py
sed 's/\r//g' /tmp/guest-check.log
