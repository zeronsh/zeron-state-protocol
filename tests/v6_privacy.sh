#!/bin/sh
# A network made with each kind of IPv6 address there is, to hold what Linux says of each, which a host tells peers of
# and binds, and what it sends from, to pipe.v6_choose's rule (host/interfaces_v6_made_test.odin): on a0, a temporary
# address beside one made from the card's hardware address (EUI-64), a stable one, a deprecated one, a tentative one, a
# duplicate one; on a1, an EUI-64 one in the temporary one's /64, which the system would send from by its own choice
# where a packet leaves by a1; and then the EUI-64 ones alone. A sink in the other namespace notes where each packet
# the host sends came from: the temporary address alone, and then nothing. Needs root: ./x nat
set -eu
BIN=${V6_TEST:-$(dirname "$0")/../build/v6-made-test}
BIN=$(readlink -f "$BIN")
NS="zv6a zv6b"
T=$(mktemp -d)
clean() { [ -n "${SINK:-}" ] && kill "$SINK" 2>/dev/null; for n in $NS; do ip netns del $n 2>/dev/null || true; done; rm -rf "$T"; }
trap clean EXIT
for n in $NS; do ip netns del $n 2>/dev/null || true; ip netns add $n; ip -n $n link set lo up; done
ip link add a0 netns zv6a type veth peer name b0 netns zv6b
ip link add a1 netns zv6a type veth peer name b1 netns zv6b
s() { ip netns exec zv6a sysctl -qw "$@"; }
# Temporary addresses made, and not preferred as sources (use_tempaddr 1); no DAD for now, so that all but the one meant
# to be is soon settled.
s net.ipv6.conf.a0.use_tempaddr=1 net.ipv6.conf.a0.dad_transmits=0 net.ipv6.conf.a1.dad_transmits=0
ip -n zv6a link set a0 address 00:1b:21:3a:4b:5c
ip -n zv6a link set a1 address 00:1b:21:3a:4b:5d
ip -n zv6b link set b0 up
ip -n zv6b link set b1 up
ip -n zv6a link set a0 up
ip -n zv6a link set a1 up
# Carrier first: its coming restarts DAD on every address an interface has, which must not be once DAD is made long.
i=0
until ip -n zv6a link show a0 | grep -q LOWER_UP && ip -n zv6a link show a1 | grep -q LOWER_UP && ! ip -n zv6a -6 addr show | grep -q tentative; do
	i=$((i + 1)); [ $i -lt 100 ] || { echo "a0 and a1 never came up"; ip -n zv6a addr show; exit 1; }; sleep 0.1
done
a() { ip -n zv6a -6 addr add "$@" dev a0; }
a 2001:db8:1::21b:21ff:fe3a:4b5c/64 nodad mngtmpaddr # EUI-64, and the temporary made from its /64
ip -n zv6a -6 addr add 2001:db8:1::21b:21ff:fe3a:4b5d/64 dev a1 nodad # EUI-64, in the same /64, on another interface
a 2001:db8:2::8d3c:12a7:44e0:9b1f/64 nodad # stable
a 2001:db8:3::1111:2222:3333:4444/64 nodad preferred_lft 0 # deprecated
a 2001:db8:7::7 peer 2001:db8:7::8 nodad # a point-to-point link's: netlink's IFA_ADDRESS is the other end's
ip -n zv6b -6 addr add 2001:db8:5::5/64 dev b0 nodad
# The sink: on both of the other end's interfaces, whichever the system sends by.
ip -n zv6b -6 addr add 2001:db8:1::99/64 dev b0 nodad
ip -n zv6b -6 addr add 2001:db8:1::99/64 dev b1 nodad
ip netns exec zv6b python3 -c '
import ipaddress, socket, sys
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.bind(("::", 9999))
open(sys.argv[1] + ".ready", "w").close()
with open(sys.argv[1], "a", buffering=1) as f:
    while True:
        d, a = s.recvfrom(2048)
        f.write(ipaddress.ip_address(a[0]).exploded + " " + str(d[0]) + "\n")
