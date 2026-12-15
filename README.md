# ImmortalWrt for Cudy TR3000 v1 (112 MiB legacy UBI)

ImmortalWrt 24.10.7 firmware for `cudy,tr3000-v1-ubootmod`, keeping the existing
U-Boot/BL2/FIP and using a 112 MiB legacy UBI layout (`0x5c0000 + 0x7000000`)
with `kernel` / `rootfs` / `rootfs_data` volumes. The presets carry the
DN42 WireGuard tunnel (`172.23.2.68/32`, `fd68:91ed:19ac:b1ae::/64`), IPv4
masquerade into `DN42_WG`, nftables NPTv6 split routing with per-line marks,
fullcone NAT and PPE flow offloading on the WAN zone, mosdns on
`127.0.0.1:5335`, and dnsmasq forwarding for `.dn42`, `.neo` and DN42 PTR zones.

## Layout

- `patches/` — patches against ImmortalWrt `v24.10.7`:
  - `001-dts-tr3000-112m-legacy-ubi.patch` — UBI size and volume layout.
  - `002-filogic-tr3000-sysupgrade-tar-and-packages.patch` — `sysupgrade.bin`
    as UBI tar plus the required package set.
  - `003-platform-tr3000-nand-upgrade.patch` — upgrade path via
    `nand_do_upgrade` with `CI_UBIPART="ubi"`.
  - `004-boardd-tr3000-lan-wan.patch` — `eth0` is LAN, `eth1` is WAN.
- `files/` — files overlaid into the image: UCI configs, fw4/nftables rules,
  `cn-split-v6.sh` (nftables), tc BPF objects, mosdns config, `wg-home1-endpoint`,
  hotplug and uci-defaults scripts, and the `www-cn-panel` panel.
- `config/immortalwrt.config` — target/device selection for `make defconfig`.
- `scripts/build-geodata.py` — converts the v2fly `geosite.dat` / `geoip.dat`
  into the plain-text domain and CIDR lists that mosdns 5.3.3 reads.
- `scripts/build-chnv6.sh` — regenerates `files/etc/chnv6.ipset`, the CN IPv6
  prefix snapshot `cn-split-v6.sh` loads at boot.
- `scripts/make-config-tarball.sh` — builds the credential config tarball by
  reading real credentials from the running router over SSH.
- `.github/workflows/build.yml` — builds the image on GitHub Actions and uploads
  `sysupgrade.bin`, `recovery.itb` and `sha256sums`.

## Build

Locally:

```sh
git clone --depth 1 --branch v24.10.7 https://github.com/immortalwrt/immortalwrt.git openwrt
for p in patches/*.patch; do patch -p1 -d openwrt < "$p"; done
mkdir -p openwrt/files && cp -a files/. openwrt/files/
cp config/immortalwrt.config openwrt/.config
cd openwrt && ./scripts/feeds update -a && ./scripts/feeds install -a \
  && make defconfig && make download -j8
cd .. && python3 scripts/build-geodata.py \
  --geosite "$(ls openwrt/dl/dlc.dat.* | head -1)" \
  --geoip "$(ls openwrt/dl/geoip.dat.* | head -1)" \
  --out openwrt/files/etc/mosdns/rule
cd openwrt && make -j"$(nproc)"
```

`scripts/build-geodata.py` has to run after `make download`, because it reads
the v2fly `.dat` files from `openwrt/dl`. The generated lists are what the
image ships; `files/etc/mosdns/rule` holds the last generated set so the
repository stays buildable without network access to the v2fly releases.

The image is `bin/targets/mediatek/filogic/immortalwrt-24.10.7-mediatek-filogic-cudy_tr3000-v1-ubootmod-squashfs-sysupgrade.bin`.

## Flash

Back up the existing MTD partitions and UBI volumes first. Then copy the
`sysupgrade.bin` and generate a config tarball:

```sh
./scripts/make-config-tarball.sh root@192.168.2.1 dist/config.tar.gz
scp immortalwrt-...-sysupgrade.bin dist/config.tar.gz root@192.168.2.1:/tmp/
ssh root@192.168.2.1 'sysupgrade -n -f /tmp/config.tar.gz /tmp/immortalwrt-...-sysupgrade.bin'
```

`scripts/make-config-tarball.sh` reads the PPPoE credentials, WireGuard private
keys, WiFi PSKs and root `authorized_keys` from the running router and fills
only `etc/config/network`, `etc/config/wireless` and
`etc/dropbear/authorized_keys`. No credentials are stored in this repository.
Delete `dist/config.tar.gz` after flashing.

On first boot `95-cn-panel` creates the `uhttpd.cnpanel` instance on 8080 and
`96-mosdns-enable` enables mosdns after the package postinst. The WAN zone has
`flow_offloading`/`flow_offloading_hw` and `fullcone` enabled; the DN42 zone
keeps `masq=0` and gets IPv4 masquerade from `/etc/nftables.d/10-cn-edge.nft`
together with the cn-panel 8080 input filter.

## Tuning

The image carries `kmod-tcp-bbr`, `kmod-sched`, `kmod-zram` (compressor
`lzo-rle`, selected by default), `kmod-lib-lzo` and `zram-swap`; all of them
are built from the same kernel tree as the image, because a module downloaded
from the release `kmods` feed carries the wrong `vermagic` for a locally built
kernel. `kmod-sched` is what provides `sch_fq.ko`: the target's base config
has `CONFIG_NET_SCH_FQ` unset, so without that package the
`default_qdisc=fq` below is rejected and the kernel keeps `pfifo_fast`.

