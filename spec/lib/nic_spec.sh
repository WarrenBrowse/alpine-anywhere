#!/bin/sh
# nic_spec.sh - Tests for lib/nic.sh

Describe 'nic.sh'
    Include lib/nic.sh

    # A /sys/class/net of a two-port Supermicro after a kexec: busybox/mdev
    # names (eth0, eth1) where the detection host had eno1, eno2, and the
    # links still negotiating.
    setup() {
        NETDIR=$(mktemp -d)
        mkdir -p "$NETDIR/lo"
        echo 00:00:00:00:00:00 > "$NETDIR/lo/address"; echo 1 > "$NETDIR/lo/carrier"
        port eth0 ac:1f:6b:85:55:ca 0
        port eth1 ac:1f:6b:85:55:cb 0
        SLEEPS=0
    }
    cleanup() { rm -rf "$NETDIR"; unset NETDIR SLEEPS; }
    Before 'setup'
    After 'cleanup'
    port() { mkdir -p "$NETDIR/$1"; echo "$2" > "$NETDIR/$1/address"; echo "$3" > "$NETDIR/$1/carrier"; }
    aa_nic_up() { :; }
    sleep() { SLEEPS=$((SLEEPS + 1)); }

    Describe 'aa_pick_nic()'
        It 'keeps the baked name when this kernel has it'
            When call aa_pick_nic eth1 "" 30 "$NETDIR"
            The output should equal eth1
        End

        # se-sto-pdem1, 2026-12-19: the cabled port is the second one, and
        # neither igb link had carrier 3 s after being raised. The first port
        # got the static address, the mirror pre-check failed, the box went
        # dark for the whole rescue window. The detected MAC names the port
        # whatever the kernel calls it and whenever its link comes up.
        It 'picks the port carrying the detected MAC before any link is up'
            When call aa_pick_nic eno2 AC:1F:6B:85:55:CB 30 "$NETDIR"
            The output should equal eth1
            The variable SLEEPS should equal 0
        End

        # A 1 GbE igb link reaches "Up 1000 Mbps" about 9 s after the driver
        # binds (measured on a Supermicro I210), so a fixed short wait reads
        # every port as unplugged.
        It 'waits for a late carrier instead of taking the first port'
            sleep() { SLEEPS=$((SLEEPS + 1)); [ "$SLEEPS" -ge 9 ] && echo 1 > "$NETDIR/eth1/carrier"; :; }
            When call aa_pick_nic eno2 "" 30 "$NETDIR"
            The output should equal eth1
        End

        It 'falls back on the carrier when the detected MAC is on no port'
            echo 1 > "$NETDIR/eth1/carrier"
            When call aa_pick_nic eno2 02:00:00:00:00:01 30 "$NETDIR"
            The output should equal eth1
        End

        It 'bounds the wait and takes the first port when no link comes up'
            When call aa_pick_nic eno2 "" 5 "$NETDIR"
            The output should equal eth0
            The variable SLEEPS should equal 5
        End

        It 'never picks the loopback'
            mkdir -p "$NETDIR/only-lo/lo"
            echo 00:00:00:00:00:00 > "$NETDIR/only-lo/lo/address"; echo 1 > "$NETDIR/only-lo/lo/carrier"
            When call aa_pick_nic eno2 00:00:00:00:00:00 0 "$NETDIR/only-lo"
            The output should equal ""
            The status should be failure
        End
    End

    Describe 'aa_nic_mac()'
        It 'reads the address of an interface in lower case'
            echo AC:1F:6B:85:55:CB > "$NETDIR/eth1/address"
            When call aa_nic_mac eth1 "$NETDIR"
            The output should equal ac:1f:6b:85:55:cb
        End

        It 'prints nothing for an interface that does not exist'
            When call aa_nic_mac eno9 "$NETDIR"
            The output should equal ""
        End
    End
End
