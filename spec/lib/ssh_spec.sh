#!/bin/sh
# ssh_spec.sh - Tests for lib/ssh.sh host-key trust + injection-safe exec

Describe 'ssh.sh'
    Include lib/common.sh
    Include lib/ssh.sh

    Describe '_ssh_hostkey_opts()'
        # A key learned on first sight (accept-new) is whatever answered first,
        # a man in the middle included: every connection is checked.
        It 'never trusts a key on first use'
            BeforeCall 'SSH_KNOWN_HOSTS=; AA_FIRST_CONTACT_KNOWN_HOSTS='
            When call _ssh_hostkey_opts
            The output should include "StrictHostKeyChecking=yes"
            The output should not include "accept-new"
        End

        It 'checks a first contact against the key matched to the out-of-band fingerprint'
            BeforeCall 'SSH_KNOWN_HOSTS=/tmp/kh; AA_FIRST_CONTACT_KNOWN_HOSTS=/tmp/fc'
            When call _ssh_hostkey_opts
            The output should include "StrictHostKeyChecking=yes"
            The output should include "UserKnownHostsFile=/tmp/kh"
            The output should include "GlobalKnownHostsFile=/tmp/fc"
        End

        It 'enforces strict checking against the pinned known_hosts file'
            BeforeCall 'SSH_KNOWN_HOSTS=/tmp/kh'
            When call _ssh_hostkey_opts
            The output should include "StrictHostKeyChecking=yes"
            The output should include "UserKnownHostsFile=/tmp/kh"
        End
    End

    Describe '_ssh_opts() / _scp_opts() consistency'
        It 'both honour the pinned known_hosts file'
            BeforeCall 'SSH_KNOWN_HOSTS=/tmp/kh; SSH_PORT=22'
            When call _ssh_opts
            The output should include "UserKnownHostsFile=/tmp/kh"
            The output should include "StrictHostKeyChecking=yes"
        End

        It 'scp opts also honour the pin'
            BeforeCall 'SSH_KNOWN_HOSTS=/tmp/kh; SSH_PORT=22'
            When call _scp_opts
            The output should include "UserKnownHostsFile=/tmp/kh"
        End
    End

    Describe 'ssh_exec_script()'
        # Injection safety: data passed as positional args must not be eval'd by
        # the local shell. We stub ssh to echo the remote arg string so we can
        # inspect how the payload was quoted.
        It 'passes data as inert single-quoted positional args (dry-run)'
            BeforeCall 'DRY_RUN=true; TARGET_USER=root; TARGET_HOST=h; SSH_PORT=22'
            When call ssh_exec_script 'echo "$1"' '$(reboot)'
            The output should include "sh -s --"
            # the payload appears single-quoted, never as a bare $(...)
            The output should include "'\$(reboot)'"
            The stderr should be defined
        End
    End

    Describe 'scp_dir_to_remote()'
        # Root extracting a tar keeps the archive's owners: staged files would
        # belong to the control host's uid on the node, an account root's
        # build must not trust (and refuses).
        It 'extracts as the remote user, never with the control host uid'
            ssh() { printf '%s\n' "$@" | tail -n 1; cat > /dev/null; }
            BeforeCall 'DRY_RUN=false; TARGET_USER=root; TARGET_HOST=h; SSH_PORT=22'
            When call scp_dir_to_remote "$SHELLSPEC_PROJECT_ROOT/spec" /root/stage
            The output should include "tar -o -C '/root/stage' -xf -"
        End
    End

    Describe 'get_remote_authorized_keys() forced-command strip'
        It 'drops the cloud image "Please login as" trap, keeps clean keys'
            ssh_exec_capture() {
                printf 'command="echo Please login as the user warren",restrict ssh-ed25519 AAAAtrap\n'
                printf 'ssh-ed25519 AAAAgood aya\n'
            }
            BeforeCall 'TARGET_USER=root'
            When call get_remote_authorized_keys
            The output should include "AAAAgood"
            The output should not include "Please login as"
            The stderr should be defined
        End
    End

    # Two real ed25519 keys per example: A is the target's, B another host's.
    hk_setup() {
        HK_DIR=$(mktemp -d)
        ssh-keygen -q -t ed25519 -N '' -C a -f "$HK_DIR/a"
        ssh-keygen -q -t ed25519 -N '' -C b -f "$HK_DIR/b"
        HK_KEY_A=$(cut -d' ' -f1,2 "$HK_DIR/a.pub")
        HK_KEY_B=$(cut -d' ' -f1,2 "$HK_DIR/b.pub")
        HK_FP_A=$(ssh-keygen -lf "$HK_DIR/a.pub" | awk '{print $2}')
        TARGET_HOST=test-host; SSH_PORT=22; DRY_RUN=false
        SSH_KNOWN_HOSTS=; AA_FIRST_CONTACT_KNOWN_HOSTS=; FIRST_CONTACT_FINGERPRINT=
        AA_SSH_EXTRA_OPTS=; SSH_HOST_KEY_DIR=; WORK_DIR="$HK_DIR/work"
        mkdir "$WORK_DIR" "$HK_DIR/bin"
        # A fake ssh-keyscan on PATH (a hyphenated function name is not POSIX
        # sh): it answers what $HK_DIR/scan holds, B's key then A's by default.
        printf '#!/bin/sh\ncat "%s/scan"\n' "$HK_DIR" > "$HK_DIR/bin/ssh-keyscan"
        chmod +x "$HK_DIR/bin/ssh-keyscan"
        PATH="$HK_DIR/bin:$PATH"
        printf 'test-host %s\ntest-host %s\n' "$HK_KEY_B" "$HK_KEY_A" > "$HK_DIR/scan"
    }
    hk_cleanup() {
        rm -rf "$HK_DIR"
        [ -z "$AA_FIRST_CONTACT_KNOWN_HOSTS" ] || rm -f "$AA_FIRST_CONTACT_KNOWN_HOSTS"
    }

    Describe 'require_host_key_policy()'
        Before 'hk_setup'
        After 'hk_cleanup'

        It 'refuses a target with no known_hosts and no fingerprint, naming both ways out'
            When run require_host_key_policy
            The status should be failure
            The stderr should include "--known-hosts"
            The stderr should include "--first-contact-fingerprint"
        End

        It 'refuses a known_hosts file that holds no key for the target'
            BeforeRun 'printf "other-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When run require_host_key_policy
            The status should be failure
            The stderr should include "holds no key for test-host"
        End

        It 'accepts a known_hosts file holding the target key'
            BeforeRun 'printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When run require_host_key_policy
            The status should be success
        End

        It 'looks a non-default port up as [host]:port'
            BeforeRun 'printf "[test-host]:2222 %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"; SSH_PORT=2222'
            When run require_host_key_policy
            The status should be success
        End

        It 'accepts an out-of-band fingerprint alone'
            BeforeRun 'FIRST_CONTACT_FINGERPRINT="$HK_FP_A"'
            When run require_host_key_policy
            The status should be success
        End
    End

    Describe 'establish_first_contact()'
        Before 'hk_setup'
        After 'hk_cleanup'
        first_contact_file() { establish_first_contact && cat "$AA_FIRST_CONTACT_KNOWN_HOSTS"; }

        It 'keeps only the scanned key whose fingerprint is the out-of-band one'
            BeforeCall 'FIRST_CONTACT_FINGERPRINT="$HK_FP_A"'
            When call first_contact_file
            The output should eq "test-host $HK_KEY_A"
            The stderr should be defined
        End

        It 'refuses before any login when no scanned key matches'
            BeforeRun 'printf "test-host %s\n" "$HK_KEY_B" > "$HK_DIR/scan"; FIRST_CONTACT_FINGERPRINT="$HK_FP_A"'
            When run establish_first_contact
            The status should be failure
            The stderr should include "mismatch"
        End

        It 'refuses a prefix of the right fingerprint'
            BeforeRun 'FIRST_CONTACT_FINGERPRINT="${HK_FP_A%????}"'
            When run establish_first_contact
            The status should be failure
            The stderr should include "mismatch"
        End

        It 'refuses to scan when the session goes through options ssh-keyscan cannot use'
            BeforeRun 'FIRST_CONTACT_FINGERPRINT="$HK_FP_A"; AA_SSH_EXTRA_OPTS="-J root@jump"'
            When run establish_first_contact
            The status should be failure
            The stderr should include "AA_SSH_EXTRA_OPTS"
        End

        It 'does nothing without a fingerprint'
            When call establish_first_contact
            The status should be success
            The variable AA_FIRST_CONTACT_KNOWN_HOSTS should equal ""
        End
    End

    Describe 'prepare_installed_host_key()'
        Before 'hk_setup'
        After 'hk_cleanup'
        It 'generates the key on this host and appends it after the lines already there'
            installed() { prepare_installed_host_key && cat "$SSH_KNOWN_HOSTS"; }
            BeforeCall 'printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When call installed
            The lines of output should eq 2
            The line 1 of output should eq "test-host $HK_KEY_A"
            The line 2 of output should start with "test-host ssh-ed25519 "
            The line 2 of output should not eq "test-host $HK_KEY_A"
            The stderr should be defined
        End

        It 'writes exactly the generated public key'
            pinned() { prepare_installed_host_key && grep -cxF "test-host $(cut -d' ' -f1,2 "$SSH_HOST_KEY_DIR/ssh_host_ed25519_key.pub")" "$SSH_KNOWN_HOSTS"; }
            BeforeCall 'printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When call pinned
            The output should eq 1
            The stderr should be defined
        End

        It 'keeps the private key readable by this user alone'
            modes() { prepare_installed_host_key && ls -ld "$SSH_HOST_KEY_DIR" "$SSH_HOST_KEY_DIR/ssh_host_ed25519_key" | cut -c1-10; }
            BeforeCall 'printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When call modes
            The line 1 of output should eq "drwx------"
            The line 2 of output should eq "-rw-------"
            The stderr should be defined
        End

        It 'pins the keys given with --ssh-host-keys instead of generating one'
            given() {
                mkdir "$HK_DIR/given"
                cp "$HK_DIR/b" "$HK_DIR/given/ssh_host_ed25519_key"
                cp "$HK_DIR/b.pub" "$HK_DIR/given/ssh_host_ed25519_key.pub"
                SSH_HOST_KEY_DIR="$HK_DIR/given"
                prepare_installed_host_key || return 1
                echo "$SSH_HOST_KEY_DIR"
                grep -cxF "test-host $HK_KEY_B" "$SSH_KNOWN_HOSTS"
            }
            BeforeCall 'printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When call given
            The line 1 of output should eq "$HK_DIR/given"
            The line 2 of output should eq 1
            The stderr should be defined
        End

        It 'names a non-default port as [host]:port'
            port() { prepare_installed_host_key && grep -c '^\[test-host\]:2222 ssh-ed25519 ' "$SSH_KNOWN_HOSTS"; }
            BeforeCall 'SSH_PORT=2222; printf "[test-host]:2222 %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When call port
            The output should eq 2
            The stderr should be defined
        End

        It 'leaves known_hosts untouched in a dry run'
            dry() { prepare_installed_host_key && cat "$SSH_KNOWN_HOSTS"; }
            BeforeCall 'DRY_RUN=true; printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/kh"; SSH_KNOWN_HOSTS="$HK_DIR/kh"'
            When call dry
            The output should eq "test-host $HK_KEY_A"
            The stderr should be defined
        End

        It 'pins into the first-contact file and says to record it when no --known-hosts was given'
            fc_only() { prepare_installed_host_key && grep -c ' ssh-ed25519 ' "$AA_FIRST_CONTACT_KNOWN_HOSTS"; }
            BeforeCall 'AA_FIRST_CONTACT_KNOWN_HOSTS="$HK_DIR/fc"; printf "test-host %s\n" "$HK_KEY_A" > "$HK_DIR/fc"'
            When call fc_only
            The output should eq 2
            The stderr should include "record"
        End
    End
End
