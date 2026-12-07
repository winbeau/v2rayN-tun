> **一句话**：自动 `fail-open` 用 `launchctl bootout` 撤掉 TUN，却留下 `route-guard.py` 的 4 条 `/1` 内核黑洞路由，导致切 Wi-Fi 后 14 秒全网死锁、重启 TUN 无效、只有重启电脑才好。

# 30. 校园网切 Wi-Fi 全网黑洞死锁与家宽防线加固

## 现象（2026-12-06 ~ 12-07）

- 校园网（`10.110.x.x`）与实验室路由（`192.168.5.x`）之间切换 Wi-Fi 后全网断连（国内外都不通）
- 重启 TUN（`launchctl kickstart -k`）无效，退出 v2rayN 无效，**只有关机重启恢复**

## 根因链条（日志实证）

| # | 根因 | 后果 |
|---|---|---|
| 1 | **`bootout` 留黑洞** | `run-tun.sh` 收到 `SIGTERM` 故意保留 4 条 `/1` 黑洞防重启泄漏；`dnsguard.sh` 自动 `bootout` 后 `utun` 消失但黑洞永驻内核 → 全网丢包、恢复探针 `baidu.com` 永不通、`kickstart` 找不到服务、退 v2rayN 无人执行 `route-guard off` |
| 2 | **14 秒自杀竞态** | 切网时 `dnsguard` 先探测失败记 `down 1` 再 `kickstart`；`stop_tun()` 立刻反踢 `dnsguard`，重建瞬间二次探测超时（`N=2`）直接 `bootout` 处死 TUN |
| 3 | **Claude 防护漏口** | `pgrep -x AdsPower` 不匹配本机真实进程名 `AdsPower Global`；Claude Code 实际二进制为 `claude.exe`；线上 `config.json` 缺少置顶的 `anthropic.com`/`claude.ai` 与 `SunBrowser.app` 规则 |
| 4 | **同网段换路由 & 日志失控** | 多路由器共用 `192.168.5.1`（不同 MAC）且离线回连同 IP 不触发重绑；`/etc/newsyslog.conf` 被系统更新覆盖 + `log.level=info` 使日志涨至 1.8 GB |

## 封装与修复

1. **永不自动 `fail-open`（[dnsguard.sh](../daemon/dnsguard.sh)）**
   - 删除自动 `bootout`；若 `v2rayN` 运行中且未手动关闭而守护意外卸载，自动 `bootstrap` 拉起。
   - 追踪 `接口 + IP + 网关 + 网关 MAC`，防抖降至 15 秒。
2. **3 秒原地切网自愈、全程黑洞武装（[run-tun.sh](../daemon/run-tun.sh) / [route-guard.py](../daemon/route-guard.py)）**
   - 检测 `iface/IP/gw/gw_mac` 变化及 `offline → online` 跳变，1 秒收敛后原地重建 `sing-box` 并同步旁路；仅在 `TUN 已就绪` 后唤醒 `dnsguard` 修 DNS。
   - 自动把 `v2rayN` 当前活跃节点 IP 合并进旁路（非 `jump` 模式）；单条路由 `add` 暂态失败回滚不饿死其余旁路。
3. **Claude 永远走家宽 + 一键核验（[harden-claude-residential.py](../scripts/harden-claude-residential.py)）**
   - DNS 与路由置顶 `anthropic.com`/`claude.ai`/`claude.com`/`clau.de`/`claudeusercontent.com` 与 `process_path_regex`（`SunBrowser.app`、`claude(.exe)`、`Claude.app`）→ `remote-dns-1` + `proxy`。
   - 清理重复规则与 WireGuard 冲突段 `192.168.99.0/24`，日志降为 `warn`，轮转规则迁入 `/etc/newsyslog.d/v2rayn-tun.conf`。
4. **安全开关（[tun-toggle.sh](../scripts/tun-toggle.sh) / [_clients_guard.py](../scripts/_clients_guard.py)）**
   - 补全 `AdsPower Global` / `claude.exe` / `SunBrowser` / `Claude` 检测；`off` 通过 `/var/run/v2rayn-tun.manual-off` 并确保 `route-guard.py off` 撤净黑洞；新增 `restart`。

## 日常运维命令

```bash
python3 scripts/harden-claude-residential.py check   # 6 层防线一键核验
./scripts/tun-toggle.sh status                       # 查看 TUN / 黑洞 / 节点 / 出口
sudo ./scripts/tun-toggle.sh restart                 # 安全重建 TUN（黑洞全程武装）
sudo ./scripts/tun-toggle.sh off                     # 显式退回纯直连（先检客户端再撤黑洞）
```
