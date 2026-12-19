#!/bin/sh
# network_spec.sh - Tests for lib/network.sh

Describe 'network.sh'
    Include lib/common.sh
    Include lib/network.sh

    Describe 'generate_interfaces_config()'
        Context 'with static IP configuration'
            setup() {
                DETECTED_INTERFACE="eth0"
                DETECTED_IP_ADDRESS="192.168.1.100"
                DETECTED_NETMASK="255.255.255.0"
                DETECTED_GATEWAY="192.168.1.1"
                NETWORK_IS_DHCP=false
            }
            Before 'setup'

            It 'generates auto lo'
                When call generate_interfaces_config
                The output should include 'auto lo'
            End

            It 'generates iface lo inet loopback'
                When call generate_interfaces_config
                The output should include 'iface lo inet loopback'
            End

            It 'generates auto eth0'
                When call generate_interfaces_config
                The output should include 'auto eth0'
            End

            It 'generates inet static'
                When call generate_interfaces_config
                The output should include 'inet static'
            End

            It 'includes the IP address'
                When call generate_interfaces_config
                The output should include 'address 192.168.1.100'
            End

            It 'includes the netmask'
                When call generate_interfaces_config
                The output should include 'netmask 255.255.255.0'
            End

            It 'includes the gateway'
                When call generate_interfaces_config
                The output should include 'gateway 192.168.1.1'
            End
        End

        Context 'with DHCP configuration'
            setup() {
                DETECTED_INTERFACE="ens3"
                NETWORK_IS_DHCP=true
            }
            Before 'setup'

            It 'generates auto interface'
                When call generate_interfaces_config
                The output should include 'auto ens3'
            End

            It 'generates inet dhcp'
                When call generate_interfaces_config
                The output should include 'inet dhcp'
            End

            It 'does not include static address'
                When call generate_interfaces_config
                The output should not include 'address'
            End
        End
    End

    Describe 'generate_interfaces_config() IPv6'
        Context 'static v4 + v6'
            setup() {
                DETECTED_INTERFACE="eth0"
                DETECTED_IP_ADDRESS="203.0.113.10"
                DETECTED_NETMASK="255.255.255.248"
                DETECTED_GATEWAY="203.0.113.9"
                NETWORK_IS_DHCP=false
                DETECTED_IPV6_ADDRESS="2001:49f0:d086:1003::2"
                DETECTED_IPV6_CIDR="64"
                DETECTED_IPV6_GATEWAY="2001:49f0:d086:1003::1"
            }
            Before 'setup'

            It 'emits an inet6 static stanza'
                When call generate_interfaces_config
                The output should include 'inet6 static'
            End
            It 'includes the v6 address'
                When call generate_interfaces_config
                The output should include 'address 2001:49f0:d086:1003::2'
            End
            It 'includes the v6 netmask (prefix)'
                When call generate_interfaces_config
                The output should include 'netmask 64'
            End
            It 'includes the v6 gateway'
                When call generate_interfaces_config
                The output should include 'gateway 2001:49f0:d086:1003::1'
            End
            It 'still emits the v4 static stanza'
                When call generate_interfaces_config
                The output should include 'address 203.0.113.10'
            End
            It 'honors a runtime interface override argument'
                When call generate_interfaces_config wlan0
                The output should include 'auto wlan0'
            End
        End

        Context 'v4-only host (no v6)'
            setup() {
                DETECTED_INTERFACE="eth0"
                DETECTED_IP_ADDRESS="203.0.113.5"
                DETECTED_NETMASK="255.255.255.0"
                DETECTED_GATEWAY="203.0.113.1"
                NETWORK_IS_DHCP=false
                DETECTED_IPV6_ADDRESS=""
            }
            Before 'setup'

            It 'emits no inet6 stanza when v6 is absent'
                When call generate_interfaces_config
                The output should not include 'inet6'
            End
        End
    End

    Describe 'apply_network_overrides()'
        Include lib/validate.sh
        setup() {
            DETECTED_INTERFACE="eth0"
            DETECTED_IP_ADDRESS="203.0.113.5"
            DETECTED_CIDR="24"
            DETECTED_NETMASK="255.255.255.0"
            DETECTED_GATEWAY="203.0.113.1"
            NETWORK_IS_DHCP=false
            DETECTED_DNS="8.8.8.8"
            DETECTED_HOSTNAME="host"
            DETECTED_IPV6_ADDRESS=""
            DETECTED_IPV6_CIDR=""
            DETECTED_IPV6_GATEWAY=""
            IPV4_OVERRIDE=""; IPV4_GATEWAY_OVERRIDE=""
            IPV6_OVERRIDE=""; IPV6_GATEWAY_OVERRIDE=""; DNS_OVERRIDE=""
        }
        Before 'setup'

        It 'adds IPv6 to a v4-only host (FDC case)'
            IPV6_OVERRIDE="2001:db8::2/64"
            IPV6_GATEWAY_OVERRIDE="2001:db8::1"
            When call apply_network_overrides
            The variable DETECTED_IPV6_ADDRESS should equal '2001:db8::2'
            The variable DETECTED_IPV6_CIDR should equal '64'
            The variable DETECTED_IPV6_GATEWAY should equal '2001:db8::1'
            The stderr should be present
        End

        It 'defaults the v6 prefix to 64 when omitted'
            IPV6_OVERRIDE="2001:db8::2"
            When call apply_network_overrides
            The variable DETECTED_IPV6_CIDR should equal '64'
            The stderr should be present
        End

        It 'overrides IPv4 address and recomputes the netmask'
            IPV4_OVERRIDE="10.0.0.5/16"
            When call apply_network_overrides
            The variable DETECTED_IP_ADDRESS should equal '10.0.0.5'
            The variable DETECTED_CIDR should equal '16'
            The variable DETECTED_NETMASK should equal '255.255.0.0'
            The stderr should be present
        End

        It 'normalizes comma-separated DNS overrides'
            DNS_OVERRIDE="1.1.1.1,9.9.9.9"
            When call apply_network_overrides
            The variable DETECTED_DNS should equal '1.1.1.1 9.9.9.9'
            The stderr should be present
        End

        It 'preserves DHCP when adding IPv6 only (does not switch v4 to static)'
            NETWORK_IS_DHCP=true
            IPV6_OVERRIDE="2001:db8::2/64"
            When call apply_network_overrides
            The variable NETWORK_IS_DHCP should equal 'true'
            The variable DETECTED_IPV6_ADDRESS should equal '2001:db8::2'
            The stderr should be present
        End

        It 'switches to static only when IPv4 is explicitly overridden'
            NETWORK_IS_DHCP=true
            IPV4_OVERRIDE="10.0.0.5/24"
            When call apply_network_overrides
            The variable NETWORK_IS_DHCP should equal 'false'
            The stderr should be present
        End
    End

    Describe 'generate_interfaces_config() DHCP v4 + static v6'
        setup() {
            DETECTED_INTERFACE="eth0"
            NETWORK_IS_DHCP=true
            DETECTED_IPV6_ADDRESS="2001:db8::2"
            DETECTED_IPV6_CIDR="64"
            DETECTED_IPV6_GATEWAY="2001:db8::1"
        }
        Before 'setup'

        It 'keeps v4 on dhcp'
            When call generate_interfaces_config
            The output should include 'inet dhcp'
        End
        It 'still adds the static v6 stanza'
            When call generate_interfaces_config
            The output should include 'inet6 static'
            The output should include 'address 2001:db8::2'
        End
    End

    Describe 'generate_resolv_conf()'
        Context 'with single DNS server'
            setup() {
                DETECTED_DNS="8.8.8.8"
            }
            Before 'setup'

            It 'generates nameserver entry'
                When call generate_resolv_conf
                The output should equal 'nameserver 8.8.8.8'
            End
        End

        Context 'with multiple DNS servers'
            setup() {
                DETECTED_DNS="8.8.8.8 8.8.4.4 1.1.1.1"
            }
            Before 'setup'

            It 'generates multiple nameserver entries'
                When call generate_resolv_conf
                The line 1 should equal 'nameserver 8.8.8.8'
                The line 2 should equal 'nameserver 8.8.4.4'
                The line 3 should equal 'nameserver 1.1.1.1'
            End
        End
    End

    Describe 'print_network_summary()'
        setup() {
            DETECTED_INTERFACE="eth0"
            DETECTED_IP_ADDRESS="192.168.1.100"
            DETECTED_CIDR="24"
            DETECTED_NETMASK="255.255.255.0"
            DETECTED_GATEWAY="192.168.1.1"
            DETECTED_DNS="8.8.8.8"
            DETECTED_HOSTNAME="testhost"
            NETWORK_IS_DHCP=false
            DETECTED_ARCH="x86_64"
        }
        Before 'setup'

        It 'outputs interface'
            When call print_network_summary
            The output should include 'Interface:    eth0'
        End

        It 'outputs IP address with CIDR'
            When call print_network_summary
            The output should include 'IP Address:   192.168.1.100/24'
        End

        It 'outputs gateway'
            When call print_network_summary
            The output should include 'Gateway:      192.168.1.1'
        End

        It 'outputs hostname'
            When call print_network_summary
            The output should include 'Hostname:     testhost'
        End

        It 'outputs architecture'
            When call print_network_summary
            The output should include 'Architecture: x86_64'
        End
    End

    Describe 'source_uses_dhcp()'
        # An alpine-anywhere source leases through busybox udhcpc (ifupdown
        # `inet dhcp`). Read as static, the pivot set the bare /32 with a
        # gateway outside it, the default route was refused, and the network
        # gate kept the reinstall from ever starting.
        Include lib/exec.sh
        no_proto_route() { echo "default via 172.31.1.1 dev eth0 metric 202"; }
        # A /proc of an Alpine host: busybox applets carry their applet name
        # as comm, their argv0 is the full path.
        setup() {
            AA_PROC=$(mktemp -d)
            for p in 1:s6-svscan 812:dropbear 2355:crond; do
                mkdir -p "$AA_PROC/${p%%:*}"; echo "${p#*:}" > "$AA_PROC/${p%%:*}/comm"
            done
            mkdir -p "$AA_PROC/self" "$AA_PROC/sys"
        }
        cleanup() { rm -rf "$AA_PROC"; unset AA_PROC; }
        Before 'setup'
        After 'cleanup'
        running() { mkdir -p "$AA_PROC/$1"; echo "$2" > "$AA_PROC/$1/comm"; printf '/sbin/%s\0-b\0' "$2" > "$AA_PROC/$1/cmdline"; }

        It 'reads a running udhcpc as DHCP'
            running 2356 udhcpc
            ip() { no_proto_route; }
            When call source_uses_dhcp
            The status should be success
        End

        It 'reads a default route installed by a DHCP client as DHCP'
            ip() { echo "default via 172.31.1.1 dev eth0 proto dhcp src 10.0.0.2 metric 100"; }
            When call source_uses_dhcp
            The status should be success
        End

        It 'still reads dhclient as DHCP'
            running 640 dhclient
            ip() { no_proto_route; }
            When call source_uses_dhcp
            The status should be success
        End

        It 'reads a host with no DHCP client and a static default route as static'
            running 2356 udhcpc6
            ip() { no_proto_route; }
            When call source_uses_dhcp
            The status should be failure
        End
    End

    Describe 'detect_local_network() and the port address'
        # The detected name does not survive into the RAM installer or the
        # installed image (eno2 there is eth1), so the port is also recorded
        # by its MAC, read where the name is still valid.
        Include lib/exec.sh
        Include lib/nic.sh
        setup() {
            AA_PROC=$(mktemp -d)
            AA_SYSFS_NET=$(mktemp -d)
            mkdir -p "$AA_SYSFS_NET/eno1" "$AA_SYSFS_NET/eno2"
            echo ac:1f:6b:85:55:ca > "$AA_SYSFS_NET/eno1/address"
            echo ac:1f:6b:85:55:cb > "$AA_SYSFS_NET/eno2/address"
        }
        cleanup() { rm -rf "$AA_PROC" "$AA_SYSFS_NET"; unset AA_PROC AA_SYSFS_NET; }
        Before 'setup'
        After 'cleanup'
        ip() {
            case "$*" in
                "route show default"|"-4 route show default") echo "default via 185.247.71.217 dev eno2 onlink" ;;
                "-4 addr show dev eno2") echo "    inet 185.247.71.218/30 brd 185.247.71.219 scope global eno2" ;;
            esac
        }
        validate_safe_inputs() { :; }
        detect_quietly() { detect_local_network >/dev/null 2>&1; }

        It 'records the MAC of the interface carrying the default route'
            When call detect_quietly
            The variable DETECTED_INTERFACE should equal eno2
            The variable DETECTED_MAC should equal ac:1f:6b:85:55:cb
        End
    End

End
