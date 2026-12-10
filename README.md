# 无公网 IPv4 时用 OpenWrt NATMap 打洞给 Windows qBittorrent 做种

> 所有 IP、端口、账号密码均已替换为 `<占位符>`，对照自己环境填写即可。
> 前提：运营商 CGNAT（无公网 IPv4），且 NAT 类型为**全锥形（NAT1）**。对称型 NAT 打洞基本无解。

## 1. 拓扑与前提

```text
                    CGNAT(运营商无公网IPv4, NAT1全锥形)
                              │
外网 peer ──→ 主路由(网关, 非OpenWrt) ──→ OpenWrt盒子(NATMap打洞+转发) ──→ Windows PC(qBittorrent)
                                              └─ NATMap 实例在 OpenWrt 上打洞并转发到 PC
```

- 宽带是 CGNAT：路由器 WAN 口 IP 落在 `100.64.0.0/10` 段，无公网 IPv4
- **关键前提：NAT 类型必须是全锥形（NAT1）**
- OpenWrt 是旁挂在局域网里的设备（不是主网关），这点后面很关键
- Windows PC 局域网 IP 固定（DHCP 保留或静态），qB WebUI 开启且允许路由器从局域网访问

## 2. OpenWrt 侧：新增一个 NATMap 实例

官方版 `luci-app-natmap` 每个实例对应一条打洞映射。新建一条 qB 专用实例，参数按下表填写；STUN 服务器与 HTTP 保活地址选一个在你的网络下能直连、延迟低的公共服务（如 `turn.cloudflare.com`、`stun.qq.com`、`qq.com` 之类）：

| 字段 | qB 实例填法 |
|---|---|
| Enable | 开 |
| Protocol | TCP |
| Restrict to address family | IPv4 only |
| Interface | OpenWrt 绑在哪个网卡上取决于拓扑：它在主路由后面时绑 `lan`，它本身是网关时绑 `wan` |
| Bind port | 一个当前空闲、且不与路由器上其他服务冲突的端口 `<QB_BIND_PORT>` |
| Keep-alive interval | `60` |
| STUN / HTTP server | `<STUN_SERVER>` / `<HTTP_KEEPALIVE_HOST>` |
| Forward mode | 勾选 |
| Forward target | `<PC_LAN_IP>` |
| Forward target port | `0`（关键：0 = 转发到打洞得到的动态公网端口） |
| Notify script | `/root/natmap/natmap_qb.sh` |

官方版插件的 Forward mode 是 NATMap 自带的用户态代理（`-t/-p`），不是改防火墙规则。

## 3. 核心：通知脚本（映射变化时自动同步 qB）

NATMap 每次拿到/变更映射都会调用该脚本，参数：`$1`=公网 IP、`$2`=公网端口、`$3`=IP4P、`$4`=bind 端口。脚本要做的事：调 qB WebAPI 改监听端口、改通告 IP、固定监听形态。仓库内 `scripts/natmap_qb.sh` 是同一份脚本的模板文件，`config/natmap.example` 是对应的 NATMap 配置模板，部署时复制过去替换占位符即可（字段含义见第 2 节的表格）。

```sh
#!/bin/sh
QB_HOST=<PC_LAN_IP>
QB_PORT=<WEBUI_PORT>
QB_USER=<USERNAME>
QB_PASS='<PASSWORD>'

PUBLIC_IP=$1
PUBLIC_PORT=$2
COOKIE=$(mktemp)

curl -s -m 10 -c "$COOKIE" -H "Referer: http://$QB_HOST:$QB_PORT" \
  --data-urlencode "username=$QB_USER" --data-urlencode "password=$QB_PASS" \
  "http://$QB_HOST:$QB_PORT/api/v2/auth/login" >/dev/null

curl -s -m 10 -b "$COOKIE" -H "Referer: http://$QB_HOST:$QB_PORT" \
  --data "json={\"listen_port\":$PUBLIC_PORT,\"announce_ip\":\"$PUBLIC_IP\",\"current_network_interface\":\"<NIC_ID>\",\"current_interface_address\":\"\",\"enable_multi_connections_from_same_ip\":true}" \
  "http://$QB_HOST:$QB_PORT/api/v2/app/setPreferences" >/dev/null

rm -f "$COOKIE"
logger -t natmap-qb "qB listen_port=$PUBLIC_PORT announce_ip=$PUBLIC_IP"
```

要点：

- `chmod 700` 权限，因为密码是明文（仅 root 可读），分享时务必脱敏
- `<NIC_ID>` 通过 qB API `GET /api/v2/app/networkInterfaceList` 查 Windows 物理网卡的 `value`
- `enable_multi_connections_from_same_ip=true`：代理模式下所有入站 peer 的源 IP 都是路由器，不开这个只进得来一个入站

## 4. qBittorrent（Windows）侧

- WebUI 开启，先在 OpenWrt 的 SSH 里验证能调通：`curl -d "username=..&password=.." http://<PC_LAN_IP>:<WEBUI_PORT>/api/v2/auth/login` 返回 `Ok.`
- **关掉 UPnP/NAT-PMP**（端口由路由器脚本统一管理）
- 传输协议只用 **TCP**（µTP 走 UDP，另一条映射的公网端口不同，没法共用通告端口）
- DHT/PeX 按各 PT 站规则（私有种子服从站方规定）；初始监听端口随便填，脚本会改写

