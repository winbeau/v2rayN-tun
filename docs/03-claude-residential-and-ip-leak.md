# 03 · Claude 家宽防线与防真实 IP 泄漏

> **一句话**：Claude 风控看的是「矛盾」（真实中国 IP、IP 跳变、机房段、DNS/WebRTC 泄漏），不是单一伪装；本机通过 6 层防线把 Claude 流量锁死在纯净住宅出口上。

*(合并自原 docs 13 / 16 / 17 / 19 / 22)*

## 1. 当前 6 层防线（一键核验）

```bash
python3 scripts/harden-claude-residential.py check   # 只读核验全部 6 层
sudo python3 scripts/harden-claude-residential.py apply  # 加固线上 sing-box config.json
```

| 层 | 机制 | 防止什么 |
|---|---|---|
| 1 | **v2rayN 活跃节点校验** | 误选 CN2 娱乐节点或机房 VPS（`check` 与 `tun-toggle.sh status` 显式标红警告） |
| 2 | **xray 第 2 层禁国内直连** | 路由必须选中 `V4-禁直连(TUN 专用)`（`make-routing-profile.py` 生成），无 `geoip:cn`/`geosite:cn` 直连，第 1 层漏网也 fail-closed |
| 3 | **sing-box 第 1 层置顶规则** | `anthropic.com` / `claude.ai` / `claude.com` / `clau.de` / `claudeusercontent.com` 以及 `process_path_regex`（`.*SunBrowser\.app.*`、`.*/claude(\.exe)?$`、`.*/Claude\.app/.*`）置顶强制走 `remote-dns-1` + `proxy`，优先级高于所有国内直连规则 |
| 4 | **内核 4 条 `/1` 黑洞** | `0.0.0.0/1`、`128.0.0.0/1`、`::/1`、`8000::/1` → `lo0 BLACKHOLE`，切 Wi-Fi / 断网 / TUN 重建 1–3 秒窗口零直连泄漏；`::/0 reject` 彻底禁 IPv6 |
| 5 | **客户端防呆与禁自动 fail-open** | `dnsguard.sh` 永不自动撤 TUN；`quit-guard` 防误按 Cmd+Q；`_clients_guard.py` 覆盖 `AdsPower Global` / `SunBrowser` / `claude` / `claude.exe` / `Claude`；`sleep-guard.sh` 合盖不断网 |
| 6 | **实测出口一致性** | `TUN` 与 `SOCKS 127.0.0.1:10808` 出口 IP 必须一致且为目标家宽 IP |

## 2. 两层国内直连定位法

本项目存在两层路由（sing-box + xray），只改一层会导致泄漏纹丝不动。定位哪一层在直连：

```bash
curl -s --noproxy '*' https://ip.3322.net                # 走 TUN（第 1 + 2 层）
curl -s -x socks5h://127.0.0.1:10808 https://ip.3322.net # 绕过 TUN，直测第 2 层 xray
```

- 两条都报真实 IP → 第 2 层 xray 还在绕过大陆（需在 v2rayN 选 `V4-禁直连(TUN 专用)`；注：DB 里决定选中状态的是 `RoutingItem.IsActive`，不是 `guiNConfig.json` 里永远为 `null` 的 `RoutingBasicItem.RoutingIndexId`）。
- 只有第 1 条报真实 IP → 第 1 层 sing-box 规则放行了直连。
- **按进程匹配必须写真正发起连接的二进制**：Chromium 系浏览器发请求的是 `SunBrowser.app` 下的 Helper 进程，Claude Code (nvm) 实际二进制是 `claude.exe`，因此统一用 `process_path_regex` 覆盖。

> **关于国内直连的取舍**：当前普通进程国内目标走 `direct`（直连）、国外走住宅 `proxy`；而 Claude 域名与 `SunBrowser` / `claude` / `Claude` 进程全部强制走 `proxy` + `remote-dns-1`，兼顾日常国内速度与 Claude 零国内直连/WebRTC STUN 泄漏。早期曾把全部国内流量改走日本节点（`cn-via-jp`/`jp-dns`），已于 2026-11-20 移除简化。

## 3. Claude 风控调研要点（含证伪）

- **真正触发风控的信号**：真实中国 IP 泄漏（切网窗口、休眠唤醒、误关代理、国内 STUN/WebRTC）、IP 类型为数据中心/共享机场、时区/语言/时钟与出口 IP 明显矛盾、高频切换地区或异常支付环境。
- **证伪谣言**：流传的「Claude Code 隐写标记（147 域名 + XOR 91 + 零宽 Unicode）」经反汇编二进制验证**字面量全部不存在** —— 细节具体不代表真实，所有结论必须实测且带阳性对照。

## 4. 怎么鉴别出口是不是真住宅 IP

**不要轻信 `ip-api` 的 ISP 字段或 `hosting=false`**（只说明不在已知机房黑名单里）。按可靠度排序：

1. **BGP / ASN 宣告**（路由事实，如 `bgp.he.net` / `ipinfo` ASN）：确认实际宣告方是否为 ISP 家宽段，而非机房广播。
2. **whois / RDAP 归属**：核对网段所有者与类型。
3. **PTR 反向解析**（区分住宅 / 企业专线 / 机房的关键）：空 PTR 或家宽动态格式多为住宅，`xxx.company.com` 多为企业专线，云厂商域名是机房。
4. **⚠️ 严禁在 TUN 下用 `ping` / `nc -z` / `curl time_connect` 测节点延迟或通断**：TUN 下这些都是 sing-box 本地回包的假信号（0.3ms / 全端口成功），必须起独立客户端或 `--interface en0` 走物理网卡测，且先用不存在目标做阳性对照。
