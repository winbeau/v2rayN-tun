#!/bin/bash
# v2rayN 网络守护 —— 保持 DNS 不被污染、TUN 在切网后自动重绑，且绝不自动 fail-open
#
# 核心职责:
#   1. 守护自愈: v2rayN 在跑且未手动关闭 TUN 时，若 com.local.v2rayn-tun 意外卸载则自动重新加载
#   2. 代理下线/手动关 TUN 时，将 DNS 还原为原始值（无残留）
#   3. 切网兜底: 检测主接口 / IPv4 / 默认网关（及网关 MAC）变化，重启 TUN 重新绑定出站
#      （run-tun.sh 会先在 3 秒内原地重建，本脚本做事件触发与兜底防线）
#   4. DNS 纠偏: 主解析器出现同网段 (on-link) DNS 或为空时，切回公网 DNS 让查询进 TUN
#
# ⚠️ 设计红线（2026-12-07 事故教训）:
#   本脚本【绝不】自动 bootout TUN / 自动 fail-open：
#   - route-guard.py 在内核维护 4 条 /1 黑洞路由防泄漏；直接 bootout 会留下黑洞导致全网死锁，
#     重启 TUN 也因服务已卸载而失败，只能整机重启恢复。
#   - 本项目用于家宽代理（Claude 专用），代理异常时宁可阻断也绝不能放回直连暴露真实 IP。
#   - 需要临时退回直连请显式执行: sudo ./scripts/tun-toggle.sh off
#
# 触发方式: launchd 每 30 秒一次 + 监听网络配置变化即时触发
# 临时停用: sudo touch /usr/local/libexec/v2rayn-dnsguard/DISABLED

set -u

DESIRED_DNS="223.5.5.5 119.29.29.29"
BASE=/usr/local/libexec/v2rayn-dnsguard
LOG=/var/log/v2rayn-dnsguard.log
BOUND_STATE=/var/run/v2rayn-tun.bound
RESTART_STAMP=/var/run/v2rayn-netguard.restart
MANUAL_OFF=/var/run/v2rayn-tun.manual-off
TUN_PLIST=/Library/LaunchDaemons/com.local.v2rayn-tun.plist
TUN_LABEL=system/com.local.v2rayn-tun
# 记录被我们改掉之前的原始 DNS。放在持久位置(不是 /var/run), 因为系统 DNS 设置
# 本身是持久化的 —— 重启后代理若没起来, 也要能把 DNS 还回去。
ORIG_DNS=$BASE/origdns

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }

[ -e "$BASE/DISABLED" ] && exit 0

# 清理旧版本 fail-open 遗留的状态文件
/bin/rm -f /var/run/v2rayn-failopen /var/run/v2rayn-proxy.health 2>/dev/null || true

svc_for_if() {
    /usr/sbin/networksetup -listnetworkserviceorder 2>/dev/null | awk -v dev="Device: $1" '
        /^\([0-9]+\)/ { s=$0; sub(/^\([0-9]+\) /, "", s) }
        $0 ~ dev     { print s; exit }'
}

# 读取某网络服务当前手动设置的 DNS; "自动"时 networksetup 会输出一句英文提示
get_dns() {
    local out
    out=$(/usr/sbin/networksetup -getdnsservers "$1" 2>/dev/null | tr '\n' ' ')
    case "$out" in
        *"aren't any"*|*"not set"*|"") echo "Empty" ;;
        *) echo "${out% }" ;;
    esac
}

flush_dns() {
    /usr/bin/dscacheutil -flushcache   2>/dev/null || true
    /usr/bin/killall -HUP mDNSResponder 2>/dev/null || true
}

is_onlink() {
    case "$1" in
        10.*|127.*|169.254.*|192.168.*)          return 0 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*)   return 0 ;;
        ::1)                                     return 0 ;;
        fe80:*|FE80:*|f[cd]*:*|F[CD]*:*)         return 0 ;;
    esac
    return 1
}

read_default_net() {
    /sbin/route -n get default 2>/dev/null | awk '
        /interface:/ { iface = $2 }
        /gateway:/   { gw = $2 }
        END { if (iface != "") print iface, (gw != "" ? gw : "-") }'
}

read_gw_mac() {
    local gw="$1" mac
    [ -z "$gw" ] || [ "$gw" = "-" ] && { echo "-"; return; }
    mac=$(/usr/sbin/arp -n "$gw" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "at") { print $(i+1); exit }}')
    case "$mac" in
        *:*:*) echo "$mac" ;;
        *)     echo "-" ;;
    esac
}

restore_dns() {
    local reason="$1" svc cur orig
    svc=$(svc_for_if "$PRIMARY_IF")
    [ -n "$svc" ] || return 0
    cur=$(get_dns "$svc")
    # 只在我们设的值还在时才还原, 避免覆盖用户后来手动改的 DNS
    if [ "$cur" = "$DESIRED_DNS" ]; then
        if [ -f "$ORIG_DNS" ]; then
            orig=$(/bin/cat "$ORIG_DNS")
            /usr/sbin/networksetup -setdnsservers "$svc" $orig
            log "$reason -> 还原 DNS「${svc}」为原值: $orig"
        else
            orig="Empty"
            /usr/sbin/networksetup -setdnsservers "$svc" Empty
            log "$reason -> DNS「${svc}」还原为自动 (无原值记录)"
        fi
        flush_dns
        sleep 1
    elif [ -f "$ORIG_DNS" ]; then
        log "$reason, 但当前 DNS「${cur}」不是我们设的值, 不动它"
    fi
    /bin/rm -f "$ORIG_DNS"
}

