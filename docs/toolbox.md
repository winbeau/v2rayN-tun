# 排查与运维工具箱

> 本项目实战高频命令速查。每一条都是排障或验收时实际用过的。

## 1. 日常体检与开关

```bash
# Claude 家宽 6 层防线一键核验（节点 / xray / sing-box / 黑洞 / 轮转 / 出口）
python3 scripts/harden-claude-residential.py check

# TUN 状态与安全控制（off 会先查客户端并撤净 4 条黑洞，不死锁）
./scripts/tun-toggle.sh status
sudo ./scripts/tun-toggle.sh restart
sudo ./scripts/tun-toggle.sh off          # 退回纯直连
sudo ./scripts/tun-toggle.sh on           # 恢复保护

# 校园网封住宅入口时走跳板机（v2rayN 保持真实地址，出口 IP 不变）
./scripts/node-jump.sh on|off|status

# GitHub 专用 CN2 出口 & 公网 SSH 反向隧道
./scripts/github-via-node.sh on|off|status
./scripts/expose-ssh.sh status|heal
```

## 2. 验证分流规则（`.srs` 必须带 `-f binary`）

```bash
SB=/usr/local/libexec/v2rayn-tun/sing-box
R=/usr/local/libexec/v2rayn-tun/rules

$SB rule-set match -f binary "$R/geoip-cn.srs" 183.47.121.90
$SB rule-set match -f binary "$R/geosite-cn.srs" qq.com
```

> 漏掉 `-f binary` 会把二进制 `.srs` 当 JSON 解析，导致全部判定为未命中。

## 3. 绕过 TUN 做对照 & 源端口比对 ⭐

```bash
# 强制走物理网卡（IP_BOUND_IF，完全跳过 TUN 与路由表）
curl -vsk -o /dev/null --interface en0 --max-time 12 \
     --resolve <SNI>:443:<节点IP> https://<SNI>/

# 绕过 sing-box 直测第 2 层 xray（分离第 1 层 vs 第 2 层问题）
curl -s --noproxy '*' https://ip.3322.net
curl -s -x socks5h://127.0.0.1:10808 https://ip.3322.net

# 固定 IP 只换 SNI，判断是否被商业节点按 SNI 屏蔽
curl -k --resolve '<sni>:443:<ip>' https://<sni>
```

**判断单条连接真实路径（源端口比对法）**：连上目标保持住，用 `netstat -an -f inet | grep <目标IP>` 看 `ESTABLISHED` 记录 —— 本地地址为 `<en0 IP>` 说明走 `direct`，否则走代理。（**不要用 `lsof`**，普通用户看不到 root `sing-box` 的 fd。）

> ⚠️ **TUN 下 `ping` / `nc -z` / `curl time_connect` 全是假信号**（sing-box 本地直接回包）。测真实通断必须走物理网卡并带阳性对照。

## 4. 切网、DNS、黑洞与路由检查

```bash
# 查 4 条内核黑洞与重建窗口验收记录
/usr/bin/python3 /usr/local/libexec/v2rayn-tun/route-guard.py status
cat /var/run/v2rayn-tun.gap-check
cat /var/run/v2rayn-tun.bound

# 查特定目标实际命中的内核路由（Anthropic / 节点 / 校园网 / WireGuard）
route -n get 160.79.104.10
route -n get 10.109.68.1
route -n get 192.168.99.1

# 查 DNS 是否回落到同网段 on-link（出现同网段地址 = 绕过 TUN 被污染）
scutil --dns | grep -E "resolver|nameserver|if_index"
networksetup -getdnsservers Wi-Fi
dig +short AAAA www.google.com          # 期望：空

# 查 sing-box 出站绑定失效
grep "can't assign requested address" /var/log/v2rayn-tun.log | tail -20
```

## 5. launchd、TCC 与节点连接状态

```bash
# launchd 服务状态（周期性任务 state = not running 属正常，看 runs 与 last exit code）
launchctl print system/com.local.v2rayn-tun
launchctl print system/com.local.v2rayn-dnsguard

# Cmd+Q 拦截器签名与 TCC 排错
codesign -d -r- /usr/local/libexec/v2rayn-tun/quit-guard
log show --last 20m --predicate 'subsystem == "com.apple.TCC"' --style compact | grep -i quit-guard
killall universalAccessAuthWarn

# 看节点真实连接状态与核心拒连日志
netstat -an -f inet | grep <节点IP>       # CLOSING + Send-Q > 0 = 不通
tail -30 ~/Library/Application\ Support/v2rayN/guiLogs/$(date +%Y-%m-%d).txt

# 分段拆解延迟（DNS / TCP / TLS / TTFB，串行测、取最小值）
curl -s -o /dev/null -w "dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer}\n" \
     --noproxy '*' --max-time 20 https://example.com
```

## 6. 附：上游证书过期时的本地 TLS 中转（`codex-tls-relay`）

上游 API 中转证书过期时，可由 `/usr/local/libexec/codex-tls-relay.py`（`com.local.codex-tls-relay`）在 `127.0.0.1:18443` 做单域名自签中转：单向结束用 `shutdown(SHUT_WR)` 半关闭、改写 `Host` 头防 CDN `456`、GUI 环境变量用不带 `sudo` 的 `launchctl setenv`。

```bash
sudo tail -f /var/log/codex-tls-relay.log
sudo launchctl bootout system/com.local.codex-tls-relay
```
