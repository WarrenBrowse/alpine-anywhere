#!/bin/sh
# nic.sh - which network interface carries the box's address.
#
# Self-contained, POSIX sh, no dependency on the other modules: it is sourced
# by the RAM installer's PID 1 and by the installed system's network-up, both
# BusyBox ash, as well as by the control-host CLI.
#
# The detection host names NICs the systemd way (eno1, ens..) while the RAM
# installer and the installed image run mdev kernel names (eth0..), so the
# detected name is often absent there. The detected MAC is what names the port
# across that rename. Carrier is only a fallback: a 1 GbE igb link reaches
# "Up 1000 Mbps" about 9 s after its driver binds, so a short fixed wait reads
# every port of a multi-port server as unplugged and the first one wins.

aa_nic_up() {
    ip link set "$1" up 2>/dev/null || ifconfig "$1" up 2>/dev/null || true
}

# aa_nic_mac IFACE [NETDIR]: the interface's MAC in lower case, or nothing.
aa_nic_mac() {
    cat "${2:-/sys/class/net}/$1/address" 2>/dev/null | tr 'A-F' 'a-f'
}

# aa_pick_nic NAME MAC WAIT [NETDIR]: print the interface to configure.
# The detected NAME when this kernel has it, else the port whose address is
# MAC, else the first port with carrier within WAIT seconds, else the first
# non-loopback port. Fails only when there is no non-loopback port at all.
aa_pick_nic() {
    _pn_name="$1"
    _pn_mac=$(printf '%s' "$2" | tr 'A-F' 'a-f')
    _pn_wait="${3:-30}"
    _pn_dir="${4:-/sys/class/net}"

    if [ -n "$_pn_name" ] && [ -e "$_pn_dir/$_pn_name" ]; then
        echo "$_pn_name"
        return 0
    fi
    if [ -n "$_pn_mac" ] && [ "$_pn_mac" != "00:00:00:00:00:00" ]; then
        for _pn_d in "$_pn_dir"/*; do
            _pn_b=${_pn_d##*/}
            [ "$_pn_b" = lo ] && continue
            if [ "$(aa_nic_mac "$_pn_b" "$_pn_dir")" = "$_pn_mac" ]; then
                echo "$_pn_b"
                return 0
            fi
        done
    fi

    for _pn_d in "$_pn_dir"/*; do
        _pn_b=${_pn_d##*/}
        [ "$_pn_b" = lo ] || aa_nic_up "$_pn_b"
    done
    _pn_w=0
    while :; do
        for _pn_d in "$_pn_dir"/*; do
            _pn_b=${_pn_d##*/}
            [ "$_pn_b" = lo ] && continue
            if [ "$(cat "$_pn_d/carrier" 2>/dev/null)" = 1 ]; then
                echo "$_pn_b"
                return 0
            fi
        done
        [ "$_pn_w" -ge "$_pn_wait" ] && break
        sleep 1
        _pn_w=$((_pn_w + 1))
    done

    for _pn_d in "$_pn_dir"/*; do
        _pn_b=${_pn_d##*/}
        [ "$_pn_b" = lo ] && continue
        [ -e "$_pn_d" ] || continue
        echo "$_pn_b"
        return 0
    done
    return 1
}
