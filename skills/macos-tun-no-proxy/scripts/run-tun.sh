#!/bin/bash
# v2rayN controls the TUN. Kernel fallback routes survive sing-box restarts.
set -u

BASE=/usr/local/libexec/v2rayn-tun
SINGBOX="$BASE/sing-box"
CONF="$BASE/config.json"
RUN_CONF="$BASE/config.run.json"
GUARD="$BASE/route-guard.py"
EXCL_CONF="$BASE/config.excludes.json"
LOG=/var/log/v2rayn-tun.log
POLL=3
BOUND_STATE=/var/run/v2rayn-tun.bound
GAP_CHECK=/var/run/v2rayn-tun.gap-check
MANUAL_OFF=/var/run/v2rayn-tun.manual-off
MTU_FLAG="__USER_HOME__/Library/Application Support/v2rayN/tun-mtu"
# TUN 排除清单（用户可编辑）。校园网 10.0.0.0/8 放这里。
EXCLUDE_FILE="__USER_HOME__/.v2rayn-tun/tun-exclude.txt"
# v2rayN 当前生成的 xray 配置：自动提取活跃节点 IP 加入旁路，订阅换 IP 后不用手动同步
XRAY_CONF="__USER_HOME__/Library/Application Support/v2rayN/binConfigs/config.json"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }

# v2rayN 进程是否存活 —— 用来区分"代理暂时不可用"和"用户主动退出"
v2rayn_alive() {
    /usr/bin/pgrep -x v2rayN >/dev/null 2>&1
}

# TUN 应该处于激活状态: v2rayN 在运行且未显式手动关闭
tun_wanted() {
    v2rayn_alive && [ ! -f "$MANUAL_OFF" ]
}

# 读取当前默认出口的接口、IPv4 地址、网关 IP 与网关 MAC
read_net_snapshot() {
    local iface="" gw="-" addr="-" mac="-"
    read -r iface gw <<EOF
$(/sbin/route -n get default 2>/dev/null | awk '
    /interface:/ { i = $2 }
    /gateway:/   { g = $2 }
    END { if (i != "") print i, (g != "" ? g : "-") }')
EOF
    if [ -n "$iface" ]; then
        addr=$(/sbin/ifconfig "$iface" 2>/dev/null | awk '/inet /{print $2; exit}')
        [ -z "$addr" ] && addr="-"
        if [ "$gw" != "-" ]; then
            mac=$(/usr/sbin/arp -n "$gw" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "at") { print $(i+1); exit }}')
            case "$mac" in
                *:*:*) ;;
                *) mac="-" ;;
            esac
        fi
    else
        iface="offline"
    fi
    echo "$iface $addr $gw $mac"
}

# 进程存活但 utun 已被系统撤掉时，也要重建。
sb_alive() {
    [ -n "$SB_PID" ] && kill -0 "$SB_PID" 2>/dev/null &&
        /sbin/ifconfig -a | awk -v addr="$TUN_ADDR" '
            /^[^[:space:]]/ { tun = ($1 ~ /^utun[0-9]+:$/) }
            tun && ($1 == "inet" || $1 == "inet6") && $2 == addr { found = 1 }
            END { exit !found }'
}

