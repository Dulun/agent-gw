#!/bin/bash
# gateway-kvm: one-time/idempotent provisioning. Run from the repo root:
#   ./kvm/setup-gateway.sh [v4|v6]
# Builds the isolated cage-lan bridge, the gateway VM, pushes mihomo + gw-mode
# and leaves the VM in the requested mode (default: current, initially v6).
set -euo pipefail
cd "$(dirname "$0")"
REPO=$(cd .. && pwd)
MODE=${1:-v6}
VM=gateway-kvm
IMG=/var/lib/libvirt/images
GW=gw@192.168.122.50
NODES=${NODES_FILE:-$REPO/nodes.yaml}
CORE_SRC=${CORE_SRC:-/var/lib/clash-verge-service/cores/verge-mihomo}

# 1. isolated L2 (forward=none, no host address: cage sees only the gateway VM)
if ! sudo virsh net-info cage-lan >/dev/null 2>&1; then
  sudo virsh net-define net-cage-lan.xml
  sudo virsh net-start cage-lan
  sudo virsh net-autostart cage-lan
fi

# 2. IPv6 for the gateway comes from the libvirt default network (ULA on virbr0,
#    NAT66, forwarding are all libvirt's). One-time host prep: README "default 网络的 IPv6".
if ! sudo virsh net-dumpxml default | grep -q "family='ipv6'"; then
  echo "ERROR: libvirt 网络 default 缺 IPv6（见 README「default 网络的 IPv6」）" >&2
  exit 1
fi

# 3. render mihomo config: exactly one node (dmit), global mode, no DIRECT
python3 - "$NODES" config.example.yaml > gw-config.yaml <<'PY'
import sys, yaml
src = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
nodes = [n for n in src if "dmit" in str(n.get("name", "")).lower()]
if len(nodes) != 1:
    sys.exit(f"nodes.yaml must contain exactly one dmit node, got {[n.get('name') for n in nodes]}")
d = yaml.safe_load(open(sys.argv[2], encoding="utf-8"))
d["proxies"] = nodes
d["proxy-groups"][0]["proxies"] = [nodes[0]["name"]]
d["proxy-groups"][1]["proxies"] = ["EXIT"]
yaml.safe_dump(d, sys.stdout, allow_unicode=True, sort_keys=False)
PY

# 4. VM (overlay on the noble cloud image; NIC1 = WAN, NIC2 = cage-lan)
if ! sudo virsh dominfo "$VM" >/dev/null 2>&1; then
  sudo qemu-img create -f qcow2 -b "$IMG/noble-base.qcow2" -F qcow2 "$IMG/$VM.qcow2" 12G
  sudo cloud-localds -N network-config.yaml "$IMG/gateway-seed.iso" user-data.yaml meta-data.yaml
  sudo virt-install --name "$VM" --memory 2048 --vcpus 2 --os-variant ubuntu24.04 --import \
    --disk "path=$IMG/$VM.qcow2,format=qcow2" \
    --disk "path=$IMG/gateway-seed.iso,device=cdrom" \
    --network network=default,mac=52:54:00:aa:22:01 \
    --network network=cage-lan,mac=52:54:00:aa:22:02 \
    --graphics none --noautoconsole
fi
sudo virsh domstate "$VM" | grep -q running || sudo virsh start "$VM"

for _ in $(seq 1 60); do
  ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new "$GW" true 2>/dev/null && break
  sleep 5
done

# 5. push the core once (host copy is the version that already works here)
ssh "$GW" 'sudo mkdir -p /etc/mihomo /etc/gw'
sudo cat "$CORE_SRC" | ssh "$GW" 'sudo tee /usr/local/bin/mihomo.new >/dev/null && sudo chmod 755 /usr/local/bin/mihomo.new && sudo mv /usr/local/bin/mihomo.new /usr/local/bin/mihomo'
scp -q gw-config.yaml "$GW:/tmp/config.yaml"
scp -q gw-mode.sh "$GW:/tmp/gw-mode.sh"
ssh "$GW" 'sudo install -m 644 /tmp/config.yaml /etc/mihomo/config.yaml
sudo install -m 755 /tmp/gw-mode.sh /usr/local/bin/gw-mode
sudo tee /etc/systemd/system/mihomo.service >/dev/null <<EOF
[Unit]
Description=mihomo (gateway-kvm)
After=network-online.target
[Service]
ExecStart=/usr/local/bin/mihomo -d /etc/mihomo
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload; sudo systemctl enable --now mihomo'

ssh "$GW" 'sudo tee /usr/local/bin/gw-mode-boot >/dev/null <<"EOF"
#!/bin/bash
# 开机恢复上次的地址家族模式（nft/eth1 v6 都是易失的）
exec /usr/local/bin/gw-mode "$(cat /etc/gw-mode 2>/dev/null || echo v6)"
EOF
sudo chmod 755 /usr/local/bin/gw-mode-boot
sudo tee /etc/systemd/system/gw-mode.service >/dev/null <<"EOF"
[Unit]
Description=gateway-kvm cage-lan mode (fail-closed nft + v6 exposure)
After=network-online.target mihomo.service
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/gw-mode-boot
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload && sudo systemctl enable gw-mode.service'
ssh "$GW" "sudo /usr/local/bin/gw-mode $MODE"
echo "gateway-kvm ready (mode=$MODE)"
