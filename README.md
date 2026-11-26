# agent-gw

cage 的所有流量都只能从一个 KVM 里出去：`gateway-kvm`。宿主（107）自己的 Clash、TUN、
节点切换、甚至断网，都不会给 cage 开出一条直连路径；代理不在就等于断网。

```mermaid
flowchart LR
  subgraph host107["107 宿主"]
    H[宿主 Clash / TUN<br/>与 cage 无关]
  end
  subgraph virbr["virbr0 (default)"]
    G
  end
  subgraph lan["cage-lan (forward=none)"]
    G --- C[cage<br/>10.99.0.2]
  end
  G[gateway-kvm<br/>10.99.0.1] -->|"v6 直连 + NAT66"| N[(DMIT hy2)]
  G -. "不允许" .-> H
```

| 路径 | 角色 |
|---|---|
| `kvm/setup-gateway.sh` | 唯一入口：隔离网 → gateway-kvm → 内核/配置 → 模式。幂等 |
| `kvm/gw-mode.sh` | 在 gateway 内切换 `v4`/`v6`，重写 nft（REDIRECT + 默认 drop） |
| `kvm/config.example.yaml` | mihomo 模板（无 TUN，只有 `redir-port`），由 setup 渲染成 `gw-config.yaml` |
| `kvm/verify.sh` | 从宿主对 cage 做泄漏自检（出口、DNS、STUN/QUIC、私网、断网） |
| `kvm/user-data.yaml` / `network-config.yaml` | gateway-kvm 的 cloud-init |
| `nodes.yaml` | 私有节点（gitignored），渲染时只取 `dmit` |
| `legacy/host-gateway/` | 旧的宿主容器方案，已退役（两个 mihomo TUN 争 `table 2022`，见 PITFALLS） |

## 为什么是 KVM 而不是宿主容器

mihomo 启动 TUN 时无条件往 **route table 2022** 写一条 `default`，一张表只能有一条：
宿主 Clash 和宿主容器里的 mihomo 只能活一个。把网关放进独立 VM 后，它有自己的 netns，
宿主怎么折腾都碰不到 cage 的转发路径。VM 里也不再需要 TUN：cage 的 TCP 直接
REDIRECT 进 `redir-port`，DNS 进 `:1053`。

## 不变式（fail-closed）

- cage 只有一块网卡，挂在 `cage-lan`（libvirt `forward=none`，宿主没有地址）；它唯一的
  下一跳是 gateway。宿主 192.168.122/192.168.0 这些 LAN 都不可达。
- gateway 的 nft `forward`/`input` 默认 **drop**：cage 的包不转发，只允许命中 REDIRECT
  （TCP→7892、53→1053）与已建立连接。mihomo 不在 = 端口关闭 = 断网，不会回落直连。
- UDP 只放行 53（被劫持给 mihomo）；STUN/TURN、QUIC、mDNS、NTP 全部丢弃 → 无 WebRTC 泄漏。
- 私网目的地在 nft 里直接 drop，`GLOBAL` 全局模式也绕不过去。
- v4/v6 两种模式只改变"cage 看到什么地址"：v6 给 cage `fdfd:99::/64` 与 AAAA；
  v4 只给 v4。节点是 v6 地址，所以 mihomo 自身永远按 v6 拨号，模式不影响出口。
- 宿主对 gateway 的 IPv6 全部来自 libvirt 的 `default` 网络：`<ip family='ipv6'>` 给 `virbr0`
  挂 ULA，`<nat ipv6='yes'/>` 让 libvirt 自己下发 NAT66 并打开 `net.ipv6.conf.all.forwarding`。
  宿主上不再有 v6 relay 脚本/单元；`ip rule` 里的 1234/1235 策略表也已移除（宿主 Clash 的
  fwmark 规则只匹配它自己打标的报文，VM 的转发流量落 `main`）。

## default 网络的 IPv6（一次性，需重启网络）

gateway 的 v6 上游由 libvirt 提供，`default` 网络必须是这个形状（`virsh net-edit default`）：

```xml
<forward mode='nat'>
  <nat ipv6='yes'>
    <port start='1024' end='65535'/>
  </nat>
</forward>
...
<ip family='ipv6' address='fd00:3c6a:484c:c7ee:122::1' prefix='64'/>
```

`<nat ipv6='yes'/>` 需要 libvirt ≥ 6.5（默认不开，历史上 v6 只做纯路由）。改完要重建网络：
先关掉 gateway VM，再 `virsh net-destroy default && virsh net-start default`，然后开机。之后
libvirt 会自己维护 `virbr0` 的 ULA、NAT66 和 IPv6 转发，开机无竞态。

验证：`ip -6 addr show virbr0`、`nft list table ip6 nat | grep masquerade`、
`sysctl net.ipv6.conf.all.forwarding`。

## 用法

```bash
./kvm/setup-gateway.sh v6      # 首次/升级；指定默认模式
ssh gateway-kvm 'sudo gw-mode v4|v6'   # 之后随时切换
./kvm/verify.sh                # 泄漏自检
./kvm/verify.sh --kill         # 额外验证：停掉核心后 cage 必须断网
```

运维入口：`ssh gateway-kvm`（192.168.122.50），`ssh vmt` / `sshcage`（经 gateway 跳板进
`root@10.99.0.2`，`~/.ssh/config` 已配好）。

## 要求

- 107：KVM/libvirt、`noble-base.qcow2`、`virt-install`/`cloud-localds`、nftables、ip6tables
- 节点只需一个 v6 可达的 hysteria2（当前 `dmit`）
- 宿主 v6 出口的 ULA + NAT66 由 ISP 路由器提供（当前网络是 ULA + NAT66；纯 v4 出口无法
  拨 v6 节点）

## 验证过的事实

- cage 出口 = 节点出口（v4 `179.255.127.122`，v6 `2605:52c0:…`）
- 关掉宿主 Clash → cage 出口不变；停掉 gateway 的 mihomo → cage 立刻 `connection refused`
- STUN/QUIC（v4、v6）无应答；DNS 返回 fake-ip；192.168.122.1/192.168.0.x 不可达
- gateway VM 与 cage VM 各自重启后自动恢复（`gw-mode.service`、netplan、autostart）
