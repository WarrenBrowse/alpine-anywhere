#!/bin/sh
# Tests for install.sh - A/B installation

Describe 'install.sh'
    Include lib/common.sh
    Include lib/install.sh

    Describe 'auto_detect_overlay_device()'
        # Regression: the detection loop used to run in a pipe subshell, so the
        # preferred/usable/unformatted assignments were lost and the function
        # always returned empty. It must now return the chosen partition.
        setup() {
            detect_root_disk() { echo /dev/sda; }
            get_partition_info() {
                printf '%s\n' \
                    "/dev/sda1 512M vfat ALPINE_BOOT /boot" \
                    "/dev/sda2 2G squashfs - /" \
                    "/dev/sda4 50G ext4 ALPINE_DATA -"
            }
            is_usable_data_partition() {
                case "$1" in
                    /dev/sda4) echo preferred ;;
                    *) echo unusable ;;
                esac
            }
        }
        Before 'setup'

        It 'returns the preferred data partition (not empty)'
            When call auto_detect_overlay_device
            The output should equal "/dev/sda4"
        End

        It 'falls back to an unformatted partition when no preferred exists'
            is_usable_data_partition() {
                case "$1" in
                    /dev/sda4) echo unformatted ;;
                    *) echo unusable ;;
                esac
            }
            When call auto_detect_overlay_device
            The output should equal "/dev/sda4"
        End
    End

    Describe 'dm-verity wiring'
        Describe 'verity_enabled()'
            It 'is on when --verity'
                BeforeRun 'VERITY_MODE=on; HARDENED_MODE=false'
                When run verity_enabled
                The status should be success
            End
            It 'is off when --no-verity even if hardened'
                BeforeRun 'VERITY_MODE=off; HARDENED_MODE=true'
                When run verity_enabled
                The status should be failure
            End
            It 'auto-enables in hardened mode'
                BeforeRun 'VERITY_MODE=auto; HARDENED_MODE=true'
                When run verity_enabled
                The status should be success
            End
            It 'auto-disables when not hardened'
                BeforeRun 'VERITY_MODE=auto; HARDENED_MODE=false'
                When run verity_enabled
                The status should be failure
            End
        End

        Describe 'slot_kernel_opts()'
            It 'appends aaverity=1 when verity is on'
                BeforeCall 'VERITY_MODE=on'
                When call slot_kernel_opts
                The output should include "aaverity=1"
            End
            It 'omits aaverity when verity is off'
                BeforeCall 'VERITY_MODE=off'
                When call slot_kernel_opts
                The output should not include "aaverity"
            End
        End

        Describe 'assert_rpi_bootable_kernel()'
            setup() {
                KDIR=$(mktemp -d)
                # Flat ARM64 Image: "ARMd" magic at offset 56.
                { printf 'MZ%54s' ''; printf 'ARMd'; } > "$KDIR/img-flat"
                # Compressed EFI-zboot vmlinuz: MZ header, "gzip" at offset 56.
                { printf 'MZ%54s' ''; printf 'gzip'; } > "$KDIR/img-zboot"
            }
            cleanup_dir() { rm -rf "$KDIR"; }
            BeforeEach 'setup'
            AfterEach 'cleanup_dir'

            It 'accepts a flat ARM64 Image on rpi'
                BeforeCall 'DETECTED_PLATFORM=rpi'
                When call assert_rpi_bootable_kernel "$KDIR/img-flat"
                The status should be success
            End

            It 'rejects a compressed vmlinuz on rpi'
                BeforeRun 'DETECTED_PLATFORM=rpi; KERNEL_PKG=linux-lts'
                When run assert_rpi_bootable_kernel "$KDIR/img-zboot"
                The status should be failure
                The stderr should include "flat ARM64 Image"
            End

            It 'is a no-op on non-rpi platforms'
                BeforeCall 'DETECTED_PLATFORM=generic'
                When call assert_rpi_bootable_kernel "$KDIR/img-zboot"
                The status should be success
            End
        End

        Describe 'kernel_supports_verity()'
            setup() { KROOT=$(mktemp -d); mkdir -p "$KROOT/boot"; }
            cleanup_dir() { rm -rf "$KROOT"; }
            BeforeEach 'setup'
            AfterEach 'cleanup_dir'

            It 'is true when CONFIG_DM_VERITY=m'
                printf 'CONFIG_BLK_DEV_DM=m\nCONFIG_DM_VERITY=m\n' > "$KROOT/boot/config-6.6"
                When call kernel_supports_verity "$KROOT"
                The status should be success
            End

            It 'is false when CONFIG_DM_VERITY is not set (Alpine linux-rpi)'
                printf 'CONFIG_BLK_DEV_DM=m\n# CONFIG_DM_VERITY is not set\n' > "$KROOT/boot/config-6.6"
                When call kernel_supports_verity "$KROOT"
                The status should be failure
            End
        End

        Describe 'format_verity_slot()'
            setup() {
                TESTDIR=$(mktemp -d)
                MOCK_BIN_DIR="$TESTDIR/bin"; mkdir -p "$MOCK_BIN_DIR"
                # Fake squashfs image (small) + fake block device (regular file
                # the mocks accept; we stub dd/[-b checks via mock veritysetup).
                printf 'IMG' > "$TESTDIR/img.sq"
                # Mock veritysetup: emit a canned Root hash / Salt block.
                make_mock_bin veritysetup 'case "$1" in
  format) printf "VERITY header information\nRoot hash:\tabc123\nSalt:\tdeadbeef\n"; : > "$3" ;;
