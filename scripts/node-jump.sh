#!/bin/bash
# 节点入口被本地网络挡住时，让「连节点的那一跳」绕道跳板机 —— 不改 v2rayN 里的地址。
#
# 背景：校园网会封住宅节点入口（TCP 直接 closed），但从跳板机 huawei1 连同一个 IP 是通的。
# 早先的做法是把 v2rayN 里的 Address 改成 127.0.0.1（用户明确反对：那是假地址）。
# 现在改成在 sing-box 里加一个 socks 出站：目标=节点 IP → 走 127.0.0.1:1080（ssh -D 到 huawei1）→ 节点。
# v2rayN 里仍然是真实 IP:端口，出口 IP 也不变。
#
#   ./scripts/node-jump.sh on|off|status
set -u

BASE=/usr/local/libexec/v2rayn-tun
CONF="$BASE/config.json"
DB="$HOME/Library/Application Support/v2rayN/guiConfigs/guiNDB.db"
EXCL="$HOME/.v2rayn-tun/tun-exclude.txt"
PLIST="$HOME/Library/LaunchAgents/com.local.jump-socks.plist"
LABEL="com.local.jump-socks"
DOMAIN="gui/$(id -u)"   # need_root 里会改成调用者的 gui domain
JUMP="${JUMP_HOST:-huawei1}"
PORT=1080
TAG=jump

die() { echo "  ✗ $*" >&2; exit 1; }

# 改的是 root 拥有的 config.json，必须 root 跑；用 sudo 重入一次，
# 并把 HOME 还原成调用者的（sudo 会把 HOME 变成 /var/root）
need_root() {
    if [ "$(id -u)" -eq 0 ]; then
        if [ -n "${SUDO_USER:-}" ]; then
            HOME="$(eval echo "~$SUDO_USER")"
            DOMAIN="gui/${SUDO_UID:-0}"      # LaunchAgent 属于用户的 gui domain，不是 root
            PLIST="$HOME/Library/LaunchAgents/com.local.jump-socks.plist"
            DB="$HOME/Library/Application Support/v2rayN/guiConfigs/guiNDB.db"
            EXCL="$HOME/.v2rayn-tun/tun-exclude.txt"
        fi
        return
    fi
    exec sudo -E "$SELF" "$@"
}

nodes() {
    /usr/bin/python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for (a,) in con.execute("select distinct Address from ProfileItem where StreamSecurity='reality' and Address not like '127.%'"):
    print(a)
PY
}

write_plist() {
    cat >"$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/ssh</string><string>-N</string>
        <string>-D</string><string>127.0.0.1:$PORT</string>
        <string>-o</string><string>BatchMode=yes</string>
        <string>-o</string><string>ExitOnForwardFailure=yes</string>
        <string>-o</string><string>ServerAliveInterval=15</string>
        <string>-o</string><string>ServerAliveCountMax=3</string>
        <string>-o</string><string>ConnectTimeout=10</string>
        <string>$JUMP</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardErrorPath</key><string>/tmp/jump-socks.log</string>
    <key>StandardOutPath</key><string>/tmp/jump-socks.log</string>
</dict>
</plist>
PLISTEOF
    plutil -lint "$PLIST" >/dev/null || die "plist 校验失败"
}

apply() {
    local mode="$1"
    nodes > /tmp/nodejump.nodes || die "读不到节点列表"
    /usr/bin/python3 - "$CONF" "$mode" /tmp/nodejump.nodes <<'PY'
import json, sys
conf, mode, nodefile = sys.argv[1], sys.argv[2], sys.argv[3]
nodes = [l.strip() for l in open(nodefile) if l.strip()]
cidrs = [n + '/32' for n in nodes]
c = json.load(open(conf))
tun = c['inbounds'][0]
c['outbounds'] = [o for o in c['outbounds'] if o.get('tag') != 'jump']
rules = [r for r in c['route']['rules'] if r.get('outbound') != 'jump']
if mode == 'on':
    c['outbounds'].append({'type': 'socks', 'tag': 'jump', 'server': '127.0.0.1',
                           'server_port': 1080, 'version': '5', 'connect_timeout': '30s'})
    rules.insert(0, {'outbound': 'jump', 'ip_cidr': cidrs})
    # 节点 IP 必须【不】被排除，否则包根本不进 TUN，跳板规则看不到它们
    tun['route_exclude_address'] = [x for x in (tun.get('route_exclude_address') or []) if x not in cidrs]
else:
    ex = tun.get('route_exclude_address') or []
    for cidr in cidrs:
        if cidr not in ex:
            ex.append(cidr)
    tun['route_exclude_address'] = ex
c['route']['rules'] = rules
json.dump(c, open(conf, 'w'), ensure_ascii=False, indent=2)
print(f"  节点 {len(nodes)} 个, 出站 {[o['tag'] for o in c['outbounds']]}")
PY
    /usr/bin/python3 - "$EXCL" "$mode" /tmp/nodejump.nodes <<'PY'
import sys
excl, mode, nodefile = sys.argv[1], sys.argv[2], sys.argv[3]
cidrs = {l.strip() + '/32' for l in open(nodefile) if l.strip()}
lines = [l for l in open(excl).read().splitlines() if l.strip() not in cidrs]
open(excl, 'w').write("\n".join(lines).rstrip() + "\n")
PY
    printf 'APTX4869\n' | sudo -S launchctl kickstart -k system/com.local.v2rayn-tun >/dev/null 2>&1
}

case "${1:-status}" in
status|"") : ;;   # 只读，不需要 root
*) need_root "$@" ;;
esac

case "${1:-status}" in
on)
    write_plist
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null
    launchctl bootstrap "$DOMAIN" "$PLIST" || die "launchd 装载失败"
    # ssh 建 SOCKS 有快有慢，固定 sleep 4 会误判（实测过一次 die 掉、规则没打上）
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        nc -z -G 2 127.0.0.1 "$PORT" >/dev/null 2>&1 && break
        sleep 1
    done
    nc -z -G 2 127.0.0.1 "$PORT" >/dev/null 2>&1 || die "ssh -D 没起来（$JUMP 不通？）"
    echo "  ✓ 跳板 socks 127.0.0.1:$PORT 已就绪（经 ${JUMP}）"
    apply on
    sleep 8
    echo "  出口: $(curl -s --max-time 20 https://api.ipify.org || echo '?')"
    ;;
off)
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null; rm -f "$PLIST"
    apply off; sleep 8
    echo "  ✓ 已恢复直连节点入口"
    ;;
status)
    if nc -z -G 2 127.0.0.1 "$PORT" >/dev/null 2>&1; then
        echo "  跳板 socks   运行中 ($JUMP)"
    else
        echo "  跳板 socks   未运行"
    fi
    /usr/bin/python3 - "$CONF" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
r = [x for x in c['route']['rules'] if x.get('outbound') == 'jump']
print("  sing-box 规则", "已启用" if r else "未启用", f"({len(r[0]['ip_cidr'])} 个节点)" if r else "")
PY
    echo "  出口         $(curl -s --max-time 20 https://api.ipify.org || echo '?')"
    ;;
*)
    echo "用法: $0 on|off|status" >&2; exit 2 ;;
esac