## 5. 通告行为调优（踩坑最多的部分）

libtorrent 对私有种子通告时带 `ipv4=`/`ipv6=` 参数（BEP7），规则是：只报**绑定了具体地址**的监听 socket（通配地址的被跳过），且只报非本地地址。实测四种绑法的结果：

| 绑定方式 | 监听 | 通告结果 |
|---|---|---|
| 绑单个局域网 IPv4 | 只有 IPv4 | 报私网 `ipv4=192.168.x.x` ❌，IPv6 监听丢失 ❌ |
| 全部通配（接口和地址都空） | 双栈 ✅ | 只报 `ip=<公网IPv4>`，无参数 ✅ |
| **只绑物理网卡（地址留空）** | 双栈 ✅ | 只报 `ip=<公网IPv4>`，无参数 ✅（采用） |
| 绑单个公网 IPv6 | 只有该 IPv6 | 报了 `ipv6=` ✅，但丢 IPv4 监听、连 IPv4 tracker 都不可能 ❌ |

结论：qB 的绑定只能三选一（单个地址 / 整地址族 / 整网卡），配不出“通配 IPv4 + 具体 IPv6”的组合，因此“公网 IPv6 走 `ipv6=` 参数通告”与“保留 IPv4 监听”不可兼得。最终方案用绑物理网卡实现：

- tracker 通告只有 `ip=<打洞公网IPv4>`、`port=<公网端口>`，无私网 IPv4、无内网 IPv6 参数
- 双栈监听保留：带 AAAA 记录的 tracker（不少 PT 站点域名有 AAAA）会经 IPv6 再收到一路通告，公网 IPv6 会话由连接源地址形成；纯 IPv4 的 tracker 只有公网 IPv4 一路
- 纯 IPv6 的 peer 可经 DHT/PeX 连入

**验证方法**：给任意种子临时加一个本地 HTTP tracker → 用 reannounce 接口指定 `urls` 强制对该 tracker 通告 → 在本地服务器记录查询参数（看 `ip/ipv4/ipv6/port`）→ 抓完移除该 tracker 并确认已删干净。配置改完对所有 tracker 强制重新通告一次。

## 6. 保留对端 IP：DNAT 为什么在这种拓扑下行不通

代理转发模式的代价是 qB 里所有入站 peer 的 IP 都显示为 OpenWrt 的地址。想用绑定模式 + 内核 DNAT 保源 IP，实测在此拓扑下连不上：

- DNAT 转发到 PC 后，PC 的 SYN-ACK 回程走默认网关（主路由），绕过 OpenWrt
- 主路由的 NAT 映射表里没有这条回程，源端口会被改写，对端收到对不上的响应，建连失败

DNAT 保源只适用于 NATMap 设备就是目标机默认网关的拓扑。可行替代：① 把打洞搬到主网关上做（需主路由固件支持，如梅林 + entware）；② 把 PC 网关改指 OpenWrt（PC 全部流量经 OpenWrt，需实测其代理策略影响）；③ qB 直接跑在 OpenWrt 上。不选则保持代理模式，这是已验证可用的状态。

## 7. 验证清单

- [ ] LuCI 里 qB 实例显示 External IP/Port；qB 偏好设置里 `listen_port` 与之相同、`announce_ip` 与之相同
- [ ] 三个入口 TCP 都能建连等握手（curl 连上后超时 = 在监听；立即拒绝或建连超时 = 没监听）：局域网 IPv4、公网 IPv6、打洞公网 IPv4
- [ ] 抓包确认通告只有 `ip=<公网IPv4>`，无 `ipv4=`/`ipv6=` 私网参数
- [ ] PT 站种子页能看到自己的公网 peer（双栈站点两条，旧的私网/内网记录等超时自然消失）
- [ ] 重启 NATMap 服务后，先等待映射重新建立（可能需要一两分钟）并确认通知脚本已执行，再做上面几项验证

## 8. 常见坑

- **重启 NATMap 后映射迟迟不建立**：旧 socket 的 FIN-WAIT/TIME_WAIT 没散，STUN 反复报“Cannot assign requested address”，它在自动重试，等 1–3 分钟即可，不要连续重启
- **网卡标识会变**：重装网卡驱动/更换网卡后 `<NIC_ID>` 要重新查接口列表
- **PC 局域网 IP 必须固定**，否则转发目标失效
- **CGNAT 的 IP/端口会变**：脚本自动同步 qB 的监听端口和通告 IP，无需值守
- **改配置前备份** `/etc/config/natmap` 和 `/etc/config/firewall`
- 映射变化时脚本会重写 qB 设置，所以不要在 qB GUI 里手动改监听端口/绑定地址，会被覆盖

## 一句话总结

NAT1 打洞的本质是“在运营商 NAT 上占一个公网 IP:端口映射并保活”；OpenWrt 负责打洞和转发，通知脚本负责把动态公网端口/IP 同步进 qB 的 `listen_port` 与 `announce_ip`，绑定/通告形态则靠“绑物理网卡 + 通配地址跳过 BEP7 参数”来同时满足双栈监听与仅通告公网 IP；对端 IP 保留与否取决于打洞设备是否在 PC 的默认回程路径上。
