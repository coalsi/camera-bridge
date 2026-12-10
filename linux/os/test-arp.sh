#!/bin/bash
# Self-test of the box on one network twice, by a cable and by Wi-Fi, each with an address of its own:
#
# 1. The kernel's ARP settings (mkosi.extra/etc/sysctl.d/90-camera-bridge.conf), in network namespaces: each connection answers ARP only for
#    its own address, and an ARP request of the box gives the address of the connection it leaves by. Without them each connection answers
#    for both addresses ("ARP flux"): a router or a Mac can learn the cable's address at the Wi-Fi's MAC address, and when the Wi-Fi goes (a
#    network forgotten, out of reach) it cannot reach the box at the cable's address until its ARP cache times out (up to 20 minutes on a
#    Mac). Needs root, iproute2 and sysctl on Linux.
# 2. cb-arp-announce (mkosi.extra/usr/lib/camera-bridge/cb-arp-announce) against stand-ins for ip and arping: when a connection drops, the
#    box announces the addresses of the connections it still has, each from its own interface, so a cache that is still wrong is put right
#    at once. Needs bash, jq, sort and comm.
#
# A part that cannot run here says "skip"; the static checks' container (test-static.sh) runs both. The addresses are documentation ranges,
# the MAC addresses locally administered ones.
#
#   bash linux/os/test-arp.sh
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SYSCTL=$HERE/mkosi.extra/etc/sysctl.d/90-camera-bridge.conf
ANNOUNCE=$HERE/mkosi.extra/usr/lib/camera-bridge/cb-arp-announce
LIB=$HERE/mkosi.extra/usr/lib/camera-bridge/lib.sh
tmp=$(mktemp -d)
ns=cb-arp-$$
cleanup() {
    local n
    for n in box cable wifi; do ip netns del "$ns-$n" 2>/dev/null || true; done
    rm -rf "$tmp"
}
trap cleanup EXIT
fail=0