' "$T/sink" &
SINK=$!
i=0
until [ -e "$T/sink.ready" ]; do i=$((i + 1)); [ $i -lt 100 ] || { echo "the sink never listened"; exit 1; }; sleep 0.1; done
# The temporary address is made, and its DAD run, by the kernel's work queue, later: settled before DAD is made long.
i=0
until ip -n zv6a -6 addr show dev a0 temporary | grep -q 2001:db8:1: && ! ip -n zv6a -6 addr show | grep -q tentative; do
	i=$((i + 1)); [ $i -lt 100 ] || { echo "the temporary address never settled"; ip -n zv6a -6 addr show; exit 1; }; sleep 0.1
done
# Now with DAD, long: one that stays tentative, and one the other end already has.
s net.ipv6.conf.a0.dad_transmits=50 net.ipv6.neigh.a0.retrans_time_ms=5000
a 2001:db8:4::4/64 # tentative
a 2001:db8:5::5/64 # duplicate
i=0
until ip -n zv6a -6 addr show dev a0 | grep -q "2001:db8:5::5/64.*dadfailed"; do
	i=$((i + 1)); [ $i -lt 100 ] || { echo "2001:db8:5::5 never failed DAD"; ip -n zv6a -6 addr show dev a0; exit 1; }; sleep 0.1
done
TEMP=$(ip -n zv6a -6 addr show dev a0 temporary | sed -n 's/.*inet6 \(2001:db8:1:[^/]*\)\/64.*/\1/p' | head -1)
[ -n "$TEMP" ] || { echo "no temporary address was made"; ip -n zv6a -6 addr show dev a0; exit 1; }
ip -n zv6a -6 addr show
ip netns exec zv6a env ZSP_V6_MADE=1 ZSP_V6_TEMP="$TEMP" ZSP_V6_SINK=2001:db8:1::99 "$BIN"
# What came to the sink: the knock (0x40) and the STUN answer (1), each from the temporary address alone; and the link's
# packet (7) from the stable one, where its peer was heard.
want=$(python3 -c 'import ipaddress, sys; print(ipaddress.ip_address(sys.argv[1]).exploded)' "$TEMP")
stable=$(python3 -c 'import ipaddress; print(ipaddress.ip_address("2001:db8:2::8d3c:12a7:44e0:9b1f").exploded)')
i=0
until [ "$(wc -l <"$T/sink")" -ge 3 ]; do i=$((i + 1)); [ $i -lt 30 ] || break; sleep 0.1; done
cat "$T/sink"
[ "$(sort -u "$T/sink")" = "$(printf '%s 1\n%s 64\n%s 7' "$want" "$want" "$stable" | sort)" ] || { echo "sent from other than $want, or $stable where heard there"; exit 1; }
# The EUI-64 ones alone.
ip -n zv6a -6 addr flush dev a0 scope global
a 2001:db8:1::21b:21ff:fe3a:4b5c/64 nodad
ip -n zv6a -6 addr show
: >"$T/sink"
ip netns exec zv6a env ZSP_V6_MADE=2 ZSP_V6_SINK=2001:db8:1::99 "$BIN"
# A marker after it, by each interface: once both have come, so has whatever the host sent before them.
for dev in a0 a1; do
	ip netns exec zv6a python3 -c 'import socket, sys; s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, 25, sys.argv[1].encode()); s.sendto(b"M", ("2001:db8:1::99", 9999))' $dev
done
i=0
until [ "$(grep -c ' 77$' "$T/sink")" -ge 2 ]; do i=$((i + 1)); [ $i -lt 100 ] || { echo "the markers never came"; exit 1; }; sleep 0.1; done
! grep -v ' 77$' "$T/sink" || { echo "sent by IPv6 with only hardware addresses"; exit 1; }
echo ok
