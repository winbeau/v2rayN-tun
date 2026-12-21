# 技术风险登记表

> 更新于 2026-12-21。聚焦当前线上架构的实际技术风险与已闭环项（用法、支付、注册环境不在本文范围）。

## 当前风险清单

| # | 风险 | 现状 | 严重度 | 处置 / 预案 |
|---|---|---|---|---|
| 1 | **v2rayN 误切到非住宅节点** | 订阅里同时有住宅节点和 CN2 娱乐节点/VPS；误切后 Claude 会走机房 IP | ★★★ | `harden-claude-residential.py check` 与 `tun-toggle.sh status` 自动标红提示；用 Claude 前核对节点名 |
| 2 | **退出 v2rayN 后裸连** | 退出 v2rayN 后 TUN 与 4 条黑洞撤销；此时再开 Claude 无保护 | ★★★ | `quit-guard`（按住 Cmd+Q 8 秒防误退）+ `tun-toggle.sh off` 先过 `_clients_guard.py` |
| 3 | **住宅节点单点 / 校园网封入口** | 住宅入口可能被校园网临时封锁或单线波动 | ★★ | 断联时**保持黑洞阻断不泄漏**；确认本地封锁后启 `./scripts/node-jump.sh on` 绕跳板机（出口 IP 不变） |
| 4 | **xray 崩溃不自动拉起** | `kill -9` 后 `10808` 下线，所有境外流量阻断（安全但需手动恢复） | ★★ | 设计上不擅自操作 v2rayN，显式可见且 fail-closed |
| 5 | **EasyConnect 升级可能改变 DNS 行为** | 当前国内 DNS 走 AliDNS TCP 53 + `newsyslog.d` 限流已规避环路与爆盘 | ★ | 见 [02 切网与内网共存](02-network-switch-and-tun-stability.md) |
| 6 | **商业节点未知 SNI 屏蔽 / 目标定向不通** | 已处理 `excalidraw.com` 与 `github.com`（`github-via-node.sh`） | ★ | 按 [04 节点排查](04-node-and-network-triage.md) 做「目标 × 出口」矩阵 |
| 7 | **订阅转换服务单点** | `sub-server.py` 挂了会导致更新失败，已有节点不受影响 | ★ | 已内置 `~/.v2rayn-tun/subcache/` 缓存兜底 |
| 8 | **本机编译/下载打满热点 → 假断网** | `cargo`/`rustc` 满核 + 热点满速下载会打爆 `utun` 队列，探针会误报 | ★ | 见 [02 §4](02-network-switch-and-tun-stability.md)：Cargo 并发硬限 4；探针 7s 超时 + 连续失败 2 次才动作 |

## 已闭环的高危项（不要再走回头路）

| 项 | 现状与依据 |
|---|---|
| **切 Wi-Fi / 重建窗口直连泄漏** | 4 条内核 `/1` 黑洞全程武装 + `run-tun.sh` 3 秒原地重建；`GAP_CHECK=blocked` 实测通过 |
| **自动 `fail-open` 黑洞死锁** | 已于 2026-12-07 彻底移除自动 `bootout`；单测强制锁定 `dnsguard.sh` 禁止 `bootout` |
| **Claude / SunBrowser 国内直连与 STUN 泄漏** | 第 1 层置顶 `anthropic.com`/`claude.ai` + `SunBrowser.app`/`claude(.exe)`/`Claude.app` → `proxy` & `remote-dns-1`；第 2 层 xray 禁国内直连 |
| **IPv6 泄漏** | `::/0 → reject` + `::/1` & `8000::/1` 黑洞 + DNS `ipv4_only`；`curl -6` 实测 `000` 阻断 |
| **日志撑爆磁盘** | 线上 `log.level = warn` + `/etc/newsyslog.d/v2rayn-tun.conf`（50MB × 3，不随系统更新丢失） |
| **系统代理 / 环境变量污染** | `scutil --proxy` 全 `0`，shell 零代理变量 |

## 一键复检

```bash
python3 scripts/harden-claude-residential.py check   # 6 层防线全检
./scripts/tun-toggle.sh status                       # TUN / 黑洞 / 节点 / 出口
```
