# Boot architecture (x86_64: BIOS + UEFI)

alpine-anywhere installs an immutable A/B system that boots on **both** legacy
BIOS and UEFI firmware. The selection is driven by one piece of state, mirrored
into each firmware's bootloader, so a slot switch or auto-rollback is honoured
whichever way the machine boots.

## Partition layout (GPT)

| # | Name  | FS    | Role |
|---|-------|-------|------|
| 1 | boot  | ext4  | kernels (`vmlinuz-A/B`), initramfs, `extlinux/` (BIOS) + `grub/` (UEFI), `slots.meta`, `current_slot` |
| 2 | slota | raw   | squashfs root image, slot A (optionally dm-verity) |
| 3 | slotb | raw   | squashfs root image, slot B |
| 4 | data  | ext4  | persistent overlay (optional) |
| last | esp | FAT32 | EFI System Partition (x86 UEFI only) |

The ESP is appended **last** so partitions 1-4 never renumber; `init.aa` and the
A/B logic key off the fixed boot/slotA/slotB/data numbers. RPi has no ESP (its
firmware reads the FAT boot partition directly).

## BIOS path

- Part 1 carries the GPT `legacy_boot` attribute; `gptmbr.bin` in the protective
  MBR chainloads its `extlinux` VBR.
- `extlinux/extlinux.conf` selects the slot via `DEFAULT alpine-A|B`.

## UEFI path

- A GRUB-EFI core is installed to the firmware **removable/fallback** path,
  `ESP:/EFI/BOOT/BOOTX64.EFI`, via `grub-install --removable --no-nvram`. No
  NVRAM boot entry is created, so it boots on cloud firmware whose NVRAM is
  reset or absent (e.g. Hetzner Cloud).
- The core embeds the modules needed to reach its prefix on the **ext4** boot
  partition (notably `ext2`), then reads `ALPINE_BOOT/grub/grub.cfg`. That config
  defines the A/B menuentries (same kernels, `root=PARTUUID`, and kernel options
  as extlinux) and `source`s the active slot from `grub/grub_aa_default.cfg`.

## A/B selection: one switch, two bootloaders

Every place that changes the boot slot updates **both** configs on the (ext4)
boot partition in the same step:

| Operation | extlinux | GRUB |
|-----------|----------|------|
| install (`install_boot_config` / `write_grub_cfg`) | `DEFAULT alpine-<slot>` | `grub_aa_default.cfg` |
| `aa switch` / upgrade (`switch_slot`) | rewrites `DEFAULT` | rewrites `grub_aa_default.cfg` |
| auto-rollback (`init.aa`, in the initramfs) | rewrites `DEFAULT` | rewrites `grub_aa_default.cfg` |

An upgrade first points both back at the slot that is running, then writes the
other slot, then points them at it: an upgrade interrupted at any point (killed,
power lost) leaves the loader on the running slot, never on a half-written
slot or a half-copied `vmlinuz-<slot>` the boot guard could not reach.

`init.aa` runs in the initramfs **before** the root mount (the patch anchors it
on the `mkdir -p /media/root-ro` line, `lib/install.sh` `wrap_boot_initramfs`),
so it counts a boot whose root then fails to mount. What the Alpine init does
next, read in mkinitfs 3.14.1-r0 (the version the Alpine 3.24 image build
installs), `/usr/share/mkinitfs/initramfs-init`, sha256
`c82ca6234998699e10920b2b4270743a3a8333f0cfe34386e74da4892f30424b`:

- `panic` is one of the options it parses (`myopts`, line 591; the loop at
  lines 611-632 sets `KOPT_panic=10` from the slot's `panic=10`).
- `recovery_shell` (lines 37-45) exits when `KOPT_panic` is set, instead of
  starting `/bin/busybox sh`. The init is PID 1, so the exit panics the kernel,
  which reboots after 10 s. With or without a console, no shell waits.
- With `overlaytmpfs=yes` (lines 834-849) the squashfs mount (line 841) is not
  checked by itself: `eend $?` (line 860) judges the overlay mount, which
  succeeds over the empty mount point. The init then runs
  `exec switch_root ... /sbin/init` (line 889); with no `/sbin/init` in the new
  root, busybox `switch_root` cannot exec it and exits, which ends PID 1 too.
  If the overlay mount fails instead, `eend` calls `recovery_shell`, which
  exits as above.

So a slot whose squashfs does not mount reboots after 10 s, and its second
unverified boot rolls back. Two cases are not shown by this reading: a
squashfs that mounts but is damaged further in (userspace may hang with PID 1
alive; the verify deadline then reboots it only if its own service runs), and
busybox `switch_root` exiting on a failed exec is read from its source, not
watched on a machine (the bench check "a truncated slot booted once" settles
both). A kernel or initramfs that the firmware loader cannot load never reaches
`init.aa`; there is no fallback entry in either loader, which is why the loader
must never point at a slot being written.

Every `aa` command reaches the boot partition through `mount_boot`, under the
lock `/run/aa/boot.lock` (README, "The boot partition lock"), so two commands
never share `/mnt/aa-boot`.

All three write to the boot partition that `init.aa` already mounts, so there is
no second mount and no extra state to keep in sync. A box with no ESP (BIOS-only)
simply has no `grub/` directory, and the GRUB writes are skipped. Conversely, a
GRUB-only box (UEFI without `extlinux/extlinux.conf` or `config.txt`, e.g. a
Hetzner cloud server) is first-class: `switch_slot` and `init.aa` treat the
`grub_aa_default.cfg` write itself as the slot flip.

The GRUB-only persist path is real-node validated (the Hetzner exits, 2026-07-03).
The remaining test gap: the QEMU VM integration matrix (`spec/integration/vm/`)
still boots BIOS/extlinux only, so the GRUB-only (UEFI, no extlinux.conf) layout
is covered by unit specs plus manual on-box validation, not an automated boot
test. Extending the VM matrix with a UEFI/GRUB case is the outstanding follow-up.