# 依据用户开关生成实际使用的配置; 校验不过就回退
# 把 $EXCLUDE_FILE 里的网段 + v2rayN 当前活跃节点 IP（未开跳板模式时）合并进
# route_exclude_address，并保证「目标=排除网段 -> direct」的规则存在。
#
# ⚠️ 必须每次启动都做，不能只在装的时候写一次：
#    fix-loop.sh / per-app-routing.py 会重写 route_exclude_address；
#    v2rayN 订阅更新也可能更换节点 IP。
apply_excludes() {
    [ -f "$RUN_CONF" ] || return 0
    /usr/bin/python3 - "$RUN_CONF" "$EXCLUDE_FILE" "$XRAY_CONF" "$LOG" <<'PYEOF' 2>/dev/null || true
import ipaddress, json, os, sys, collections, time

conf, excl_file, xray_conf, log_file = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

# 绝不允许进 route_exclude_address 的网段：这些是别的隧道自己的段，
# 排除的语义是「走物理网卡」，会和 wg-quick 的同前缀路由互相覆盖（docs/02）。
FORBIDDEN_EXCLUDES = ("192.168.99.0/24",)
_forbidden = [ipaddress.ip_network(x, strict=False) for x in FORBIDDEN_EXCLUDES]

def _record(msg):
    try:
        with open(log_file, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")
    except Exception:
        pass

def _allowed(entry):
    """与 FORBIDDEN_EXCLUDES 有任何重叠（相同 / 更具体 / 更笼统）都拒绝。"""
    try:
        n = ipaddress.ip_network(entry, strict=False)
    except ValueError:
        return False
    return not any(n.overlaps(f) for f in _forbidden)
d = json.load(open(conf, encoding="utf-8"), object_pairs_hook=collections.OrderedDict)

tun = next((i for i in d.get("inbounds", []) if i.get("type") == "tun"), None)
if tun is None:
    raise SystemExit(0)

# 现有排除（来自 config.json 的节点 IP），去重保序
excl = []
for item in (tun.get("route_exclude_address") or []):
    if not item or item in excl:
        continue
    if not _allowed(item):
        _record("⚠ route_exclude_address 丢弃禁止网段 " + item + "（来自 config.json，会和 WireGuard 抢同前缀路由）")
        continue
    excl.append(item)

# 加上用户清单
if os.path.exists(excl_file):
    for line in open(excl_file, encoding="utf-8"):
        line = line.split("#")[0].strip()
        if not line or line in excl:
            continue
        if not _allowed(line):
            _record("⚠ route_exclude_address 丢弃禁止网段 " + line + "（来自 tun-exclude.txt，会和 WireGuard 抢同前缀路由）")
            continue
        excl.append(line)

# 未启用 jump 跳板出站时，自动把 v2rayN 当前活跃节点的服务器 IP 加入排除清单，
# 防止订阅更换 IP 后 xray 连节点缺旁路路由。
jump_active = any(o.get("tag") == "jump" for o in d.get("outbounds", []))
if not jump_active and os.path.exists(xray_conf):
    try:
        xc = json.load(open(xray_conf, encoding="utf-8"))
        for ob in xc.get("outbounds", []):
            if ob.get("tag") != "proxy":
                continue
            s = ob.get("settings") or {}
            candidates = []
            if isinstance(s.get("address"), str):
                candidates.append(s["address"])
            for v in s.get("vnext") or []:
                if isinstance(v, dict) and isinstance(v.get("address"), str):
                    candidates.append(v["address"])
            for srv in s.get("servers") or []:
                if isinstance(srv, dict) and isinstance(srv.get("address"), str):
                    candidates.append(srv["address"])
            for addr in candidates:
                try:
                    ip = ipaddress.ip_address(addr.strip())
                except ValueError:
                    continue
                if ip.is_loopback or ip.is_private:
                    continue
                cidr = f"{ip}/{ip.max_prefixlen}"
                if cidr not in excl and _allowed(cidr):
                    excl.append(cidr)
    except Exception:
        pass

tun["route_exclude_address"] = excl

# 规则层双保险：目标在排除网段内 -> direct
# 注意: 不要往规则里塞自定义字段（比如 _tun_excl）—— sing-box 会拒绝未知键，
#       check 失败后守护会回退到未合并的配置，规则就白加了。实测踩过。
rules = d.setdefault("route", {}).setdefault("rules", [])
target = set(excl)
rules[:] = [r for r in rules
            if not (r.get("outbound") == "direct" and "ip_cidr" in r
                    and set(r["ip_cidr"]) == target)]
pos = next((i for i, r in enumerate(rules) if r.get("action") == "hijack-dns"), len(rules))
if excl:
    rules.insert(pos, collections.OrderedDict([
        ("outbound", "direct"),
        ("ip_cidr", excl),
    ]))

json.dump(d, open(conf, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
PYEOF
}

prepare_conf() {
    local mtu
    mtu=$(/usr/bin/head -c 16 "$MTU_FLAG" 2>/dev/null | /usr/bin/tr -dc '0-9')
    case "$mtu" in ''|*[!0-9]*) mtu="" ;; esac

    if [ -n "$mtu" ] && [ "$mtu" -ge 576 ] && [ "$mtu" -le 9000 ]; then
        /usr/bin/sed "s/\"mtu\": [0-9]*/\"mtu\": $mtu/" "$CONF" > "$RUN_CONF" 2>/dev/null
        apply_excludes
        if "$SINGBOX" check -c "$RUN_CONF" >/dev/null 2>&1; then
            echo "mtu=$mtu excl=$(excl_count)"
            return
        fi
        log "自定义 MTU $mtu 生成的配置校验失败, 回退默认配置"
    fi

    /bin/cp "$CONF" "$RUN_CONF"
    apply_excludes
    if ! "$SINGBOX" check -c "$RUN_CONF" >/dev/null 2>&1; then
        log "合并排除清单后校验失败, 回退到未合并的配置"
        /bin/cp "$CONF" "$RUN_CONF"
        echo "mtu=default excl=FAILED"
        return
    fi
    echo "mtu=default excl=$(excl_count)"
}

excl_count() {
    /usr/bin/python3 - "$RUN_CONF" 2>/dev/null <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
t = next((i for i in d.get("inbounds", []) if i.get("type") == "tun"), None)
print(len((t or {}).get("route_exclude_address") or []))
PYEOF
}

SB_PID=""
TUN_ADDR=""
GUARD_OFF=0
BOUND_IF=""
BOUND_ADDR=""
BOUND_GW=""
BOUND_MAC=""
OFFLINE_SEEN=0

# 自检：WireGuard 段必须还走 utun*。
# 原则 29：TUN 下 ping / nc / curl time_connect 都是假信号，只能看 route get。
# 只告警、不改路由（那属于 arlab-nas 那一侧）。
# 运行期探针：TUN 就绪后每 ~12 秒从本机试一次国内/国外，只写日志、不做任何动作。
# 目的：下次再出现「v2rayN 测试正常但全电脑断网」时，日志里能直接看到是哪个方向坏、
# 持续多久（之前只有启动/停止记录，故障窗口内没有任何痕迹）。
PROBE_TICK=0
PROBE_STATE=""
PROBE_BAD_SINCE=0
PROBE_LAST=""
PROBE_FAIL_STREAK=0

# 清系统 DNS 缓存（负缓存/旧答案）：切网重建后、连续探针确认异常时调用。
flush_dns_cache() {
    /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
    /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
}

# 运行期探针：每 ~12 秒经 TUN 试 baidu / google / api.deepseek.com。
# 防抖策略：
#   - 单次超时放宽至 7s（兼容手机热点与住宅节点正常 RTT 波动）
#   - 连续失败 2 次才判定故障，避免单次瞬时抖动误报与误清缓存
#   - 全机正常、仅单条国外目标异常时跳过清 DNS 缓存，避免放大整机冷解析抖动
probe_net() {
    local cn=0 net=0 ds=0 r1="" r2="" r3="" dur=0 ok_cnt=0 flush_note=""
    r1=$(/usr/bin/curl -s -o /dev/null --max-time 7 -w '%{http_code}' https://www.baidu.com 2>/dev/null || true)
    r2=$(/usr/bin/curl -s -o /dev/null --max-time 7 -w '%{http_code}' https://www.google.com/generate_204 2>/dev/null || true)
    r3=$(/usr/bin/curl -s -o /dev/null --max-time 7 -w '%{http_code}' https://api.deepseek.com/anthropic/v1/messages 2>/dev/null || true)
    case "$r1" in ''|000) ;; *) cn=1 ;; esac
    case "$r2" in ''|000) ;; *) net=1 ;; esac
    case "$r3" in ''|000) ;; *) ds=1 ;; esac
    PROBE_LAST="baidu=${r1:-000} google=${r2:-000} deepseek=${r3:-000}"
    if [ "$cn" = "1" ] && [ "$net" = "1" ] && [ "$ds" = "1" ]; then
        if [ "$PROBE_STATE" = "bad" ]; then
            dur=$(( $(/bin/date +%s) - ${PROBE_BAD_SINCE:-0} ))
            log "网络探针恢复 (国内=ok 国外=ok deepseek=ok) 历时 ${dur}s"
        fi
        PROBE_STATE=ok
        PROBE_FAIL_STREAK=0
    else
        PROBE_FAIL_STREAK=$((PROBE_FAIL_STREAK + 1))
        if [ "$PROBE_FAIL_STREAK" -eq 1 ]; then
            PROBE_BAD_SINCE=$(/bin/date +%s)
        elif [ "$PROBE_STATE" != "bad" ]; then
            ok_cnt=$((cn + net + ds))
            if [ "$cn" = "0" ] || [ "$ok_cnt" -le 1 ]; then
                flush_dns_cache
                flush_note="已清 DNS 缓存"
            else
                flush_note="跳过清 DNS 缓存(仅单目标异常)"
            fi
            log "⚠ 网络探针连续 ${PROBE_FAIL_STREAK} 次失败 (国内=$cn 国外=$net deepseek=$ds) -> ${flush_note} | $PROBE_LAST | default_if=$(/sbin/route -n get default 2>/dev/null | awk '/interface:/{print $2}') | dns=$(/usr/sbin/scutil --dns 2>/dev/null | awk '/nameserver\[0\]/{printf "%s ", $3}' | sort -u)"
            PROBE_STATE=bad
        elif [ $((PROBE_TICK % 10)) -eq 0 ]; then
            log "⚠ 网络探针持续失败 (国内=$cn 国外=$net deepseek=$ds) | $PROBE_LAST"
        fi
    fi
    PROBE_TICK=$((PROBE_TICK + 1))
}

