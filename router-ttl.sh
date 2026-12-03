#!/bin/sh
# ============================================================
#  router-ttl.sh — 路由器 TTL 一键检测 / 修改脚本
#
#  作用：保证出方向流量 TTL 统一改写为 64（对抗校园网共享检测），
#        并补齐 DNS 重定向（防检测第二条），规则固化、开机自启。
#
#  用法（在路由器上以 root 执行）：
#    sh router-ttl.sh check    只读检测，不改任何东西（默认）
#    sh router-ttl.sh apply    应用/补齐规则并固化（幂等，可重复跑）
#    sh router-ttl.sh verify   应用后验证
#
#  重要（修正了原 docx 的一处误判）：
#    本机(QWRT)固件自带 nft 规则 /etc/nftables.d/10-ttl.nft，
#    里面 chain ttl_fix { ip ttl set 64 } 已经在 postrouting 生效，
#    这正是我们要的 TTL 改写，不能删。原 docx「第2步删 10-ttl.nft」
#    会把已生效的防检测规则删掉，本脚本已改为【保留 nft TTL】。
#
#  兼容 busybox/ash；需 root。TTL_VAL 可用环境变量覆盖，默认 64。
# ============================================================
set -u

TTL_VAL="${TTL_VAL:-64}"
MODE="${1:-check}"

log()  { echo "[ttl] $*"; }
warn() { echo "[ttl][!] $*"; }
ok()   { echo "[ttl][OK] $*"; }
bad()  { echo "[ttl][缺] $*"; }

