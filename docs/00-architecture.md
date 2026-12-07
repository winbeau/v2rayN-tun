# 00 · 整体架构

> **一句话**：v2rayN 只做节点管理与第 2 层转发，独立的 root `sing-box` 守护接管系统 TUN；本机零系统代理、零环境变量，4 条内核 `/1` 黑洞保证切网与重建期间零泄漏。

## 数据流与两层路由

```
  应用流量
     │
     ├─ 排除网段 (10/8 校园网、活跃节点 /32) ──────────► en0 直连 (不进 TUN)
     ├─ WireGuard (192.168.99/24) / EasyConnect (/16) ─► 各自 utun (最长前缀胜出)
     │
     ▼ 其余默认流量（4 条 /1 内核黑洞兜底防泄漏）
  ┌──────────────────────────────────────────────────────────┐
  │ 第 1 层：sing-box (root LaunchDaemon, utun* 172.19.0.1)  │
  │  1. ::/0 ──► reject（彻底禁 IPv6 防泄漏）                  │
  │  2. Claude 域名 + SunBrowser/claude 进程 ──► proxy       │
  │  3. 国内例外/geoip-cn/geosite-cn ──► direct              │
  │  4. 其余国外 ──► proxy (socks5 127.0.0.1:10808)          │
  └──────────────────────────┬───────────────────────────────┘
                             ▼
  ┌──────────────────────────────────────────────────────────┐
  │ 第 2 层：xray (v2rayN, 路由「V4-禁直连(TUN 专用)」)        │
  │  仅 private 直连，其余 0-65535 全部 ──► 住宅节点 (家宽 IP) │
  └──────────────────────────────────────────────────────────┘
```

- **两层必须一致**：第 1 层决定国内直连与 Claude 强制代理，第 2 层（xray）不设 `geoip:cn`/`geosite:cn` 直连，兜底 fail-closed（详见 [03 Claude 家宽防线](03-claude-residential-and-ip-leak.md)）。
- **多隧道共存原则**：谁赢看**最长前缀**，不看网段大小；接口编号（`utun5/6/7`）每次重启都会变，脚本一律动态探测。
- **切网与重启期间**：内核 4 条 `/1` 黑洞（`0.0.0.0/1`、`128.0.0.0/1`、`::/1`、`8000::/1` → `lo0 BLACKHOLE`）始终武装，`run-tun.sh` 3 秒内原地重建 `sing-box` 并同步旁路，全程零直连窗口。

## 运行组件

| 组件 | 级别 | 职责 | 开关 |
|---|---|---|---|
| `com.local.v2rayn-tun` | system | 维护 4 条内核黑洞、托管 `sing-box`、3 秒切网原地重建、同步节点/内网旁路 | `v2rayN` 启停 / `tun-toggle.sh` |
| `com.local.v2rayn-dnsguard` | system | 纠正 on-link DNS 污染、切网兜底重启、意外卸载自愈拉起（永不自动 `bootout`） | 自动 |
| `com.local.v2rayn-sleepguard` | system | 合盖不休眠（`disablesleep=1`）+ 空闲超时过热保护 | `no-sleep-timeout` |
| `com.local.v2rayn-quitguard` | gui | 按键层拦截 `Cmd+Q`（按住满 8 秒才退出 v2rayN） | 辅助功能授权 |
| `com.local.v2rayn-subserver` | gui | 本地 `127.0.0.1:18080` 把 Clash 订阅转为 v2rayN 自动更新订阅 | 自动 |
| `com.local.github-proxy` | gui | 独立 `127.0.0.1:1090` CN2 出口，专供 `github.com` 绕开住宅线丢包 | `github-via-node.sh` |
| `com.local.expose-ssh` | gui | 经跳板机反向暴露本机 SSH，带对端 banner 验收自愈 | `expose-ssh.sh` |

## 关键文件与日常命令

| 文件 | 作用 |
|---|---|
| `config/sing-box.json` | 首次安装模板（与线上配置结构一致） |
| `/usr/local/libexec/v2rayn-tun/config.json` | 线上分流配置（升级守护时保留） |
| `/usr/local/libexec/v2rayn-tun/config.run.json` | 每次启动动态生成的配置（合并 MTU、排除网段、活跃节点 IP 与 `/2+` 捕获前缀） |
| `~/.v2rayn-tun/tun-exclude.txt` | 用户自定义排除网段（如校园网 `10.0.0.0/8`；**勿放** WireGuard 段 `192.168.99.0/24`） |
| `/etc/newsyslog.d/v2rayn-tun.conf` | 日志体积上限（50MB × 3，bzip2），不随 macOS 更新丢失 |

```bash
# 安装 / 仅更新守护（保留线上节点与配置）
sudo ./install.sh
sudo ./install.sh --guards-only

# 一键核验 Claude 家宽 6 层防线 & 安全开关
python3 scripts/harden-claude-residential.py check
./scripts/tun-toggle.sh status
sudo ./scripts/tun-toggle.sh restart
sudo ./scripts/tun-toggle.sh off        # 显式撤 TUN + 4 条黑洞（先检查 Claude/AdsPower）
```
