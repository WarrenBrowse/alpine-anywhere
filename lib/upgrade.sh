#!/bin/sh
# upgrade.sh - A/B upgrade management for alpine-anywhere
#
# Atomic upgrades for the raw-partition squashfs A/B layout (see docs/BOOT.md):
#   sda1  boot       - vmlinuz-A/B, initramfs-A/B, current_slot, slots.meta, and
#                      the bootloader config(s): extlinux.conf (BIOS) + grub/
#                      (UEFI) on x86; config.txt/cmdline.txt on RPi
#   sda2  slot A     - raw squashfs root image
#   sda3  slot B     - raw squashfs root image
#   sda4  data       - persistent overlay (optional)
#   (last) esp       - FAT EFI System Partition, x86 UEFI only
#
# Upgrade flow: build new image -> write to the INACTIVE slot -> point the
# bootloader at it -> reboot. The previous slot is preserved for rollback.
#
# Depends on functions from install.sh (sourced before this file):
#   slot_to_partnum, get_part_dev, place_slot_kernel, install_boot_config,
#   generate_system_squashfs, DETECTED_PLATFORM

# =============================================================================
# Constants
# =============================================================================

BOOT_MNT="/mnt/aa-boot"
# Lock file serialising every aa command that mounts the boot partition (see
# acquire_boot_lock), and the flock binary taking it (busybox applet on Alpine).
# The lock lives in a root-only (0700) directory: Linux grants an exclusive
# flock on a read-only descriptor, so a lock file any account can open is a
# lock any account (the exit's own unprivileged user) can hold for ever.
AA_BOOT_LOCK="${AA_BOOT_LOCK:-/run/aa/boot.lock}"
# Seconds a command waits for the lock before giving up (the boot-time verify
# waits without a bound). Longer than any persist's build.
AA_BOOT_LOCK_WAIT="${AA_BOOT_LOCK_WAIT:-1800}"
AA_FLOCK="${AA_FLOCK:-flock}"
# How a command treats the lock: strict (default: upgrade, switch, rollback,
# status, install) refuses when the lock cannot be taken; lenient (bootcount)
# goes on unlocked only when flock or the lock file is unavailable; verify
# waits without a bound and goes on when no lock can be had (see
# slot_action_lock_mode).
AA_LOCK_MODE="${AA_LOCK_MODE:-strict}"

# Lock mode of a slot action. verify: a slot left unverified is rolled back at
# its next boot, so the boot-time verify must never stop on the lock.
# verify-deadline: it exists to reboot a slot that never verified and its
# service runs it once, so refusing or giving up would leave such a node on
# that slot for ever; it only reads the records and reboots.
slot_action_lock_mode() {
    case "$1" in
        verify|verify-deadline) echo verify ;;
        bootcount)              echo lenient ;;
        *)                      echo strict ;;
    esac
}

# Re-execute a local upgrade inside a private mount namespace whose /tmp is a
# fresh root-only tmpfs. Whatever the build or a tool it runs puts in /tmp is
# then out of reach of every other account of the node, and the build's
# mounts (its chroot's /dev, /proc, /sys, the tmpfs itself) disappear with the
# namespace even when the build is killed. Without unshare, or where the
# kernel refuses a namespace, the build still runs in its private work
# directory under root's home (create_work_dir).
AA_UNSHARE="${AA_UNSHARE:-unshare}"
# AA_SELF: this script, as it was invoked ($0 of the main script).
maybe_enter_private_tmp() {
    [ "$UPGRADE_MODE" = "true" ] && [ "$LOCAL_MODE" = "true" ] || return 0
    [ "${AA_PRIVATE_TMP:-}" = 1 ] && return 0
    [ "$(aa_euid)" -eq 0 ] || return 0
    if ! "$AA_UNSHARE" -m --propagation private true 2>/dev/null; then
        log_warn "No private mount namespace here (${AA_UNSHARE}); building under $(aa_work_parent) only"
        return 0
    fi
    log_info "Building in a private mount namespace with its own /tmp"
    exec "$AA_UNSHARE" -m --propagation private /bin/sh -c \
        'mount -t tmpfs -o mode=0700,nosuid,nodev aa-private-tmp /tmp && AA_PRIVATE_TMP=1 exec /bin/sh "$0" "$@"' \
        "$AA_SELF" "$@"
}

# A slot that boots into the OS but fails to reach the verified/healthy state
# rolls back after this many unverified boots. 1 = give it a single retry then
# roll back (a healthy slot self-verifies on its first boot, count 0->1->reset).
MAX_BOOT_ATTEMPTS=1

# Append a timestamped line to the persistent A/B log on the boot partition
# (requires BOOT_MNT mounted). Also echoes to stderr. This is the breadcrumb
# trail for debugging boots/upgrades/rollbacks after the fact.
aa_log() {
    local ts
    ts=$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null) || ts="up$(cut -d. -f1 /proc/uptime 2>/dev/null)s"
    echo "aa[$ts] $*" >&2
    if [ -d "$BOOT_MNT" ]; then
        echo "[$ts] $*" >> "${BOOT_MNT}/aa.log" 2>/dev/null
        sync 2>/dev/null || true
    fi
}

# =============================================================================
# Disk / boot partition discovery
# =============================================================================

