#!/bin/sh
# A root build trusts what it stages (the kernel and initramfs it copies to the
# boot partition, the slot image, the captured host keys). On a node, /tmp is
# writable by every account, the exit's unprivileged user among them, so none
# of it may live under a name such an account can create first.

Describe 'private build directory'
    Include lib/common.sh
    Include lib/install.sh
    Include lib/upgrade.sh
    Include lib/exec.sh

    # A fresh directory with no link above it (macOS puts mktemp under the
    # /var -> /private/var link).
    real_tmpdir() { (cd "$(mktemp -d)" && pwd -P); }

    # Stand in for root: every path owned by uid 0 unless listed in FOREIGN.
    as_root() {
        aa_euid() { echo 0; }
        aa_path_uid() {
            case " ${FOREIGN:-} " in *" $1 "*) echo 1234 ;; *) echo 0 ;; esac
        }
    }

    Describe 'no fixed name in a shared directory'
        It 'keeps every build path out of /tmp in the code that runs as root'
            # The build root's own /tmp (${root}/tmp, inside the private
            # directory) is the image's, not the host's.
            fixed_tmp_paths() {
                grep -n '/tmp/\|/var/tmp/' alpine-anywhere lib/common.sh lib/install.sh lib/upgrade.sh lib/exec.sh \
                    | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' \
                    | grep -v '\${root}/tmp/\|chroot "\$root"\|"/tmp/aa_ih_\|=/tmp/aa-custom-files' \
                    || true
            }
            When call fixed_tmp_paths
            The output should equal ""
        End
    End

    Describe 'create_work_dir() as root'
        setup() {
            T=$(real_tmpdir)
            AA_WORK_PARENT="$T/run/aa"
            FOREIGN=""
            as_root
        }
        cleanup() { chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"; unset AA_WORK_PARENT; }
        Before 'setup'
        After 'cleanup'

        It 'creates it with mktemp under a root-only parent, mode 0700'
            check() {
                create_work_dir
                case "$WORK_DIR" in "$T/run/aa/build."*) echo under-parent ;; *) echo "elsewhere: $WORK_DIR" ;; esac
                aa_path_mode "$T/run/aa"
                aa_path_mode "$WORK_DIR"
            }
            When call check
            The line 1 of output should equal "under-parent"
            The line 2 of output should equal "700"
            The line 3 of output should equal "700"
        End

        It 'refuses a parent that is a symbolic link'
            mkdir -p "$T/run" "$T/elsewhere"
            chmod 700 "$T/elsewhere"
            ln -s "$T/elsewhere" "$T/run/aa"
            When run create_work_dir
            The status should be failure
            The stderr should include "symbolic link"
        End

        It 'refuses a parent other accounts can enter'
            mkdir -p "$T/run/aa"
            chmod 755 "$T/run/aa"
            When run create_work_dir
            The status should be failure
            The stderr should include "mode 755"
        End

        It 'refuses a parent another account owns'
            mkdir -p "$T/run/aa"
            chmod 700 "$T/run/aa"
            FOREIGN="$T/run/aa"
            When run create_work_dir
            The status should be failure
            The stderr should include "uid 1234"
        End

        It 'refuses a parent under a directory another account can write'
            mkdir -p "$T/open"
            chmod 777 "$T/open"
            AA_WORK_PARENT="$T/open/aa"
            When run create_work_dir
            The status should be failure
            The stderr should include "writable by another account"
        End
    End

    Describe 'aa_work_parent()'
        setup() { T=$(real_tmpdir); unset AA_WORK_PARENT AA_PRIVATE_TMP; }
        cleanup() { rm -rf "$T"; unset AA_PASSWD_FILE; }
        Before 'setup'
        After 'cleanup'

        It 'puts a build under root'"'"'s home, where its chroot can execute what it installs'
            # systemd mounts /run noexec: a build root there could not run
            # its own apk (seen on a Debian 12 host, 2026-12-05).
            printf 'root:x:0:0:root:/srv/roothome:/bin/sh\nuser:x:1000:1000::/home/user:/bin/sh\n' > "$T/passwd"
            AA_PASSWD_FILE="$T/passwd"
            When call aa_work_parent
            The output should equal "/srv/roothome/.alpine-anywhere/work"
        End

        It 'uses the private namespace'"'"'s own /tmp inside it'
            AA_PRIVATE_TMP=1
            When call aa_work_parent
            The output should equal "/tmp"
        End
    End

    Describe 'install_to_slot()'
        setup() {
            T=$(real_tmpdir)
            export AA_MOUNTS_FILE="$T/mounts"
            BOOT_MNT="$T/boot"
            mkdir -p "$BOOT_MNT"
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n/dev/sda1 %s ext4 rw 0 0\n' "$BOOT_MNT" > "$AA_MOUNTS_FILE"
            printf 'SLOT_B_VERSION=old\nSLOT_B_VERIFIED=true\n' > "$BOOT_MNT/slots.meta"
            get_boot_disk() { echo /dev/sda; }
            get_part_dev() { echo "/dev/sda$2"; }
            verity_enabled() { return 1; }
            write_image_to_device() { echo deadbeef; }
            record_slot_kernel() { :; }
            generate_system_squashfs() {
                echo "image $1" >> "$T/log"
                mkdir "$WORK_DIR/boot-files"
                echo kernel > "$WORK_DIR/boot-files/vmlinuz"
                echo initrd > "$WORK_DIR/boot-files/initramfs"
                echo image > "$1"
            }
            place_slot_kernel() { echo "kernel $3 $4" >> "$T/log"; }
            WORK_DIR="$T/work"
            mkdir "$WORK_DIR"
            chmod 700 "$WORK_DIR"
        }
        cleanup() { rm -rf "$T"; unset AA_MOUNTS_FILE; }
        Before 'setup'
        After 'cleanup'
        install_errexit() { set -e; install_to_slot B 3.24; }

        It 'builds the image, the kernel and the initramfs in the private work directory'
            When run install_errexit
            The status should be success
            The line 1 of contents of file "$T/log" should equal "image $T/work/system-B.squashfs"
            The line 2 of contents of file "$T/log" should equal "kernel $T/work/boot-files/vmlinuz $T/work/boot-files/initramfs"
            The stdout should be defined
            The stderr should be defined
        End

        It 'builds nothing without a private work directory'
            chmod 755 "$WORK_DIR"
            When run install_errexit
            The status should be failure
            The stderr should include "mode 755"
            The path "$T/log" should not be exist
            The contents of file "$BOOT_MNT/slots.meta" should include "SLOT_B_VERSION=old"
        End
    End

    Describe 'host keys'
        setup() { T=$(real_tmpdir); }
        cleanup() { rm -rf "$T"; }
        Before 'setup'
        After 'cleanup'

        It 'refuses a destination that already exists, whoever made it'
            mkdir "$T/keys"
            When run capture_host_identity "$T/keys"
            The status should be failure
            The stderr should include "must not exist"
        End
    End

    Describe 'place_slot_kernel()'
        setup() {
            T=$(real_tmpdir)
            printf 'KERNEL' > "$T/vmlinuz"
            printf 'INITRD' > "$T/initramfs"
            mkdir "$T/boot"
        }
        cleanup() { rm -rf "$T"; }
        Before 'setup'
        After 'cleanup'

        It 'refuses a boot partition copy that is not what the build produced'
            cp() { printf 'SWAPPED' > "$2"; }
            When run place_slot_kernel "$T/boot" B "$T/vmlinuz" "$T/initramfs"
            The status should be failure
            The stderr should include "does not match what the build produced"
        End
    End

    Describe 'what root runs or bakes'
        setup() {
            T=$(real_tmpdir)
            FOREIGN=""
            as_root
            mkdir -p "$T/root/tmp" "$T/hooks"
            chmod 755 "$T/hooks"
            printf '#!/bin/sh\necho hook\n' > "$T/hooks/custom.sh"
            chmod 644 "$T/hooks/custom.sh"
            CUSTOM_SCRIPT="$T/hooks/custom.sh"
            CUSTOM_FILES=""
            chroot() { echo "chroot ran" >> "$T/log"; }
        }
        cleanup() { chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"; CUSTOM_SCRIPT=""; }
        Before 'setup'
        After 'cleanup'

        It 'runs a build hook only root can change'
            When run run_custom_script "$T/root"
            The status should be success
            The contents of file "$T/log" should equal "chroot ran"
            The stderr should include "Custom build hook completed"
        End

        It 'refuses a build hook in a directory another account can write'
            chmod 777 "$T/hooks"
            When run run_custom_script "$T/root"
            The status should be failure
            The stderr should include "writable by another account"
            The path "$T/log" should not be exist
        End

        It 'refuses a build hook another account owns'
            FOREIGN="$T/hooks/custom.sh"
            When run run_custom_script "$T/root"
            The status should be failure
            The stderr should include "uid 1234"
            The path "$T/log" should not be exist
        End

        It 'refuses an install directory under a HOME another account created first'
            mkdir -p "$T/var/tmp"
            chmod 1777 "$T/var/tmp"
            mkdir "$T/var/tmp/aa-build"
            FOREIGN="$T/var/tmp/aa-build"
            setup_install_dirs "$T/var/tmp/aa-build"
            When run assert_install_base_trusted
            The status should be failure
            The stderr should include "uid 1234"
        End

        It 'creates and accepts its own install directory under a sticky shared directory'
            mkdir -p "$T/var/tmp"
            chmod 1777 "$T/var/tmp"
            setup_install_dirs "$T/var/tmp/aa-build"
            When run assert_install_base_trusted
            The status should be success
            The path "$T/var/tmp/aa-build/.local/share/alpine-anywhere" should be directory
        End
    End

    Describe 'run_on_remote() staging'
        setup() {
            T=$(real_tmpdir)
            INSTALL_BASE_DIR=""
            CUSTOM_SCRIPT="$T/custom.sh"
            : > "$CUSTOM_SCRIPT"
            ssh_exec_capture() { echo /root; }
            ssh_exec() { echo "ssh $*" >> "$T/log"; }
            scp_to_remote() { echo "copy $2" >> "$T/log"; }
            ssh_exec_interactive() { echo "run $*" >> "$T/log"; }
            aa_version() { echo test; }
        }
        cleanup() { rm -rf "$T"; CUSTOM_SCRIPT=""; INSTALL_BASE_DIR=""; }
        Before 'setup'
        After 'cleanup'

        It 'stages what root will build from in a private directory, never in the remote /tmp'
            When call run_on_remote status
            The contents of file "$T/log" should include "copy /root/.local/share/alpine-anywhere/aa-custom-script.sh"
            The contents of file "$T/log" should not include "/tmp/"
            The stderr should be defined
        End
    End

    Describe 'maybe_enter_private_tmp()'
        setup() {
            T=$(real_tmpdir)
            MOCK_BIN_DIR="$T/bin"
            make_mock_bin unshare 'echo "unshare $*"'
            AA_UNSHARE="$MOCK_BIN_DIR/unshare"
            UPGRADE_MODE=true LOCAL_MODE=true
            AA_SELF=/usr/local/bin/aa
            aa_euid() { echo 0; }
        }
        cleanup() { rm -rf "$T"; UPGRADE_MODE=false; LOCAL_MODE=false; unset AA_PRIVATE_TMP; }
        Before 'setup'
        After 'cleanup'

        It 're-executes a local upgrade in its own mount namespace over a root-only tmpfs /tmp'
            When run maybe_enter_private_tmp upgrade --local --yes
            The output should include "unshare -m --propagation private /bin/sh -c"
            The output should include "mount -t tmpfs -o mode=0700,nosuid,nodev aa-private-tmp /tmp"
            The output should include "/usr/local/bin/aa upgrade --local --yes"
            The stderr should include "private mount namespace"
        End

        It 'stays where it is once inside'
            AA_PRIVATE_TMP=1
            When run maybe_enter_private_tmp upgrade --local --yes
            The status should be success
            The output should equal ""
        End

        It 'builds in its private work directory when no namespace can be had'
            make_mock_bin unshare 'exit 1'
            When run maybe_enter_private_tmp upgrade --local --yes
            The status should be success
            The output should equal ""
            The stderr should include "No private mount namespace"
        End
    End

    Describe 'cleanup of the work directory'
        setup() {
            T=$(real_tmpdir)
            export AA_MOUNTS_FILE="$T/mounts"
            WORK_DIR="$T/work"
            mkdir -p "$WORK_DIR/root/dev"
            echo device > "$WORK_DIR/root/dev/sda"
            printf 'devtmpfs %s/root/dev devtmpfs rw 0 0\nproc %s/root/proc proc rw 0 0\n' "$WORK_DIR" "$WORK_DIR" > "$AA_MOUNTS_FILE"
        }
        cleanup() { rm -rf "$T"; unset AA_MOUNTS_FILE; }
        Before 'setup'
        After 'cleanup'

        It 'unmounts what the build mounted, deepest first, before it removes anything'
            umount() { echo "umount $1" >> "$T/log"; grep -v " $1 " "$AA_MOUNTS_FILE" > "$T/m2"; mv "$T/m2" "$AA_MOUNTS_FILE"; }
            When call aa_remove_work_dir "$WORK_DIR"
            The line 1 of contents of file "$T/log" should equal "umount $WORK_DIR/root/proc"
            The line 2 of contents of file "$T/log" should equal "umount $WORK_DIR/root/dev"
            The path "$WORK_DIR" should not be exist
        End

        It 'removes nothing while something is still mounted under it'
            umount() { return 1; }
            When call aa_remove_work_dir "$WORK_DIR"
            The path "$WORK_DIR/root/dev/sda" should be exist
            The stderr should include "still mounted"
        End
    End

    Describe 'a TERM during the image build'
        # The real signal path: the build runs a grandchild that would outlive
        # a shell waiting in the foreground; TERM must stop the whole tree at
        # once, leave the slot record and the loader as they were, and remove
        # the work directory.
        no_pgrep() { ! command -v pgrep >/dev/null 2>&1; }
        Skip if "pgrep is not installed" no_pgrep

        setup() {
            T=$(real_tmpdir)
            mkdir -p "$T/boot" "$T/work"
            chmod 700 "$T/work"
            printf 'SLOT_A_VERSION=3.24\nSLOT_A_VERIFIED=true\nSLOT_B_VERSION=old\nSLOT_B_VERIFIED=true\n' > "$T/boot/slots.meta"
            printf '/dev/sda2 /media/root-ro squashfs ro 0 0\n/dev/sda1 %s/boot ext4 rw 0 0\n' "$T" > "$T/mounts"
            cat > "$T/driver.sh" <<EOS
set -eu
. lib/common.sh; . lib/install.sh; . lib/upgrade.sh
AA_MOUNTS_FILE="$T/mounts" BOOT_MNT="$T/boot" WORK_DIR="$T/work"
get_boot_disk() { echo /dev/sda; }
get_part_dev() { echo "/dev/sda\$2"; }
generate_system_squashfs() {
    sh -c 'echo \$\$ > "$T/grandchild"; exec sleep 120'
}
setup_cleanup_trap
install_to_slot B 3.24
EOS
        }
        cleanup() {
            [ -f "$T/grandchild" ] && kill -KILL "$(cat "$T/grandchild")" 2>/dev/null
            rm -rf "$T"
        }
        Before 'setup'
        After 'cleanup'

        It 'stops the build tree at once and leaves the slot record as it was'
            interrupt() {
                sh "$T/driver.sh" 2>"$T/err" &
                d=$!
                n=0; until [ -s "$T/grandchild" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
                kill -TERM "$d"
                n=0; while kill -0 "$d" 2>/dev/null && [ "$n" -lt 150 ]; do sleep 0.1; n=$((n + 1)); done
                if kill -0 "$d" 2>/dev/null; then
                    echo "still running"
                    kill -KILL "$d"
                fi
                rc=0; wait "$d" || rc=$?
                echo "rc=$rc"
                if kill -0 "$(cat "$T/grandchild")" 2>/dev/null; then echo "build child alive"; else echo "build child gone"; fi
                if [ -e "$T/work" ]; then echo "work dir left"; else echo "work dir removed"; fi
            }
            When call interrupt
            The line 1 of output should equal "rc=143"
            The line 2 of output should equal "build child gone"
            The line 3 of output should equal "work dir removed"
            The contents of file "$T/boot/slots.meta" should include "SLOT_B_VERSION=old"
            The contents of file "$T/boot/slots.meta" should include "SLOT_B_VERIFIED=true"
        End
    End
End
