#!/bin/sh
# Tests for upgrade.sh - A/B upgrade management (raw-partition design)

Describe 'upgrade.sh'
    Include lib/common.sh
    Include lib/install.sh
    Include lib/upgrade.sh
    Include lib/exec.sh

    # Force the file-based fallback in get_current_slot by neutralising the
    # cmdline/disk derivation (no /proc/cmdline in the test environment).
    no_runtime_disk() {
        get_root_device() { echo ""; }
        get_boot_disk() { return 1; }
    }

    Describe 'get_root_device()'
        setup_cmdline() {
            RDDIR=$(mktemp -d)
            export AA_CMDLINE_FILE="$RDDIR/cmdline" AA_MOUNTS_FILE="$RDDIR/mounts"
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"
        }
        cleanup_cmdline() { rm -rf "$RDDIR"; }
        Before 'setup_cmdline'
        After 'cleanup_cmdline'

        It 'returns a plain /dev root verbatim'
            printf 'BOOT_IMAGE=/vmlinuz root=/dev/sda2 rootfstype=squashfs\n' > "$AA_CMDLINE_FILE"
            When call get_root_device
            The output should equal "/dev/sda2"
        End

        It 'resolves root=PARTUUID to the live squashfs slot device'
            printf 'BOOT_IMAGE=/vmlinuz root=PARTUUID=81a9efcc-fcca-46e6-bdb7-ff77e8cfce61 rootfstype=squashfs\n' > "$AA_CMDLINE_FILE"
            When call get_root_device
            The output should equal "/dev/sda2"
        End

        It 'falls back to the squashfs source when cmdline has no root='
            printf 'BOOT_IMAGE=/vmlinuz quiet\n' > "$AA_CMDLINE_FILE"
            When call get_root_device
            The output should equal "/dev/sda2"
        End
    End

    Describe 'mount_boot() stale-state recovery'
        # A prior upgrade killed mid-flight (SSH severed on a control-host load
        # spike) leaves its EXIT-trap umount unrun, so the mountpoint keeps
        # residual files that shadow the real boot partition and make
        # switch_slot die "No known bootloader config". mount_boot must recover.
        setup_mb() {
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            MB_DIR=$(mktemp -d)
            BOOT_MNT="$MB_DIR/mnt"
            mkdir -p "$BOOT_MNT"
            printf 'SLOT_A_VERSION=stale\n' > "$BOOT_MNT/slots.meta"
            # Readable mounts table that does not list $BOOT_MNT: the real
            # boot_is_mounted sees a trustworthy "not mounted".
            export AA_MOUNTS_FILE="$MB_DIR/mounts"
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"
            MOUNTED=""
            mount() { MOUNTED="$*"; }
            umount() { :; }
            # The lock has its own examples below; taking it here would put
            # fd 9 in the spec runner (these examples need `call`).
            AA_BOOT_LOCK_HELD=1
        }
        cleanup_mb() { rm -rf "$MB_DIR"; unset AA_MOUNTS_FILE AA_BOOT_LOCK_HELD; }
        Before 'setup_mb'
        After 'cleanup_mb'

        It 'clears residual files then mounts the real boot partition'
            When call mount_boot
            The variable MOUNTED should include "/dev/sda1"
            The path "$BOOT_MNT/slots.meta" should not be exist
        End

        It 'skips the residual-file rm when the mounts table is unreadable'
            # An absent/unreadable /proc/mounts is NOT proof the boot partition
            # is unmounted: rm-ing here could delete bootloader files through a
            # live mount. Fail closed and keep the files.
            export AA_MOUNTS_FILE="$MB_DIR/absent/mounts"
            When call mount_boot
            The variable MOUNTED should include "/dev/sda1"
            The path "$BOOT_MNT/slots.meta" should be exist
        End
    End

    Describe 'mount_boot() boot partition lock'
        # Every aa command shares $BOOT_MNT, and mount_boot unmounts whatever is
        # mounted there. On a bench exit the verify-deadline timer fired during
        # a persist: its mount_boot unmounted the upgrade's boot partition, the
        # upgrade wrote its kernel and slots.meta into the bare directory, and
        # switch_slot died "No known bootloader config". The lock serialises
        # them: a second command waits instead of unmounting.
        setup_lock() {
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            LK_DIR=$(mktemp -d)
            BOOT_MNT="$LK_DIR/mnt"
            AA_BOOT_LOCK="$LK_DIR/run/aa/boot.lock"
            AA_BOOT_LOCK_WAIT=2
            LK_LOG="$LK_DIR/calls"
            : > "$LK_LOG"
            export AA_MOUNTS_FILE="$LK_DIR/mounts"
            # Another command holds a live mount of the boot partition.
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" > "$AA_MOUNTS_FILE"
            mount() { echo "mount $*" >> "$LK_LOG"; }
            umount() { echo "umount $*" >> "$LK_LOG"; : > "$AA_MOUNTS_FILE"; }
            # flock stand-in: the first non-blocking try finds the lock busy,
            # the next ones get it; a blocking call is granted at once.
            AA_FLOCK="$LK_DIR/flock"
            printf '#!/bin/sh\nif [ "$1" = -n ]; then\n  if [ -e "%s.tried" ]; then echo "flock ok" >> "%s"; exit 0; fi\n  : > "%s.tried"; echo "flock busy" >> "%s"; exit 1\nfi\necho "flock $*" >> "%s"\n' \
                "$LK_LOG" "$LK_LOG" "$LK_LOG" "$LK_LOG" "$LK_LOG" > "$AA_FLOCK"
            chmod +x "$AA_FLOCK"
            unset AA_BOOT_LOCK_HELD
        }
        lock_perms() {
            printf '%s %s\n' "$(ls -ld "$LK_DIR/run/aa" | cut -c1-10)" "$(ls -l "$AA_BOOT_LOCK" | cut -c1-10)"
        }
        cleanup_lock() { rm -rf "$LK_DIR"; unset AA_MOUNTS_FILE AA_BOOT_LOCK_HELD; }
        Before 'setup_lock'
        After 'cleanup_lock'

        It 'waits for the lock before it touches a mount another command holds'
            # run, not call: the lock fd 9 must not land in the spec runner.
            When run mount_boot
            The stderr should include "Waiting for another aa command"
            The line 1 of contents of file "$LK_LOG" should equal "flock busy"
            The line 2 of contents of file "$LK_LOG" should equal "flock ok"
            The line 3 of contents of file "$LK_LOG" should start with "umount"
            The path "$AA_BOOT_LOCK" should be exist
        End

        It 'gives up after its bound, untouched, while the lock stays busy'
            printf '#!/bin/sh\nexit 1\n' > "$AA_FLOCK"
            When run mount_boot
            The status should be failure
            The stderr should include "Gave up after 2 s"
            The contents of file "$LK_LOG" should not include "mount"
        End

        It 'lets the boot-time verify wait without a bound'
            AA_LOCK_MODE=verify
            When run mount_boot
            The stderr should include "Waiting for another aa command"
            The line 2 of contents of file "$LK_LOG" should equal "flock 9"
            The line 3 of contents of file "$LK_LOG" should start with "umount"
        End

        It 'keeps the lock where only root can open it'
            # Linux grants an exclusive flock on a read-only descriptor: a lock
            # file any account can open is a lock any account can hold forever.
            run_and_report() { ( mount_boot ) 2>/dev/null; lock_perms; }
            When call run_and_report
            The output should equal "drwx------ -rw-------"
        End

        It 'proceeds unlocked when flock is missing, so the boot-time verify is never blocked'
            AA_FLOCK="$LK_DIR/no-such-flock"
            AA_LOCK_MODE=verify
            When call mount_boot
            The stderr should include "not serialised"
            The contents of file "$LK_LOG" should include "mount /dev/sda1"
        End

        It 'lets bootcount proceed unlocked when flock is missing'
            AA_FLOCK="$LK_DIR/no-such-flock"
            AA_LOCK_MODE=lenient
            When call mount_boot
            The stderr should include "not serialised"
            The contents of file "$LK_LOG" should include "mount /dev/sda1"
        End

        It 'refuses an upgrade, switch or rollback when flock is missing'
            AA_FLOCK="$LK_DIR/no-such-flock"
            When run mount_boot
            The status should be failure
            The stderr should include "refusing"
            The contents of file "$LK_LOG" should not include "mount"
        End

        It 'refuses an upgrade, switch or rollback when the lock file cannot be opened'
            AA_BOOT_LOCK="$LK_LOG/lock"
            When run mount_boot
            The status should be failure
            The stderr should include "refusing"
            The contents of file "$LK_LOG" should not include "mount"
        End

        It 'leaves alone a mount this process did not make (a die or a signal before mount_boot)'
            # The exit trap runs umount_boot on every path, including a die
            # before mount_boot (`aa switch Z`) or a signal while waiting: the
            # mount there is the lock holder's, not ours.
            When call umount_boot
            The contents of file "$LK_LOG" should not include "umount"
        End

        It 'gives up, untouched, when the wait for the lock fails'
            printf '#!/bin/sh\nexit 1\n' > "$AA_FLOCK"
            When run mount_boot
            The status should be failure
            The stderr should include "lock"
            The contents of file "$LK_LOG" should not include "umount"
            The contents of file "$LK_LOG" should not include "mount /dev/sda1"
        End

        It 'lets the boot-time verify go on when its wait fails'
            printf '#!/bin/sh\nexit 1\n' > "$AA_FLOCK"
            AA_LOCK_MODE=verify
            When run mount_boot
            The status should be success
            The stderr should include "not serialised"
            The contents of file "$LK_LOG" should include "mount /dev/sda1"
        End

        It 'turns TERM into an exit, so the exit trap is the only cleanup'
            # A command waiting for the lock gets no further than its trap.
            term_self() {
                sh -c '. lib/common.sh; . lib/install.sh; . lib/upgrade.sh
                    install_boot_traps; kill -TERM $$; echo survived'
            }
            When run term_self
            The status should equal 143
            The output should not include "survived"
        End
    End

    Describe 'slot_action_lock_mode()'
        # verify-deadline exists to reboot a slot that never verified; its
        # service runs it once. Refusing or giving up on the lock would leave
        # such a node on that slot for ever, so it treats the lock as verify
        # does: it waits without a bound, and goes on unlocked when no lock
        # can be had.
        It 'lets the verify deadline treat the lock as the boot-time verify does'
            When call slot_action_lock_mode verify-deadline
            The output should equal verify
        End
        It 'keeps verify on its unbounded wait'
            When call slot_action_lock_mode verify
            The output should equal verify
        End
        It 'lets bootcount go on unlocked only when no lock can be had'
            When call slot_action_lock_mode bootcount
            The output should equal lenient
        End
        It 'keeps switch, rollback and status strict'
            check_strict() { for a in switch rollback status; do slot_action_lock_mode "$a"; done; }
            When call check_strict
            The output should equal "strict
