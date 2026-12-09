<p align="center">
  <img src=".github/warren-logo.svg" alt="Warren" width="130"/>
</p>

# alpine-anywhere

Take over a running Linux server over SSH and install an **immutable Alpine
Linux A/B system**: a musl, RAM-overlay root served from a read-only squashfs
slot, with atomic no-reboot upgrades and initramfs auto-rollback. It is the tool
that provisions the Warren exit-node fleet.

It also supports a temporary RAM-only **live** boot (reverts on reboot) and
on-device slot management (`aa status/verify/rollback/switch/upgrade`).

## What it produces

An immutable A/B install (see [`docs/BOOT.md`](docs/BOOT.md) for the boot
architecture):

- Two squashfs root slots (A/B) on raw partitions; the live root is an overlay
  (squashfs `ro` + tmpfs `rw`), so the running system is disposable.
- A FAT/ext4 boot partition holding `vmlinuz-A/B`, initramfs, `slots.meta`,
  `current_slot`, and the bootloader config (extlinux for BIOS, GRUB for UEFI,
  `config.txt` for Raspberry Pi).
- An initramfs **boot-guard** (`init.aa`, injected before `switch_root`) that
  counts boot attempts and rolls back to the other slot if a new slot fails to
  reach the verified state. `aa verify` (run once a boot is healthy) commits the
  slot and stops the rollback.
- `--hardened`: s6 init + key-only dropbear (instead of OpenRC + OpenSSH), a
  KSPP-aligned kernel cmdline (cloud-KVM safe: no `iommu=force`, no SMT disable),
  hardened_malloc, sysctl hardening, and an nftables firewall.

## Usage

```sh
# Install an immutable A/B system onto a remote server (repartitions the disk).
# First contact: the fingerprint of the server's host key, read out of band
# (provider console or API); the installed system's key lands in hosts.known.
alpine-anywhere --install --hardened --known-hosts hosts.known \
    --first-contact-fingerprint SHA256:... root@server

# Temporary RAM-only Alpine (reverts on reboot)
alpine-anywhere --known-hosts hosts.known root@server

# Atomic A/B upgrade of an already-installed system (no reboot; operator reboots later)
alpine-anywhere upgrade --known-hosts hosts.known root@server

# On the installed device (or `<subcommand> user@host` to run it remotely):
aa status          # active slot + per-slot metadata
aa verify          # mark the running slot known-good (stops auto-rollback)
aa switch A|B      # set the next-boot slot
aa rollback        # switch to the other slot and reboot
aa upgrade         # rebuild the inactive slot and point the bootloader at it
aa --version       # print the git describe of the installed build
```

Run `alpine-anywhere --help` for the full option list.

### Host keys: checked, never learned

Every ssh to the target runs with `StrictHostKeyChecking=yes`. A remote command
refuses to start without one of:

- `--known-hosts FILE` holding the target's key (under `host`, or `[host]:port`
  off port 22);
- `--first-contact-fingerprint SHA256:...`, the target's host key fingerprint
  read out of band. The scanned keys are compared with it before any login, and
  only the matching one is accepted, from a private file of the run (the
  caller's `--known-hosts` never receives a rescue system's key). `ssh-keyscan`
  connects directly, so a session through `AA_SSH_EXTRA_OPTS` (`-J`) is refused.

An install decides the new system's identity on the control host before the
pivot: an ed25519 key generated in the run's work directory (or the keys of
`--ssh-host-keys`), baked into the image, its public half appended to the
`--known-hosts` file. The reconnect to the installed system is then checked
like any other connection. Without `--known-hosts` the key goes to the run's
private file and its fingerprint is printed to be recorded.

### Rollback semantics

- A freshly installed/switched slot is **unverified**. `init.aa` increments its
  boot counter each boot; a healthy boot runs `aa verify`, which resets the
  counter. If the slot fails to verify, the second unverified boot
  (`MAX_BOOT_ATTEMPTS=1`, i.e. one retry) rolls back to the other slot.
