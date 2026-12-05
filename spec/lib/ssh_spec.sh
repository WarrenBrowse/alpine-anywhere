#!/bin/sh
# ssh_spec.sh - Tests for lib/ssh.sh host-key trust + injection-safe exec

Describe 'ssh.sh'
    Include lib/common.sh
    Include lib/ssh.sh

    Describe '_ssh_hostkey_opts()'
        It 'uses accept-new (TOFU) when no known-hosts file is pinned'
            BeforeCall 'SSH_KNOWN_HOSTS='
            When call _ssh_hostkey_opts
            The output should include "StrictHostKeyChecking=accept-new"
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
End
