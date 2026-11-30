#!/bin/sh
# A network made with each kind of IPv6 address there is, to hold what Linux says of each, which a host tells peers of,
# and whether it sends by IPv6 at all, to pipe.v6_choose's rule (host/interfaces_v6_made_test.odin): a temporary address
# beside one made from the card's hardware address (EUI-64), a stable one, a deprecated one, a tentative one, a
# duplicate one; and then the EUI-64 one alone. Needs root: ./x nat
set -eu
BIN=${V6_TEST:-$(dirname "$0")/../build/v6-made-test}
BIN=$(readlink -f "$BIN")
NS="zv6a zv6b"
clean() { for n in $NS; do ip netns del $n 2>/dev/null || true; done; }
trap clean EXIT
for n in $NS; do ip netns del $n 2>/dev/null || true; ip netns add $n; ip -n $n link set lo up; done
ip link add a0 netns zv6a type veth peer name b0 netns zv6b
s() { ip netns exec zv6a sysctl -qw "$@"; }
# Temporary addresses made, and not preferred as sources unless a socket asks (use_tempaddr 1); no DAD for now, so that
# all but the one meant to be is soon settled.
s net.ipv6.conf.a0.use_tempaddr=1 net.ipv6.conf.a0.dad_transmits=0
ip -n zv6a link set a0 address 00:1b:21:3a:4b:5c
ip -n zv6b link set b0 up
ip -n zv6a link set a0 up
# Carrier first: its coming restarts DAD on every address a0 has, which must not be once DAD is made long below.
i=0
until ip -n zv6a link show a0 | grep -q LOWER_UP && ! ip -n zv6a -6 addr show dev a0 | grep -q tentative; do
	i=$((i + 1)); [ $i -lt 100 ] || { echo "a0 never came up"; ip -n zv6a addr show dev a0; exit 1; }; sleep 0.1
done
a() { ip -n zv6a -6 addr add "$@" dev a0; }
a 2001:db8:1::21b:21ff:fe3a:4b5c/64 nodad mngtmpaddr # EUI-64, and the temporary made from its /64
a 2001:db8:2::8d3c:12a7:44e0:9b1f/64 nodad # stable
a 2001:db8:3::1111:2222:3333:4444/64 nodad preferred_lft 0 # deprecated
ip -n zv6b -6 addr add 2001:db8:5::5/64 dev b0 nodad
# The temporary address is made, and its DAD run, by the kernel's work queue, later: settled before DAD is made long.
i=0
until ip -n zv6a -6 addr show dev a0 temporary | grep -q 2001:db8:1: && ! ip -n zv6a -6 addr show dev a0 | grep -q tentative; do
	i=$((i + 1)); [ $i -lt 100 ] || { echo "the temporary address never settled"; ip -n zv6a -6 addr show dev a0; exit 1; }; sleep 0.1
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
ip -n zv6a -6 addr show dev a0
ip netns exec zv6a env ZSP_V6_MADE=1 ZSP_V6_TEMP="$TEMP" "$BIN"
# The EUI-64 one alone.
ip -n zv6a -6 addr flush dev a0 scope global
a 2001:db8:1::21b:21ff:fe3a:4b5c/64 nodad
ip -n zv6a -6 addr show dev a0
ip netns exec zv6a env ZSP_V6_MADE=2 "$BIN"
echo ok