- Pointing the loader at a slot (`aa switch`, `aa rollback`, an upgrade, or the
  boot guard's own rollback) resets that slot's boot counter, so boots that
  failed before the switch do not roll it back at once; its verified flag is
  kept, so an unverified slot still gets exactly one retry.
- `aa switch` to the running slot while it is unverified re-arms its retry the
  same way: its counter restarts at 0.
- Rollback lives in the **initramfs**. A slot whose kernel/initramfs never
  executes (corrupt kernel, broken bootloader core) cannot self-roll-back; there
  is no bootloader-level try-counter. Validate a new build before wide rollout.
- An upgrade puts the loader back on the running slot before it writes the
  other one, then points it at the new slot once written, so an interrupted
  upgrade boots what was running. The slot being written loses its record
  first: after an interrupted upgrade `aa status` shows it `(empty)`, it is no
  rollback target, and `aa switch` to it is refused until the next upgrade
  rewrites it.
- An upgrade refuses to start while the running slot is unverified (its target
  is the only fallback); wait for `aa status` to show the slot verified, or pass
  `--replace-verified-fallback` (`-f` only skips prompts and does not override it).

### The boot partition lock

Every `aa` command that mounts the boot partition takes an exclusive `flock` on
`/run/aa/boot.lock` (a root-only 0700 directory, in RAM, so it never outlives a
boot) and holds it until it exits. A second command waits and prints
`Waiting for another aa command to release the boot partition (/run/aa/boot.lock, up to 1800 s)...`;
after 1800 s (`AA_BOOT_LOCK_WAIT`) it gives up with
`Gave up after 1800 s waiting for /run/aa/boot.lock` and changes nothing. The
boot-time `aa verify` and the verify deadline wait without a bound: both exist
to settle a slot that may never verify, and the deadline runs once per boot.
Ctrl-C or TERM on a waiting command exits it without touching the mount the
holder uses.

Without `flock`, or when the lock file cannot be opened, `upgrade`, `switch`,
`rollback` and `status` refuse; `verify`, `verify-deadline` and `bootcount` go
on unlocked. An image build fails when the image has no `flock` (busybox's
applet, or util-linux-misc), so no node ships without the lock.

A node runs the `aa` baked into its slots, not the copy an upgrade brings. Until
both of its slots carry a build with the lock, its own `aa` commands (the boot
time verify, the verify deadline, an operator's `aa status`) take no lock and
can still unmount the boot partition under an upgrade; the upgrade then stops
with the target `(empty)` and the loader on the running slot, and has to be run
again. Until then, persist only more than 600 s after a boot (past the verify
deadline) and never beside another `aa` command.

### Where a build works, and what it trusts

A root build stages what it later trusts (the kernel and initramfs it copies
to the boot partition, the slot image, the captured SSH host keys) in one
directory it creates with `mktemp` under a root-only (0700) parent,
`~root/.alpine-anywhere/work` (not `/run`, which systemd mounts `noexec`).
`aa upgrade --local` first re-executes itself in a private mount namespace
whose `/tmp` is a fresh root-only tmpfs, and builds there: the build's chroot
mounts and its files disappear with the namespace, even when it is killed.
Nothing a build trusts has a fixed name in `/tmp` or `/var/tmp`, where any
account of the machine (an exit's unprivileged user among them) could create
it first and swap the initramfs before it reaches the boot partition.

Each kernel and initramfs is read back from the boot partition and compared
with the build's copy (sha256), and the slot record keeps both digests
(`SLOT_<slot>_KERNEL_SHA256`, `SLOT_<slot>_INITRAMFS_SHA256`) next to the
image's `SLOT_<slot>_SHA256`.

Run as root, `aa` refuses a build input another account could change: the
`--custom-script`, the `--custom-files` and `--ssh-host-keys` directories,
and `$HOME/.local/share/alpine-anywhere` (whose copy of the tool and its
initramfs payloads a build prefers), when the path or a directory above it
belongs to another account or is writable by one (a sticky directory such as
`/var/tmp` may sit above a path that is root's). `HOME=/var/tmp/aa-build` is
therefore accepted only once root created that directory.

TERM or INT stops a build at once: the build runs in the background, and the
signal freezes, terminates and then kills its whole process tree before the
work directory is unmounted and removed. A stop during the build leaves the
loader on the running slot and the target slot's record as it was; the build
starts again from nothing on the next run.

A node runs the `aa` baked into its running slot for an on-node rebuild (`aa
upgrade --local`), and the control host's copy for a control-host persist
(`alpine-anywhere upgrade`, which deploys its scripts first). The second takes
effect at once; the first only once the node booted a slot built at this
version.

### Build hooks (`--custom-script` / `--custom-files`)

`--custom-files PATH` stages a file or directory into the image build, exposed to
`--custom-script` via `$AA_CUSTOM_FILES_DIR`. `--custom-script FILE` runs inside
the image chroot at build time (e.g. to drop in a pre-built binary without
network access). See [`examples/custom-script.sh`](examples/custom-script.sh).

## Integrity and signing

- Every artifact download (minirootfs, kexec installer kernel/modloop) is
  verified against its published `sha512` and **fails closed** if the checksum is
  missing (override with `--checksum-dir` for an air-gapped mirror, or the unsafe
  `--no-verify`). Slot images written on a live system are read back and
  sha256-checked.
- dm-verity (`--verity`, on by default under `--hardened` unless `--no-verity`)
  fails closed at boot: if the verified mapper cannot be opened the initramfs
  refuses to mount the raw slot and reboots into rollback. If a signing public
  key is embedded (`/etc/alpine-anywhere/verity.pub`), a valid minisign
  signature of the root hash is **required** (closes downgrade-by-suppression).
  The Warren fleet currently runs `--no-verity`.
- Signing invocation: `--verity-pubkey verity.pub` to require signatures at boot,
  plus either `--verity-sig rh.minisig` (detached signature produced offline on
  the release box, production) or `--verity-sign-key dev.key` (inline dev/test).

## Install / development

```sh
make test          # unit + integration (shellspec, mocked)
make test-vm       # real QEMU lifecycle: install -> upgrade -> rollback (needs QEMU)
make lint          # shellcheck + POSIX syntax check
make install       # install to PREFIX (default /usr/local; script -> bin, libs -> lib/aa)
```

Requires a POSIX `/bin/sh` (BusyBox ash, dash, or bash). The generated system is
musl; a slot binary must be built for musl.

## Warren fleet

This repo provisions the Warren exit nodes. Warren's internal deploy tooling
drives `alpine-anywhere` for install and for the hot-swap + persist upgrade
flow; the tool itself is generic and works on any server you can SSH into.

## License

MIT, see [`LICENSE`](LICENSE).
