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
  && make defconfig && make download -j8 && make -j"$(nproc)"
```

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
