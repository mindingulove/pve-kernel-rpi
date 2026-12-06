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
# Keep board boot drivers and page size from the Pi defconfig. Enable host
# features shared with PVE without forcing lockdown on the running system.
host_builtin=(
  KSM TRANSPARENT_HUGEPAGE TRANSPARENT_HUGEPAGE_MADVISE
  SECURITY_APPARMOR SECURITY_YAMA SECURITY_LOCKDOWN_LSM SECURITY_LOCKDOWN_LSM_EARLY
  MODULE_SIG MODULE_SIG_ALL MODULE_SIG_SHA512 MEMCG SWAP CGROUP_HUGETLB
  SECURITY_APPARMOR_HASH SECURITY_APPARMOR_EXPORT_BINARY SECCOMP_FILTER USER_NS
  CGROUP_MISC CGROUP_DMEM CGROUP_RDMA FANOTIFY_ACCESS_PERMISSIONS
  CEPH_FS_POSIX_ACL CEPH_FS_SECURITY_LABEL CEPH_FSCACHE NFS_FSCACHE
  CEPH_LIB_USE_DNS_RESOLVER NFS_V4_1_MIGRATION QUOTA_NETLINK_INTERFACE
  INTEGRITY IMA VIRTIO_MENU
  HUGETLBFS INFINIBAND_ADDR_TRANS CIFS_SMB_DIRECT VFIO_GROUP VFIO_CONTAINER
)
host_modules=(
  BLK_DEV_UBLK VFIO VFIO_PCI INFINIBAND RDMA_RXE
  CEPH_FS BLK_DEV_RBD BLK_DEV_NBD BCACHE OPENVSWITCH VXLAN
  DM_THIN_PROVISIONING BTRFS_FS TARGET_CORE VHOST_SCSI
  VIRTIO_PCI VIRTIO_MMIO VIRTIO_BLK VIRTIO_NET VIRTIO_BALLOON VIRTIO_FS
  VIRTIO_CONSOLE VIRTIO_VSOCKETS TCG_VTPM_PROXY NET_ACT_BPF NET_ACT_CT
  NET_ACT_VLAN NET_ACT_TUNNEL_KEY
)
for symbol in "${host_builtin[@]}"; do scripts/config --enable "$symbol"; done
for symbol in "${host_modules[@]}"; do scripts/config --module "$symbol"; done
scripts/config --disable TRANSPARENT_HUGEPAGE_ALWAYS --disable MODULE_SIG_FORCE \
  --enable LOCK_DOWN_KERNEL_FORCE_NONE --disable VFIO_NOIOMMU \
  --set-str MODULE_SIG_KEY certs/signing_key.pem --set-str LSM lockdown,yama,integrity,apparmor,ima
make olddefconfig
for symbol in "${host_builtin[@]}"; do
  grep -qx "CONFIG_${symbol}=y" .config || { echo "Missing built-in: $symbol" >&2; exit 1; }
done
for symbol in "${host_modules[@]}" VFIO_IOMMU_TYPE1; do
  grep -Eq "^CONFIG_${symbol}=[ym]$" .config || { echo "Missing feature: $symbol" >&2; exit 1; }
done
grep -qx 'CONFIG_LSM="lockdown,yama,integrity,apparmor,ima"' .config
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
# Use Linux's own external-module header packager and compile a real module
# against the staged headers, independent of the original source tree.
headers="$out/usr/src/linux-headers-$release"
srctree=. SRCARCH=arm64 CC="${CROSS_COMPILE:-}gcc" HOSTCC=gcc MAKE=make \
  scripts/package/install-extmod-build "$headers"
install -m644 .config "$headers/.config"
ln -s "/usr/src/linux-headers-$release" "$out/lib/modules/$release/build"
probe="$work/header-test"
mkdir "$probe"
printf '%s\n' 'obj-m := probe.o' > "$probe/Makefile"
printf '%s\n' '#include <linux/module.h>' 'MODULE_LICENSE("GPL");' > "$probe/probe.c"
make -C "$headers" M="$probe" modules
[[ $(modinfo -F vermagic "$probe/probe.ko" | cut -d' ' -f1) == "$release" ]]

# Build the same ZFS source and Debian patch series pinned by pve-kernel.
zpkg="$work/zfs-packaging"
git init -q "$zpkg"
zrev=$(git -C "$work/packaging" rev-parse HEAD:submodules/zfsonlinux)
git -C "$zpkg" fetch -q --depth=1 https://git.proxmox.com/git/zfsonlinux.git "$zrev"
git -C "$zpkg" checkout -q FETCH_HEAD
zsrc="$work/pkg-zfs"
git init -q "$zsrc"
upstream_zfs=$(git -C "$zpkg" rev-parse HEAD:upstream)
git -C "$zsrc" fetch -q --depth=1 https://github.com/openzfs/zfs.git "$upstream_zfs"
git -C "$zsrc" checkout -q FETCH_HEAD
cp -a "$zpkg/debian" "$zsrc/"
while read -r file; do
  patch --batch --forward -d "$zsrc" -p1 < "$zpkg/debian/patches/$file"
done < "$zpkg/debian/patches/series"
(
  cd "$zsrc"
  make -f debian/rules adapt_meta_file
  ./autogen.sh
  ./configure --with-config=kernel --with-linux="$work/linux" --with-linux-obj="$work/linux"
  make -j"${JOBS:-$(nproc)}"
)
for name in spl zfs; do
  dest="$out/lib/modules/$release/extra/$name.ko"
  install -Dm644 "$zsrc/module/$name.ko" "$dest"
  scripts/sign-file sha512 certs/signing_key.pem certs/signing_key.x509 "$dest"
  [[ $(modinfo -F vermagic "$dest" | cut -d' ' -f1) == "$release" ]]
  [[ -n $(modinfo -F signer "$dest") ]]
done
depmod -b "$out" "$release"
modprobe --show-depends -d "$out" -S "$release" zfs

install -m644 arch/arm64/boot/Image "$out/boot/$image"
install -m644 "arch/arm64/boot/dts/broadcom/$board.dtb" "$out/boot/"
install -m644 arch/arm/boot/dts/overlays/*.dtbo "$out/boot/overlays/" 2>/dev/null || install -m644 arch/arm64/boot/dts/overlays/*.dtbo "$out/boot/overlays/"
install -m644 .config "$out/config-$release"
# Record every remaining configuration difference against the pinned PVE
# ARM64 settings. Keep the server reference separate from the Pi config.
reference="$work/pve-arm64.config"
python3 debian/scripts/misc/annotations --arch arm64 --export > "$reference"
for options in common arm64; do
  while read -r -a args; do
    [[ ${#args[@]} -gt 0 && ${args[0]} != '#' ]] || continue
    scripts/config --file "$reference" "${args[@]}"
  done < "$work/packaging/debian/rules.d/config-$options.opts"
done
scripts/diffconfig "$reference" .config > "$out/config-differences-$release.txt"
tar --owner=0 --group=0 --numeric-owner -C "$out" -czf "$repo/dist/$1-$release.tar.gz" .