# Strip the partition suffix from a device path:
#   /dev/sda3 -> /dev/sda   /dev/nvme0n1p3 -> /dev/nvme0n1   /dev/mmcblk0p3 -> /dev/mmcblk0
strip_partition() {
    case "$1" in
        *p[0-9])      echo "${1%p[0-9]}" ;;
        *p[0-9][0-9]) echo "${1%p[0-9][0-9]}" ;;
        *[0-9])       echo "$1" | sed 's/[0-9]*$//' ;;
        *)            echo "$1" ;;
    esac
}

# Device the running system was booted from (root=... in the kernel cmdline).
# x86_64 slots boot with root=PARTUUID=..., which busybox cannot resolve to a
# /dev node (no PARTUUID support) - strip_partition on the raw tag would yield
# garbage and mount_boot then fails. The running immutable root IS a squashfs
# mounted from the slot partition, so its source is the real device we booted;
# use that for any tag-style (or absent) root. Paths are overridable for tests.
get_root_device() {
    local cmdline="${AA_CMDLINE_FILE:-/proc/cmdline}" mounts="${AA_MOUNTS_FILE:-/proc/mounts}" r s
    r=$(sed -n 's/.*[ ]root=\([^ ]*\).*/\1/p' "$cmdline" 2>/dev/null | head -n1)
    case "$r" in
        ""|PARTUUID=*|UUID=*|LABEL=*)
            # dm-verity caveat: with a verity-mapped root the squashfs source is
            # /dev/dm-* and never matches a slot partition, so slot detection
            # falls back to the current_slot marker (or fails closed). The
            # deploy path currently uses --no-verity, where this is exact.
            s=$(awk '$3=="squashfs"{print $1; exit}' "$mounts" 2>/dev/null)
            [ -n "$s" ] && { echo "$s"; return; }
            s=$(findmnt -no SOURCE /media/root-ro 2>/dev/null)
            [ -n "$s" ] && { echo "$s"; return; }
            ;;
    esac
    echo "$r"
}

# Whole disk that holds the install (derived from the running root device)
get_boot_disk() {
    local rootdev
    rootdev=$(get_root_device)
    [ -n "$rootdev" ] || rootdev=$(findmnt -no SOURCE /media/root-ro 2>/dev/null)
    [ -n "$rootdev" ] || die "Cannot determine root device from cmdline"
    strip_partition "$rootdev"
}

# Is $BOOT_MNT currently a mountpoint? (busybox-safe, no `mountpoint` dependency)
boot_is_mounted() {
    grep -q " ${BOOT_MNT} " "${AA_MOUNTS_FILE:-/proc/mounts}" 2>/dev/null
}

# Confirmed-unmounted check for destructive recovery: only a readable mounts
# table with no $BOOT_MNT entry (grep exit 1) is a trusted negative. An
# unreadable/absent table (grep exit 2) must read as "maybe mounted" so a
# caller never rm's bootloader files through a live mount.
boot_is_definitely_unmounted() {
    _bdu_rc=0
    grep -q " ${BOOT_MNT} " "${AA_MOUNTS_FILE:-/proc/mounts}" 2>/dev/null || _bdu_rc=$?
    [ "$_bdu_rc" -eq 1 ]
}

# Serialise the aa commands that mount the boot partition. They all share
# $BOOT_MNT, and mount_boot unmounts whatever is mounted there: on a bench exit
# the verify-deadline timer fired during a persist, its mount_boot unmounted
# the upgrade's boot partition, the upgrade then wrote the new kernel and
# slots.meta into the bare directory, and switch_slot died "No known
# bootloader config". The lock is held on fd 9 until this process exits and
# every child that inherited fd 9 has ended (the build runs without it, see
# install_to_slot), so a killed holder leaves no stale lock behind. Without flock, or without a writable
# lock file, only the lenient and verify modes proceed (see AA_LOCK_MODE).
acquire_boot_lock() {
    [ "${AA_BOOT_LOCK_HELD:-}" = 1 ] && return 0
    if ! command -v "$AA_FLOCK" >/dev/null 2>&1; then
        boot_lock_unavailable "flock not found"
        return 0
    fi
    # Probe in a subshell first: a failed redirection on `exec` (a special
    # built-in) makes a non-interactive shell exit. umask 077: the directory
    # and the file are root's alone.
    local lock_dir old_umask
    lock_dir=$(dirname "$AA_BOOT_LOCK")
    if ! ( umask 077; mkdir -p "$lock_dir" && chmod 700 "$lock_dir" && exec 9>>"$AA_BOOT_LOCK" ) 2>/dev/null; then
        boot_lock_unavailable "Cannot open ${AA_BOOT_LOCK}"
        return 0
    fi
    old_umask=$(umask)
    umask 077
    exec 9>>"$AA_BOOT_LOCK"
    umask "$old_umask"
    if ! "$AA_FLOCK" -n 9; then
        if [ "$AA_LOCK_MODE" = verify ]; then
            log_info "Waiting for another aa command to release the boot partition (${AA_BOOT_LOCK})..."
            if ! "$AA_FLOCK" 9; then
                log_warn "Could not lock ${AA_BOOT_LOCK}: boot partition access is not serialised"
                return 0
            fi
        else
            # busybox flock has no -w: a bounded wait is a loop on -n.
            log_info "Waiting for another aa command to release the boot partition (${AA_BOOT_LOCK}, up to ${AA_BOOT_LOCK_WAIT} s)..."
            local waited=0
            until "$AA_FLOCK" -n 9; do
                if [ "$waited" -ge "$AA_BOOT_LOCK_WAIT" ]; then
                    die "Gave up after ${AA_BOOT_LOCK_WAIT} s waiting for ${AA_BOOT_LOCK}: another aa command (an upgrade?) still holds the boot partition. Nothing was changed; retry once it has ended."
                fi
                sleep 1
                waited=$((waited + 1))
            done
        fi
    fi
    AA_BOOT_LOCK_HELD=1
}