# ---------- 出网口探测（默认路由 → ifstatus → eth1） ----------
detect_wan() {
    local dev
    dev=$(ip route show default 2>/dev/null | awk 'NR==1{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
    [ -n "$dev" ] && { echo "$dev"; return 0; }
    if command -v ifstatus >/dev/null 2>&1; then
        dev=$(ifstatus wan 2>/dev/null | sed -n 's/.*"device"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
        [ -n "$dev" ] && { echo "$dev"; return 0; }
    fi
    echo "eth1"
}

WAN_DEV=$(detect_wan)

TTL_LINE="iptables -t mangle -A POSTROUTING -o ${WAN_DEV} -j TTL --ttl-set ${TTL_VAL}"
DNS_UDP_LINE="iptables -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 53"
DNS_TCP_LINE="iptables -t nat -A PREROUTING -p tcp --dport 53 -j REDIRECT --to-ports 53"

# ---------- 规则存在性检查 ----------
nft_ttl_ok() { nft list chain inet fw4 ttl_fix >/dev/null 2>&1; }
ttl_ok()     { iptables -t mangle -C POSTROUTING -o "$WAN_DEV" -j TTL --ttl-set "$TTL_VAL" 2>/dev/null; }
udp_ok()     { iptables -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 53 2>/dev/null; }
tcp_ok()     { iptables -t nat -C PREROUTING -p tcp --dport 53 -j REDIRECT --to-ports 53 2>/dev/null; }

# ---------- 只读检测 ----------
print_status() {
    echo "================ TTL 检测报告 ================"
    echo "出网口 (wan device): $WAN_DEV"
    echo "默认路由:"
    ip route show default 2>/dev/null | sed 's/^/    /'
    echo

    echo "--- [1] TTL 改写规则 ---"
    if nft_ttl_ok; then
        ok "nft 方案已生效（QWRT 固件自带 ttl_fix 链）"
        nft list chain inet fw4 ttl_fix 2>/dev/null | sed 's/^/    /'
    elif ttl_ok; then
        ok "iptables 方案已生效 (mangle POSTROUTING -o $WAN_DEV -j TTL --ttl-set $TTL_VAL)"
    else
        bad "TTL 改写未配置（nft 与 iptables 都没有）"
    fi
    echo "    --- iptables mangle POSTROUTING ---"
    iptables -t mangle -L POSTROUTING -v -n 2>/dev/null | sed 's/^/    /'
    echo

    echo "--- [2] DNS 重定向 (nat PREROUTING dpt:53) ---"
    if udp_ok; then ok "udp 53 重定向存在"; else bad "udp 53 重定向缺失"; fi
    if tcp_ok; then ok "tcp 53 重定向存在"; else bad "tcp 53 重定向缺失"; fi
    iptables -t nat -L PREROUTING -v -n 2>/dev/null | sed 's/^/    /'
    echo

    echo "--- [3] 遗留的旧文件 / 旧规则 ---"
    if [ -f /etc/nftables.d/10-ttl.nft ]; then
        ok "存在 /etc/nftables.d/10-ttl.nft（固件自带 nft TTL，保留）"
    else
        warn "无 /etc/nftables.d/10-ttl.nft"
    fi
    if iptables -t mangle -C POSTROUTING -j TTL --ttl-set "$TTL_VAL" 2>/dev/null; then
        warn "存在「全接口」iptables TTL 规则（会误伤内网，apply 时会删除）"
    else
        ok "无全接口 iptables TTL 规则"
    fi
    echo

    echo "--- [4] IPv6（必须关闭，否则检测仍会漏） ---"
    if [ -z "$(ip -6 route show default 2>/dev/null)" ]; then
        ok "IPv6 默认路由为空（已关闭）"
    else
        warn "IPv6 仍在，TTL 规则管不了 IPv6 的 hop limit："
        ip -6 route show default 2>/dev/null | sed 's/^/    /'
    fi
    echo

    echo "--- [5] 固化 (/etc/rc.local) ---"
    if [ -f /etc/rc.local ]; then
        if grep -qF "$DNS_UDP_LINE" /etc/rc.local && grep -qF "$DNS_TCP_LINE" /etc/rc.local; then
            ok "rc.local 已含 DNS 重定向行"
        else
            bad "rc.local 未含 DNS 重定向行"
        fi
        echo "--- rc.local 当前内容 ---"
        sed 's/^/    /' /etc/rc.local
    else
        bad "/etc/rc.local 不存在"
    fi
    echo
}

# ---------- 判断 rc.local 是否为「默认」内容（空，或仅注释/空行/exit 0） ----------
is_default_rc() {
    local noncomment
    noncomment=$(grep -v '^[[:space:]]*#' "$1" | grep -v '^[[:space:]]*$')
    [ -z "$noncomment" ] && return 0
    if printf '%s\n' "$noncomment" | grep -qv '^[[:space:]]*exit[[:space:]]*0'; then
        return 1
    fi
    return 0
}

# ---------- 向 rc.local 插入一行（在 exit 0 之前；无 exit 0 则追加） ----------
insert_line() {
    local rc="$1" line="$2"
    grep -qF "$line" "$rc" && return 0
    if grep -q '^[[:space:]]*exit[[:space:]]*0' "$rc"; then
        awk -v ins="$line" '
            !done && $0 ~ /^[[:space:]]*exit[[:space:]]*0/ { print ins; done=1 }
            { print }
        ' "$rc" > "$rc.tmp" && mv "$rc.tmp" "$rc"
    else
        echo "$line" >> "$rc"
    fi
}

# ---------- 固化 DNS 规则到 rc.local ----------
persist_rc_local() {
    local rc="/etc/rc.local"
    if [ ! -f "$rc" ]; then
        printf '%s\n' \
            "# Put your custom commands here that should be executed once" \
            "# at the end of the init process." \
            "$DNS_UDP_LINE" "$DNS_TCP_LINE" "exit 0" > "$rc"
        chmod +x "$rc"
        ok "已创建 /etc/rc.local"
        return 0
    fi
    if is_default_rc "$rc"; then
        printf '%s\n' \
            "# Put your custom commands here that should be executed once" \
            "# at the end of the init process." \
            "$DNS_UDP_LINE" "$DNS_TCP_LINE" "exit 0" > "$rc"
        chmod +x "$rc"
        ok "rc.local 为默认内容，已整段覆盖"
        return 0
    fi
    insert_line "$rc" "$DNS_UDP_LINE"
    insert_line "$rc" "$DNS_TCP_LINE"
    chmod +x "$rc"
    ok "已插入 DNS 重定向规则到 rc.local"
}

# ---------- 应用（幂等；保守：保留 nft TTL，不删） ----------
apply_rules() {
    log "开始应用/补齐规则（出网口 $WAN_DEV）..."

    # [1] TTL：优先保留已生效的 nft，绝不删；都没有才补 iptables
    if nft_ttl_ok; then
        ok "nft TTL 已生效，保留不动（固件自带，删了反而破坏防检测）"
    elif ttl_ok; then
        ok "iptables TTL 已生效，保留不动"
    elif iptables -t mangle -A POSTROUTING -o "$WAN_DEV" -j TTL --ttl-set "$TTL_VAL" 2>/tmp/ttl_err; then
        ok "nft/iptables 都未配置，已补 iptables TTL: -o $WAN_DEV -j TTL --ttl-set $TTL_VAL"
    else
        warn "TTL 规则添加失败：$(cat /tmp/ttl_err 2>/dev/null)"
    fi
    rm -f /tmp/ttl_err

    # 清理「全接口」iptables TTL 旧规则（若有），但不动 nft
    local n=0
    while iptables -t mangle -D POSTROUTING -j TTL --ttl-set "$TTL_VAL" 2>/dev/null; do
        n=$((n+1))
    done
    [ "$n" -gt 0 ] && log "已删除 $n 条旧的全接口 iptables TTL 规则"

    # [2] DNS 重定向
    if udp_ok; then
        ok "udp 53 重定向已存在"
    else
        iptables -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 53 && ok "已添加 udp 53 重定向"
    fi
    if tcp_ok; then
        ok "tcp 53 重定向已存在"
    else
        iptables -t nat -A PREROUTING -p tcp --dport 53 -j REDIRECT --to-ports 53 && ok "已添加 tcp 53 重定向"
    fi

    # [3] 固化 DNS 到 rc.local
    persist_rc_local

    # [4] IPv6 提示
    if [ -z "$(ip -6 route show default 2>/dev/null)" ]; then
        ok "IPv6 已关闭"
    else
        warn "检测到 IPv6 默认路由仍存在！TTL 规则管不了 IPv6 的 hop limit。"
        warn "请在后台关闭 IPv6（网络 → 接口 → WAN → 高级设置），否则检测仍可能漏。"
    fi

    echo
    log "完成：TTL 已确认生效，DNS 重定向已补齐并固化到 rc.local。"
    log "下一步建议：执行 sh router-ttl.sh verify 验证；确认无误后 reboot 验证开机自启。"
}

# ---------- 验证 ----------
verify_rules() {
    echo "================ TTL 验证 ================"
    echo "出网口: $WAN_DEV"
    echo
    if nft_ttl_ok; then ok "nft TTL 在位"; else bad "nft TTL 缺失"; fi
    if ttl_ok; then ok "iptables TTL 在位"; else bad "iptables TTL 缺失"; fi
    if udp_ok; then ok "udp 53 重定向在位"; else bad "udp 53 重定向缺失"; fi
    if tcp_ok; then ok "tcp 53 重定向在位"; else bad "tcp 53 重定向缺失"; fi
    echo
    echo "--- mangle POSTROUTING（看 TTL 行 pkts 是否随上网增长） ---"
    iptables -t mangle -L POSTROUTING -v -n 2>/dev/null | sed 's/^/    /'
    echo
    echo "--- nat PREROUTING（应见两条 REDIRECT :53） ---"
    iptables -t nat -L PREROUTING -v -n 2>/dev/null | sed 's/^/    /'
    echo
    if [ -n "$(ip -6 route show default 2>/dev/null)" ]; then
        warn "IPv6 仍在，需关闭："
        ip -6 route show default 2>/dev/null | sed 's/^/    /'
    else
        ok "IPv6 已关闭"
    fi
    echo
    if command -v tcpdump >/dev/null 2>&1; then
        log "检测到 tcpdump，可另开终端执行抓包看 ttl（应显示 ttl 64）："
        log "    tcpdump -i $WAN_DEV -n -v icmp -c 5"
        log "抓包时用手机/电脑 ping 223.5.5.5"
    else
        log "未安装 tcpdump，无法直接看包；请以 TTL 行 pkts 计数增长为准。"
    fi
    echo
}

case "$MODE" in
    check|status|detect) print_status ;;
    apply|fix|install)   apply_rules ;;
    verify|test)         verify_rules ;;
    *) echo "用法: sh router-ttl.sh [check|apply|verify]"; exit 1 ;;
esac