check_wg_route() {
    local dev
    dev=$(/sbin/route -n get 192.168.99.1 2>/dev/null | awk '/interface:/{print $2}')
    case "$dev" in
        utun*) log "WireGuard 段自检通过: 192.168.99.1 -> $dev" ;;
        "")    log "⚠ WireGuard 段自检: 192.168.99.1 无路由（WireGuard 可能没启动）" ;;
        *)     log "⚠ WireGuard 段自检失败: 192.168.99.1 -> $dev（应为 utun*；检查 route_exclude_address 是否混入 192.168.99.0/24）" ;;
    esac
}

# 提升代理与隧道数据面进程优先级（sing-box / xray / wireguard-go），避免高 CPU 负载时被饿死。
# 仅在 nice != -10 或 pri < 31 时执行 renice/taskpolicy，日常轮询零额外开销。
boost_pid() {
    local pid="$1" ni="" pri=""
    [ -n "$pid" ] || return 0
    read -r ni pri <<EOF
$(/bin/ps -o ni=,pri= -p "$pid" 2>/dev/null || true)
EOF
    [ -n "$ni" ] || return 0
    if [ "$ni" != "-10" ] || [ "${pri:-0}" -lt 31 ]; then
        /usr/bin/renice -n -10 -p "$pid" >/dev/null 2>&1 || true
        /usr/sbin/taskpolicy -B -t 0 -l 0 -p "$pid" >/dev/null 2>&1 || true
    fi
}