# The lock cannot be taken at all: strict mode refuses, the others go on.
boot_lock_unavailable() {
    if [ "$AA_LOCK_MODE" = strict ]; then
        die "$1: refusing to touch the boot partition without its lock (${AA_BOOT_LOCK})"
    fi
    log_warn "$1: boot partition access is not serialised"
}

# Exit on INT and TERM, so the EXIT trap (umount_boot) is the only cleanup and
# runs once; a signal must never let a waiting command carry on.
install_boot_traps() {
    trap 'umount_boot 2>/dev/null || true' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# Device mounted on $BOOT_MNT (the last mount there wins), empty when none.
boot_mount_source() {
    awk -v m="$BOOT_MNT" '$2 == m { s = $1 } END { print s }' "${AA_MOUNTS_FILE:-/proc/mounts}" 2>/dev/null
}

# Refuse to write boot state unless $BOOT_MNT holds the boot partition itself
# (the one mount_boot mounted, default partition 1 of the boot disk): a bare
# directory there takes every write and boots nothing, and so does another
# device.
assert_boot_mounted() {
    local want="${AA_BOOT_PART:-}" got
    [ -n "$want" ] || want=$(get_part_dev "$(get_boot_disk)" 1)
    got=$(boot_mount_source)
    [ -n "$got" ] || die "The boot partition is not mounted on ${BOOT_MNT} any more (unmounted by another command?): stopping before writing boot state. Retry once no other aa command runs."
    [ "$got" = "$want" ] && return 0
    # The same device under another name (a symlink) is the boot partition.
    local got_real want_real
    got_real=$(readlink -f "$got" 2>/dev/null) || got_real=""
    want_real=$(readlink -f "$want" 2>/dev/null) || want_real=""
    [ -n "$got_real" ] && [ "$got_real" = "$want_real" ] && return 0
    die "${BOOT_MNT} holds ${got}, not the boot partition ${want}: stopping before writing boot state."
}

# Mount the boot partition (partition 1 of DISK, default the running system's
# boot disk) at $BOOT_MNT, under the boot partition lock.
# shellcheck disable=SC2120  # install_secondary_slot (lib/install.sh) passes DISK
mount_boot() {
    local disk="${1:-}" part1
    acquire_boot_lock
    [ -n "$disk" ] || disk=$(get_boot_disk)
    part1=$(get_part_dev "$disk" 1)
    AA_BOOT_PART="$part1"
    # Recover from a prior run killed mid-flight (SSH severed on a control-host
    # load spike): its EXIT-trap umount never fired, leaving a stale mount or
    # residual files here that shadow the real boot partition, so switch_slot
    # then dies "No known bootloader config on /mnt/aa-boot". Drop any stale
    # mount, and clear residual files ONLY when the mounts table positively
    # proves the mountpoint is not a live mount - never rm through a
    # still-mounted (or unprovable) boot partition, that would delete the
    # bootloader.
    if boot_is_mounted; then
        umount "$BOOT_MNT" 2>/dev/null || umount -l "$BOOT_MNT" 2>/dev/null || true
    fi
    if boot_is_definitely_unmounted; then
        rm -rf "$BOOT_MNT" 2>/dev/null || true
    fi
    mkdir -p "$BOOT_MNT"
    if ! boot_is_mounted; then
        mount "$part1" "$BOOT_MNT" || die "Cannot mount boot partition $part1"
    fi
    AA_BOOT_MOUNTED_HERE=1
}

# Unmount only a mount this process made: the EXIT trap also fires on a die
# before mount_boot or on a signal while waiting for the lock, and the mount
# then on $BOOT_MNT belongs to the command holding the lock.
umount_boot() {
    [ "${AA_BOOT_MOUNTED_HERE:-}" = 1 ] || return 0
    sync
    if boot_is_mounted; then umount "$BOOT_MNT" || true; fi
    AA_BOOT_MOUNTED_HERE=""
}

# =============================================================================
# Slot Management
# =============================================================================

# Currently active slot. The running root device is authoritative; the
# current_slot marker file is only a fallback (e.g. when run off-device).
# Fail-closed on purpose: a guessed slot once sent an upgrade over the RUNNING
# slot's partition, so no positive answer means abort, never a default.
get_current_slot() {
    local disk root marker
    disk=$(get_boot_disk 2>/dev/null) || disk=""
    root=$(get_root_device)

    if [ -n "$disk" ] && [ -n "$root" ]; then
        if [ "$root" = "$(get_part_dev "$disk" 2)" ]; then echo A; return; fi
        if [ "$root" = "$(get_part_dev "$disk" 3)" ]; then echo B; return; fi
    fi
    marker=$(cat "${BOOT_MNT}/current_slot" 2>/dev/null) || marker=""
    case "$marker" in
        A|B) echo "$marker"; return ;;
    esac
    die "Cannot determine the active slot: running root (${root:-unknown}) matches no slot partition and ${BOOT_MNT}/current_slot has no valid A/B marker. Inspect 'aa status' and the marker file before retrying; guessing a slot risks overwriting the running system."
}

