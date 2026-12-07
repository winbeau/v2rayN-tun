#!/bin/bash
# TUN 开关：安全地关闭、开启、重启或检查 TUN（绝不遗留内核黑洞死锁）。
#
#   sudo ./scripts/tun-toggle.sh off [--force]   撤掉 TUN 与 4 条内核黑洞，回到纯直连
#   sudo ./scripts/tun-toggle.sh on              重新启用 TUN 与黑洞保护
#   sudo ./scripts/tun-toggle.sh restart         重建 TUN（全程黑洞保持武装，零泄漏）
#   ./scripts/tun-toggle.sh status               查看 TUN、黑洞、活跃节点与出口 IP
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BASE=/usr/local/libexec/v2rayn-tun
GUARD="$BASE/route-guard.py"
PLIST=/Library/LaunchDaemons/com.local.v2rayn-tun.plist
LABEL=system/com.local.v2rayn-tun
MANUAL_OFF=/var/run/v2rayn-tun.manual-off
DNSGUARD_LABEL=system/com.local.v2rayn-dnsguard

die() { echo "✗ $*" >&2; exit 1; }

need_root() {
    [ "$(id -u)" -eq 0 ] || die "需要 root 权限运行: sudo $0 $*"
}

resolve_home() {
    if [ -n "${SUDO_USER:-}" ]; then
        dscl . -read "/Users/$SUDO_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}'
    else
        echo "$HOME"
    fi
}

wait_tun_ready() {
    local i
    for i in $(seq 1 20); do
        if /sbin/ifconfig -a 2>/dev/null | grep -q "172.19.0.1" &&
           /usr/bin/python3 "$GUARD" status >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

ensure_loaded_and_restart() {
    /bin/rm -f "$MANUAL_OFF" /var/run/v2rayn-failopen /var/run/v2rayn-proxy.health
    if /bin/launchctl print "$LABEL" >/dev/null 2>&1; then
        /bin/launchctl kickstart -k "$LABEL" || die "kickstart $LABEL 失败"
    else
        [ -f "$PLIST" ] || die "找不到 $PLIST"
        /bin/launchctl bootstrap system "$PLIST" || die "bootstrap $PLIST 失败"
    fi
}

CMD="${1:-status}"
shift || true

case "$CMD" in
off)
    need_root off "$@"
    FORCE=0
    [ "${1:-}" = "--force" ] && FORCE=1
    if [ "$FORCE" != "1" ] && [ -f "$REPO/scripts/_clients_guard.py" ]; then
        /usr/bin/python3 "$REPO/scripts/_clients_guard.py" || \
            die "检测到 Claude/AdsPower 正在运行！撤 TUN 会暴露真实 IP。请先关闭它们，或确认后加 --force"
    fi
    # 先写手动关闭标记，再停 sing-box 并撤掉全部 4 条内核黑洞路由，避免全网死锁
    : > "$MANUAL_OFF"
    if /bin/launchctl print "$LABEL" >/dev/null 2>&1; then
        # 让 run-tun.sh 在 3s 内自行 stop_tun + route-guard.py off；超时则兜底清理
        for _ in $(seq 1 8); do
            if ! /usr/bin/pgrep -x sing-box >/dev/null 2>&1 &&
               ! /usr/bin/python3 "$GUARD" status >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
    fi
    /usr/bin/pkill -x sing-box 2>/dev/null || true
    /usr/bin/python3 "$GUARD" off || die "撤掉内核黑洞路由失败，请检查 route-guard.py"
    /bin/launchctl kickstart -k "$DNSGUARD_LABEL" 2>/dev/null || true
    echo "✓ TUN 与 4 条内核黑洞路由均已撤掉，流量回到系统直连"
    echo "  恢复保护: sudo $0 on"
    ;;
on)
    need_root on
    ensure_loaded_and_restart
    if /usr/bin/pgrep -x v2rayN >/dev/null 2>&1; then
        if wait_tun_ready; then
            echo "✓ TUN 与内核黑洞保护已就绪"
        else
            echo "⚠ 已触发启动，但 20 秒内未检测到 TUN 就绪，请检查 /var/log/v2rayn-tun.log"
            exit 1
        fi
    else
        echo "✓ 已解除手动关闭标记并加载守护；启动 v2rayN 后自动挂上 TUN"
    fi
    ;;
restart)
    need_root restart
    ensure_loaded_and_restart
    if /usr/bin/pgrep -x v2rayN >/dev/null 2>&1; then
        if wait_tun_ready; then
            echo "✓ TUN 已安全重建（重建期间黑洞路由保持武装）"
        else
            echo "⚠ 已触发重建，但 20 秒内未检测到 TUN 就绪，请检查 /var/log/v2rayn-tun.log"
            exit 1
        fi
    else
        echo "⚠ v2rayN 当前未运行，守护已加载但 TUN 处于待机"
    fi
    ;;
status)
    USER_HOME="$(resolve_home)"
    if [ -f "$MANUAL_OFF" ]; then
        echo "开关:   手动关闭 ($MANUAL_OFF)"
    elif /bin/launchctl print "$LABEL" >/dev/null 2>&1; then
        SB_PID=$(/usr/bin/pgrep -x sing-box 2>/dev/null | tr '\n' ' ')
        TUN_IF=$(/sbin/ifconfig -a 2>/dev/null | awk '/^[^[:space:]]/{i=$1; sub(/:$/,"",i)} $1=="inet" && $2=="172.19.0.1"{print i; exit}')
        echo "TUN:    运行中 (sing-box pid=${SB_PID:-无} if=${TUN_IF:-无})"
    else
        echo "TUN:    ⚠ 守护未加载 (可运行 sudo $0 on 恢复)"
    fi
    echo "黑洞:"
    /usr/bin/python3 "$GUARD" status 2>&1 | sed 's/^/        /' || true
    /usr/bin/python3 - "$USER_HOME" <<'PY' 2>/dev/null || true
import json, os, sqlite3, sys
home = sys.argv[1]
cfg_p = os.path.join(home, "Library/Application Support/v2rayN/guiConfigs/guiNConfig.json")
db_p = os.path.join(home, "Library/Application Support/v2rayN/guiConfigs/guiNDB.db")
if os.path.exists(cfg_p) and os.path.exists(db_p):
    idx = json.load(open(cfg_p)).get("IndexId")
    row = sqlite3.connect(db_p).execute(
        "SELECT Remarks, Address, Port FROM ProfileItem WHERE IndexId=?", (idx,)
    ).fetchone()
    if row:
        remarks, addr, port = row
        is_res = any(k in (remarks or "") for k in ("住宅", "家宽", "residential"))
        tag = "✓ 住宅节点" if is_res else "⚠ 非住宅节点（注意 Claude 风险！）"
        print(f"节点:   {remarks} ({addr}:{port})  [{tag}]")
PY
    echo "出口:   $(/usr/bin/curl -s --max-time 10 https://api.ipify.org || echo '?')"
    ;;
*)
    echo "用法: $0 on|off [--force]|restart|status" >&2; exit 2 ;;
esac
