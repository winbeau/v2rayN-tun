# 排查文档

本项目从「v2rayN 打不开」一路做到「TUN 模式托管」的全部排查记录。

记录重点是**走过的弯路**：每篇写明「当时怎么想的、为什么错、怎么纠正」。结论会过时，误判的模式不会。

> 看整体逻辑先读 [00 整体架构](00-architecture.md)；看当前风险读 [18 风险登记表](18-risk-register.md)。

| # | 主题 | 一句话（教训）|
|---|---|---|
| [01](01-gatekeeper.md) | v2rayN 报「已损坏，应移到废纸篓」 | 隔离标记与签名损坏是**两个独立问题**，只修一个不够。 |
| [02](02-dock-and-passwordless-tun.md) | Dock 常驻 + TUN 免密 | v2rayN 把「每次必须输密码」写死在源码里 —— 改用独立 root 守护进程绕开。 |
| [03](03-login-item-ipv6-dns.md) | 登录项 + 假 IPv6 + DNS 污染 | `hijack-dns` 拦不住**同网段**的 DNS；假 IPv6 会把它引到错误的解析器。 |
| [04](04-network-switch-bugs.md) | 网络切换引发的两个真实 bug | 长驻进程「启动时探测一次」= 定时炸弹；`stop_tun` 里的 kickstart 会造成无限重建。 |
| [05](05-wechat-lag.md) | 微信卡顿排查（三次错误结论） | **空日志 ≠ 没有事件** —— 三次错误结论都源于此。 |
| [06](06-github-slow.md) | GitHub 访问慢（含一次把服务搞断的失误） | 延迟与吞吐要分开查；本文含一次把服务搞断的失误。 |
| [07](07-repo-and-bootout-race.md) | 建仓与 install.sh 的 bootout 竞态 | `launchctl` 的 `bootout`/`bootstrap` **不是同步的**。 |
| [08](08-node-failure-triage.md) | 节点故障的分层定位 | 先证明问题不在本地，再往外查 —— 端口 → TUN → DNS → 节点。 |
| [09](09-vps-tuning.md) | VPS 服务端调优与 Cloudflare 优选 IP | CDN 前置的节点，故障点可能在 CDN 而不在 VPS。 |
| [10](10-reality-setup.md) | 在自建服务器上启用 Reality + XTLS-Vision | 旧配置的 `dest` 已被**静默改名**为 `target`。 |
| [11](11-hysteria2-real-cert.md) | 修复 Hysteria2 节点（换真实证书） | QUIC 无法躲在 CDN 后面；TCP-in-TCP 是隐形税。 |
| [12](12-quit-guard.md) | 误按 Cmd+Q 保护（quit-guard） | 三次推倒重做，每次都因为一个更基础的前提假设错了 —— 前提错比实现错更致命。 |
| [13](13-ip-leak-protection.md) | 真实 IP 泄漏防护 | v2rayN 开关、IPv4/IPv6 重建断流，以及升级时如何验证两种地址族的实际选路。 |
| [14](14-node-sni-blocking.md) | 商业节点会按 SNI 选择性屏蔽 | **「节点只是中转」是错误的心智模型** —— 商业节点会按 SNI 屏蔽。 |
| [15](15-clash-sub-to-v2rayn.md) | 机场只给 Clash 订阅，怎么让 v2rayN 自动更新 | **「粘贴节点」和「订阅」是两种东西** —— 前者一次性，后者才会更新。 |
| [16](16-cn-direct-ip-leak.md) | 国内直连导致的真实 IP 泄漏（两层规则 + 按进程豁免） | **这个项目有两层国内直连规则**，只改一层，泄漏纹丝不动。 |
| [17](17-claude-ban-detection-analysis.md) | Claude 封号检测机制调研（含一次证伪） | **细节的具体程度不是可信度** —— 风控看的是「矛盾」，不是「伪装」。 |
| [18](18-risk-register.md) | 技术风险登记表 | 记录各项风险的处理状态，以及哪些结论需要在本机验收。 |
| [19](19-routing-implementation.md) | 路由实施记录 | 当前国内统一直连，国外走选中节点；含旧国内节点方案与切网测试记录。 |
| [20](20-node-params-changed.md) | 节点参数被官方改了怎么办 | 节点连不上时，**先比对端口/uuid/公钥有没有变**，再怀疑自己的配置 —— 官方改参数不会通知任何人。 |
| [21](21-tun-eats-private-networks.md) | TUN 把内网也吃掉了 | `auto_route` 的覆盖路由会把 `10/8`、`192.168` 这些内网一起抓进 TUN —— 校园网、WireGuard、路由器后台全废。 |
| [22](22-identifying-residential-ip.md) | 怎么判断一个出口 IP 是不是真住宅 | 看 **whois/BGP + PTR**，别看 `ip-api` 的 ISP 字段 —— 它会告诉你 Comcast，实际是别家的段。 |
| [23](23-easyconnect-dns-loop.md) | EasyConnect 与国内 DNS 查询冲突 | （缺） |
| [24](24-intermittent-tls-reset.md) | TLS 握手被间歇性重置 | RST 在 8–10 ms 到达、而到节点 RTT 有 190 ms —— 服务器来不及回话，是在路上被掐的；而这种掐断会自己恢复。 |
| [25](25-local-network-block.md) | 全部代理入口突然不通 | **同一个 IP 从跳板机通、从本机不通** —— 是本地网络的封锁；SSH 只做 TCP 中继，出口 IP 不变。 |
| [26](26-expose-ssh.md) | 公网 SSH 挂着但本地看着正常 | **本地进程活着 ≠ 外面能连** —— 去跳板机抓 banner 才算验收，`status`/`heal` 现已这么做。 |
| [27](27-github-via-node.md) | GitHub 只在住宅线上不通 | **一条线通不通要看目标** —— 住宅线到 `140.82.x:443` 只握手没回音，给 GitHub 单开一个 CN2 出口即可。 |
| [28](28-node-jump.md) | 节点入口被本地网络封掉 | **只把「连节点那一跳」绕到跳板机** —— v2rayN 里仍是真实 IP，出口 IP 不变。 |
| [29](29-fail-open.md) | ~~断联不许连累国内（fail-open）~~ | **已废止**：自动 `bootout` 留着内核黑洞导致切网死锁，见 [30](30-campus-wifi-blackhole-deadlock.md)。 |
| [30](30-campus-wifi-blackhole-deadlock.md) | 校园网切 Wi-Fi 后全网黑洞死锁 | **禁止自动 fail-open**：`bootout` 留着 4 条 `/1` 黑洞会永久锁死全网；改为 3 秒原地重建 + Claude/家宽 6 层加固。 |

另见 [toolbox](toolbox.md) —— 实际定位问题时用过的命令。