get_inactive_slot() {
    local cur
    cur=$(get_current_slot) || die "Cannot pick an upgrade target: active slot unknown"
    if [ "$cur" = "A" ]; then echo B; else echo A; fi
}

# =============================================================================
# Slot metadata (KEY=VALUE in $BOOT_MNT/slots.meta, keys SLOT_<slot>_<NAME>)
# =============================================================================

get_slot_meta() {
    local slot="$1" key="$2"
    grep "^SLOT_${slot}_${key}=" "${BOOT_MNT}/slots.meta" 2>/dev/null | cut -d= -f2-
}

set_slot_meta() {
    local slot="$1" key="$2" value="$3"
    local meta="${BOOT_MNT}/slots.meta"
    local full="SLOT_${slot}_${key}"
    touch "$meta"
    # Rebuild the whole file in one pass and write it atomically (tmp+fsync+
    # rename+dir sync). The previous "grep -v > tmp; mv; then >> append" had a
    # window where a crash between the mv and the append lost the key entirely,
    # and never fsync'd - dangerous on the boot partition under power loss.
    { grep -v "^${full}=" "$meta" 2>/dev/null || true; echo "${full}=${value}"; } \
        | atomic_write "$meta"
}

# Remove one key of a slot from slots.meta (atomic rewrite, like set_slot_meta).
unset_slot_meta() {
    local meta="${BOOT_MNT}/slots.meta"
    [ -f "$meta" ] || return 0
    { grep -v "^SLOT_${1}_${2}=" "$meta" || true; } | atomic_write "$meta"
}

# Remove all dm-verity metadata for a slot (used when (re)installing a
# non-verity image where a previous verity install left stale keys behind).
clear_slot_verity_meta() {
    local slot="$1"
    local meta="${BOOT_MNT}/slots.meta"
    [ -f "$meta" ] || return 0
    grep -vE "^SLOT_${slot}_(ROOT_HASH|SALT|DATA_SIZE|HASH_OFFSET|ROOT_HASH_SIG)=" "$meta" \
        | atomic_write "$meta"
}

# Set a non-slot (global) key in slots.meta, e.g. ROLLBACK_COUNT / BOOT_HALTED.
set_global_meta() {
    local key="$1" value="$2"
    local meta="${BOOT_MNT}/slots.meta"
    touch "$meta"
    { grep -v "^${key}=" "$meta" 2>/dev/null || true; echo "${key}=${value}"; } \
        | atomic_write "$meta"
}

# =============================================================================
# Upgrade Process
# =============================================================================

# Block device backing the currently mounted squashfs root, best-effort: a
# dm-mapped root (verity) is resolved through its /sys slaves; anything the
# heuristic cannot resolve returns as-is (or empty), and the caller's guard
# simply cannot match. Paths overridable for tests.
live_root_backing_dev() {
    local src name slave
    local mounts="${AA_MOUNTS_FILE:-/proc/mounts}" sysblk="${AA_SYS_BLOCK_DIR:-/sys/block}"
    src=$(awk '$3=="squashfs"{print $1; exit}' "$mounts" 2>/dev/null)
    [ -n "$src" ] || return 0
    case "$src" in
        /dev/dm-*)
            name=${src##*/}
            slave=$(ls "$sysblk/$name/slaves" 2>/dev/null | head -n1)
            [ -n "$slave" ] && { echo "/dev/$slave"; return 0; }
            ;;
    esac
    echo "$src"
}