boost_proxy_priority() {
    local p
    [ -n "$SB_PID" ] && boost_pid "$SB_PID"
    for p in $(/usr/bin/pgrep -x xray 2>/dev/null || true) $(/usr/bin/pgrep -x wireguard-go 2>/dev/null || true); do
        boost_pid "$p"
    done
}

sync_routes() {
    local err
    if ! err=$(/usr/bin/python3 "$GUARD" sync "$EXCL_CONF" 2>&1); then
        log "断流路由同步失败: ${err:-unknown}，稍后重试"
        return 1
    fi
    return 0
}

start_tun() {
    local info iface addr gw mac err
    [ -n "$SB_PID" ] && stop_tun restart
    info=$(prepare_conf)
    /usr/sbin/chown root:wheel "$RUN_CONF" 2>/dev/null
    /bin/chmod 644 "$RUN_CONF" 2>/dev/null
    if ! /bin/cp "$RUN_CONF" "$EXCL_CONF" ||
       ! err=$(/usr/bin/python3 "$GUARD" prepare "$RUN_CONF" 2>&1) ||
       ! "$SINGBOX" check -c "$RUN_CONF" >>"$LOG" 2>&1; then
        log "准备 sing-box 配置失败: ${err:-check failed}"
        return 1
    fi
    sync_routes || return 1

    TUN_ADDR=$(/usr/bin/python3 -c 'import json,sys; print(next(i for i in json.load(open(sys.argv[1]))["inbounds"] if i["type"] == "tun")["address"][0].split("/")[0])' "$RUN_CONF") || return 1
    # 在实际重建窗口查内核决定，不向测试地址发包。
    if /sbin/route -n get 1.1.1.1 2>/dev/null | grep -q 'flags:.*BLACKHOLE' &&
        /sbin/route -n get -inet6 2606:4700:4700::1111 2>/dev/null | grep -q 'flags:.*BLACKHOLE'; then
        echo blocked > "$GAP_CHECK"
    else
        echo other-route > "$GAP_CHECK"
        log "重建窗口测试地址未全部命中黑洞，请检查其他 VPN 的更具体路由"
    fi
    read -r iface addr gw mac <<EOF
$(read_net_snapshot)
EOF
    "$SINGBOX" run -c "$RUN_CONF" >>"$LOG" 2>&1 &
    SB_PID=$!
    for _ in {1..20}; do
        if sb_alive; then
            # 记启动前的快照，启动期间再次切网也会被本循环或 dnsguard 察觉。
            BOUND_IF="$iface"
            BOUND_ADDR="$addr"
            BOUND_GW="$gw"
            BOUND_MAC="$mac"
            OFFLINE_SEEN=0
            echo "$iface $addr $gw $mac" > "$BOUND_STATE.new" && /bin/mv -f "$BOUND_STATE.new" "$BOUND_STATE"
            boost_proxy_priority
            log "TUN 已就绪 sing-box pid=$SB_PID ($info net=$iface/$addr/$gw)"
            check_wg_route
            # 切网前后那次解析失败会被 macOS 负缓存；重建完成立刻清一次，别等应用踩到。
            flush_dns_cache
            log "重建后已清系统 DNS 缓存"
            # TUN 就绪后再唤醒 dnsguard 纠偏新网络的 on-link DNS，切勿在 stop_tun 期间唤醒
            /bin/launchctl kickstart -k system/com.local.v2rayn-dnsguard 2>/dev/null || true
            return 0
        fi
        kill -0 "$SB_PID" 2>/dev/null || break
        sleep 0.5
    done
    log "sing-box 或 TUN 接口未就绪，稍后重试"
    stop_tun restart
    return 1
}