read -r PRIMARY_IF CUR_GW <<EOF
$(read_default_net)
EOF
[ -z "${PRIMARY_IF:-}" ] && exit 0

CUR_ADDR=$(/sbin/ifconfig "$PRIMARY_IF" 2>/dev/null | awk '/inet /{print $2; exit}')
CUR_MAC=$(read_gw_mac "${CUR_GW:-}")

# ================= 问题 3: TUN 不在(v2rayN 退出或手动关闭)时, 把 DNS 还回原样 =================
if ! /usr/bin/pgrep -x v2rayN >/dev/null; then
    restore_dns "v2rayN 已退出"
    exit 0
fi

if [ -f "$MANUAL_OFF" ]; then
    restore_dns "TUN 已手动关闭"
    exit 0
fi

# ================= 问题 0: 确保 TUN 守护已加载 (绝不自动撤 TUN) =================
if ! /bin/launchctl print "$TUN_LABEL" >/dev/null 2>&1; then
    if [ -f "$TUN_PLIST" ] && /bin/launchctl bootstrap system "$TUN_PLIST" 2>/dev/null; then
        log "检测到 TUN 守护未加载 -> 自动重新 bootstrap"
    else
        log "⚠ TUN 守护未加载且自动 bootstrap 失败"
    fi
fi

# ================= 问题 2: 本机地址/网关变化 -> 重启 TUN (兜底防线) =================
# 只有 run-tun 在接口就绪后才更新基线。节流、抢占或重启失败不会吞掉变化。
# BOUND_STATE 格式: "<iface> <addr> [gw] [gw_mac]" (向后兼容旧的 "<iface> <addr>")
BOUND=$(/bin/cat "$BOUND_STATE" 2>/dev/null || true)
if [ -n "${CUR_ADDR:-}" ] && [ -n "$BOUND" ]; then
    read -r B_IF B_ADDR B_GW B_MAC <<EOF
$BOUND
EOF
    NET_CHANGED=0
    if [ "$B_IF" != "$PRIMARY_IF" ] || [ "$B_ADDR" != "$CUR_ADDR" ]; then
        NET_CHANGED=1
    elif [ -n "${B_GW:-}" ] && [ -n "${CUR_GW:-}" ] && [ "$B_GW" != "-" ] && [ "$CUR_GW" != "-" ] && [ "$B_GW" != "$CUR_GW" ]; then
        NET_CHANGED=1
    elif [ -n "${B_MAC:-}" ] && [ -n "${CUR_MAC:-}" ] && [ "$B_MAC" != "-" ] && [ "$CUR_MAC" != "-" ] && [ "$B_MAC" != "$CUR_MAC" ]; then
        NET_CHANGED=1
    fi
    if [ "$NET_CHANGED" = "1" ]; then
        NOW=$(/bin/date +%s)
        LAST_RESTART=$(/bin/cat "$RESTART_STAMP" 2>/dev/null || echo 0)
        if [ "$NOW" -lt "$LAST_RESTART" ] || [ $((NOW - LAST_RESTART)) -ge 15 ]; then
            /bin/echo "$NOW" > "$RESTART_STAMP"
            log "网络变化 [$BOUND] -> [$PRIMARY_IF $CUR_ADDR ${CUR_GW:--} ${CUR_MAC:--}], 重启 TUN 让 sing-box 重新绑定出站"
            /bin/launchctl kickstart -k "$TUN_LABEL" || log "重启失败，下次防抖结束后重试"
        fi
    fi
fi

# ================= 问题 1: DNS 回落到 on-link =================
DNS_IN_USE=$(/usr/sbin/scutil --dns 2>/dev/null | awk -v ifn="$PRIMARY_IF" '
    /^resolver #[0-9]+/ { rel = 1; next }
    /^  if_index/       { rel = (index($0, "(" ifn ")") > 0) }
    /^  nameserver/     { if (rel) print $3 }
')

BAD=""
for ip in $DNS_IN_USE; do
    if is_onlink "$ip"; then BAD="$ip"; break; fi
done

if [ -z "$DNS_IN_USE" ]; then
    REASON="主解析器当前没有任何 DNS, 解析会完全失效"
elif [ -n "$BAD" ]; then
    REASON="检测到 on-link DNS [$BAD], 会绕过 TUN 被污染"
else
    exit 0
fi

SVC=$(svc_for_if "$PRIMARY_IF")
[ -z "$SVC" ] && { log "接口 $PRIMARY_IF: $REASON, 但找不到对应网络服务, 跳过"; exit 0; }

# 改之前先把原值记下来, 供「代理下线时还原」使用。
# 只在首次记录 —— 否则第二次运行会把我们自己设的值当成"原值"存进去。
if [ ! -f "$ORIG_DNS" ]; then
    ORIG=$(get_dns "$SVC")
    /bin/echo "$ORIG" > "$ORIG_DNS"
    log "记录原始 DNS「${SVC}」= $ORIG"
fi

log "接口 $PRIMARY_IF / 服务「${SVC}」: $REASON -> 改回公网 DNS"

/usr/sbin/networksetup -setdnsservers "$SVC" $DESIRED_DNS
flush_dns
sleep 1

NEW=$(get_dns "$SVC")
log "修复完成: $NEW"
