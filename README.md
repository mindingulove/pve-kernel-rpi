# Proxmox Linux 7.0 for Raspberry Pi 4 and 5

Experimental ARM64 builds based on Proxmox's Ubuntu kernel revision and Proxmox patch series. The workflow applies the Raspberry Pi downstream delta for Linux 7.0.14 and builds separately with the BCM2711 configuration for Pi 4 Model B and BCM2712 configuration for Pi 5. Raspberry Pi has ended maintenance of its 7.0 branch. Use these builds for evaluation.

## First hardware boot

1. Use a spare USB SSD for each test. Shut down the Pi cleanly, disconnect its production disk, and boot the spare using a known-good Raspberry Pi OS kernel first. Confirm the boot and root filesystems both belong to the spare with `findmnt /boot/firmware`, `findmnt /`, and `lsblk`. If using a clone on another Pi, isolate it from the production network to avoid duplicate addresses and guest identities.
2. Extract the artifact into a staging directory. Install the matching modules in the spare's `/lib/modules/<release>/`, run `depmod <release>`, and generate an initramfs for that exact release. Verify that the initramfs and kernel configuration cover the USB storage controller, UAS or USB mass storage, and the root filesystem. OpenZFS requires a module built for the exact kernel before testing ZFS storage.
3. Stage the candidate image, initramfs, board device tree, and overlays in their own boot directory. Keep the working boot files, normal boot configuration, and EEPROM intact. Configure `tryboot.txt` to select the candidate files together, preserving the spare's root partition argument. Check for any existing A/B boot configuration before using file-based tryboot.
4. With physical access or independent remote power control available, request a one-shot test with `sudo reboot '0 tryboot'`. Verify `uname -r`, `findmnt /`, Ethernet, SSH, and CPU, memory and I/O pressure metrics. On a Proxmox test installation, boot a disposable KVM guest and container, check the web API, and exercise any storage drivers required for deployment.
5. If the candidate hangs, power-cycle the Pi. A normal boot should select the working configuration. For immediate production recovery, power down, remove the spare and reconnect the original SSD. Test Pi 4 and Pi 5 separately.

[Raspberry Pi bootloader tryboot documentation](https://www.raspberrypi.com/documentation/computers/raspberry-pi.html#fail-safe-os-updates-tryboot)

## One-shot test on an existing installation

A Pi 4 can also use its existing root filesystem and boot disk for one test. Give the candidate kernel a unique module release and stage its kernel, initramfs, DTB, and overlays under a separate OS prefix on the FAT partition. Derive a separate `tryboot.txt` from the board's working configuration. Before trying it, verify how the firmware resolves each prefixed filename, the initramfs selection, and any `include` directives. Confirm the normal `config.txt`, kernel, initramfs, DTB, and overlays still select the known-good boot. Keep an external copy of the original boot files.

With local power control available, a one-shot reboot selects the alternate configuration. The next normal reboot or power cycle selects the normal configuration again. The shared root filesystem and any attached guest disks retain writes made during the test. An isolated test disk additionally protects against those writes.
