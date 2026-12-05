#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  pi4) config=bcm2711_defconfig; board=bcm2711-rpi-4-b; image=kernel8.img ;;
  pi5) config=bcm2712_defconfig; board=bcm2712-rpi-5-b; image=kernel_2712.img ;;
  *) echo "Usage: build.sh pi4|pi5" >&2; exit 2 ;;
esac
repo=$(cd "$(dirname "$0")" && pwd)
if [[ -n ${KERNEL_BUILD_DIR:-} ]]; then
  # A stable source path lets ccache reuse objects containing debug paths.
  work=$KERNEL_BUILD_DIR
  mkdir -- "$work"
else
  work=$(mktemp -d)
fi
trap 'rm -rf "$work"' EXIT
cd "$work"
export ARCH=arm64
if [[ $(uname -m) != aarch64 ]]; then
  export CROSS_COMPILE=aarch64-linux-gnu-
fi
git init -q packaging
git -C packaging fetch -q --depth=1 https://github.com/proxmox/pve-kernel.git cddc93870998a931668b4f07f539c2b181542773
git -C packaging checkout -q FETCH_HEAD
ubuntu=$(git -C packaging rev-parse HEAD:submodules/ubuntu-kernel)
git init -q linux
cd linux
git fetch -q --depth=1 https://git.proxmox.com/git/mirror_ubuntu-kernels.git "$ubuntu"
git checkout -q FETCH_HEAD
for file in "$work"/packaging/patches/kernel/*.patch; do
  patch --batch --forward -p1 < "$file"
done
git add -A
git -c user.name=build -c user.email=build@localhost commit -qm 'Apply Proxmox kernel patches'
git fetch -q --depth=1 https://github.com/gregkh/linux.git 458c6079fc1d41d564c37679c8ace02cd83ee817
upstream=$(git rev-parse FETCH_HEAD)
git fetch -q --depth=1 https://github.com/raspberrypi/linux.git 42d9bb9081f1c55e11abb5cbf4d7bede01d7bdde
pi=$(git rev-parse FETCH_HEAD)
# Keep Proxmox versioning and packaging. Apply Raspberry Pi's downstream
# changes against their common upstream release, including dependent subsystems.
# These files overlap Ubuntu/Proxmox backports; the reviewed patch ports
# their Pi-specific changes to the exact pinned Proxmox sources.
exclude=()
while read -r file; do
  exclude+=(":!$file")
done < <(sed -n 's,^--- a/,,p' "$repo/pi-backports.patch")
# The Pi change to the overlay root path is already incorporated upstream.
exclude+=(":!drivers/of/overlay.c" ":!drivers/net/wireless/broadcom/brcm80211/brcmfmac/p2p.c")
git diff --binary --full-index "$upstream" "$pi" -- . ':!Makefile' ':!debian*' ':!.github' ':!Documentation' "${exclude[@]}" > "$work/pi.patch"
git apply --3way --index "$work/pi.patch"
git apply --index "$repo/pi-backports.patch"
revision=$(git -C "$repo" rev-parse --short=8 HEAD)
make "$config"
scripts/config --set-str LOCALVERSION "-pve-$1-$revision" --disable LOCALVERSION_AUTO --enable KVM --enable PSI --disable PSI_DEFAULT_DISABLED --module SOFT_WATCHDOG --enable NETWORK_SECMARK
# pve-firewall uses the legacy IPv4, IPv6, and bridge table interfaces.
scripts/config --enable NETFILTER_XTABLES_LEGACY
firewall_modules=(
  IP_NF_IPTABLES_LEGACY IP_NF_FILTER IP_NF_RAW IP_NF_MANGLE
  IP6_NF_IPTABLES_LEGACY IP6_NF_FILTER IP6_NF_RAW IP6_NF_MANGLE
  BRIDGE_NF_EBTABLES_LEGACY BRIDGE_EBT_T_FILTER BRIDGE_EBT_T_NAT
  NETFILTER_XT_SET
)
for symbol in "${firewall_modules[@]}"; do
  scripts/config --module "$symbol"
done
make olddefconfig
for symbol in "${firewall_modules[@]}"; do
  grep -Eq "^CONFIG_${symbol}=[ym]$" .config
done
# Proxmox AppArmor network hooks access sk_buff.secmark on both boards.
grep -qx CONFIG_NETWORK_SECMARK=y .config
make -k -j"${JOBS:-$(nproc)}" Image modules dtbs
out="$work/artifact"
mkdir -p "$out/boot/overlays" "$repo/dist"
make INSTALL_MOD_PATH="$out" modules_install
release=$(make -s kernelrelease)
rm -f "$out/lib/modules/$release/build" "$out/lib/modules/$release/source"
install -m644 arch/arm64/boot/Image "$out/boot/$image"
install -m644 "arch/arm64/boot/dts/broadcom/$board.dtb" "$out/boot/"
install -m644 arch/arm/boot/dts/overlays/*.dtbo "$out/boot/overlays/" 2>/dev/null || install -m644 arch/arm64/boot/dts/overlays/*.dtbo "$out/boot/overlays/"
install -m644 .config "$out/config-$release"
tar -C "$out" -czf "$repo/dist/$1-$release.tar.gz" .
