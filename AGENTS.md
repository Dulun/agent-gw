# AGENTS.md

Rules for coding agents in this repo. Human docs: `README.md`. Traps: `PITFALLS.md`.

## What this is

One host (107) runs two VMs:

- `gateway-kvm` — mihomo (`redir-port`, no TUN), nft REDIRECT + default-drop, on
  `virbr0` (WAN) and `cage-lan` (10.99.0.1).
- `cage` (`agent-vm-xlarge`) — one NIC, `cage-lan` only, 10.99.0.2, default via 10.99.0.1.

`legacy/host-gateway/` is retired: the same host cannot run two mihomo TUNs (table 2022).

## Invariants

- **Fail closed.** `forward`/`input` are `policy drop`. cage's packets only leave through the
  REDIRECT into mihomo; if mihomo is down the ports are closed and cage is offline. Never add a
  forward rule from `eth1` to `eth0`, never add a `masquerade` for `cage-lan`.
- **No UDP except DNS.** UDP 53 is redirected to mihomo (`:1053`); everything else from `eth1` is
  dropped by policy (no STUN/TURN/QUIC/mDNS/NTP). Do not open UDP.
- **Private destinations are dropped in nft**, before the redirect: global mode ignores proxy
  rules, so RFC1918/link-local/loopback must never reach mihomo as a dial target.
- **`cage-lan` stays `forward='none'`** and the host has no address on `virbr-cage`; cage must
  never see 192.168.122.x, 192.168.0.x or the host.
- **One node, no DIRECT.** `setup-gateway.sh` renders exactly one `dmit` node, `mode: global`,
  `GLOBAL -> EXIT`, and aborts otherwise. The node is reached over IPv6; mihomo keeps `ipv6: true`
  regardless of mode.
- **Mode is exposure, not transport.** `gw-mode v4|v6` only changes cage's address family: `eth1`
  ULA + `dns.ipv6` + nft handling. It must stay idempotent: delete `table inet gw` before loading,
  and it must not touch `ipv6` on mihomo.
- **Host never owns cage's path.** The gateway's IPv6 comes from the libvirt `default` network
  (`<ip family='ipv6'>` + `<nat ipv6='yes'/>`): libvirt puts the ULA on `virbr0`, enables IPv6
  forwarding and generates the NAT66 masquerade. There is no host-side relay script or unit, and
  no `iif virbr0` policy tables (the host Clash fwmark rules only match marked packets; forwarded
  VM traffic falls through to `main`). Do not rely on the host's proxy for cage.
- **Never run `legacy/host-gateway/setup.sh` on 107.** It re-creates the host TUN and the
  `agentvm_lock` nft table that drops everything from `virbr0`.
- **Push changes through `kvm/setup-gateway.sh`.** Editing files in the VM by hand gets lost on
  rebuild; the script installs `mihomo`, `gw-mode`, `gw-mode.service` and the boot-time mode.
- **Ops path is the gateway.** `ssh gateway-kvm` → `ssh root@10.99.0.2` (or `ssh vmt` with
  `ProxyJump`). There is no host→cage L2 path anymore.

## Verify

`./kvm/verify.sh` (add `--kill` to prove fail-closed). Host-side: `ssh gateway-kvm sudo nft list
table inet gw`, `gw-mode` output, `systemctl status mihomo gw-mode`.
