#!/bin/bash
# Host-side IPv6 relay for gateway-kvm (idempotent; root).
# The nodes are v6-only, and the host LAN is ULA + NAT66: hand the VM a ULA
# address on virbr0 and masquerade its traffic out of the WAN interface.
set -euo pipefail
PREFIX=fd00:3c6a:484c:c7ee:122::/64
GW6=fd00:3c6a:484c:c7ee:122::1
WAN_IF=${WAN_IF:-$(ip route show default | awk '{print $5; exit}')}
sysctl -qw net.ipv6.conf.all.forwarding=1
sysctl -qw net.ipv6.conf.virbr0.disable_ipv6=0
ip -6 addr replace "$GW6/64" dev virbr0
ip6tables -C FORWARD -i virbr0 -o "$WAN_IF" -j ACCEPT 2>/dev/null ||
  ip6tables -I FORWARD 1 -i virbr0 -o "$WAN_IF" -j ACCEPT
ip6tables -C FORWARD -i "$WAN_IF" -o virbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null ||
  ip6tables -I FORWARD 1 -i "$WAN_IF" -o virbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
ip6tables -t nat -C POSTROUTING -s "$PREFIX" ! -d fd00::/8 -o "$WAN_IF" -j MASQUERADE 2>/dev/null ||
  ip6tables -t nat -A POSTROUTING -s "$PREFIX" ! -d fd00::/8 -o "$WAN_IF" -j MASQUERADE

# Host Clash 的 policy rules 会吃掉转发流量：给 virbr0 一张独立表,直接走 WAN
GW4=${GW4:-$(ip route show default | awk "NR==1{print \$3}")}
GW6_WAN=$(ip -6 route show default | awk "/default via/{print \$3; exit}")
ip rule add iif virbr0 lookup 1234 pref 5100 2>/dev/null || true
ip route replace default via "$GW4" dev "$WAN_IF" table 1234
ip -6 rule add iif virbr0 lookup 1235 pref 5100 2>/dev/null || true
ip -6 route replace default via "$GW6_WAN" dev "$WAN_IF" table 1235

echo "host v6 relay: $PREFIX -> $WAN_IF"