# Build a fresh system image and write it to the given (inactive) slot,
# including that slot's kernel + initramfs on the boot partition.
install_to_slot() {
    local target_slot="$1"
    local version="${2:-$ALPINE_VERSION}"

    local disk partnum slot_dev live_dev
    disk=$(get_boot_disk)
    partnum=$(slot_to_partnum "$target_slot")
    slot_dev=$(get_part_dev "$disk" "$partnum")

    # Last-line guard against slot mis-detection: a mis-detected active slot
    # once sent the new image over the RUNNING slot's backing partition.
    live_dev=$(live_root_backing_dev)
    if [ -n "$live_dev" ] && [ "$live_dev" = "$slot_dev" ]; then
        die "Refusing to write slot $target_slot: $slot_dev backs the live root filesystem (slot detection is wrong; check 'aa status')"
    fi

    log_step "Building Alpine $version for slot $target_slot..."

    # The image, the kernel and the initramfs are built into the private work
    # directory (create_work_dir), never under a name another account of this
    # machine can create first. The build's children (apk, chroot,
    # mksquashfs) run for minutes without the lock fd (aa_build_image); the
    # slot write below keeps fd 9 on purpose: while a dd outlives a killed
    # holder, the slot it writes is still in use and the lock must say so.
    aa_require_work_dir
    local squashfs="${WORK_DIR}/system-${target_slot}.squashfs"
    local boot_files="${WORK_DIR}/boot-files"
    aa_build_image "$squashfs"

    # The build runs for minutes: check the boot partition is still the one
    # mounted before the slot and its record diverge.
    assert_boot_mounted

    # Drop the slot's record before its device is overwritten: until the new
    # record is written below, the slot holds no image anything may boot. An
    # interrupted write (killed persist, power loss) otherwise leaves the
    # previous image's record, VERIFIED=true included, over a half-written
    # partition, which the boot guard's rollback or `aa switch` would boot
    # with no rollback left. With no VERSION both refuse it.
    set_slot_meta "$target_slot" "VERIFIED" "false"
    unset_slot_meta "$target_slot" "VERSION"
    assert_boot_mounted

    log_step "Writing image to slot $target_slot ($slot_dev)..."
    local slot_sha slot_vmeta=""
    if verity_enabled; then
        slot_vmeta=$(format_verity_slot "$squashfs" "$slot_dev")
        slot_sha=$(sha256_file "$squashfs")
    else
        slot_sha=$(write_image_to_device "$squashfs" "$slot_dev")
    fi
    log_info "Slot $target_slot written: $(du -h "$squashfs" | cut -f1)"

    # The write runs for minutes too: the kernel and the record go only onto
    # the boot partition, never into a bare $BOOT_MNT.
    assert_boot_mounted

    # Per-slot kernel on the boot partition (rollback-safe: kernel + userspace
    # stay paired even if the kernel version differs between slots).
    place_slot_kernel "$BOOT_MNT" "$target_slot" \
        "${boot_files}/vmlinuz" "${boot_files}/initramfs"
    record_slot_kernel "$target_slot"

    set_slot_meta "$target_slot" "INSTALLED" "$(date -Iseconds)"
    set_slot_meta "$target_slot" "BOOT_COUNT" "0"
    set_slot_meta "$target_slot" "VERIFIED" "false"
    set_slot_meta "$target_slot" "SHA256" "$slot_sha"
    if [ -n "$slot_vmeta" ]; then
        set -- $slot_vmeta
        set_slot_meta "$target_slot" "ROOT_HASH" "$1"
        set_slot_meta "$target_slot" "SALT" "$2"
        set_slot_meta "$target_slot" "DATA_SIZE" "$3"
        set_slot_meta "$target_slot" "HASH_OFFSET" "$4"
        local slot_sig; slot_sig=$(verity_sig_for_hash "$1")
        verity_assert_sig_or_die "$slot_sig"
        if [ -n "$slot_sig" ]; then
            set_slot_meta "$target_slot" "ROOT_HASH_SIG" "$slot_sig"
        fi
    else
        # Non-verity image: drop any stale verity metadata from a prior verity
        # install of this slot, so `switch` won't spuriously add aaverity=1.
        clear_slot_verity_meta "$target_slot"
    fi
    # VERSION last: it is what makes the slot bootable to switch, rollback and
    # the boot guard, so it goes on only over a complete record.
    set_slot_meta "$target_slot" "VERSION" "$version"

    rm -f "$squashfs"
    rm -rf "$boot_files"
    log_info "Slot $target_slot ready (Alpine $version)"
}

# Point the bootloader at a slot by editing the EXISTING boot config in place.
# Runs on the installed device, so it must not depend on build-time vars like
# DETECTED_PLATFORM - it detects the bootloader from the files actually present.
# switch_slot SLOT [keep-count]: keep-count leaves SLOT's boot count alone
# (used to put the loader back on the slot that is running).
switch_slot() {
    local new_slot="$1" count_mode="${2:-}"
    local disk slot_dev partnum
    disk=$(get_boot_disk)
    partnum=$(slot_to_partnum "$new_slot")
    slot_dev=$(get_part_dev "$disk" "$partnum")
    assert_boot_mounted

    # Refuse to point the bootloader at an empty slot: it has no installed image
    # (no SLOT_x_VERSION), so its vmlinuz-<slot> never loads, the boot counter
    # never advances, and auto-rollback cannot fire - a hang, not a fallback.
    # (rollback_slot has the same guard; switch is reachable directly via `aa
    # switch` on a fresh single-slot install.)
    if [ -z "$(get_slot_meta "$new_slot" VERSION)" ]; then
        die "Refusing to switch to slot $new_slot: no image installed there (SLOT_${new_slot}_VERSION empty)"
    fi

    log_step "Switching boot to slot $new_slot..."

    # A fresh boot count for the slot the loader is about to point at, as the
    # boot guard gives its own rollback target (init.aa). A count left by boots
    # that failed before this switch would otherwise roll the slot back on its
    # very next boot; VERIFIED stays as it is, so an unverified slot still gets
    # exactly one retry. Written before the loader edit: a crash in between
    # leaves a reset count on a slot nothing boots.
    [ "$count_mode" = keep-count ] || set_slot_meta "$new_slot" "BOOT_COUNT" "0"

    # Per-slot verity: enable aaverity=1 iff THIS slot was built with dm-verity
    # (its slots.meta carries a ROOT_HASH). This is detected from the on-disk
    # metadata, not a build-time flag, so `switch` does the right thing for a
    # verity slot regardless of how it is invoked.
    local kopts="$SLOT_KERNEL_OPTS"
    if [ -n "$(get_slot_meta "$new_slot" ROOT_HASH)" ]; then
        kopts="$kopts aaverity=1"
        log_info "Slot $new_slot is dm-verity protected; adding aaverity=1"
    fi

    if [ -f "${BOOT_MNT}/config.txt" ]; then
        # Raspberry Pi: select the slot's kernel/initramfs + root device.
        # Patterns are ANCHORED to the slot letter ([AB]) so a trailing comment
        # or a partial match can't eat the rest of the line, and the post-edit
        # state is verified - a no-op edit (slot not actually switched) would
        # otherwise leave the bootloader pointing at the old slot after an
        # upgrade: a brick path. Atomic write protects the FAT partition.
        sed_inplace_checked "${BOOT_MNT}/config.txt" "^kernel=vmlinuz-${new_slot}\$" \
            -e "s|^kernel=vmlinuz-[AB].*|kernel=vmlinuz-${new_slot}|" \
            -e "s|^initramfs initramfs-[AB].*|initramfs initramfs-${new_slot} followkernel|"
        printf 'root=%s %s\n' "$slot_dev" "$kopts" | atomic_write "${BOOT_MNT}/cmdline.txt"
    elif [ -f "${BOOT_MNT}/extlinux/extlinux.conf" ]; then
        sed_inplace_checked "${BOOT_MNT}/extlinux/extlinux.conf" "^DEFAULT alpine-${new_slot}\$" \
            -e "s|^DEFAULT alpine-[AB].*|DEFAULT alpine-${new_slot}|"
        # Mirror the flip for UEFI/GRUB (same boot partition; no-op without an ESP).
        [ -d "${BOOT_MNT}/grub" ] && \
            printf 'set default=alpine-%s\n' "$new_slot" | atomic_write "${BOOT_MNT}/grub/grub_aa_default.cfg"
    elif [ -f "${BOOT_MNT}/grub/grub.cfg" ]; then
        # GRUB-only layout (UEFI-only boxes, e.g. Hetzner cloud servers): the
        # active slot lives solely in grub_aa_default.cfg, sourced by grub.cfg.
        printf 'set default=alpine-%s\n' "$new_slot" | atomic_write "${BOOT_MNT}/grub/grub_aa_default.cfg"
    else
        die "No known bootloader config on ${BOOT_MNT} (config.txt / extlinux.conf / grub/grub.cfg)"
    fi
    # Only flip current_slot AFTER the bootloader config was confirmed changed.
    printf '%s\n' "$new_slot" | atomic_write "${BOOT_MNT}/current_slot"
    sync
    aa_log "switch: boot slot set to $new_slot (root=${slot_dev})"
    log_info "Boot slot switched to $new_slot (reboot to activate)"
}

