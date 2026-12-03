# 校园网反共享检测 — 进度跟踪

## 目标
路由器（JDCloud AX1800 Pro / QWRT）被校园网检测到"共享上网"并踢下线。
诊断原因并实施全面反检测方案，使路由器对校园网表现为单台普通电脑。

## 完成标准
- [x] TTL 统一为 64（所有出站流量）
- [x] DHCP 主机名改为通用名（OpenWrt）
- [x] dnsmasq 不再监听 WAN IP
- [x] dnsmasq authoritative 模式关闭
- [x] Fullcone NAT 关闭
- [x] WAN 侧服务全部清理（UPnP/WS-Discovery/KMS/FTP/SMB/uhttpd）
- [x] ICMP 信息泄露阻断（timestamp/address-mask）
- [x] WAN 侧组播阻断
- [x] bridge-nf-call-iptables 启用
- [x] conntrack 超时缩短（减少流痕迹留存）
- [x] TTL 规则三重持久化（procd + rc.local + hotplug）
- [x] KMS WAN 放行规则删除
- [ ] 重启验证（需用户手动重启路由器确认规则自动恢复）
- [ ] 长时间观察（24h+ 不被踢下线即确认成功）

## 诊断发现

### 根因分析（按可能性排序）

| # | 检测向量 | 修复前状态 | 风险等级 |
|---|---------|-----------|---------|
| 1 | **TTL 不一致** | ttlfix 表为空（重启后丢失），ttlfix2 的 `iifname "br-lan"` 限制导致部分流量漏过 | 🔴 致命 |
| 2 | **DHCP 主机名暴露** | udhcpc 发送 `hostname:QWRT`，校园网 DHCP 服务器直接看到路由器标识 | 🔴 致命 |
| 3 | **dnsmasq 监听 WAN IP** | 10.11.5.64:53 对外开放，校园网可探测到路由器 DNS 服务 | 🟠 高 |
| 4 | **Fullcone NAT** | 开启状态，端口映射模式与 Linux 主机不同，可被指纹识别 | 🟠 高 |
| 5 | **WAN 侧服务暴露** | UPnP(5000)/WS-Discovery(5355,3702)/KMS(1688)/FTP(21)/SMB(445,139)/uhttpd(80,443) 全部监听 0.0.0.0 | 🟠 高 |
| 6 | **dnsmasq authoritative** | 开启状态，响应特征与普通 PC 不同 | 🟡 中 |
| 7 | **ICMP 信息泄露** | timestamp/address-mask 请求未阻断 | 🟡 中 |
| 8 | **WAN 侧组播** | SSDP/mDNS 组播包从 WAN 口发出 | 🟡 中 |
| 9 | **conntrack 超时过长** | UDP 默认超时留痕久，多设备流模式可被统计 | 🟢 低 |
| 10 | **MAC OUI 指纹** | 00:e0:61 = JDCloud 厂商 OUI，校园网可能有数据库 | 🟢 低（改 MAC 风险大，暂不动） |

### 网络拓扑
```
校园网墙 → eth3 (WAN, 10.11.5.64/19, gw 10.11.0.1)
                ↓ NAT/masquerade
         br-lan (LAN, 192.168.1.1/24)
           ├── eth0/eth1/eth2 (有线 LAN)
           ├── ath0/ath1 (WiFi)
           ├── PC: 192.168.1.x (device-1)
           ├── iPad: 192.168.1.x
           └── iPhone: 192.168.1.x
```

## 已实施的修复

### 1. TTL 统一 (nftables inet ttlfix)
```
oifname "eth3" ip ttl set 64 counter    ← packets 427+ 持续计数
oifname "eth3" ip6 hoplimit set 64 counter
```
- 修复了 ttlfix UCI 配置：`interface` 从单值 `option` 改为 `list` 语法
- 删除了旧的 `inet ttlx` 表（ttlfix2，有 iifname 限制 bug）
- 三重持久化：procd init + rc.local 直接 nft 命令 + hotplug iface 事件

### 2. DHCP 主机名
- `system.@system[0].hostname` → OpenWrt
- `network.wan.hostname` → OpenWrt
- `network.wan.sendhostname` → 1
- udhcpc 现在发送 `hostname:OpenWrt`（已验证）

### 3. dnsmasq 加固
- `authoritative` → 0
- `bindinterfaces` → 1，`interface` → br-lan, lo
- WAN IP 10.11.5.64:53 已不再监听
- iptables 额外阻断 WAN 侧 53 端口访问

### 4. NAT 模式
- `fullcone` → 0（改为标准 symmetric NAT）

### 5. WAN 侧服务清理
| 服务 | 状态 |
|------|------|
| miniupnpd (UPnP) | ✅ 已停止+禁用 |
| wsdd2 (WS-Discovery) | ✅ 已停止+禁用 |
| vlmcsd (KMS) | ✅ 已停止+禁用 |
| vsftpd (FTP) | ✅ 已停止+禁用 |
| smbd (SMB) | ✅ 已停止+禁用 |
| uhttpd (Web管理) | ✅ 改为仅监听 192.168.1.1 |
| dropbear (SSH) | ✅ 已改为仅监听 192.168.1.1 |
| dnsmasq (DNS) | ✅ 仅监听 127.0.0.1 + 192.168.1.1 |

### 6. 防火墙加固
- KMS (1688) WAN ACCEPT 规则已从 UCI 和 iptables 删除
- ICMP timestamp-request / address-mask-request → DROP
- WAN 侧组播 224.0.0.0/4 → DROP
- 所有规则写入 `/etc/firewall.user` 持久化

### 7. 内核参数
- `bridge-nf-call-iptables` = 1
- `bridge-nf-call-ip6tables` = 1
- `nf_conntrack_udp_timeout` = 30
- `nf_conntrack_udp_timeout_stream` = 60
- `nf_conntrack_tcp_timeout_time_wait` = 30
- `nf_conntrack_tcp_timeout_close_wait` = 30

## 当前监听端口（修复后）
```
192.168.1.1:80    uhttpd (LAN only)
192.168.1.1:443   uhttpd (LAN only)
192.168.1.1:22    dropbear (LAN only)
192.168.1.1:53    dnsmasq (LAN only)
127.0.0.1:53      dnsmasq (loopback)
192.168.1.1:7681  ttyd (LAN only)
```
WAN 侧（10.11.5.64）无任何监听端口 ✅

## 待用户操作
1. **重启路由器**验证规则自动恢复
2. **观察 24h+** 确认不再被踢下线
3. **改密码**：root 密码 ***REDACTED*** 已暴露在对话中
4. 如仍被检测，考虑改 WAN MAC（当前 xx:xx:xx:xx:xx:xx 是 JDCloud OUI）
