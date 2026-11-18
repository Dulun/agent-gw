#!/bin/bash
# gw-mode v4|v6 — runs inside gateway-kvm.
# 只决定 cage 能拿到哪一族地址；两族的一切流量都仍然只能进代理，任何一族都没有直连路径。
# Fail-closed: forward/input 默认 drop，mihomo 不在就没人监听 redir/DNS 端口。
set -euo pipefail
MODE=${1:?usage: gw-mode v4|v6}
case "$MODE" in v4|v6) ;; *) echo "mode must be v4|v6" >&2; exit 2 ;; esac
LAN_IF=eth1
LAN_V6=fdfd:99::1/64

# 1. cage 侧地址家族
if [ "$MODE" = v6 ]; then
  sysctl -qw net.ipv6.conf.$LAN_IF.disable_ipv6=0
  ip -6 addr replace "$LAN_V6" dev "$LAN_IF"
else
  ip -6 addr flush dev "$LAN_IF" scope global || true
fi

# 2. mihomo：v6 模式下才接受/生成 v6
python3 - "$MODE" <<'PY'
import sys, yaml
mode = sys.argv[1]
p = "/etc/mihomo/config.yaml"
d = yaml.safe_load(open(p, encoding="utf-8")) or {}
on = mode == "v6"
# 节点只有 v6 地址：mihomo 自己永远需要 ipv6，模式只控制对 cage 的 v6 暴露
d.setdefault("dns", {})["ipv6"] = on
yaml.safe_dump(d, open(p, "w", encoding="utf-8"), allow_unicode=True, sort_keys=False)
PY

# 3. nft：唯一入口是 REDIRECT；转发一律 drop（cage 没有任何"出去"的路由）
cat > /etc/nftables-gw.nft <<EOF
table inet gw {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname "$LAN_IF" tcp dport 53 redirect to :1053
    iifname "$LAN_IF" udp dport 53 redirect to :1053
    iifname "$LAN_IF" ip daddr { 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } drop
    iifname "$LAN_IF" ip6 daddr fdfe:dcba:9876::/64 meta l4proto tcp redirect to :7892
    iifname "$LAN_IF" ip6 daddr { fc00::/7, fe80::/10 } drop
    iifname "$LAN_IF" meta l4proto tcp redirect to :7892
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
    iifname "eth0" oifname "$LAN_IF" ct state established,related accept
  }
  chain input {
    type filter hook input priority filter; policy drop;
    iifname "lo" accept
    iifname "eth0" ct state established,related accept
    iifname "eth0" tcp dport 22 accept
    iifname "eth0" ip protocol icmp accept
    iifname "eth0" icmpv6 type { echo-request, nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert, nd-router-solicit } accept
    iifname "$LAN_IF" ct state established,related accept
    iifname "$LAN_IF" tcp dport { 1053, 7892 } accept
    iifname "$LAN_IF" udp dport 1053 accept
    iifname "$LAN_IF" ip protocol icmp accept
    iifname "$LAN_IF" icmpv6 type { echo-request, nd-neighbor-solicit, nd-neighbor-advert } accept
  }
}
EOF
nft delete table inet gw 2>/dev/null || true
nft -f /etc/nftables-gw.nft

# 4. 核心按新配置重启；重启期间端口关闭 = 断网，不是直连
systemctl restart mihomo
sleep 2
echo "$MODE" > /etc/gw-mode
systemctl is-active --quiet mihomo && echo "gw-mode=$MODE core=up" || { echo "core DOWN" >&2; exit 1; }
