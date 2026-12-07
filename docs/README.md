# 文档索引

> 本目录由早期 30 篇按时间累积的排查日志精简合并而来，按主题封装为 **9 篇现役文档**（完整历史仍在 `git log` 中保留）。

| 文档 | 主题 | 一句话定位 |
|---|---|---|
| [00-architecture.md](00-architecture.md) | 整体架构 | 两层路由、多隧道共存、守护组件与配置文件总览 |
| [01-macos-install-and-daemons.md](01-macos-install-and-daemons.md) | 安装、守护与 Cmd+Q 保护 | Gatekeeper/签名、免密 TUN 原理、IPv6/on-link DNS、`bootout` 竞态与 `quit-guard` TCC 坑 |
| [02-network-switch-and-tun-stability.md](02-network-switch-and-tun-stability.md) | 切网自愈与黑洞死锁教训 | 3 秒原地切网重建、禁用自动 `fail-open` 复盘、TUN 内网排除与 WireGuard/EasyConnect 共存 |
| [03-claude-residential-and-ip-leak.md](03-claude-residential-and-ip-leak.md) | Claude 家宽防线与防泄漏 | 6 层家宽核验、两层直连定位法、Claude 风控调研（含证伪）与 whois/BGP/PTR 住宅鉴别 |
| [04-node-and-network-triage.md](04-node-and-network-triage.md) | 节点故障与本地封锁排查 | 三层隔离、SNI 屏蔽、官方静默改参数、TLS 间歇 RST、校园网跳板 `node-jump` 与 GitHub 专口 |
| [05-subscriptions-and-vps.md](05-subscriptions-and-vps.md) | 订阅转换与自建 VPS | Clash 订阅转 v2rayN (`sub-server.py`)、VPS BBR 调优、REALITY (`target`) 与 Hysteria2 真实证书 |
| [06-expose-ssh.md](06-expose-ssh.md) | 公网 SSH 反向隧道 | `expose-ssh.sh` 结构、对端 `SSH-2.0-` banner 验收与定时自愈 |
| [risk-register.md](risk-register.md) | 技术风险登记表 | 当前剩余风险、已闭环高危项与一键复检命令 |
| [toolbox.md](toolbox.md) | 排查与运维工具箱 | 高频实战命令速查（规则匹配、绕 TUN 对照、路由/DNS/TCC/延迟排查） |