`/etc/config/system` sets `zram_size_mb='128'`, `zram_comp_algo='lzo-rle'` and
`zram_priority='100'`. The upstream formula (`MemTotal / 2048`) would give
242 MiB on this 496 MiB router, which leaves little room for the page cache
that backs the 3127-prefix nft set and the mosdns domain lists; 128 MiB
keeps swap at a quarter of RAM. zram never writes to flash, so the 112 MiB
UBI keeps its write endurance.

`/etc/sysctl.d/99-local-tcp.conf` keeps `default_qdisc=fq` (BBR paces against
it), enables `tcp_mtu_probing` for the PPPoE 1492 and WireGuard 1280/1440
paths, turns off `tcp_slow_start_after_idle`, raises socket buffer maxima
from the 208 KiB kernel default, and sets `vm.swappiness=100` /
`vm.page-cluster=0` for the zram device. `kmod-tcp-bbr` itself installs
`/etc/sysctl.d/12-tcp-bbr.conf` with `tcp_congestion_control=bbr`.

`packet_steering` is already enabled in `files/etc/config/network`; the
`packet_steering` init script distributes flows across the two A53 cores.

No `tc` shaping is configured: the WAN is PPPoE with an unknown rate, and a
shaper without a correct bandwidth estimate hurts more than the default
`fq_codel` on the WAN device. Configure one only after measuring the line;
`kmod-sched-cake` is not installed, so adding cake means adding that package
first.

## Verified with emulation, not on the router

The image was exercised on an x86_64 host three ways: by chrooting into the
extracted squashfs root and running its aarch64 binaries through `qemu-aarch64`
binfmt; by booting an Alpine aarch64 kernel under `qemu-system-aarch64`
(`-M virt -cpu cortex-a53`) with the image's userspace and its own `nft` 1.1.1
on top; and by booting ImmortalWrt's `armsr/armv8` 24.10.7 kernel, which is the
same source tree and vermagic, and running the image's `cn-split-v6.sh` inside
it. The guest checks below ran against a generated dnsmasq config, the ruleset
`cn-split-v6.sh` emits, and shims for `ubus`/`ip`/`wg`:

- `nft -f` of that ruleset, run by the image's own `nft` 1.1.1 inside the
  guest, applies with no diagnostics and lists one `ip6 cn_split_v6` table
  with the 3127 CHN prefixes merged into 2047 set elements,
  `dnat ip6 prefix`/`snat ip6 prefix` pairs for every line and
  `meta mark set 0x4a` for DN42. Earlier builds wrote the
  connmark round trip as `... & 0xffffff00 | ct mark & 0xff`; 1.1.1 rejects a
  non-constant right operand in `|`, so those two rules are now emitted as one
  constant rule per mark in `lines.conf`. The host `nft` 1.1.7 accepts the old
  form, which is why the earlier chroot-only check passed it.

- mosdns 5.3.3 loads the shipped `/etc/mosdns/config.yaml` inside the guest and
  listens on `127.0.0.1:5335`; the config answers `www.baidu.com` from the
  domestic resolver and returns NXDOMAIN for `1rx.io`.
- `dnsmasq --test` accepts the forwarding config: `127.0.0.1#5335` as the
  default server, `172.20.0.53` for `.dn42` and `.neo`, and the four
  `rev_server` entries that serve DN42 PTR records.
- `fw4 check` passes, including `/etc/nftables.d/10-cn-edge.nft`; that file
  also applies cleanly into an `inet` table on its own.
- All three shipped sysctl files apply with `rc=0` and the values stick:
  `default_qdisc=fq`, `tcp_congestion_control=bbr`, `tcp_mtu_probing=1`,
  `rmem_max=4194304`, `swappiness=100`, `page-cluster=0`. BusyBox `sysctl -p`
  stops at the first line it cannot write, so every line of a file we ship was
  checked to be a key this kernel provides.
- `cn-split-v6.sh` builds its table from the shipped `chnv6.ipset`
  (3127 prefixes) and the resulting ruleset is accepted by the image's `nft`:
  DN42 traffic is marked `0x4a`, DNATed into `2602:2a3:12:dead::/64` and
  SNATed back to `fd68:91ed:19ac:b1ae::/64`. A second run in a row is a no-op
  (`rc=0`), and a missing `DN42_WG` stops the script in `preflight` before it
  writes a table or a route.
- `wg-home1-endpoint` keeps a fresh learned endpoint untouched and installs
  the `/128` route with `src 2602:2a3:12:dead::1`.
- The panel CGI reports `"applied": true` for a host whose address appears in
  the policy chain.

`tools/guest-check.sh` reproduces the third run: it downloads the `armsr`
kernel and rootfs, builds an overlay from the image's own squashfs, and runs
the image's `cn-split-v6.sh` inside a chroot. There the image's `nft` 1.1.1
builds `ip6 cn_split_v6` and lists the DN42 rows described above.

That run cannot reproduce the router's interfaces: the virt machine has one
NIC and netifd's bridge never leaves `operstate down`, so `ip -6 route replace`
for the per-line tables fails and the script exits 1 after the table is
written. Only the nft half is meaningful from it; route installation and
anything that depends on a real `br-lan` remain unverified.

Not covered: UBI erase-block writes, first boot of the real kernel, wireless
driver bring-up, PPE hardware offload and fullcone, and any throughput or
latency measurement.
