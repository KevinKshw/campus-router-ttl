# campus-router-ttl

校园网路由器反共享检测工具集 —— 让路由器对校园网表现为单台普通设备。

## 背景

许多高校校园网通过以下手段检测"共享上网"（路由器/NAT 设备）并强制下线：

| 检测向量 | 原理 |
|---------|------|
| **TTL 不一致** | 不同 OS 默认 TTL 不同（Windows=128, Linux=64, macOS=64），NAT 后多设备 TTL 混杂 |
| **DHCP 主机名** | 路由器向校园网 DHCP 发送的主机名暴露设备类型（如 `QWRT`、`OpenWrt`） |
| **DNS 服务探测** | 路由器 dnsmasq 监听 WAN IP，校园网可主动探测 |
| **Fullcone NAT** | 端口映射模式与普通 Linux 主机不同，可被指纹识别 |
| **WAN 侧服务** | UPnP/WS-Discovery/SMB/KMS 等服务监听 0.0.0.0，扫端口即暴露 |
| **MAC OUI** | 路由器厂商 MAC 前缀（如京东云 `00:e0:61`）在指纹库中 |

## 项目文件

```
├── deploy_ttl.py          # Python 一键部署脚本（SSH 到路由器执行）
├── router-ttl.sh          # 路由器端 Shell 脚本（TTL + DNS 重定向）
├── luci-app-ttlfix_*.ipk  # LuCI TTL 管理插件（opkg 安装）
├── PROGRESS.md            # 实施进度与诊断记录
└── README.md              # 本文件
```

## 快速使用

### 方法一：deploy_ttl.py（推荐）

```bash
# 检查当前状态
python deploy_ttl.py check

# 应用 TTL=64 + DNS 重定向
python deploy_ttl.py apply

# 验证规则是否生效
python deploy_ttl.py verify
```

默认连接 `root@192.168.1.1`，可通过参数覆盖：

```bash
python deploy_ttl.py apply --host 192.168.1.1 --user root --ttl 64 --port 22
```

依赖：`paramiko`（`pip install paramiko`）

### 方法二：手动上传 router-ttl.sh

```bash
# 上传到路由器
scp router-ttl.sh root@192.168.1.1:/tmp/

# SSH 执行
ssh root@192.168.1.1
TTL_VAL=64 sh /tmp/router-ttl.sh apply
```

### 方法三：LuCI 插件

```bash
# 上传 ipk 到路由器
scp luci-app-ttlfix_1.0.0-r1_all.ipk root@192.168.1.1:/tmp/

# 安装
ssh root@192.168.1.1
opkg install /tmp/luci-app-ttlfix_1.0.0-r1_all.ipk

# 配置
uci set ttlfix.main.enabled='1'
uci set ttlfix.main.ttl='64'
uci add_list ttlfix.main.interface='wan'
uci commit ttlfix
/etc/init.d/ttlfix restart
```

安装后在 LuCI 界面 **网络 → TTL fix** 管理。

## 完整反检测方案

仅靠 TTL 改写不够，以下是经过实战验证的完整方案：

### 1. TTL 统一（核心）

```sh
# nftables 方式（推荐，不依赖 iptables TTL 模块）
nft add table inet ttlfix
nft add chain inet ttlfix postrouting '{ type filter hook postrouting priority 300; policy accept; }'
nft add rule inet ttlfix postrouting oifname "eth3" ip ttl set 64 counter
nft add rule inet ttlfix postrouting oifname "eth3" ip6 hoplimit set 64 counter
```

> ⚠️ 将 `eth3` 替换为你的实际 WAN 设备名（`ip route show default` 查看）

### 2. DHCP 主机名伪装

```sh
uci set system.@system[0].hostname='OpenWrt'
uci set network.wan.hostname='OpenWrt'
uci set network.wan.sendhostname='1'
uci commit system network
# 重启 WAN 接口使 udhcpc 使用新主机名
ifdown wan; sleep 2; ifup wan
```

### 3. dnsmasq 加固

```sh
# 关闭 authoritative 模式
uci set dhcp.@dnsmasq[0].authoritative='0'
# 仅监听 LAN
uci set dhcp.@dnsmasq[0].bindinterfaces='1'
uci add_list dhcp.@dnsmasq[0].interface='br-lan'
uci add_list dhcp.@dnsmasq[0].interface='lo'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

### 4. 关闭 Fullcone NAT

```sh
uci set firewall.@defaults[0].fullcone='0'
uci commit firewall
/etc/init.d/firewall restart
```

### 5. 清理 WAN 侧服务

```sh
# 停止并禁用危险服务
for svc in miniupnpd wsdd2 vlmcsd vsftpd samba4; do
    /etc/init.d/$svc stop 2>/dev/null
    /etc/init.d/$svc disable 2>/dev/null
done

# uhttpd 改为仅监听 LAN
uci set uhttpd.main.listen_http='192.168.1.1:80'
uci set uhttpd.main.listen_https='192.168.1.1:443'
uci commit uhttpd
/etc/init.d/uhttpd restart

# dropbear 改为仅监听 LAN
uci set dropbear.@dropbear[0].Interface='lan'
uci commit dropbear
/etc/init.d/dropbear restart
```

### 6. 防火墙加固

```sh
# 阻断 WAN 侧 DNS 访问
iptables -A input_wan_rule -p tcp --dport 53 -j DROP
iptables -A input_wan_rule -p udp --dport 53 -j DROP

# 阻断 ICMP 信息泄露
iptables -A input_wan_rule -p icmp --icmp-type timestamp-request -j DROP
iptables -A input_wan_rule -p icmp --icmp-type address-mask-request -j DROP

# 阻断 WAN 侧组播
nft add rule inet fw4 forward oifname "eth3" ip daddr 224.0.0.0/4 drop
nft add rule inet fw4 postrouting oifname "eth3" ip daddr 224.0.0.0/4 drop

# 删除 KMS WAN 放行规则（如有）
iptables -D zone_wan_input -p tcp --dport 1688 -j ACCEPT 2>/dev/null
```

### 7. 内核参数调优

```sh
sysctl -w net.bridge.bridge-nf-call-iptables=1
sysctl -w net.bridge.bridge-nf-call-ip6tables=1
sysctl -w net.netfilter.nf_conntrack_udp_timeout=30
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_time_wait=30
```

### 8. 持久化

将上述规则写入以下位置确保重启后自动恢复：

- `/etc/rc.local` — TTL nft 规则 + DNS 重定向
- `/etc/hotplug.d/iface/90-ttlfix` — WAN 接口 up 事件触发
- `/etc/firewall.user` — 防火墙自定义规则
- UCI 配置 — fullcone/hostname/dnsmasq 等

## 适用设备

- **已验证**：JDCloud AX1800 Pro (ipq60xx) / QWRT (ImmortalWrt 21.02 / OpenWrt 25.12)
- **应兼容**：任何 OpenWrt/ImmortalWrt/QWRT 设备（需有 nftables 支持）

## 注意事项

- 修改路由器密码！默认密码 + SSH 开启 = 校园网同二层用户可爆破
- WAN MAC 地址是最后的底牌（厂商 OUI 可能被指纹库收录），非必要不改
- 不同校园网检测策略不同，本方案基于实测经验，不保证对所有校园网有效

## License

MIT