# =============================================================================
# Rollback Support
# =============================================================================

# Mark the running slot as known-good (call after a successful boot)
verify_current_slot() {
    mount_boot
    local current
    current=$(get_current_slot)
    set_slot_meta "$current" "VERIFIED" "true"
    set_slot_meta "$current" "BOOT_COUNT" "0"
    # A healthy, operator-confirmed boot clears the global rollback guard so a
    # future genuine failure gets a fresh retry budget (and lifts any halt).
    set_global_meta "ROLLBACK_COUNT" "0"
    set_global_meta "BOOT_HALTED" "0"
    aa_log "verify: slot $current marked VERIFIED, boot_count + rollback guard reset"
    umount_boot
    log_info "Slot $current marked verified"
}

# Increment the boot counter for the running slot; roll back if it keeps
# failing without being verified. Intended to run from the early boot guard.
increment_boot_counter() {
    mount_boot
    local current count verified
    current=$(get_current_slot)
    count=$(get_slot_meta "$current" "BOOT_COUNT")
    count=$((${count:-0} + 1))
    set_slot_meta "$current" "BOOT_COUNT" "$count"
    verified=$(get_slot_meta "$current" "VERIFIED")
    aa_log "bootcount: slot=$current root=$(get_root_device) count=$count verified=$verified max=$MAX_BOOT_ATTEMPTS"

    if [ "$count" -gt "$MAX_BOOT_ATTEMPTS" ] && [ "$verified" != "true" ]; then
        aa_log "bootcount: slot $current exceeded ($count>$MAX_BOOT_ATTEMPTS) unverified -> ROLLBACK"
        log_warn "Slot $current failed $count boots without verify; rolling back"
        rollback_slot
        return
    fi
    aa_log "bootcount: slot $current ok to proceed (count=$count)"
    umount_boot
}

# Clean reboot through the running init; forced when no init answers.
reboot_now() {
    reboot 2>/dev/null || busybox reboot -f 2>/dev/null || reboot -f
}

# Reboot a slot still unverified once its image's verify deadline has passed,
# so the boot guard rolls it back on that boot. A slot that boots without its
# payload otherwise stays up, serving nothing, until something reboots it, and
# a box whose network never came back has no operator able to. Acts only when
# the other slot is a verified image to land on: rebooting towards nothing
# better would only trade a broken slot for a boot loop.
enforce_verify_deadline() {
    mount_boot
    local current other
    current=$(get_current_slot)
    if [ "$current" = "A" ]; then other=B; else other=A; fi
    if [ "$(get_slot_meta "$current" VERIFIED)" = "true" ]; then
        aa_log "verify-deadline: slot $current verified, nothing to do"
        umount_boot
        return 0
    fi
    # A halted boot guard flips no slot: a reboot would only boot this slot
    # again, every deadline, for ever.
    if [ "$(grep '^BOOT_HALTED=' "${BOOT_MNT}/slots.meta" 2>/dev/null | cut -d= -f2-)" = "1" ]; then
        aa_log "verify-deadline: slot $current unverified but the boot guard is halted (BOOT_HALTED=1), not rebooting"
        umount_boot
        return 0
    fi
    if [ "$(get_slot_meta "$other" VERIFIED)" != "true" ] \
        || [ -z "$(get_slot_meta "$other" VERSION)" ]; then
        aa_log "verify-deadline: slot $current unverified but slot $other is no verified image, keeping $current"
        umount_boot
        return 0
    fi
    aa_log "verify-deadline: slot $current still unverified, rebooting so the boot guard rolls back to $other"
    umount_boot
    reboot_now
}