esac
exit 0'
                # dd / sync no-ops
                make_mock_bin dd 'exit 0'
                make_mock_bin sync 'exit 0'
                PATH="$MOCK_BIN_DIR:$PATH"
                # Accept our regular-file stand-in as a block device.
                is_block_device() { return 0; }
            }
            cleanup_dir() { rm -rf "$TESTDIR"; }
            BeforeEach 'setup'
            AfterEach 'cleanup_dir'

            It 'parses root hash + salt and echoes the meta line'
                When call format_verity_slot "$TESTDIR/img.sq" "$TESTDIR/slot.dev"
                The status should be success
                The output should include "abc123"
                The output should include "deadbeef"
                The stderr should be defined
            End
        End
    End

    Describe 'upgrade_base_system()'
        # The minirootfs is the branch's first release (.0): without an
        # upgrade, every package it ships keeps that build, so an image built
        # today carries libssl, musl and zlib as they were at the branch's
        # first day, whatever fixes the branch has published since.
        It 'upgrades every package of the build root from the configured repositories'
            chroot() { echo "chroot $*"; }
            When call upgrade_base_system /tmp/build
            The output should include "chroot /tmp/build /sbin/apk upgrade --no-cache --available"
            The status should be success
        End

        It 'fails the build when the upgrade fails'
            chroot() { return 3; }
            When run upgrade_base_system /tmp/build
            The status should be failure
            The stderr should include "apk upgrade failed"
        End
    End

    Describe 'generate_system_squashfs() order'
        It 'upgrades the base system after the repositories are set and before adding packages'
            # From the source, not `type`: dash prints no function body.
            body=$(sed -n '/^generate_system_squashfs() {/,/^}/p' lib/install.sh)
            repos_at=$(printf '%s\n' "$body" | grep -n '/etc/apk/repositories' | head -1 | cut -d: -f1)
            upgrade_at=$(printf '%s\n' "$body" | grep -n 'upgrade_base_system' | head -1 | cut -d: -f1)
            add_at=$(printf '%s\n' "$body" | grep -n 'apk add --no-cache' | head -1 | cut -d: -f1)
            When call test "${repos_at:-0}" -lt "${upgrade_at:-0}" -a "${upgrade_at:-0}" -lt "${add_at:-0}"
            The status should be success
        End
    End

    Describe 'get_partition_device()'
        It 'handles standard disks (sda)'
            When call get_partition_device "/dev/sda" 1
            The output should equal "/dev/sda1"
        End

        It 'handles standard disks (sdb)'
            When call get_partition_device "/dev/sdb" 3
            The output should equal "/dev/sdb3"
        End

        It 'handles NVMe disks'
            When call get_partition_device "/dev/nvme0n1" 1
            The output should equal "/dev/nvme0n1p1"
        End

        It 'handles MMC disks (SD cards)'
            When call get_partition_device "/dev/mmcblk0" 2
            The output should equal "/dev/mmcblk0p2"
        End

        It 'handles loop devices'
            When call get_partition_device "/dev/loop0" 1
            The output should equal "/dev/loop0p1"
        End
    End

    Describe 'Partition constants'
        It 'defines boot partition size'
            The variable PART_BOOT_SIZE_MB should equal 512
        End

        It 'defines slot size'
            The variable PART_SLOT_SIZE_MB should equal 2048
        End

        It 'defines minimum disk size'
            The variable MIN_DISK_SIZE_MB should equal 5120
        End
    End

    Describe 'is_usable_data_partition()'
        It 'is defined as a function'
            The value "$(type is_usable_data_partition 2>/dev/null)" should include "function"
        End

        It 'returns unformatted when fstype is empty'
            # Non-existent device returns empty fstype -> unformatted
            When call is_usable_data_partition "/dev/nonexistent999"
            The output should equal "unformatted"
            The status should be success
        End
    End

    Describe 'auto_detect_overlay_device()'
        It 'is defined as a function'
            The value "$(type auto_detect_overlay_device 2>/dev/null)" should include "function"
        End
    End

    Describe 'list_available_disks()'
        It 'is defined as a function'
            The value "$(type list_available_disks 2>/dev/null)" should include "function"
        End
    End

    Describe 'detect_disk_layout()'
        It 'is defined as a function'
            The value "$(type detect_disk_layout 2>/dev/null)" should include "function"
        End
    End

    Describe 'slot helpers'
        It 'slot_to_partnum maps A->2'
            When call slot_to_partnum A
            The output should equal 2
        End
        It 'slot_to_partnum maps B->3'
            When call slot_to_partnum B
            The output should equal 3
        End
        Context 'place_slot_kernel'
            setup() {
                BD=$(mktemp -d)
                printf 'KERNEL'  > "$BD/vmlinuz"
                printf 'INITRD'  > "$BD/initramfs"
            }
            cleanup() { rm -rf "$BD"; }
            Before 'setup'
            After 'cleanup'

            It 'writes per-slot kernel + initramfs'
                When call place_slot_kernel "$BD" A "$BD/vmlinuz" "$BD/initramfs"
                The path "$BD/vmlinuz-A" should be exist
                The path "$BD/initramfs-A" should be exist
                The stderr should include "sha256"
            End
        End
    End

    Describe 'run_custom_script()'
        It 'is a no-op when CUSTOM_SCRIPT is unset'
            CUSTOM_SCRIPT=""
            When call run_custom_script /tmp
            The status should be success
        End
        It 'fails when CUSTOM_SCRIPT points to a missing file'
            CUSTOM_SCRIPT="/nonexistent/aa-custom.sh"
            When run run_custom_script /tmp
            The status should be failure
            The stderr should include "not found"
        End
    End

    Describe 'detect_root_disk() multi-disk safety'
        Context 'tmpfs root with two disks (SD + USB)'
            setup() {
                stat() { echo tmpfs; }
                lsblk() { printf '/dev/mmcblk0 disk\n/dev/sda disk\n'; }
                list_available_disks() { printf '/dev/mmcblk0 16G\n/dev/sda 931G\n'; }
            }
            Before 'setup'

            It 'refuses to guess and asks for --disk'
                When run detect_root_disk
                The status should be failure
                The stderr should include "Refusing to guess"
            End
        End

        Context 'tmpfs root with a single disk'
            setup() {
                stat() { echo tmpfs; }
                lsblk() { printf '/dev/sda disk\n'; }
            }
            Before 'setup'

            It 'uses the only disk'
                When call detect_root_disk
                The output should equal "/dev/sda"
            End
        End
    End

    Describe 'resolve_init_system()'
        It 'defaults to openrc when not hardened'
            HARDENED_MODE=false; INIT_SYSTEM=""
            When call resolve_init_system
            The variable INIT_SYSTEM should equal openrc
        End
        It 'defaults to s6 when hardened'
            HARDENED_MODE=true; INIT_SYSTEM=""
            When call resolve_init_system
            The variable INIT_SYSTEM should equal s6
        End
        It 'respects an explicit choice'
            HARDENED_MODE=true; INIT_SYSTEM=openrc
            When call resolve_init_system
            The variable INIT_SYSTEM should equal openrc
        End
        It 'rejects an invalid value'
            INIT_SYSTEM=runit
            When run resolve_init_system
            The status should be failure
            The stderr should include "Invalid --init"
        End
    End

    Describe 'install_ab_services()'
        setup() { ROOT=$(mktemp -d); INIT_SYSTEM=openrc; }
        cleanup() { rm -rf "$ROOT"; }
        Before 'setup'
        After 'cleanup'

        It 'writes the aa-verify service'
            When call install_ab_services "$ROOT"
            The path "$ROOT/etc/init.d/aa-verify" should be exist
            The contents of file "$ROOT/etc/init.d/aa-verify" should include "verify"
            The stderr should be defined
        End
    End

    Describe 'bake_management_tools()'
        setup() {
            ROOT=$(mktemp -d)
            INSTALL_BASE_DIR="$PWD"
            # busybox's flock applet, as an Alpine root carries it.
            mkdir -p "$ROOT/usr/bin"
            ln -s /bin/busybox "$ROOT/usr/bin/flock"
        }
        cleanup() { rm -rf "$ROOT"; }
        Before 'setup'
        After 'cleanup'

        It 'installs the aa tool in /usr/local/bin/aa with libs in /usr/local/lib/aa'
            When call bake_management_tools "$ROOT"
            The path "$ROOT/usr/local/bin/aa" should be exist
            # The script is the alpine-anywhere tool itself, not a share/ wrapper.
            The contents of file "$ROOT/usr/local/bin/aa" should include "alpine-anywhere"
            The path "$ROOT/usr/local/lib/aa/upgrade.sh" should be exist
            The path "$ROOT/usr/local/lib/aa/common.sh" should be exist
            The path "$ROOT/usr/local/share/alpine-anywhere" should not be exist
            The stderr should be defined
        End

        It 'bakes the initramfs payloads, so the installed aa can build a slot'
            # A slot built on the node by `aa upgrade --local` wraps its
            # initramfs from the installed copy: without these files the build
            # stops at wrap_boot_initramfs.
            When call bake_management_tools "$ROOT"
            The path "$ROOT/usr/local/lib/aa/initramfs/init.aa" should be exist
            The path "$ROOT/usr/local/lib/aa/initramfs/aa-resolve-root" should be exist
            The path "$ROOT/usr/local/lib/aa/initramfs/aa-verity-open" should be exist
            The stderr should be defined
        End

        # The installed layout of a node: /usr/local/bin/aa, its modules and
        # initramfs payloads under /usr/local/lib/aa, no source tree anywhere.
        bake_from_installed() {
            INST=$(mktemp -d)
            mkdir -p "$INST/bin" "$INST/lib/initramfs"
            cp "$PWD/alpine-anywhere" "$INST/bin/aa"
            cp "$PWD"/lib/*.sh "$INST/lib/"
            cp "$PWD"/lib/initramfs/* "$INST/lib/initramfs/"
            SCRIPT_DIR="$INST/bin"; LIB_DIR="$INST/lib"; INSTALL_BASE_DIR=""
            bake_management_tools "$ROOT" 2>&1
            [ -f "$ROOT/usr/local/bin/aa" ] && echo "BAKED_CLI"
            [ -f "$ROOT/usr/local/lib/aa/upgrade.sh" ] && echo "BAKED_LIBS"
            [ -f "$ROOT/usr/local/lib/aa/initramfs/init.aa" ] && echo "BAKED_GUARD"
            rm -rf "$INST"
        }

        It 'bakes itself into the next slot when it runs installed, with no source tree'
            When call bake_from_installed
            The output should include "BAKED_CLI"
            The output should include "BAKED_LIBS"
            The output should include "BAKED_GUARD"
            The output should not include "aa CLI source not found"
        End

        It 'fails the image build when the image has no flock'
            # Without flock every aa command but verify refuses on the node,
            # and the boot partition lock is gone on every node of the image.
            rm -f "$ROOT/usr/bin/flock"
            When run bake_management_tools "$ROOT"
            The status should be failure
            The stderr should include "flock"
        End

    End

    Describe 'wrap_boot_initramfs()'
        setup() {
            WD=$(mktemp -d)
            # init.aa is now resolved from ${SCRIPT_DIR}/lib/initramfs/init.aa;
            # point SCRIPT_DIR at the repo root so the real file is used.
            SCRIPT_DIR="$PWD"
            SRC="$WD/src"
            mkdir -p "$SRC/bin" "$SRC/sbin"
            # Minimal Alpine-like initramfs init ending in an exec switch_root.
            printf '#!/bin/sh\nmount -t proc proc /proc\nexec switch_root "$sysroot" /sbin/init "$@"\n' > "$SRC/init"
            chmod +x "$SRC/init"
            ( cd "$SRC" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WD/initramfs"
        }
        cleanup() { rm -rf "$WD"; }
        Before 'setup'
        After 'cleanup'

        # wrap, repack, then unpack and report what we find
        wrap_and_inspect() {
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -x "$WD/out/sbin/init.aa" ] && echo "HAS_GUARD_FILE"
            # guard call must appear BEFORE the switch_root line
            awk '/\/sbin\/init\.aa/{g=NR} /exec .*switch_root/{s=NR} END{ if (g>0 && s>0 && g<s) print "ORDER_OK" }' "$WD/out/init"
            # the guard must receive the init's own root + sysroot (they are passed
            # because /proc and /dev are moved into $sysroot before switch_root)
            grep -q '/sbin/init.aa "$KOPT_root" "$sysroot"' "$WD/out/init" && echo "ARGS_OK"
            # idempotent: a second wrap must not insert the call twice
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            echo "GUARD_CALLS=$(grep -c '/sbin/init.aa' "$WD/out/init")"
        }

        It 'injects /sbin/init.aa (with KOPT_root+sysroot args) before switch_root, idempotently'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_and_inspect
            The output should include "HAS_GUARD_FILE"
            The output should include "ORDER_OK"
            The output should include "ARGS_OK"
            The output should include "GUARD_CALLS=1"
        End

        # When verity is enabled, aa-verity-open is embedded and a call inserted
        # before the root mount (anchored on `mount ... $sysroot`).
        wrap_verity_inspect() {
            VERITY_MODE=on
            # Rebuild the fixture init mirroring the REAL Alpine mkinitfs overlay
            # path: nlplug-findfs, then `mkdir -p /media/root-ro ...`, then the
            # root mount of $KOPT_root onto /media/root-ro (NOT $sysroot).
            {
                printf '#!/bin/sh\n'
                printf 'nlplug-findfs -p /sbin/mdev $KOPT_root\n'
                printf 'mkdir -p /media/root-ro /media/root-rw $sysroot/media/root-ro\n'
                printf 'mount -t squashfs -o ro $KOPT_root /media/root-ro\n'
                printf 'mount -t overlay -o lowerdir=/media/root-ro overlayfs $sysroot\n'
                printf 'exec switch_root $sysroot /sbin/init "$@"\n'
            } > "$SRC/init"
            chmod +x "$SRC/init"
            ( cd "$SRC" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WD/initramfs"
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -x "$WD/out/sbin/aa-verity-open" ] && echo "HAS_VERITY_FILE"
            # verity-open must come AFTER nlplug-findfs and BEFORE the root mount
            awk '/nlplug-findfs/{n=NR} /aa-verity-open/{v=NR} /mount .*\/media\/root-ro/{m=NR} END{ if (n>0 && v>n && m>0 && v<m) print "VERITY_AFTER_NLPLUG_BEFORE_MOUNT" }' "$WD/out/init"
        }

        It 'embeds aa-verity-open and calls it after nlplug-findfs, before the root mount'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_verity_inspect
            The output should include "HAS_VERITY_FILE"
            The output should include "VERITY_AFTER_NLPLUG_BEFORE_MOUNT"
        End

        # When VERITY_PUBKEY is set, aa-verity-open REQUIRES `minisign -Vm` at boot,
        # so the verifier binary AND its shared-library closure must be staged into
        # the initramfs. elf_needed_libs is stubbed to name two fixture libs so the
        # test is hermetic (no ldd nor a real dynamic ELF needed on the host); the
        # copy must preserve each lib's absolute path under the initramfs root.
        overlay_init_fixture() {
            {
                printf '#!/bin/sh\n'
                printf 'nlplug-findfs -p /sbin/mdev $KOPT_root\n'
                printf 'mkdir -p /media/root-ro /media/root-rw $sysroot/media/root-ro\n'
                printf 'mount -t squashfs -o ro $KOPT_root /media/root-ro\n'
                printf 'mount -t overlay -o lowerdir=/media/root-ro overlayfs $sysroot\n'
                printf 'exec switch_root $sysroot /sbin/init "$@"\n'
            } > "$SRC/init"
            chmod +x "$SRC/init"
            ( cd "$SRC" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WD/initramfs"
        }

        wrap_verity_minisign_inspect() {
            VERITY_MODE=on
            MOCK_BIN_DIR="$WD/mockbin"; mkdir -p "$MOCK_BIN_DIR"
            PATH="$MOCK_BIN_DIR:$PATH"
            make_mock_bin minisign 'exit 0'
            VERITY_PUBKEY="$WD/verity.pub"
            printf 'untrusted comment: pk\nRWQpub\n' > "$VERITY_PUBKEY"
            LIBSODIUM="$WD/fakeroot/usr/lib/libsodium.so.test"
            LOADER="$WD/fakeroot/lib/ld-musl-test.so.1"
            mkdir -p "$(dirname "$LIBSODIUM")" "$(dirname "$LOADER")"
            printf 'SODIUM' > "$LIBSODIUM"; printf 'LOADER' > "$LOADER"
            elf_needed_libs() { printf '%s\n' "$LIBSODIUM" "$LOADER"; }
            overlay_init_fixture
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -x "$WD/out/usr/bin/minisign" ] && echo "HAS_MINISIGN"
            [ -f "$WD/out/etc/alpine-anywhere/verity.pub" ] && echo "HAS_PUBKEY"
            # each resolved lib lands at its absolute source path under the root
            [ -f "$WD/out$LIBSODIUM" ] && echo "HAS_LIBSODIUM"
            [ -f "$WD/out$LOADER" ] && echo "HAS_LOADER"
        }

        It 'stages minisign and its shared libs when VERITY_PUBKEY is set'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_verity_minisign_inspect
            The output should include "HAS_MINISIGN"
            The output should include "HAS_PUBKEY"
            The output should include "HAS_LIBSODIUM"
            The output should include "HAS_LOADER"
        End

        # Gating is on VERITY_PUBKEY, not merely verity_enabled: with verity on but
        # no pubkey, aa-verity-open falls back to hash-only and needs no verifier,
        # so minisign must NOT be staged.
        wrap_verity_nopubkey_inspect() {
            VERITY_MODE=on
            VERITY_PUBKEY=""
            MOCK_BIN_DIR="$WD/mockbin"; mkdir -p "$MOCK_BIN_DIR"
            PATH="$MOCK_BIN_DIR:$PATH"
            make_mock_bin minisign 'exit 0'
            overlay_init_fixture
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -x "$WD/out/sbin/aa-verity-open" ] && echo "HAS_VERITY_FILE"
            [ -e "$WD/out/usr/bin/minisign" ] || echo "NO_MINISIGN"
        }

        It 'does not stage minisign when verity is on but no pubkey is embedded'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_verity_nopubkey_inspect
            The output should include "HAS_VERITY_FILE"
            The output should include "NO_MINISIGN"
        End

        # verity off (the fleet default): the initramfs must be byte-for-byte the
        # A/B-guard-only shape, with no verity artifacts at all, minisign included.
        wrap_noverity_no_minisign_inspect() {
            VERITY_MODE=off
            overlay_init_fixture
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -e "$WD/out/usr/bin/minisign" ] || echo "NO_MINISIGN"
            [ -e "$WD/out/sbin/aa-verity-open" ] || echo "NO_VERITY_OPEN"
        }

        It 'stages neither minisign nor aa-verity-open when verity is off'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_noverity_no_minisign_inspect
            The output should include "NO_MINISIGN"
            The output should include "NO_VERITY_OPEN"
        End

        Describe 'elf_needed_libs()'
            # Hermetic: stub ldd with canned output covering the three line shapes
            # (soname => /abs/path, the bare loader line, and a vdso line with no
            # path that must be skipped) so the parser is exercised on any host.
            It 'extracts the absolute lib paths from ldd output, skipping the vdso'
                MOCK_BIN_DIR="$WD/elfmock"; mkdir -p "$MOCK_BIN_DIR"
                PATH="$MOCK_BIN_DIR:$PATH"
                make_mock_bin ldd 'printf "\tlinux-vdso.so.1 (0x0)\n\tlibsodium.so.26 => /usr/lib/libsodium.so.26 (0x1)\n\t/lib/ld-musl-x86_64.so.1 (0x2)\n"'
                When call elf_needed_libs /usr/bin/minisign
                The status should be success
                The line 1 of output should equal "/usr/lib/libsodium.so.26"
                The line 2 of output should equal "/lib/ld-musl-x86_64.so.1"
            End
        End

        # The PARTUUID resolver must be embedded and called after nlplug-findfs but
        # before the root mount, so a root=PARTUUID= becomes a real /dev node that
        # busybox mount can use (busybox cannot resolve PARTUUID= itself).
        wrap_resolver_inspect() {
            VERITY_MODE=off
            {
                printf '#!/bin/sh\n'
                printf 'nlplug-findfs -p /sbin/mdev $KOPT_root\n'
                printf 'mkdir -p /media/root-ro /media/root-rw $sysroot/media/root-ro\n'
                printf 'mount -t squashfs -o ro $KOPT_root /media/root-ro\n'
                printf 'mount -t overlay -o lowerdir=/media/root-ro overlayfs $sysroot\n'
                printf 'exec switch_root $sysroot /sbin/init "$@"\n'
            } > "$SRC/init"
            chmod +x "$SRC/init"
            ( cd "$SRC" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WD/initramfs"
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -x "$WD/out/sbin/aa-resolve-root" ] && echo "HAS_RESOLVER_FILE"
            grep -q 'aa-resolve-root "$KOPT_root"' "$WD/out/init" && echo "ARGS_OK"
            awk '/nlplug-findfs/{n=NR} /aa-resolve-root/{r=NR} /mount .*\/media\/root-ro/{m=NR} END{ if (n>0 && r>n && m>0 && r<m) print "RESOLVER_AFTER_NLPLUG_BEFORE_MOUNT" }' "$WD/out/init"
            # idempotent: a second wrap must not inject the resolver call twice
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            echo "RESOLVER_CALLS=$(grep -c 'aa-resolve-root "$KOPT_root"' "$WD/out/init")"
        }

        It 'embeds aa-resolve-root and calls it after nlplug-findfs, before the root mount, idempotently'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_resolver_inspect
            The output should include "HAS_RESOLVER_FILE"
            The output should include "ARGS_OK"
            The output should include "RESOLVER_AFTER_NLPLUG_BEFORE_MOUNT"
            The output should include "RESOLVER_CALLS=1"
        End

        # The boot-guard must be injected BEFORE the root mount (not merely before
        # switch_root) so a slot whose root fails to MOUNT still bumps its boot
        # counter and rolls back instead of looping forever. Order must be:
        # resolver -> guard -> root mount.
        wrap_guard_premount_inspect() {
            VERITY_MODE=off
            {
                printf '#!/bin/sh\n'
                printf 'nlplug-findfs -p /sbin/mdev $KOPT_root\n'
                printf 'mkdir -p /media/root-ro /media/root-rw $sysroot/media/root-ro\n'
                printf 'mount -t squashfs -o ro $KOPT_root /media/root-ro\n'
                printf 'mount -t overlay -o lowerdir=/media/root-ro overlayfs $sysroot\n'
                printf 'exec switch_root $sysroot /sbin/init "$@"\n'
            } > "$SRC/init"
            chmod +x "$SRC/init"
            ( cd "$SRC" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WD/initramfs"
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1
            rm -rf "$WD/out"; mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            awk '/aa-resolve-root/{r=NR} /\/sbin\/init\.aa/{g=NR} /mount .*\/media\/root-ro/{m=NR} END{ if (r>0 && g>r && m>0 && g<m) print "GUARD_AFTER_RESOLVER_BEFORE_MOUNT" }' "$WD/out/init"
            echo "GUARD_CALLS=$(grep -c '/sbin/init.aa' "$WD/out/init")"
        }

        It 'injects the boot-guard after the resolver and before the root mount'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_guard_premount_inspect
            The output should include "GUARD_AFTER_RESOLVER_BEFORE_MOUNT"
            The output should include "GUARD_CALLS=1"
        End

        # A missing boot-guard source must FAIL the build, not silently ship a
        # guard-less, PARTUUID-unresolvable (i.e. unbootable) slot.
        wrap_missing_src() {
            SCRIPT_DIR=$(mktemp -d)        # contains no lib/initramfs
            INSTALL_LIB_DIR=""; INSTALL_BASE_DIR=""; LIB_DIR=""
            wrap_boot_initramfs "$WD/initramfs"
        }

        # `aa upgrade --local` on a node: no source tree, the payloads sit in
        # the installed library directory.
        wrap_from_installed() {
            SCRIPT_DIR=$(mktemp -d)        # /usr/local/bin: no lib/ beside it
            INSTALL_LIB_DIR=""; INSTALL_BASE_DIR=""
            LIB_DIR=$(mktemp -d)
            mkdir -p "$LIB_DIR/initramfs"
            cp "$PWD"/lib/initramfs/* "$LIB_DIR/initramfs/"
            wrap_boot_initramfs "$WD/initramfs" >/dev/null 2>&1 || echo "WRAP_FAILED"
            mkdir -p "$WD/out"
            ( cd "$WD/out" && gzip -dc "$WD/initramfs" | cpio -idm 2>/dev/null )
            [ -x "$WD/out/sbin/init.aa" ] && echo "HAS_GUARD_FILE"
            rm -rf "$SCRIPT_DIR" "$LIB_DIR"
        }

        It 'takes the boot guard from the installed library directory'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When call wrap_from_installed
            The output should not include "WRAP_FAILED"
            The output should include "HAS_GUARD_FILE"
        End

        It 'fails loudly when the init.aa boot-guard source is missing'
            command -v cpio >/dev/null 2>&1 || Skip "cpio not available"
            When run wrap_missing_src
            The status should be failure
            The stderr should include "init.aa source not found"
        End
    End

    Describe 'persist_host_keys()'
        setup() {
            HARDENED_MODE=false
            SSH_HOST_KEY_DIR=""
            KEYSRC=$(mktemp -d)
            ROOT=$(mktemp -d)
            printf 'PRIV' > "$KEYSRC/ssh_host_ed25519_key"
            printf 'PUB'  > "$KEYSRC/ssh_host_ed25519_key.pub"
        }
        cleanup() { rm -rf "$KEYSRC" "$ROOT"; }
        Before 'setup'
            After 'cleanup'

        It 'reuses the provided OpenSSH host identity for an OpenSSH image'
            SSH_HOST_KEY_DIR="$KEYSRC"
            When call persist_host_keys "$ROOT"
            The path "$ROOT/etc/ssh/ssh_host_ed25519_key" should be exist
            The path "$ROOT/etc/ssh/ssh_host_ed25519_key.pub" should be exist
            The stderr should include "reusing OpenSSH host keys"
        End
    End

    Describe 'capture_host_identity()'
        setup() {
            DEST=$(mktemp -d)
            FAKE_SSH=$(mktemp -d)   # stand-in we point at via a tiny wrapper
        }
        cleanup() { rm -rf "$DEST" "$FAKE_SSH"; }
        host_has_openssh_keys() { ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; }
        Before 'setup'
            After 'cleanup'

        It 'returns non-zero when the source has no host keys'
            # Only meaningful on a box whose /etc/ssh has no host keys
            Skip if "host has OpenSSH keys" host_has_openssh_keys
            When call capture_host_identity "$DEST"
            The status should be failure
            The stderr should be defined
        End
    End
End

Describe 'partition safety (mounted gate + tolerant parted)'
    Include lib/common.sh
    Include lib/install.sh

    Describe 'assert_disk_not_mounted()'
        It 'passes when no partition of the disk is mounted'
            # /dev/sdzz is not in /proc/mounts on any test host
            When call assert_disk_not_mounted /dev/sdzz
            The status should be success
        End

        # The LUKS mapping of an encrypted source survives the pivot: its
        # filesystems are unmounted, the mapping stays open over the data
        # partition. It passed the mount check, the GPT was rewritten, and
        # luksFormat then failed on a device in use.
        fake_held_disk() {
            AA_SYS_CLASS_BLOCK=$(mktemp -d)
            mkdir -p "$AA_SYS_CLASS_BLOCK/sdzz" "$AA_SYS_CLASS_BLOCK/sdzz1/holders" \
                "$AA_SYS_CLASS_BLOCK/sdzz4/holders" "$AA_SYS_CLASS_BLOCK/dm-0/dm"
            echo aa-data > "$AA_SYS_CLASS_BLOCK/dm-0/dm/name"
            ln -s ../../dm-0 "$AA_SYS_CLASS_BLOCK/sdzz4/holders/dm-0"
        }
        drop_fake_disk() { rm -rf "$AA_SYS_CLASS_BLOCK"; unset AA_SYS_CLASS_BLOCK; }

        It 'refuses a disk whose partition is still held by a device-mapper device'
            fake_held_disk
            When run assert_disk_not_mounted /dev/sdzz
            The status should be failure
            The stderr should include "sdzz4 held by aa-data"
            The stderr should include "has NOT been modified"
            drop_fake_disk
        End
    End

    Describe 'release_disk_holders()'
        setup() {
            AA_SYS_CLASS_BLOCK=$(mktemp -d)
            mkdir -p "$AA_SYS_CLASS_BLOCK/sdzz4/holders" "$AA_SYS_CLASS_BLOCK/dm-0/dm"
            echo aa-data > "$AA_SYS_CLASS_BLOCK/dm-0/dm/name"
            ln -s ../../dm-0 "$AA_SYS_CLASS_BLOCK/sdzz4/holders/dm-0"
            CALLS=$(mktemp)
        }
        cleanup() { rm -rf "$AA_SYS_CLASS_BLOCK" "$CALLS"; unset AA_SYS_CLASS_BLOCK; }
        Before 'setup'
        After 'cleanup'
        command_exists() { return 0; }
        ensure_host_pkg() { :; }

        It 'closes the mapping left open on a partition of the target'
            cryptsetup() { echo "cryptsetup $*" >> "$CALLS"; rm "$AA_SYS_CLASS_BLOCK/sdzz4/holders/dm-0"; }
            When call release_disk_holders /dev/sdzz
            The status should be success
            The contents of file "$CALLS" should equal "cryptsetup close aa-data"
            The stderr should include "aa-data"
        End

        It 'leaves a disk with no holder alone'
            rm "$AA_SYS_CLASS_BLOCK/sdzz4/holders/dm-0"
            cryptsetup() { echo "cryptsetup $*" >> "$CALLS"; }
            When call release_disk_holders /dev/sdzz
            The status should be success
            The contents of file "$CALLS" should equal ""
        End
    End

    Describe 'parted_tolerant()'
        # Must NOT capture parted output via $(...) (would hang on a busy disk
        # where parted's inform-kernel helper holds the pipe). Always succeeds;
        # a genuinely failed parted is caught by the post-layout sfdisk -d check.
        It 'tolerates parted exiting non-zero on a busy disk'
            parted() { echo "...unable to inform the kernel..." >&2; return 1; }
            When call parted_tolerant /dev/sdzz mklabel gpt
            The status should be success
            The stderr should include "kernel re-read deferred"
        End
        It 'passes a successful parted through quietly'
            parted() { return 0; }
            When call parted_tolerant /dev/sdzz mklabel gpt
            The status should be success
        End
    End

    Describe 'setup_openrc_fs_modules()'
        # Regression: under OpenRC nothing loaded the ext4 driver, so the installed
        # system could not mount its ext4 boot partition and every `aa status` /
        # verify / rollback / upgrade failed with EINVAL. The s6 init loads it
        # inline (lib/init_s6.sh); this gives the OpenRC image the same. The VM
        # integration test exercises it end to end; this guards it cheaply.
        setup() { OR_ROOT=$(mktemp -d); mkdir -p "$OR_ROOT/etc/init.d"; }
        cleanup() { rm -rf "$OR_ROOT"; }
        Before 'setup'
        After 'cleanup'

        It 'installs a boot service that modprobes ext4 before the partitions mount'
            chroot() { :; }   # rc-update runs inside the chroot; stub it out
            When call setup_openrc_fs_modules "$OR_ROOT"
            The status should be success
            The path "$OR_ROOT/etc/init.d/aa-modules" should be file
            The contents of file "$OR_ROOT/etc/init.d/aa-modules" should include "modprobe"
            The contents of file "$OR_ROOT/etc/init.d/aa-modules" should include "ext4"
            The contents of file "$OR_ROOT/etc/init.d/aa-modules" should include "before localmount"
            The contents of file "$OR_ROOT/etc/init.d/aa-modules" should include "aa-mount-data"
        End
    End
    Describe 'write_build_manifest()'
        # What makes the NEXT upgrade reproducible. Identity must stay out of
        # it: a host renamed between two upgrades has to keep its new name.
        setup_manifest() {
            WBM_ROOT=$(mktemp -d)
            ALPINE_VERSION=3.24
            ALPINE_MIRROR="https://example.invalid/alpine"
            KERNEL_FLAVOR=lts
            HARDENED_MODE=true
            INIT_SYSTEM=s6
            EXTRA_PACKAGES=""
            PERSIST_DATA=true
            DATA_FS=btrfs
            ENCRYPT_DATA=false
            UNLOCK_METHOD=ssh
            CONTAINERS=docker
            CONTAINER_RUNTIME=crun
            VERITY_MODE=false
            CUSTOM_SCRIPT=""
            DETECTED_HOSTNAME=the-old-name
        }
        cleanup_manifest() { rm -rf "$WBM_ROOT"; }
        Before 'setup_manifest'
        After 'cleanup_manifest'

        It 'records the build options an upgrade would otherwise default away'
            When call write_build_manifest "$WBM_ROOT"
            The status should be success
            The stderr should include "Build manifest written"
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should include 'CONTAINERS="docker"'
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should include 'HARDENED_MODE="true"'
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should include 'DATA_FS="btrfs"'
        End

        It 'records no identity, so a rename survives the next upgrade'
            When call write_build_manifest "$WBM_ROOT"
            The status should be success
            The stderr should include "Build manifest written"
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should not include "the-old-name"
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should not include "HOSTNAME"
        End

        It 'carries the custom hook and its digest'
            printf '#!/bin/sh\napk add --no-cache docker\n' > "$WBM_ROOT/hook.sh"
            CUSTOM_SCRIPT="$WBM_ROOT/hook.sh"
            expected=$(sha256_file "$WBM_ROOT/hook.sh")
            When call write_build_manifest "$WBM_ROOT"
            The status should be success
            The stderr should include "Build manifest written"
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/custom-script.sh" should include "apk add --no-cache docker"
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should include "CUSTOM_SCRIPT=\"/etc/alpine-anywhere/custom-script.sh\""
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should include "$expected"
        End

        It 'leaves the hook reference empty when there is no hook'
            When call write_build_manifest "$WBM_ROOT"
            The status should be success
            The stderr should include "Build manifest written"
            The contents of file "$WBM_ROOT/etc/alpine-anywhere/install.conf" should include 'CUSTOM_SCRIPT=""'
            The path "$WBM_ROOT/etc/alpine-anywhere/custom-script.sh" should not be exist
        End
    End
End

Describe 'setup_system_ssh() authorized_keys fallback'
    Include lib/common.sh
    Include lib/install.sh

    # Regression: running as root, `~/.ssh/authorized_keys` and
    # `/root/.ssh/authorized_keys` are the SAME file, and the fallback cat'ed
    # both into the image with no de-duplication. Every persist re-baked the
    # doubled list, so a fleet exit reached 321 lines for 4 distinct keys.
    setup() {
        WORK="$SHELLSPEC_TMPBASE/ssh-fallback"
        rm -rf "$WORK"
        mkdir -p "$WORK/home/.ssh" "$WORK/target"
        HOME="$WORK/home"
        printf '%s\n' \
            "ssh-rsa AAAAKEYONE poka" \
            "ssh-ed25519 AAAAKEYTWO aya" > "$WORK/home/.ssh/authorized_keys"
        # What the installer sees when it runs as root on a node: the two source
        # paths are one and the same file.
        ROOT_AUTHORIZED_KEYS="$WORK/home/.ssh/authorized_keys"
        log_info() { :; }
        chown() { :; }
    }
    Before 'setup'

    keyfile() { grep -c . "$WORK/target/root/.ssh/authorized_keys"; }

    It 'writes each key once when both source paths resolve to one file'
        When call setup_system_ssh "$WORK/target"
        The status should be success
        The contents of file "$WORK/target/root/.ssh/authorized_keys" should include "AAAAKEYONE"
        The contents of file "$WORK/target/root/.ssh/authorized_keys" should include "AAAAKEYTWO"
        The result of function keyfile should equal 2
    End

    # The s6 takeover starts the RAM installer from a PID 1 with no HOME; under
    # `set -u` the fallback stopped the image build of every in-place
    # reinstall of an s6 host.
    no_home_build() {
        unset HOME
        set -u
        setup_system_ssh "$WORK/target"
    }

    It 'reads the root keys when the installer runs with no HOME'
        When run no_home_build
        The status should be success
        The contents of file "$WORK/target/root/.ssh/authorized_keys" should include "AAAAKEYONE"
    End
End