pass() { printf 'ok    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
expect() { # expect DESCRIPTION ACTUAL EXPECTED
    if [ "$2" = "$3" ]; then pass "$1"; else bad "$1"; printf '        expected: %s\n        actual:   %s\n' "$3" "$2"; fi
}

# --- 1. the kernel's ARP settings, in network namespaces --------------------------------------------------------------------------------
# The box has a cable (eth: 192.0.2.10, route metric 100, as networkd gives it) and Wi-Fi (wl: 192.0.2.20, metric 600, as NetworkManager
# gives it) on one network. Each leads to a neighbour of its own at 192.0.2.99, who sees only what the box sends on that connection. (At home
# the two are one network: a neighbour's request reaches the box on both connections, and the neighbour keeps whichever answer it takes.)
CABLE=02:00:5e:20:00:10
WIFI=02:00:5e:20:00:20

# lladdrs: the "address MAC" pairs in `ip neigh` lines that have a MAC address (an entry still waiting for an answer has none).
lladdrs() { awk '{ for (i = 1; i < NF; i++) if ($i == "lladdr") print $1, $(i + 1) }'; }
# learned SIDE [ADDRESS]: what the neighbour on SIDE learned (for ADDRESS), waiting up to a second for it.
learned() {
    local side=$1 out=""
    shift
    for _ in 1 2 3 4 5; do
        out=$(ip -n "$ns-$side" neigh show "$@" dev nb | lladdrs | sort | tr '\n' ' ')
        [ -z "$out" ] || break
        sleep 0.2
    done
    printf '%s' "$out"
}
# ask SIDE ADDRESS: the neighbour on SIDE sends a datagram to ADDRESS, so it asks by ARP who has it; prints the MAC address it learned.
ask() {
    ip netns exec "$ns-$1" bash -c "echo >/dev/udp/$2/9" 2>/dev/null || true
    learned "$1" "$2" | awk '{ print $2 }'
}

if [ "$(id -u)" -ne 0 ] || ! command -v ip >/dev/null || ! command -v sysctl >/dev/null; then
    echo "skip  the kernel's ARP settings (need root, iproute2 and sysctl on Linux: run in the static checks' container)"
else
    for n in box cable wifi; do ip netns add "$ns-$n"; done
    # The kernel's defaults first, as on a box without the file (a new namespace takes these from the machine running the test), then the
    # file's lines for the network interfaces (net.ipv4.conf.*): the rest of the file is the whole kernel's, not one namespace's.
    for key in arp_ignore arp_announce arp_filter rp_filter; do
        ip netns exec "$ns-box" sysctl -q -w "net.ipv4.conf.all.$key=0" "net.ipv4.conf.default.$key=0"
    done
    grep -E '^net\.ipv4\.conf\.' "$SYSCTL" >"$tmp/interfaces.conf" || true
    ip netns exec "$ns-box" sysctl -q -p "$tmp/interfaces.conf"

    ip link add eth netns "$ns-box" address "$CABLE" type veth peer name nb netns "$ns-cable"
    ip link add wl netns "$ns-box" address "$WIFI" type veth peer name nb netns "$ns-wifi"
    for dev in lo eth wl; do ip -n "$ns-box" link set "$dev" up; done
    ip -n "$ns-box" address add 192.0.2.10/24 dev eth metric 100
    ip -n "$ns-box" address add 192.0.2.20/24 dev wl metric 600
    for side in cable wifi; do
        ip -n "$ns-$side" link set lo up
        ip -n "$ns-$side" link set nb up
        ip -n "$ns-$side" address add 192.0.2.99/24 dev nb
    done

    expect "the cable answers for its own address" "$(ask cable 192.0.2.10)" "$CABLE"
    expect "the Wi-Fi answers for its own address" "$(ask wifi 192.0.2.20)" "$WIFI"
    expect "the Wi-Fi does not answer for the cable's address (no neighbour learns it at the Wi-Fi's MAC address)" "$(ask wifi 192.0.2.10)" ""
    expect "the cable does not answer for the Wi-Fi's address" "$(ask cable 192.0.2.20)" ""

    # The box sends from the Wi-Fi's address by the cable, as it answers a connection made to the Wi-Fi's address while the cable's route
    # comes first (a route of its own stands in for that). Its ARP request must give the cable's own address, or the neighbour learns the
    # Wi-Fi's address at the cable's MAC address.
    ip -n "$ns-box" neigh flush dev eth
    ip -n "$ns-cable" neigh flush dev nb
    ip -n "$ns-box" route add 192.0.2.99/32 dev eth src 192.0.2.20
    ip netns exec "$ns-box" bash -c 'echo >/dev/udp/192.0.2.99/9' 2>/dev/null || true
    expect "an ARP request leaving by the cable gives the cable's address, not the Wi-Fi's" "$(learned cable)" "192.0.2.10 $CABLE "
fi

# --- 2. cb-arp-announce against stand-ins for ip and arping -----------------------------------------------------------------------------
if ! command -v jq >/dev/null || ! command -v comm >/dev/null; then
    echo "skip  cb-arp-announce (needs jq and comm: run in the static checks' container)"
elif [ ! -x "$ANNOUNCE" ]; then
    bad "cb-arp-announce is missing or not executable"
else
    mkdir -p "$tmp/bin" "$tmp/run"
    # The stand-in ip prints $tmp/links as `ip -j -4 address show` prints the box's links (and fails without it); the stand-in arping adds
    # its arguments to $tmp/arping, a line a call.
    cat >"$tmp/bin/ip" <<STUB
#!/bin/bash
[ "\$*" = "-j -4 address show" ] && cat "$tmp/links"
STUB
    cat >"$tmp/bin/arping" <<STUB
#!/bin/bash
echo "\$*" >>"$tmp/arping"
STUB
    chmod +x "$tmp/bin/ip" "$tmp/bin/arping"
    sed -e "s#^export PATH=.*#export PATH=$tmp/bin:\$PATH#" -e "s#^\. /usr/lib/camera-bridge/lib.sh#. $LIB; CB_RUN=$tmp/run#" "$ANNOUNCE" >"$tmp/cb-arp-announce"

    # link NAME OPERSTATE [ADDRESS...]: one link as ip -j prints it. links LINK...: the box's links now.
    link() {
        local name=$1 state=$2 a addrs="" sep=""
        shift 2
        for a in "$@"; do addrs+="$sep{\"family\":\"inet\",\"local\":\"$a\",\"prefixlen\":24,\"metric\":100,\"scope\":\"global\"}"; sep=,; done
        printf '{"ifname":"%s","flags":["BROADCAST","MULTICAST","UP","LOWER_UP"],"operstate":"%s","addr_info":[%s]}' "$name" "$state" "$addrs"
    }
    links() { local IFS=,; printf '[%s]\n' "$*" >"$tmp/links"; }
    # look: one look of cb-arp-announce; prints the arping calls it made.
    look() { : >"$tmp/arping"; bash "$tmp/cb-arp-announce" 2>>"$tmp/log" || true; cat "$tmp/arping"; }

    lo=$(link lo UNKNOWN 127.0.0.1)
    vpn=$(link wg-away UNKNOWN 198.51.100.1)
    cable=$(link enp1s0 UP 192.0.2.10)
    wifi=$(link wlo1 UP 192.0.2.20)

    links "$lo" "$cable" "$wifi" "$vpn"
    expect "the first look announces nothing: there is nothing to compare it with" "$(look)" ""
    links "$lo" "$cable" "$vpn"
    expect "the Wi-Fi goes: the cable's address is announced from the cable (never the loopback's or the VPN's)" "$(look)" "-q -U -c 2 -I enp1s0 192.0.2.10"
    expect "nothing changed: nothing is announced" "$(look)" ""
    links "$lo" "$cable" "$wifi" "$vpn"
    expect "the Wi-Fi comes back: nothing is announced" "$(look)" ""
    rm "$tmp/links"
    expect "a look that cannot read the addresses announces nothing" "$(look)" ""
    links "$lo" "$cable" "$vpn"
    expect "... and forgets nothing: the Wi-Fi's going is seen at the next look" "$(look)" "-q -U -c 2 -I enp1s0 192.0.2.10"
    links "$lo" "$cable" "$wifi" "$vpn"
    look >/dev/null
    links "$lo" "$(link enp1s0 DOWN 192.0.2.10)" "$wifi" "$vpn"
    expect "the cable loses its link but keeps its address: the Wi-Fi's address is announced from the Wi-Fi" "$(look)" "-q -U -c 2 -I wlo1 192.0.2.20"
    links "$lo" "$cable" "$(link enp2s0 UP 198.51.100.10 198.51.100.11)" "$wifi" "$vpn"
    look >/dev/null
    links "$lo" "$cable" "$(link enp2s0 UP 198.51.100.10 198.51.100.11)" "$vpn"
    expect "two connections left: each announces its own addresses" "$(look | tr '\n' ';')" \
        "-q -U -c 2 -I enp1s0 192.0.2.10;-q -U -c 2 -I enp2s0 198.51.100.10;-q -U -c 2 -I enp2s0 198.51.100.11;"
fi

# --- 3. in the image ---------------------------------------------------------------------------------------------------------------------
U=$HERE/mkosi.extra/usr/lib/systemd/system/camera-bridge-arp-announce.service
if grep -qx 'ExecStart=/usr/lib/camera-bridge/cb-arp-announce --watch' "$U" 2>/dev/null && grep -q 'camera-bridge-arp-announce.service' "$HERE/mkosi.postinst.chroot"; then
    pass "cb-arp-announce watches from boot (camera-bridge-arp-announce.service, enabled in the image)"
else
    bad "camera-bridge-arp-announce.service is missing, or not enabled in mkosi.postinst.chroot"
fi
if sed 's/#.*//' "$HERE/mkosi.conf" | grep -qx '[[:space:]]*iputils-arping[[:space:]]*'; then
    pass "the image has arping (iputils-arping in mkosi.conf)"
else
    bad "the image has no arping: iputils-arping is not among mkosi.conf's packages"
fi

[ "$fail" -eq 0 ] && echo "all passed"
exit "$fail"