# $1 = "exit" 时表示代理真正下线，需要唤醒 dnsguard 还原 DNS；
# $1 = "restart" / "signal" 时黑洞保持武装且不唤醒 dnsguard，避免竞态。
stop_tun() {
    local mode="${1:-restart}"
    if [ -n "$SB_PID" ] && kill -0 "$SB_PID" 2>/dev/null; then
        kill "$SB_PID" 2>/dev/null
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$SB_PID" 2>/dev/null || break
            sleep 0.5
        done
        kill -9 "$SB_PID" 2>/dev/null
        log "TUN 已停止 sing-box pid=$SB_PID (mode=$mode)"
    fi
    SB_PID=""
    /bin/rm -f "$BOUND_STATE"
    if [ "$mode" = "exit" ]; then
        # 代理下线并撤掉保护后立刻通知 dnsguard 还原系统 DNS，避免等 30 秒轮询
        /bin/launchctl kickstart -k system/com.local.v2rayn-dnsguard 2>/dev/null || true
    fi
}

cleanup() {
    log "收到退出信号, 停止 sing-box (黑洞路由保持武装防泄漏)"
    stop_tun signal
    exit 0
}
trap cleanup TERM INT

log "=== v2rayn-tun 守护启动 ==="

while true; do
    if tun_wanted; then
        GUARD_OFF=0
        if sb_alive; then
            read -r cur_if cur_addr cur_gw cur_mac <<EOF