# Switch back to the other slot and reboot
rollback_slot() {
    mount_boot
    local current previous prev_ver
    current=$(get_current_slot)
    previous=$(get_inactive_slot)

    prev_ver=$(get_slot_meta "$previous" "VERSION")
    if [ -z "$prev_ver" ]; then
        aa_log "rollback: ABORTED - slot $previous has no installed image"
        umount_boot
        log_error "Cannot roll back: slot $previous has no installed image"
        return 1
    fi

    aa_log "rollback: $current -> $previous"
    log_warn "Rolling back: $current -> $previous"
    switch_slot "$previous"
    umount_boot
    log_info "Rolled back to slot $previous. Rebooting..."
    # Force the reboot(2) syscall directly via busybox: rollback can run from the
    # PID 1 boot-guard shim (before the real init), where the normal /sbin/reboot
    # (now wired to s6-linux-init-shutdownd) has no shutdownd fifo to talk to yet.
    # busybox `reboot -f` bypasses init entirely. Fallbacks cover odd images.
    busybox reboot -f 2>/dev/null || reboot -f 2>/dev/null || reboot
}

# =============================================================================
# Upgrade Command
# =============================================================================

run_upgrade() {
    local version="${1:-$ALPINE_VERSION}"
    local current target

    mount_boot
    current=$(get_current_slot)
    target=$(get_inactive_slot)

    log_step "Upgrading to Alpine $version"
    log_info "Active slot:  $current ($(get_slot_meta "$current" VERSION || echo unknown))"
    log_info "Target slot:  $target"

    assert_build_inputs_known

    # The target slot is the node's only fallback. Overwriting it from a slot
    # that never verified leaves nothing verified to roll back to, and the
    # verify deadline then has no slot to reboot into. A persist right after a
    # boot waits for `aa status` to show the running slot verified.
    if [ "$(get_slot_meta "$current" VERIFIED)" != "true" ]; then
        if [ "$REPLACE_VERIFIED_FALLBACK" != "true" ]; then
            die "Refusing to upgrade: the running slot $current is not verified, and slot $target is its only fallback. Wait for 'aa status' to show slot $current verified (aa verify runs once the slot is healthy), or pass --replace-verified-fallback to overwrite the fallback anyway (-f does not)."
        fi
        log_warn "Running slot $current is not verified: --replace-verified-fallback overwrites slot $target, its only fallback"
    fi

    if [ "$DRY_RUN" = "true" ]; then
        log_info "[DRY-RUN] Would build $version into slot $target and switch to it"
        umount_boot
        return 0
    fi

    if [ "$FORCE" != "true" ]; then
        echo ""
        echo "This will build Alpine $version into slot $target and switch boot to it."
        echo "Slot $current is preserved for rollback."
        echo ""
        confirm_action "Proceed with upgrade?"
    fi

    # The target is always the slot opposite the running one, and a previous
    # persist with no reboot since has already pointed the loader at it. Put
    # the loader back on the running slot before overwriting the target, so
    # an interruption (killed persist, power loss) boots what runs, never a
    # half-written slot or a half-copied kernel the boot guard cannot reach.
    # The running slot keeps its boot count: this is no new attempt at it.
    switch_slot "$current" keep-count
    install_to_slot "$target" "$version"
    switch_slot "$target"
    umount_boot

    echo ""
    echo "=========================================="
    echo "         UPGRADE COMPLETE"
    echo "=========================================="
    echo ""
    echo "Alpine $version installed to slot $target."
    echo "Reboot to activate:  reboot"
    echo ""
    echo "After a successful boot, confirm it:  aa verify"
    echo "If slot $target fails to boot ${MAX_BOOT_ATTEMPTS}x, it auto-rolls back to slot $current."
    echo ""
}

# =============================================================================
# Status Command
# =============================================================================