strict
strict"
        End
    End

    Describe 'boot partition lock, with a real flock'
        # The stubs above prove the call order only. These take the real lock
        # (util-linux flock on the CI runner, busybox flock on a node).
        no_flock() { ! command -v flock >/dev/null 2>&1; }
        Skip if "flock is not installed" no_flock

        setup_real() {
            RL_DIR=$(mktemp -d)
            RL_LOG="$RL_DIR/log"
            : > "$RL_LOG"
            AA_BOOT_LOCK="$RL_DIR/run/aa/boot.lock"
            mkdir -p "$RL_DIR/run/aa"
            BOOT_MNT="$RL_DIR/mnt"
            # The holder's live mount of the boot partition.
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" > "$RL_DIR/mounts"
            # A waiter in its own shell, as `aa status` would be on a node.
            cat > "$RL_DIR/waiter.sh" <<EOS
. lib/common.sh; . lib/install.sh; . lib/upgrade.sh
AA_BOOT_LOCK="$AA_BOOT_LOCK" BOOT_MNT="$BOOT_MNT" AA_MOUNTS_FILE="$RL_DIR/mounts" AA_FLOCK=flock AA_BOOT_LOCK_WAIT=20
get_boot_disk() { echo /dev/sda; }
get_part_dev() { echo "/dev/sda\$2"; }
mount() { echo "mount \$*" >> "$RL_LOG"; }
umount() { echo "umount \$*" >> "$RL_LOG"; : > "\$AA_MOUNTS_FILE"; }
install_boot_traps
mount_boot
EOS
        }
        cleanup_real() { rm -rf "$RL_DIR"; }
        Before 'setup_real'
        After 'cleanup_real'

        # hold SECONDS: take the lock, log held/released around a sleep.
        hold() {
            flock "$AA_BOOT_LOCK" sh -c "echo held >> '$RL_LOG'; sleep $1; echo released >> '$RL_LOG'" &
            HOLDER=$!
            n=0; until grep -q held "$RL_LOG" || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
        }

        It 'waits for the holder to release before it unmounts anything'
            contend() {
                hold 2
                sh "$RL_DIR/waiter.sh" 2>/dev/null
                wait "$HOLDER"
                cat "$RL_LOG"
            }
            When call contend
            The line 1 of output should equal "held"
            The line 2 of output should equal "released"
            The line 3 of output should start with "umount"
        End

        It 'leaves the holder mount alone when its wait is interrupted'
            interrupt() {
                hold 3
                sh "$RL_DIR/waiter.sh" 2>"$RL_DIR/err" &
                w=$!
                n=0; until grep -q Waiting "$RL_DIR/err" || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
                kill -TERM "$w"
                rc=0; wait "$w" || rc=$?
                wait "$HOLDER"
                echo "rc=$rc"
                cat "$RL_LOG"
            }
            When call interrupt
            The line 1 of output should equal "rc=143"
            The output should not include "umount"
            The output should not include "mount /dev/sda1"
            The output should include "released"
        End
    End

    Describe 'strip_partition()'
        It 'strips a plain sdX partition'
            When call strip_partition "/dev/sda3"
            The output should equal "/dev/sda"
        End
        It 'strips an nvme pN partition'
            When call strip_partition "/dev/nvme0n1p3"
            The output should equal "/dev/nvme0n1"
        End
        It 'strips an mmcblk pN partition'
            When call strip_partition "/dev/mmcblk0p2"
            The output should equal "/dev/mmcblk0"
        End
    End

    Describe 'slot_to_partnum()'
        It 'maps slot A to partition 2'
            When call slot_to_partnum "A"
            The output should equal "2"
        End
        It 'maps slot B to partition 3'
            When call slot_to_partnum "B"
            The output should equal "3"
        End
    End

    Describe 'get_inactive_slot()'
        Context 'when current slot is A'
            setup() {
                no_runtime_disk
                BOOT_MNT=$(mktemp -d)
                echo "A" > "${BOOT_MNT}/current_slot"
            }
            cleanup() { rm -rf "$BOOT_MNT"; }
            Before 'setup'
            After 'cleanup'

            It 'returns B'
                When call get_inactive_slot
                The output should equal "B"
            End
        End

        Context 'when current slot is B'
            setup() {
                no_runtime_disk
                BOOT_MNT=$(mktemp -d)
                echo "B" > "${BOOT_MNT}/current_slot"
            }
            cleanup() { rm -rf "$BOOT_MNT"; }
            Before 'setup'
            After 'cleanup'

            It 'returns A'
                When call get_inactive_slot
                The output should equal "A"
            End
        End

        Context 'when the active slot is unknown'
            setup() {
                no_runtime_disk
                BOOT_MNT=$(mktemp -d)
            }
            cleanup() { rm -rf "$BOOT_MNT"; }
            Before 'setup'
            After 'cleanup'

            It 'propagates the failure instead of inventing a target'
                When run get_inactive_slot
                The status should be failure
                The stderr should include "Cannot determine the active slot"
            End
        End
    End

    Describe 'get_current_slot()'
        Context 'when current_slot file exists'
            setup() {
                no_runtime_disk
                BOOT_MNT=$(mktemp -d)
                echo "B" > "${BOOT_MNT}/current_slot"
            }
            cleanup() { rm -rf "$BOOT_MNT"; }
            Before 'setup'
            After 'cleanup'

            It 'returns the slot from the marker file'
                When call get_current_slot
                The output should equal "B"
            End
        End

        Context 'when current_slot file does not exist'
            setup() {
                no_runtime_disk
                BOOT_MNT=$(mktemp -d)
            }
            cleanup() { rm -rf "$BOOT_MNT"; }
            Before 'setup'
            After 'cleanup'

            It 'fails closed instead of guessing a slot'
                When run get_current_slot
                The status should be failure
                The stderr should include "Cannot determine the active slot"
                The stderr should include "current_slot"
                The stderr should include "aa status"
            End
        End

        Context 'when current_slot file holds garbage'
            setup() {
                no_runtime_disk
                BOOT_MNT=$(mktemp -d)
                echo "X" > "${BOOT_MNT}/current_slot"
            }
            cleanup() { rm -rf "$BOOT_MNT"; }
            Before 'setup'
            After 'cleanup'

            It 'fails closed instead of guessing a slot'
                When run get_current_slot
                The status should be failure
                The stderr should include "Cannot determine the active slot"
            End
        End
    End

    Describe 'slot metadata'
        setup() { BOOT_MNT=$(mktemp -d); }
        cleanup() { rm -rf "$BOOT_MNT"; }
        Before 'setup'
        After 'cleanup'

        It 'sets and reads back a slot key'
            When call set_slot_meta "B" "VERSION" "3.20"
            The path "${BOOT_MNT}/slots.meta" should be exist
        End

        It 'round-trips a value'
            set_slot_meta "A" "VERSION" "3.20"
            When call get_slot_meta "A" "VERSION"
            The output should equal "3.20"
        End

        It 'updates an existing key in place'
            set_slot_meta "A" "BOOT_COUNT" "1"
            set_slot_meta "A" "BOOT_COUNT" "2"
            When call get_slot_meta "A" "BOOT_COUNT"
            The output should equal "2"
        End
    End

    Describe 'live_root_backing_dev()'
        setup_live() {
            LRDIR=$(mktemp -d)
            export AA_MOUNTS_FILE="$LRDIR/mounts" AA_SYS_BLOCK_DIR="$LRDIR/sys"
        }
        cleanup_live() { rm -rf "$LRDIR"; unset AA_MOUNTS_FILE AA_SYS_BLOCK_DIR; }
        Before 'setup_live'
        After 'cleanup_live'

        It 'returns the live squashfs source verbatim'
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"
            When call live_root_backing_dev
            The output should equal "/dev/sda2"
        End

        It 'resolves a dm-mapped root to its backing partition'
            printf '/dev/dm-0 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"
            mkdir -p "$LRDIR/sys/dm-0/slaves/sda2"
            When call live_root_backing_dev
            The output should equal "/dev/sda2"
        End

        It 'returns nothing when no squashfs root is mounted'
            printf '/dev/sda1 / ext4 rw 0 0\n' > "$AA_MOUNTS_FILE"
            When call live_root_backing_dev
            The output should equal ""
        End
    End

    Describe 'install_to_slot()'
        setup_install() {
            IDIR=$(mktemp -d)
            export AA_MOUNTS_FILE="$IDIR/mounts"
            printf '/dev/sda3 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            generate_system_squashfs() { echo built > "$IDIR/built"; }
            record_slot_kernel() { :; }
            WORK_DIR=$(mktemp -d)
        }
        cleanup_install() { rm -rf "$IDIR" "$WORK_DIR"; unset AA_MOUNTS_FILE; }
        Before 'setup_install'
        After 'cleanup_install'

        It 'refuses to write the target slot over the live root device'
            When run install_to_slot B 3.20
            The status should be failure
            The stderr should include "live root"
            The path "$IDIR/built" should not be exist
        End

        It 'leaves the target slot untouched when the boot partition is not mounted'
            # The slot device and its record on the boot partition go together:
            # writing one without the other leaves a record that lies.
            BOOT_MNT="$IDIR/boot"
            mkdir -p "$BOOT_MNT"
            write_image_to_device() { echo written > "$IDIR/written"; }
            When run install_to_slot A 3.20
            The status should be failure
            The stderr should include "not mounted"
            The path "$IDIR/written" should not be exist
        End

        It 'keeps the lock fd away from the build, and on the slot write'
            # A child holding fd 9 holds the lock: the multi-minute build (apk,
            # chroot, mksquashfs) must not keep it past a killed holder. dd
            # keeps it: until dd ends, the slot it writes is still in use.
            BOOT_MNT="$IDIR/boot"
            mkdir -p "$BOOT_MNT"
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" >> "$AA_MOUNTS_FILE"
            verity_enabled() { return 1; }
            place_slot_kernel() { :; }
            fd9() { if { true >&9; } 2>/dev/null; then echo "$1 open"; else echo "$1 closed"; fi >> "$IDIR/fd9"; }
            generate_system_squashfs() { fd9 build; }
            write_image_to_device() { fd9 write; echo deadbeef; }
            install_holding_lock() { set -e; exec 9>"$IDIR/lock"; install_to_slot A 3.20; }
            When run install_holding_lock
            The status should be success
            The line 1 of contents of file "$IDIR/fd9" should equal "build closed"
            The line 2 of contents of file "$IDIR/fd9" should equal "write open"
            The stdout should be defined
            The stderr should be defined
        End

        It 'stops before the kernel and the record when the boot partition went away during the write'
            # A node's old, unlocked aa (its deadline) can still unmount during
            # the multi-minute write: the kernel and the record would then go
            # into the bare directory, over the slot's dropped record.
            BOOT_MNT="$IDIR/boot"
            mkdir -p "$BOOT_MNT"
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" >> "$AA_MOUNTS_FILE"
            verity_enabled() { return 1; }
            place_slot_kernel() { echo placed > "$IDIR/placed"; }
            write_image_to_device() { printf '/dev/sda3 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"; echo deadbeef; }
            install_errexit() { set -e; install_to_slot A 3.20; }
            When run install_errexit
            The status should be failure
            The stderr should include "not mounted"
            The path "$IDIR/placed" should not be exist
            The stdout should be defined
        End

        It 'writes VERSION last, so a death on the verity keys leaves no versioned record'
            BOOT_MNT="$IDIR/boot"
            mkdir -p "$BOOT_MNT"
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" >> "$AA_MOUNTS_FILE"
            : > "$BOOT_MNT/slots.meta"
            verity_enabled() { return 0; }
            format_verity_slot() { echo "hash salt 100 200"; }
            sha256_file() { echo deadbeef; }
            place_slot_kernel() { :; }
            verity_sig_for_hash() { echo sig; }
            verity_assert_sig_or_die() { die "signature does not verify"; }
            install_errexit() { set -e; install_to_slot A 3.20; }
            When run install_errexit
            The status should be failure
            The stderr should include "signature does not verify"
            The contents of file "$BOOT_MNT/slots.meta" should not include "SLOT_A_VERSION="
            The stdout should be defined
        End

        It 'drops the slot record before writing, so an interrupted write leaves no bootable record'
            # Killed between the device write and the new record, a persist
            # used to leave the previous image's record (VERIFIED=true) over a
            # half-written partition: the boot guard's rollback or an `aa
            # switch` would boot it, and a verified slot is never rolled back.
            BOOT_MNT="$IDIR/boot"
            mkdir -p "$BOOT_MNT"
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" >> "$AA_MOUNTS_FILE"
            printf 'SLOT_A_VERSION=old\nSLOT_A_VERIFIED=true\nSLOT_A_BOOT_COUNT=0\nSLOT_B_VERSION=3.20\n' > "$BOOT_MNT/slots.meta"
            verity_enabled() { return 1; }
            write_image_to_device() { die "write interrupted"; }
            # errexit as in the real script (common.sh sets -eu), so the death
            # inside the command substitution stops install_to_slot there.
            install_errexit() { set -e; install_to_slot "$@"; }
            When run install_errexit A 3.20
            The status should be failure
            The stderr should include "write interrupted"
            The contents of file "$BOOT_MNT/slots.meta" should not include "SLOT_A_VERSION="
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_A_VERIFIED=false"
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_VERSION=3.20"
        End
    End

    Describe 'install_secondary_slot()'
        # The twin of install_to_slot (`--install --slot B` on an existing
        # layout): the same lock, and the same record drop before the write.
        setup_sec() {
            SDIR=$(mktemp -d)
            export AA_MOUNTS_FILE="$SDIR/mounts"
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n' > "$AA_MOUNTS_FILE"
            get_part_dev() { echo "/dev/sda$2"; }
            is_block_device() { return 0; }
            persist_enabled() { return 1; }
            verity_enabled() { return 1; }
            generate_system_squashfs() { echo build >> "$SDIR/log"; }
            place_slot_kernel() { echo kernel >> "$SDIR/log"; }
            BOOT_MNT="$SDIR/boot"
            mkdir -p "$BOOT_MNT"
            printf 'SLOT_B_VERSION=old\nSLOT_B_VERIFIED=true\nSLOT_A_VERSION=3.24\n' > "$BOOT_MNT/slots.meta"
            mount_boot() {
                echo "mount_boot $*" >> "$SDIR/log"
                printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" >> "$AA_MOUNTS_FILE"
            }
            umount_boot() { echo umount_boot >> "$SDIR/log"; }
            record_slot_kernel() { :; }
            WORK_DIR=$(mktemp -d)
        }
        cleanup_sec() { rm -rf "$SDIR" "$WORK_DIR"; unset AA_MOUNTS_FILE; }
        Before 'setup_sec'
        After 'cleanup_sec'
        install_sec_errexit() { set -e; install_secondary_slot /dev/sda B; }

        It 'mounts the boot partition under the lock before anything is built or written'
            write_image_to_device() { echo write >> "$SDIR/log"; echo deadbeef; }
            When run install_sec_errexit
            The status should be success
            The line 1 of contents of file "$SDIR/log" should equal "mount_boot /dev/sda"
            The line 2 of contents of file "$SDIR/log" should equal "build"
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_VERSION="
            The stdout should be defined
            The stderr should be defined
        End

        It 'drops the slot record before writing, so an interrupted write leaves no bootable record'
            write_image_to_device() { die "killed mid-write"; }
            When run install_sec_errexit
            The status should be failure
            The stderr should include "killed mid-write"
            The contents of file "$BOOT_MNT/slots.meta" should not include "SLOT_B_VERSION="
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_VERIFIED=false"
            The stdout should be defined
        End
    End

    Describe 'sed_inplace_checked()'
        setup() {
            F=$(mktemp)
            printf 'kernel=vmlinuz-A\nother=1\n' > "$F"
        }
        cleanup() { rm -f "$F"; }
        Before 'setup'
        After 'cleanup'

        It 'edits a file in place portably and verifies the result'
            When call sed_inplace_checked "$F" "^kernel=vmlinuz-B\$" -e 's|^kernel=vmlinuz-[AB].*|kernel=vmlinuz-B|'
            The contents of file "$F" should include "vmlinuz-B"
        End

        It 'aborts (leaving file intact) on a no-op edit'
            When run sed_inplace_checked "$F" "^kernel=vmlinuz-B\$" -e 's|^nomatch$|x|'
            The status should be failure
            The stderr should include "expected state"
            The contents of file "$F" should include "vmlinuz-A"
        End
    End

    Describe 'switch_slot()'
        setup() {
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            BOOT_MNT=$(mktemp -d)
            {
                echo 'arm_64bit=1'
                echo '[pi4]'
                echo 'kernel=vmlinuz-A'
                echo 'initramfs initramfs-A followkernel'
            } > "$BOOT_MNT/config.txt"
            echo 'root=/dev/sda2 rootfstype=squashfs' > "$BOOT_MNT/cmdline.txt"
            # switch_slot refuses an empty target slot: give slot B an installed image.
            printf 'SLOT_B_VERSION=3.20\n' > "$BOOT_MNT/slots.meta"
            # The boot partition is mounted on $BOOT_MNT.
            export AA_MOUNTS_FILE="${BOOT_MNT}.mounts"
            printf '/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" > "$AA_MOUNTS_FILE"
        }
        cleanup() {
            rm -rf "$BOOT_MNT" "${BOOT_MNT}.mounts" "${BOOT_MNT}.bin" "${BOOT_MNT}.reboot"
            unset AA_MOUNTS_FILE
        }
        Before 'setup'
        After 'cleanup'

        It 'refuses to switch when another device is mounted there'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            printf '/dev/sdb1 %s ext4 rw 0 0\n' "$BOOT_MNT" > "$AA_MOUNTS_FILE"
            When run switch_slot B
            The status should be failure
            The stderr should include "/dev/sda1"
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-A"
        End

        It 'refuses to switch when the boot partition is not mounted any more'
            # A bare $BOOT_MNT holds no bootloader config: writing there flips
            # nothing the firmware reads. Say so, instead of "No known bootloader".
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            : > "$AA_MOUNTS_FILE"
            When run switch_slot B
            The status should be failure
            The stderr should include "not mounted"
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-A"
            The path "$BOOT_MNT/current_slot" should not be exist
        End

        It 'flips the RPi config.txt + cmdline + marker to the new slot'
            When call switch_slot B
            The contents of file "$BOOT_MNT/config.txt" should include "kernel=vmlinuz-B"
            The contents of file "$BOOT_MNT/config.txt" should include "initramfs initramfs-B followkernel"
            The contents of file "$BOOT_MNT/cmdline.txt" should include "root=/dev/sda3"
            The contents of file "$BOOT_MNT/current_slot" should include "B"
            The stderr should be defined
        End

        It 'adds aaverity=1 only when the target slot has a ROOT_HASH (verity)'
            printf 'SLOT_B_VERSION=3.20\nSLOT_B_ROOT_HASH=deadbeef\n' > "$BOOT_MNT/slots.meta"
            When call switch_slot B
            The contents of file "$BOOT_MNT/cmdline.txt" should include "aaverity=1"
            The stderr should be defined
        End

        It 'omits aaverity for a non-verity target slot'
            printf 'SLOT_B_VERSION=3.20\n' > "$BOOT_MNT/slots.meta"
            When call switch_slot B
            The contents of file "$BOOT_MNT/cmdline.txt" should not include "aaverity"
            The stderr should be defined
        End

        It 'refuses to switch to a slot with no installed image'
            printf '' > "$BOOT_MNT/slots.meta"
            When run switch_slot B
            The status should be failure
            The stderr should include "no image installed"
        End

        It 'flips both bootloaders on x86: extlinux DEFAULT and the GRUB default'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux" "$BOOT_MNT/grub"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            When call switch_slot B
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-B"
            The contents of file "$BOOT_MNT/grub/grub_aa_default.cfg" should include "set default=alpine-B"
            The contents of file "$BOOT_MNT/current_slot" should include "B"
            The stderr should be defined
        End

        It 'skips the GRUB write on a BIOS-only x86 boot partition (no grub dir)'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            When call switch_slot B
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-B"
            The path "$BOOT_MNT/grub/grub_aa_default.cfg" should not be exist
            The stderr should be defined
        End

        It 'flips the GRUB default on a GRUB-only boot partition (UEFI, no extlinux)'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/grub"
            printf 'set default=alpine-A\n' > "$BOOT_MNT/grub/grub_aa_default.cfg"
            printf 'menuentry "Alpine Linux (Slot A)" --id alpine-A {\n}\n' > "$BOOT_MNT/grub/grub.cfg"
            When call switch_slot B
            The contents of file "$BOOT_MNT/grub/grub_aa_default.cfg" should include "set default=alpine-B"
            The contents of file "$BOOT_MNT/current_slot" should include "B"
            The stderr should be defined
        End

        It 'gives the target slot a fresh boot count and leaves it unverified'
            # The boot guard rolls a slot back once its count passes
            # MAX_BOOT_ATTEMPTS unverified. A count left by boots that failed
            # before an operator switched back to the slot would roll it back
            # on its very next boot (count 3 on a bench exit).
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            printf 'SLOT_B_VERSION=3.20\nSLOT_B_VERIFIED=false\nSLOT_B_BOOT_COUNT=2\n' > "$BOOT_MNT/slots.meta"
            When call switch_slot B
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_BOOT_COUNT=0"
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_VERIFIED=false"
            The stderr should be defined
        End

        It 'keeps the boot count of a slot put back under the loader with keep-count'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            printf 'SLOT_B_VERSION=3.20\nSLOT_B_VERIFIED=false\nSLOT_B_BOOT_COUNT=1\n' > "$BOOT_MNT/slots.meta"
            When call switch_slot B keep-count
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_BOOT_COUNT=1"
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-B"
            The stderr should be defined
        End

        It 'lets the boot guard give a slot switched to after failed boots its retry, not a rollback'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            printf 'SLOT_A_VERSION=3.20\nSLOT_A_VERIFIED=true\nSLOT_A_BOOT_COUNT=0\nSLOT_B_VERSION=3.20\nSLOT_B_VERIFIED=false\nSLOT_B_BOOT_COUNT=2\n' \
                > "$BOOT_MNT/slots.meta"
            switch_then_boot_b() {
                switch_slot B 2>/dev/null
                # The real boot guard, on slot B's next boot, with the
                # system-mutating applets stubbed.
                GB="${BOOT_MNT}.bin"
                mkdir -p "$GB"
                for b in mount umount sync modprobe; do printf '#!/bin/sh\n' > "$GB/$b"; chmod +x "$GB/$b"; done
                printf '#!/bin/sh\necho fired >> "%s"\n' "${BOOT_MNT}.reboot" > "$GB/reboot"; chmod +x "$GB/reboot"
                PATH="$GB:$PATH" AA_BOOT_DIR="$BOOT_MNT" sh lib/initramfs/init.aa /dev/sda3 ""
            }
            When run switch_then_boot_b
            The status should be success
            The path "${BOOT_MNT}.reboot" should not be exist
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_BOOT_COUNT=1"
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-B"
            The stdout should be defined
            The stderr should be defined
        End

        It 'rolls that slot back on its second unverified boot: exactly one retry'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            mkdir -p "$BOOT_MNT/extlinux"
            echo 'DEFAULT alpine-A' > "$BOOT_MNT/extlinux/extlinux.conf"
            printf 'SLOT_A_VERSION=3.20\nSLOT_A_VERIFIED=true\nSLOT_A_BOOT_COUNT=0\nSLOT_B_VERSION=3.20\nSLOT_B_VERIFIED=false\nSLOT_B_BOOT_COUNT=2\n' \
                > "$BOOT_MNT/slots.meta"
            switch_then_boot_b_twice() {
                switch_slot B 2>/dev/null
                GB="${BOOT_MNT}.bin"
                mkdir -p "$GB"
                for b in mount umount sync modprobe; do printf '#!/bin/sh\n' > "$GB/$b"; chmod +x "$GB/$b"; done
                printf '#!/bin/sh\necho fired >> "%s"\n' "${BOOT_MNT}.reboot" > "$GB/reboot"; chmod +x "$GB/reboot"
                PATH="$GB:$PATH" AA_BOOT_DIR="$BOOT_MNT" sh lib/initramfs/init.aa /dev/sda3 ""
                [ -e "${BOOT_MNT}.reboot" ] && { echo "rolled back on the first boot"; return 1; }
                # B never verified: its second boot.
                PATH="$GB:$PATH" AA_BOOT_DIR="$BOOT_MNT" sh lib/initramfs/init.aa /dev/sda3 ""
            }
            When run switch_then_boot_b_twice
            The status should be success
            The path "${BOOT_MNT}.reboot" should be exist
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_BOOT_COUNT=2"
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-A"
            The contents of file "$BOOT_MNT/current_slot" should include "A"
            The stdout should be defined
            The stderr should be defined
        End

        It 'dies when no bootloader config exists at all'
            rm -f "$BOOT_MNT/config.txt" "$BOOT_MNT/cmdline.txt"
            When run switch_slot B
            The status should be failure
            The stderr should include "No known bootloader config"
            The path "$BOOT_MNT/current_slot" should not be exist
        End
    End

    Describe 'show_status()'
        setup_status() {
            get_boot_disk() { echo /dev/sda; }
            get_root_device() { echo /dev/sda2; }
            get_part_dev() { echo "/dev/sda$2"; }
            mount_boot() { :; }
            umount_boot() { :; }
            BOOT_MNT=$(mktemp -d)
            echo B > "$BOOT_MNT/current_slot"
            mkdir -p "$BOOT_MNT/grub"
            printf 'set default=alpine-B\n' > "$BOOT_MNT/grub/grub_aa_default.cfg"
            {
                echo 'menuentry "Alpine Linux (Slot A)" --id alpine-A {'
                echo '    linux ($aaroot)/vmlinuz-A root=PARTUUID=aaaa quiet'
                echo '}'
                echo 'menuentry "Alpine Linux (Slot B)" --id alpine-B {'
                echo '    linux ($aaroot)/vmlinuz-B root=PARTUUID=bbbb quiet'
                echo '}'
            } > "$BOOT_MNT/grub/grub.cfg"
        }
        cleanup_status() { rm -rf "$BOOT_MNT"; }
        Before 'setup_status'
        After 'cleanup_status'

        It 'reports the next-boot root from grub.cfg on a GRUB-only layout'
            When call show_status
            The output should include "Boot slot:     B"
            The output should include "root=PARTUUID=bbbb"
            The stderr should be defined
        End

        # extlinux.conf holds BOTH slots. Reading the first root= in the file
        # reports slot A whatever the bootloader will do, which is how a box
        # set to boot B advertised A's PARTUUID on 2026-09-17. An operator
        # reads this line precisely to decide whether it is safe to reboot.
        setup_extlinux() {
            rm -rf "$BOOT_MNT/grub"
            mkdir -p "$BOOT_MNT/extlinux"
            {
                echo 'DEFAULT alpine-B'
                echo 'LABEL alpine-A'
                echo '    APPEND root=PARTUUID=aaaa rootfstype=squashfs quiet'
                echo 'LABEL alpine-B'
                echo '    APPEND root=PARTUUID=bbbb rootfstype=squashfs quiet'
            } > "$BOOT_MNT/extlinux/extlinux.conf"
        }

        It 'reports the label DEFAULT names, not the first one in the file'
            setup_extlinux
            When call show_status
            The output should include "Boot slot:     B"
            The output should include "root=PARTUUID=bbbb"
            The output should not include "root=PARTUUID=aaaa"
            The stderr should be defined
        End

        It 'follows DEFAULT when it points at the other slot'
            setup_extlinux
            sed -i.bak 's/^DEFAULT alpine-B/DEFAULT alpine-A/' "$BOOT_MNT/extlinux/extlinux.conf"
            echo A > "$BOOT_MNT/current_slot"
            When call show_status
            The output should include "Boot slot:     A"
            The output should include "root=PARTUUID=aaaa"
            The output should not include "root=PARTUUID=bbbb"
            The stderr should be defined
        End

        It 'still answers on a single unlabelled APPEND'
            rm -rf "$BOOT_MNT/grub"
            mkdir -p "$BOOT_MNT/extlinux"
            printf 'APPEND root=PARTUUID=cccc rootfstype=squashfs\n' > "$BOOT_MNT/extlinux/extlinux.conf"
            When call show_status
            The output should include "root=PARTUUID=cccc"
            The stderr should be defined
        End
    End

    Describe 'enforce_verify_deadline()'
        setup_deadline() {
            mount_boot() { :; }
            umount_boot() { :; }
            get_current_slot() { echo B; }
            BOOT_MNT=$(mktemp -d)
            REBOOTED="$BOOT_MNT/rebooted"
            reboot_now() { : > "$REBOOTED"; }
        }
        cleanup_deadline() { rm -rf "$BOOT_MNT"; }
        Before 'setup_deadline'
        After 'cleanup_deadline'

        It 'leaves a verified slot alone'
            printf 'SLOT_A_VERSION=3.20\nSLOT_A_VERIFIED=true\nSLOT_B_VERSION=3.24\nSLOT_B_VERIFIED=true\n' > "$BOOT_MNT/slots.meta"
            When call enforce_verify_deadline
            The status should be success
            The path "$REBOOTED" should not be exist
            The stderr should include "verified"
        End

        It 'reboots an unverified slot into the boot guard when the other slot is a verified image'
            printf 'SLOT_A_VERSION=3.20\nSLOT_A_VERIFIED=true\nSLOT_B_VERSION=3.24\nSLOT_B_VERIFIED=false\n' > "$BOOT_MNT/slots.meta"
            When call enforce_verify_deadline
            The status should be success
            The path "$REBOOTED" should be exist
            The contents of file "$BOOT_MNT/aa.log" should include "verify-deadline"
            The stderr should include "rolls back to A"
        End

        It 'keeps an unverified slot when the other slot is no verified image to land on'
            printf 'SLOT_A_VERSION=3.20\nSLOT_A_VERIFIED=false\nSLOT_B_VERSION=3.24\nSLOT_B_VERIFIED=false\n' > "$BOOT_MNT/slots.meta"
            When call enforce_verify_deadline
            The status should be success
            The path "$REBOOTED" should not be exist
            The stderr should include "keeping"
        End

        It 'does not reboot while the boot guard is halted, which would only boot the same slot again'
            printf 'SLOT_A_VERSION=3.20\nSLOT_A_VERIFIED=true\nSLOT_B_VERSION=3.24\nSLOT_B_VERIFIED=false\nBOOT_HALTED=1\n' > "$BOOT_MNT/slots.meta"
            When call enforce_verify_deadline
            The status should be success
            The path "$REBOOTED" should not be exist
            The stderr should include "BOOT_HALTED"
        End

        It 'is reachable as the verify-deadline slot action'
            When call parse_arguments verify-deadline
            The variable SLOT_ACTION should equal "verify-deadline"
        End
    End

    Describe 'run_upgrade() second persist without a reboot'
        # The first persist pointed the loader at B; the node still runs A.
        # A second persist targets B again: the slot the loader boots.
        setup_ru() {
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            get_current_slot() { echo A; }
            mount_boot() { :; }
            umount_boot() { :; }
            assert_build_inputs_known() { :; }
            generate_system_squashfs() { :; }
            place_slot_kernel() { :; }
            verity_enabled() { return 1; }
            BOOT_MNT=$(mktemp -d)
            export AA_MOUNTS_FILE="${BOOT_MNT}.mounts"
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" > "$AA_MOUNTS_FILE"
            mkdir -p "$BOOT_MNT/extlinux" "$BOOT_MNT/grub"
            echo 'DEFAULT alpine-B' > "$BOOT_MNT/extlinux/extlinux.conf"
            echo 'set default=alpine-B' > "$BOOT_MNT/grub/grub_aa_default.cfg"
            echo B > "$BOOT_MNT/current_slot"
            printf 'SLOT_A_VERSION=3.24\nSLOT_A_VERIFIED=true\nSLOT_A_BOOT_COUNT=0\nSLOT_B_VERSION=3.24\nSLOT_B_VERIFIED=false\nSLOT_B_BOOT_COUNT=0\n' \
                > "$BOOT_MNT/slots.meta"
            DRY_RUN=false FORCE=true
            record_slot_kernel() { :; }
            WORK_DIR=$(mktemp -d)
        }
        cleanup_ru() { rm -rf "$BOOT_MNT" "${BOOT_MNT}.mounts" "$WORK_DIR"; unset AA_MOUNTS_FILE; DRY_RUN=true; }
        Before 'setup_ru'
        After 'cleanup_ru'
        # errexit as in the real script, so a death in $(...) stops the upgrade.
        upgrade_errexit() { set -e; run_upgrade 3.24; }

        It 'puts the loader back on the running slot before overwriting the slot it points at'
            write_image_to_device() { die "killed mid-write"; }
            When run upgrade_errexit
            The status should be failure
            The stderr should include "killed mid-write"
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-A"
            The contents of file "$BOOT_MNT/grub/grub_aa_default.cfg" should include "alpine-A"
            The contents of file "$BOOT_MNT/current_slot" should include "A"
            The contents of file "$BOOT_MNT/slots.meta" should not include "SLOT_B_VERSION="
            The stdout should be defined
        End

        It 'points the loader at the new slot once it is written'
            write_image_to_device() { echo deadbeef; }
            When run upgrade_errexit
            The status should be success
            The contents of file "$BOOT_MNT/extlinux/extlinux.conf" should include "DEFAULT alpine-B"
            The contents of file "$BOOT_MNT/current_slot" should include "B"
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_VERSION=3.24"
            The stdout should be defined
            The stderr should be defined
        End
    End

    Describe 'run_upgrade() from an unverified slot'
        # The target is the only verified fallback: overwriting it from a slot
        # that never verified leaves the node nothing to roll back to.
        setup_uv() {
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            get_current_slot() { echo A; }
            mount_boot() { :; }
            umount_boot() { :; }
            assert_build_inputs_known() { :; }
            install_to_slot() { echo "wrote $1" >> "${BOOT_MNT}.log"; }
            switch_slot() { echo "switch $*" >> "${BOOT_MNT}.log"; }
            BOOT_MNT=$(mktemp -d)
            printf 'SLOT_A_VERSION=3.24\nSLOT_A_VERIFIED=false\nSLOT_A_BOOT_COUNT=1\nSLOT_B_VERSION=3.24\nSLOT_B_VERIFIED=true\n' \
                > "$BOOT_MNT/slots.meta"
            : > "${BOOT_MNT}.log"
            DRY_RUN=false
        }
        cleanup_uv() { rm -rf "$BOOT_MNT" "${BOOT_MNT}.log"; DRY_RUN=true FORCE=true REPLACE_VERIFIED_FALLBACK=false; }
        Before 'setup_uv'
        After 'cleanup_uv'

        It 'refuses, leaving the verified slot as it is'
            FORCE=false ASSUME_YES=true
            When run run_upgrade 3.24
            The status should be failure
            The stderr should include "not verified"
            The contents of file "${BOOT_MNT}.log" should not include "wrote"
            The stdout should be defined
        End

        It 'still refuses with -f, which only skips prompts'
            # deploy-exit.sh passes its own -f (skip the disk-wipe prompt)
            # through: a habitual -f must not overwrite the fallback.
            FORCE=true
            When run run_upgrade 3.24
            The status should be failure
            The stderr should include "--replace-verified-fallback"
            The contents of file "${BOOT_MNT}.log" should not include "wrote"
            The stdout should be defined
        End

        It 'goes on with --replace-verified-fallback'
            FORCE=true REPLACE_VERIFIED_FALLBACK=true
            When run run_upgrade 3.24
            The status should be success
            The stderr should include "not verified"
            The contents of file "${BOOT_MNT}.log" should include "wrote B"
            The stdout should be defined
        End

        It 'parses --replace-verified-fallback'
            When call parse_arguments upgrade --replace-verified-fallback root@host
            The variable REPLACE_VERIFIED_FALLBACK should equal true
        End

        It 'passes --replace-verified-fallback to the node, and -f as -f'
            ssh_exec_interactive() { echo "$1"; }
            aa_version() { echo test; }
            show_remote() { FORCE=true REPLACE_VERIFIED_FALLBACK=true CUSTOM_SCRIPT="" CUSTOM_FILES="" SSH_HOST_KEY_DIR="" ENCRYPT_DATA=false; run_on_remote upgrade 2>/dev/null; }
            When call show_remote
            The output should include " -f "
            The output should include "--replace-verified-fallback"
        End
    End

    Describe 'Upgrade constants'
        It 'defines max boot attempts'
            The variable MAX_BOOT_ATTEMPTS should equal 1
        End
    End
    Describe 'assert_build_inputs_known()'
        # The guard that stands between `aa upgrade` on a container host and a
        # stock image in the inactive slot. Each branch is one way an operator
        # can arrive at the upgrade.
        setup_guard() {
            AA_BUILD_MANIFEST=/nonexistent/install.conf
            AA_MANIFEST_LOADED=false
            IGNORE_MANIFEST=false
            CONTAINERS=none
            CUSTOM_SCRIPT=""
        }
        Before 'setup_guard'

        It 'proceeds when the system carries a build manifest'
            AA_MANIFEST_LOADED=true
            CONTAINERS=docker
            When call assert_build_inputs_known
            The status should be success
            The stderr should include "Build inputs"
        End

        It 'proceeds when build options were given on the command line'
            CONTAINERS=docker
            When call assert_build_inputs_known
            The status should be success
            The stderr should include "No build manifest"
        End

        It 'proceeds on a custom script alone, with no container runtime'
            CUSTOM_SCRIPT=/tmp/hook.sh
            When call assert_build_inputs_known
            The status should be success
            The stderr should include "custom-script=/tmp/hook.sh"
        End

        It 'refuses a bare upgrade on a system with no manifest'
            When run assert_build_inputs_known
            The status should be failure
            The stderr should include "Refusing to upgrade"
            The stderr should include "STOCK image"
        End

        It 'builds a stock image when the operator asks for one'
            IGNORE_MANIFEST=true
            When call assert_build_inputs_known
            The status should be success
            The stderr should include "building a STOCK image"
        End
    End
End