$(read_net_snapshot)
EOF
            if [ "$cur_if" = "offline" ] || [ "$cur_addr" = "-" ] || [ "$cur_gw" = "-" ]; then
                if [ "$OFFLINE_SEEN" = "0" ]; then
                    log "默认出口离线，保持黑洞路由武装等待恢复"
                fi
                OFFLINE_SEEN=1
                sync_routes || true
            else
                need_rebuild=0
                reason=""
                if [ "$OFFLINE_SEEN" = "1" ]; then
                    need_rebuild=1
                    reason="离线后恢复 ($cur_if/$cur_addr/$cur_gw)"
                elif [ -n "$BOUND_IF" ] && { [ "$cur_if" != "$BOUND_IF" ] || [ "$cur_addr" != "$BOUND_ADDR" ] || [ "$cur_gw" != "$BOUND_GW" ]; }; then
                    need_rebuild=1
                    reason="网络变化 $BOUND_IF/$BOUND_ADDR/$BOUND_GW -> $cur_if/$cur_addr/$cur_gw"
                elif [ "$BOUND_MAC" != "-" ] && [ -n "$BOUND_MAC" ] && [ "$cur_mac" != "-" ] && [ "$cur_mac" != "$BOUND_MAC" ]; then
                    need_rebuild=1
                    reason="同网段网关切换 MAC $BOUND_MAC -> $cur_mac"
                fi
                if [ "$need_rebuild" = "1" ]; then
                    # 给 DHCP/路由表 1 秒收敛，再原地重建 sing-box（全程黑洞保持武装，零泄漏）
                    sleep 1
                    log "$reason -> 原地重建 TUN"
                    start_tun || sleep 2
                else
                    # 持续同步节点与内网旁路，并确保新拉起的 xray 也保持高优先级
                    sync_routes || true
                    boost_proxy_priority
                    # 每 4 次轮询（POLL=3，约 12 秒）探一次国内/国外，只记日志
                    if [ $((PROBE_TICK % 4)) -eq 0 ]; then
                        probe_net
                    else
                        PROBE_TICK=$((PROBE_TICK + 1))
                    fi
                fi
            fi
        elif /usr/bin/python3 "$GUARD" arm; then
            start_tun || sleep 2
        fi
    elif [ "$GUARD_OFF" = 0 ]; then
        [ -n "$SB_PID" ] && stop_tun restart
        if /usr/bin/python3 "$GUARD" off; then
            GUARD_OFF=1
            log "已撤掉 TUN 与内核兜底路由"
            /bin/launchctl kickstart -k system/com.local.v2rayn-dnsguard 2>/dev/null || true
        else
            log "⚠ 撤掉内核兜底路由失败，稍后重试"
        fi
    fi
    sleep "$POLL"
done
