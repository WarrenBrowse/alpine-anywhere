#!/bin/sh
# init_s6_spec.sh - s6 init wiring (docker longrun wrapper, cgroup v2 mount).

Describe 's6 init'
    Include lib/common.sh
    Include lib/init_s6.sh

    Describe 'install_s6_docker_run()'
        setup() { HD=$(mktemp -d); }
        cleanup_dir() { rm -rf "$HD"; }
        BeforeEach 'setup'
        AfterEach 'cleanup_dir'

        It 'writes a valid POSIX sh wrapper'
            install_s6_docker_run "$HD"
            When call sh -n "$HD/docker-run"
            The status should be success
        End

        It 'waits for the aa-data ready marker before starting dockerd'
            install_s6_docker_run "$HD"
            When call cat "$HD/docker-run"
            The output should include "/run/aa-data-ready"
            The output should include "/var/lib/docker"
            The output should include "exec /usr/bin/dockerd --data-root=/var/lib/docker"
        End
    End

    Describe '_s6_logger()'
        setup() { SRC=$(mktemp -d); }
        cleanup_dir() { rm -rf "$SRC"; }
        BeforeEach 'setup'
        AfterEach 'cleanup_dir'

        It 'wires an s6-rc pipeline with stderr folded into the pipe'
            _s6_longrun "$SRC" chronyd "/usr/sbin/chronyd -d"
            _s6_logger "$SRC" chronyd /run/log/chronyd
            When call cat "$SRC/chronyd/producer-for" "$SRC/chronyd-log/consumer-for" "$SRC/chronyd/run" "$SRC/chronyd-log/run"
            The output should include "chronyd-log"
            The output should include "fdmove -c 2 1"
            The output should include "/usr/sbin/chronyd -d"
            The output should include "s6-log -b n10 s1000000 T /run/log/chronyd"
        End

        It 'keeps the logger run a valid sh script'
            _s6_longrun "$SRC" x "/bin/true"
            _s6_logger "$SRC" x /run/log/x
            When call sh -n "$SRC/x-log/run"
            The status should be success
        End
    End

    Describe 'hardened dropbear longrun'
        # Regression guard: dropbear's 24 KB default receive window caps any
        # inbound stream at window/RTT (~480 KB/s at 50 ms, measured), which
        # starved the update-channel uploads. The s6 run script hardcodes the
        # daemon options, so the window must be widened here, not in conf.d.
        It 'widens the receive window past the 24 KB default'
            When call cat lib/init_s6.sh
            The output should include "dropbear -F -R -s -g -W 1048576 -p 22"
        End
    End

    Describe 'install_s6_network_up()'
        render() {
            hd=$(mktemp -d)
            DETECTED_INTERFACE=eno2; DETECTED_MAC=ac:1f:6b:85:55:cb
            install_s6_network_up "$hd"
            cat "$hd/network-up"
            rm -rf "$hd"
        }

        # The image runs mdev names, so the detected eno2 is eth1 at boot. A
        # fixed 3 s carrier wait then took the unplugged first port of a
        # two-port server, and the box booted unreachable.
        It 'bakes the detected MAC and resolves the port through nic.sh'
            When call render
            The output should include 'AA_NET_IF="eno2"'
            The output should include 'AA_NET_MAC="ac:1f:6b:85:55:cb"'
            The output should include '. /usr/local/lib/aa/nic.sh'
            The output should include 'aa_pick_nic "$AA_NET_IF" "$AA_NET_MAC"'
            The output should not include "sleep 3"
        End
    End

    Describe 'boot-time mounts'
        # Regression guard: dockerd cannot start without a cgroup hierarchy, and
        # only mounts-up provides one on the s6 path (OpenRC has its own service).
        It 'mounts-up provides cgroup v2'
            When call cat lib/init_s6.sh
            The output should include "mount -t cgroup2"
        End
    End
End
