#!/bin/bash
# 从宿主对 cage 做泄漏自检。全部 PASS 才算没漏。
#   ./kvm/verify.sh          # 常规检查
#   ./kvm/verify.sh --kill   # 额外：停掉核心，cage 必须断网（不泄漏）
set -uo pipefail
GW=${GW:-gw@192.168.122.50}
CAGE=${CAGE:-root@10.99.0.2}
SSH="ssh -o BatchMode=yes -T -o RemoteCommand=none -J $GW $CAGE"
fail=0
ok() { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
run() { $SSH "$1" 2>/dev/null; }

ip4=$(run 'curl -4 -sS -m 8 https://api.ipify.org')
[ -n "$ip4" ] && ok "v4 egress via node: $ip4" || bad "v4 egress"

ip6=$(run 'curl -6 -sS -m 8 https://[2606:4700:4700::1111]/cdn-cgi/trace | grep "^ip=" | cut -d= -f2')
[ -n "$ip6" ] && ok "v6 egress via node: $ip6" || bad "v6 egress"

dns=$(run 'getent ahostsv4 example.com | head -1 | cut -d" " -f1')
case "$dns" in 198.18.*) ok "DNS is fake-ip: $dns" ;; *) bad "DNS not fake-ip: ${dns:-none}" ;; esac

udp=$(run 'python3 - <<"PY"
import socket
def probe(fam, dst, port):
    s = socket.socket(fam, socket.SOCK_DGRAM); s.settimeout(3)
    try:
        s.sendto(bytes.fromhex("000100002112a442") + b"abcd" * 3 if port == 19302 else b"x" * 80, (dst, port))
        s.recvfrom(512); return "reply"
    except Exception:
        return "dropped"
    finally:
        s.close()
print(probe(socket.AF_INET, "74.125.250.129", 19302), probe(socket.AF_INET, "1.1.1.1", 443), probe(socket.AF_INET6, "2606:4700:4700::1111", 443))
PY')
[ "$udp" = "dropped dropped dropped" ] && ok "STUN/QUIC (v4+v6) dropped" || bad "UDP leak: ${udp:-probe failed}"

lan=$(run 'timeout 4 bash -c "echo > /dev/tcp/192.168.122.1/22" 2>&1 && echo open || echo blocked')
[ "$lan" = "blocked" ] && ok "host LAN unreachable" || bad "host LAN reachable"

if [ "${1:-}" = "--kill" ]; then
  ssh -o BatchMode=yes "$GW" 'sudo systemctl stop mihomo'
  down=$(run 'timeout 6 curl -4 -sS -m 4 -o /dev/null https://api.ipify.org 2>&1; echo rc=$?')
  ssh -o BatchMode=yes "$GW" 'sudo systemctl start mihomo'
  case "$down" in *rc=0*) bad "core down but cage still online" ;; *) ok "core down => cage offline" ;; esac
  sleep 3
  run 'curl -4 -sS -m 6 https://api.ipify.org >/dev/null' && ok "core back => cage online" || bad "core did not recover"
fi

[ "$fail" = 0 ] && echo "== no leak" || { echo "== LEAK"; exit 1; }
