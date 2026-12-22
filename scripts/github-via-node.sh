#!/bin/bash
# GitHub 专用出口：住宅线路过不去 github.com:443 时的兜底。
#
# 为什么会过不去：住宅出口对 140.82.x 的 443 只完成 TCP 握手，ClientHello 发出去
# 就没了回音（所有 github 域名一样），而同一条线访问 Cloudflare/Google 正常。
# 换 CN2 娱乐节点访问 GitHub 全部 200（见 docs/04-node-and-network-triage.md）。
#
# 做法：起一个独立的 xray 监听 127.0.0.1:1090（SOCKS），只把 github.com 的
# HTTPS 交给它 —— 不动 v2rayN、不动 sing-box、不用重启 TUN。
#
# 用法:
#   ./scripts/github-via-node.sh on        # 起代理 + 给 git 配好
#   ./scripts/github-via-node.sh off       # 停 + 摘掉 git 配置
#   ./scripts/github-via-node.sh status    # 实测 github 能不能过
#   ./scripts/github-via-node.sh run       # 前台跑（launchd 调这个）
set -u

NODE_NAME="${GITHUB_NODE:-(赠送)德国CN2专线娱乐节点}"
PORT=1090
RUNDIR="$HOME/.github-via-node"
CONF="$RUNDIR/config.json"
PLIST="$HOME/Library/LaunchAgents/com.local.github-proxy.plist"
LABEL="com.local.github-proxy"
DOMAIN="gui/$(id -u)"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
XRAY="$HOME/Library/Application Support/v2rayN/bin/xray/xray"
SUBSERVER="http://127.0.0.1:18080/sub2"

die() { echo "  ✗ $*" >&2; exit 1; }
mkdir -p "$RUNDIR"

fetch_sub() {
    local body
    body=$(curl -s --max-time 10 "$SUBSERVER")
    # 订阅服务出错时会返回一段 JSON，别把它当内容
    case "$body" in
        *vless://*) ;;
        *) body=$(cat "$HOME/.v2rayn-tun/subcache/sub2.txt" 2>/dev/null) ;;
    esac
    [ -n "$body" ] || die "拿不到订阅（$SUBSERVER 和缓存都空）"
    printf '%s' "$body"
}

# 从订阅链接里挑一个节点，生成 xray 配置（订阅服务输出的是 vless:// 链接）
build_conf() {
    [ -x "$XRAY" ] || die "找不到 xray: $XRAY"
    fetch_sub >"$RUNDIR/sub.txt" || return 1
    /usr/bin/python3 - "$NODE_NAME" "$CONF" "$PORT" "$RUNDIR/sub.txt" <<'PYEOF'
import base64, json, sys
from urllib.parse import urlsplit, parse_qs, unquote

name, out, port, src = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
text = open(src, encoding="utf-8", errors="replace").read()
if "vless://" not in text:
    # 订阅服务按通用格式给的是 base64（v2rayN 自己会解，我们这里手动解）
    try:
        text = base64.b64decode(text.strip() + "===").decode("utf-8", "replace")
    except Exception:
        pass
links = [l.strip() for l in text.splitlines() if l.startswith("vless://")]
if not links:
    raise SystemExit("订阅里没有 vless 链接")

def parse(link):
    body = link[len("vless://"):]
    frag = ""
    if "#" in body:
        body, frag = body.split("#", 1)
    u = urlsplit("//" + body)
    q = parse_qs(u.query)
    one = lambda k, d="": (q.get(k) or [d])[0]
    return dict(name=unquote(frag), uuid=u.username, server=u.hostname,
                port=u.port, flow=one("flow"), sni=one("sni"), fp=one("fp", "chrome"),
                pbk=one("pbk"), sid=one("sid"))

for n in (parse(l) for l in links):
    if name and name not in n["name"]:
        continue
    cfg = {
        "log": {"loglevel": "warning"},
        "inbounds": [{"tag": "socks", "port": port, "listen": "127.0.0.1",
                      "protocol": "socks", "settings": {"auth": "noauth", "udp": True}}],
        "outbounds": [{
            "tag": "proxy", "protocol": "vless",
            "settings": {"address": n["server"], "port": n["port"], "id": n["uuid"],
                         "encryption": "none", "flow": n["flow"]},
            "streamSettings": {"network": "raw", "security": "reality",
                               "realitySettings": {"serverName": n["sni"],
                                                   "fingerprint": n["fp"],
                                                   "publicKey": n["pbk"],
                                                   "shortId": n["sid"]}}}],
        "routing": {"domainStrategy": "AsIs",
                    "rules": [{"type": "field", "inboundTag": ["socks"], "outboundTag": "proxy"}]},
    }
    json.dump(cfg, open(out, "w"), ensure_ascii=False, indent=2)
    print(f"  节点 {n['name']}  {n['server']}:{n['port']}")
    break
else:
    raise SystemExit(f"订阅里没有名字含「{name}」的节点")
PYEOF
}

write_plist() {
    cat >"$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>$SELF</string><string>run</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Interactive</string>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardErrorPath</key><string>$RUNDIR/proxy.log</string>
    <key>StandardOutPath</key><string>$RUNDIR/proxy.log</string>
</dict>
</plist>
PLISTEOF
    plutil -lint "$PLIST" >/dev/null || die "plist 校验失败"
}

git_proxy_on()  { git config --global "http.https://github.com/.proxy" "socks5h://127.0.0.1:$PORT"; }
git_proxy_off() { git config --global --unset "http.https://github.com/.proxy" 2>/dev/null; }

probe() {
    curl -s -o /dev/null --max-time 12 --socks5-hostname "127.0.0.1:$PORT" \
         -w "%{http_code} %{time_total}s" https://github.com/ 2>/dev/null
}

case "${1:-status}" in
on)
    build_conf || exit 1
    write_plist
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null
    launchctl bootstrap "$DOMAIN" "$PLIST" || die "launchd 装载失败"
    sleep 3
    code=$(probe)
    case "$code" in
        200*) git_proxy_on
              echo "  ✓ 代理就绪，git 已指向 socks5h://127.0.0.1:${PORT}（github.com 实测 ${code}）" ;;
        *)    echo "  ✗ 代理起来了但 GitHub 不通（${code}），看 $RUNDIR/proxy.log"
              exit 1 ;;
    esac
    ;;
off)
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null && echo "  ✓ 已停代理" || echo "  · 本来就没跑"
    rm -f "$PLIST"
    git_proxy_off && echo "  ✓ 已摘掉 git 的 github.com 代理"
    ;;
run)
    [ -f "$CONF" ] || die "缺少 ${CONF}（先跑 on）"
    exec "$XRAY" run -c "$CONF"
    ;;
status)
    echo "节点        $NODE_NAME"
    echo "本地端口    socks5h://127.0.0.1:$PORT"
    if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
        echo "代理进程    运行中"
    else
        echo "代理进程    未运行"
    fi
    echo "git 代理    $(git config --global --get 'http.https://github.com/.proxy' || echo '未设置')"
    echo "GitHub      $(probe)"
    ;;
*)
    echo "用法: $0 on|off|status|run" >&2; exit 2 ;;
esac