show_status() {
    mount_boot
    local running boot_slot boot_root
    running=$(get_current_slot)                                    # slot we're executing
    boot_slot=$(cat "${BOOT_MNT}/current_slot" 2>/dev/null || echo "?")   # slot configured for next boot
    # Next-boot root= lives in cmdline.txt (RPi bootloader) OR extlinux.conf
    # (x86/extlinux). Read whichever exists; never abort (set -e) when the
    # RPi-style file is absent on an extlinux host (this is what made `aa status`
    # exit 1 with no output on the bare-metal exit).
    local boot_cfg=""
    [ -f "${BOOT_MNT}/cmdline.txt" ] && boot_cfg="${BOOT_MNT}/cmdline.txt"
    [ -z "$boot_cfg" ] && [ -f "${BOOT_MNT}/extlinux/extlinux.conf" ] && boot_cfg="${BOOT_MNT}/extlinux/extlinux.conf"
    boot_root=""
    case "$boot_cfg" in
        */extlinux.conf)
            # extlinux.conf carries BOTH slots, and the one that boots is the
            # one DEFAULT names. Taking the first root= in the file instead
            # reports slot A's root= whatever the bootloader will really do:
            # before an upgrade on 2026-09-17 this line claimed slot A's
            # PARTUUID while the box was set to boot B, which is the kind of
            # status an operator checks precisely to avoid rebooting blind.
            _ext_label=$(sed -n 's/^[[:space:]]*DEFAULT[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$boot_cfg" 2>/dev/null | head -n1) || true
            if [ -n "$_ext_label" ]; then
                boot_root=$(awk -v want="$_ext_label" '
                    $1 == "LABEL" { inlabel = ($2 == want) }
                    inlabel && $1 == "APPEND" {
                        for (i = 2; i <= NF; i++)
                            if ($i ~ /^root=/) { print $i; exit }
                    }
                ' "$boot_cfg" 2>/dev/null) || true
            fi
            # A file with a single unlabelled APPEND still answers here.
            [ -n "$boot_root" ] || boot_root=$(sed -n 's/.*\(root=[^ ]*\).*/\1/p' "$boot_cfg" 2>/dev/null | head -n1) || true
            unset _ext_label
            ;;
        ?*)
            boot_root=$(sed -n 's/.*\(root=[^ ]*\).*/\1/p' "$boot_cfg" 2>/dev/null | head -n1) || true
            ;;
    esac
    # GRUB-only layout: the next-boot root lives in the slot menuentry of
    # grub.cfg, selected by grub_aa_default.cfg.
    if [ -z "$boot_cfg" ] && [ -f "${BOOT_MNT}/grub/grub.cfg" ]; then
        local grub_slot
        grub_slot=$(sed -n 's/^set default=alpine-\([AB]\).*/\1/p' "${BOOT_MNT}/grub/grub_aa_default.cfg" 2>/dev/null | head -n1) || true
        [ -n "$grub_slot" ] && boot_root=$(sed -n "/vmlinuz-${grub_slot} /s/.*\(root=[^ ]*\).*/\1/p" "${BOOT_MNT}/grub/grub.cfg" 2>/dev/null | head -n1) || true
    fi

    echo "Alpine Anywhere A/B Status"
    echo "=========================="
    echo ""
    echo "Disk:          $(get_boot_disk)"
    echo "Running slot:  $running   (booted from $(get_root_device))"
    echo "Boot slot:     $boot_slot   (next boot -> ${boot_root:-unknown})"
    if [ "$running" != "$boot_slot" ]; then
        echo "  NOTE: boot slot differs from running slot - reboot will switch to $boot_slot"
    fi
    echo ""

    for slot in A B; do
        local mark=""
        [ "$slot" = "$running" ] && mark="${mark} [running]"
        [ "$slot" = "$boot_slot" ] && mark="${mark} [boot]"
        echo "Slot ${slot}${mark}:"
        local ver
        ver=$(get_slot_meta "$slot" "VERSION")
        if [ -n "$ver" ]; then
            echo "  Version:    $ver"
            echo "  Installed:  $(get_slot_meta "$slot" INSTALLED)"
            echo "  Boot count: $(get_slot_meta "$slot" BOOT_COUNT)"
            echo "  Verified:   $(get_slot_meta "$slot" VERIFIED)"
        else
            echo "  (empty)"
        fi
        echo ""
    done
    umount_boot
}

# An upgrade must not rebuild blind.
#
# The build is driven by flags, and their defaults describe a stock Alpine:
# CONTAINERS=none, CUSTOM_SCRIPT empty. On a host that exists to run
# containers, an upgrade with no flags therefore writes a system with no
# container runtime and none of the host's own setup into the inactive slot,
# points the bootloader at it, and says nothing. The failure surfaces at the
# next reboot, which is both the worst moment and the hardest to attribute.
#
# So: proceed when the system carries a build manifest (normal case, written by
# write_build_manifest since manifest version 1), or when the operator passed
# build options explicitly (a pre-manifest system being upgraded by hand, which
# is also what writes the first manifest). Otherwise stop and say what is
# missing. `--no-manifest` is for the case where a stock image really is what
# is wanted.
assert_build_inputs_known() {
    [ "${AA_MANIFEST_LOADED:-false}" = "true" ] && {
        log_info "Build inputs: ${AA_BUILD_MANIFEST} (containers=${CONTAINERS}, custom-script=${CUSTOM_SCRIPT:-none})"
        return 0
    }
    [ "$IGNORE_MANIFEST" = "true" ] && {
        log_warn "No build manifest, and --no-manifest was given: building a STOCK image"
        return 0
    }
    if [ "$CONTAINERS" != "none" ] || [ -n "$CUSTOM_SCRIPT" ]; then
        log_warn "No build manifest on this system; using the options given on the command line"
        log_warn "  containers=${CONTAINERS}, custom-script=${CUSTOM_SCRIPT:-none}"
        log_warn "  This upgrade writes one, so the next can rebuild without them"
        return 0
    fi
    die "Refusing to upgrade: this system carries no build manifest (${AA_BUILD_MANIFEST}) and no build options were given.
An upgrade rebuilds from flags, so it would write a STOCK image into the inactive
slot: no container runtime, no custom build hook, none of this host's setup, and
you would find out at the next reboot.

Pass the options this system was installed with (see its INSTALL.md), for example:
  --hardened --persist --data-fs btrfs --containers docker --custom-script <path>
or --no-manifest if a stock image is genuinely what you want."
}
