#!/bin/bash
# TUN 开关：代理出问题时，一条命令回到纯直连（不用退 v2rayN）。
#   sudo ./scripts/tun-toggle.sh off     撤掉 TUN（国内立刻恢复直连）
#   sudo ./scripts/tun-toggle.sh on      重新挂上
#   ./scripts/tun-toggle.sh status       看当前状态
set -u
PLIST=/Library/LaunchDaemons/com.local.v2rayn-tun.plist
LABEL=system/com.local.v2rayn-tun
case "${1:-status}" in
off)
    /bin/launchctl bootout "$LABEL" 2>/dev/null && echo "✓ TUN 已撤，流量回到系统直连"
    /usr/sbin/networksetup -setdnsservers "$(/usr/sbin/networksetup -listnetworkserviceorder | awk -v d="Device: $(/sbin/route -n get default | awk '/interface:/{print $2}')" '/^\([0-9]+\)/{s=$0;sub(/^\([0-9]+\) /,"",s)} $0~d{print s;exit}')" Empty 2>/dev/null
    ;;
on)
    /bin/launchctl bootstrap system "$PLIST" 2>/dev/null && echo "✓ TUN 已挂上"
    ;;
status)
    if /bin/launchctl print "$LABEL" >/dev/null 2>&1; then echo "TUN: 运行中"; else echo "TUN: 未运行（纯直连）"; fi
    echo "出口: $(/usr/bin/curl -s --max-time 12 https://api.ipify.org || echo '?')"
    ;;
*)
    echo "用法: $0 on|off|status" >&2; exit 2 ;;
esac
