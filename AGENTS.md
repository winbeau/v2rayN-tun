# AGENTS.md

本仓库是**代理工具链**的唯一归口：Linux VPS 的服务端部署 + macOS 客户端的透明代理。
所有代理相关的配置、脚本、记录都放在这里。

## 目录导航

| 目录 | 内容 |
|---|---|
| [`skills/`](skills/) | **技能包**（agent 入口）。开始相关任务前先读对应的 `SKILL.md` |
| [`docs/`](docs/README.md) | 现役文档：9 篇按主题封装的架构、防泄漏、排障与运维记录 |
| [`scripts/`](scripts/) | 服务端调优、运维工具、签名证书准备（可独立使用） |
| `config/` `daemon/` `launchd/` | TUN 守护进程与 Cmd+Q 拦截器的安装源文件 |
| `install.sh` `uninstall.sh` | TUN 守护进程的安装 / 卸载 |

### 装完之后先跑这个（只在新机器上需要）

```bash
./scripts/setup-signing-cert.sh      # 本地代码签名证书, 一次性
```

`daemon/quit-guard.swift` 需要**辅助功能**权限，而 macOS 的 TCC 授权对 adhoc
签名是按 CDHash 校验的 —— **每次重编译都等于换了个程序，授权立即失效**，
用户得反复去设置里重新添加。用固定证书签名后授权绑定证书，重编译不再失效。

**没有这个证书时，`install.sh` 会回退 adhoc 签名并打印警告 —— 功能能用，
但每次改代码都会让用户白授权一轮。** 详见 [docs/01](docs/01-macos-install-and-daemons.md)。

## 技能索引

技能放在 [`skills/`](skills/)。**开始相关任务前先读对应的 `SKILL.md`。**

| 技能 | 用途 | 入口 |
|---|---|---|
| [`deploy-us-proxy`](skills/deploy-us-proxy/SKILL.md) | 把一台 Linux VPS 刷成 **REALITY + Hysteria2** 节点，输出可导入 v2rayN 的分享链接 | [SKILL.md](skills/deploy-us-proxy/SKILL.md) |
| [`macos-tun-no-proxy`](skills/macos-tun-no-proxy/SKILL.md) | macOS 上把代理整成 **TUN 透明模式**（无系统代理、无代理环境变量），并排查切网后的疑难故障 | [SKILL.md](skills/macos-tun-no-proxy/SKILL.md) |

两个技能是配套的：前者产出节点链接，后者在本机把流量透明地送过去。

### 什么时候用哪个

| 用户说 | 用 |
|---|---|
| 搭建 / 部署 / 刷节点、要链接、节点连不上 | `deploy-us-proxy` |
| 开 TUN、去掉代理变量、微信卡、切网后程序报错、IPv6 泄漏 | `macos-tun-no-proxy` |

## 两条链路的分工

部署出来的两条链路**不是冗余重复，而是应对不同失效场景**：

| 链路 | 协议 | 定位 |
|---|---|---|
| Hysteria2 | QUIC/UDP | **首选**。延迟显著更低（实测 0.21s vs 1.2s）——不存在 TCP-in-TCP |
| REALITY + Vision | TCP/TLS | 备用。UDP 被限制、或需要更强抗封锁伪装时 |

**不要只部署其中一条。** 只部署 Hysteria2 会在 UDP 受限的网络里全断；
只部署 REALITY 会白丢 5-6 倍的延迟优势。

## 贯穿两份技能的几条原则

这些是踩坑换来的，优先级高于「看起来更省事」的做法：

1. **先分层定位，再动手。** 证明问题不在本地，再往外查。
   国内能通就说明 TUN / 路由 / DNS 都健康，不要在自己的配置里空转。
2. **间歇性故障必须在故障发生时取数。** 事后测到的「正常」会误导结案。
3. **不要相信"没报错"。** 检查脚本产物时要检查它**写出的文件**：
   - `xray run -test` 输出 `Configuration OK`，仍可能因为字段改名（`dest` → `target`）而完全不可用
   - 调优脚本「执行成功」，仍可能因为持久化写在错误的分支里，重启后静默失效
4. **字段/参数的"表面条件"不足以判断可用性，必须实测。**
   两个都是 Akamai、都支持 TLS 1.3 的站点，一个能用作 REALITY target 一个不能。
5. **用户的体感描述是一手数据，优先级高于推断。**
   本项目两次「已排除」都是错的，而用户的两次直觉都指向了真因。
6. **不要用 `sudoers` NOPASSWD 走捷径。** 它会让用户可写目录下的文件获得免提权能力。
7. **不要自己跑需要密码的 `sudo`。** 把命令交给用户执行。
8. **不要把"需要用户授权"的步骤排在改动链的中间。** 每改一次代码就要用户重新
   授权一次（见下条），所以相关改动要**攒够了一次性做完**，否则用户会白做好几轮。
9. **涉及 TCC 权限的功能，先解决签名的稳定性再动代码。**
   adhoc 签名的二进制，TCC 授权绑 CDHash，**重编译即失效**。本项目因此让用户
   反复授权了五六轮，最后演变成"授权框反复弹出、点了还有"。
   正确顺序是：先把 `scripts/setup-signing-cert.sh` 跑通，再开始改。
10. **破坏性命令要算影响面。** `tccutil reset Accessibility`（不带标识）会清掉
   **系统里所有应用**的辅助功能授权，包括终端本身 —— 一次误用就能让整机的
   自动化工具全废。能带标识就带标识；带不了就优先手动操作。
11. **"代理断了就恢复直连"是危险的默认值。** 它的出发点是"不让用户断网"，
   但对 Claude / ChatGPT 这类强风控服务，代价是**把真实 IP 交出去** ——
   用户因此被封过号。对这类场景，代理不可用时的正确默认是**阻断**而不是放行。
12. **判断代理健康不能只看端口。** 休眠时进程还在、socket 还在，但网络栈已被
   系统拆掉。必须同时确认"接口是否真的存在"。
13. **轮询周期就是泄漏窗口。** 30 秒轮询 = 30 秒暴露。能用事件驱动就别轮询。
14. **不要假设"节点只是中转"。** 实测商业节点会按 SNI 选择性屏蔽域名。
    "某个网站打不开但其他都正常"时, 节点本身要列为嫌疑对象。
    定位方法: 固定 IP 只换 SNI —— `curl -k --resolve '<sni>:443:<ip>' https://<sni>`。
15. **DNS 和路由是两套规则, 加直连例外时必须一起改。** 只改一处会得到
    "DNS 走代理、流量走直连"的不一致状态。参考微信为什么直连: 两处都命中
    `geosite-cn`。
16. **"粘贴节点"和"订阅"是两种东西。** 前者一次性, 后者才会更新。
    要自动更新就必须走 SubItem。排查"节点全挂"时【先看订阅有没有在更新】,
    再去怀疑服务商 —— 本项目曾因此误判成"机场跑路"。
17. **写完 plist 必须 `plutil -lint`。** XML 注释里出现 `--` 会提前结束注释,
    报错信息 (`Unexpected character h at line 9`) 完全指不到真正原因。
18. **本地服务要先监听再拉数据, 且锁不能覆盖网络 IO。** 两个错误都表现为
    客户端拿到 HTTP 000, 症状一模一样。
19. **★★ 改路由规则前先数清楚有几层。★★**
    本项目有【两层】国内直连: sing-box 一层、xray(v2rayN 路由)一层。
    只改一层, 泄漏纹丝不动。定位方法: 固定同一个目标, 对比"走 TUN"和
    "强制走 socks5h://127.0.0.1:10808", 结果不同就说明是后一层在直连。
20. **按进程匹配要写【真正发起连接的那个进程】, 不是它所在的程序。**
    用户想在 Terminal 里让 Claude Code 走代理, 写 "Terminal" 完全不生效 ——
    发请求的是子进程 curl / git / node。验证方法: 临时把 curl 加进名单看是否立即生效。
21. **给被豁免的进程配节点时, 必须先实测节点可用性。**
    配错了不是"泄漏"而是"完全没网", 体验上更糟。本项目实测中被这一步救过一次
    (默认取了已被阻断的节点)。
22. **"连不上"的第一反应不该是改自己的配置。** 先证明**是外部变了**
    —— TCP 通不通、对照组节点通不通、上游订阅里的参数有没有变。
    端口从 443 改成 4561 这件事, 官方不通知任何人; 而在没坏的地方改来改去,
    会把好的东西也改坏。
23. **改缓存/超时策略时必须测失败路径。** `block=True` 让请求变成同步的,
    如果上游挂了还硬等, 就会把客户端卡住。测法是: 把上游地址改坏、
    强制缓存过期, 看它是否在可接受时间内退回上次的好数据。
24. **"切换了分组"不等于"选中了节点"。** v2rayN 里 `SubIndexId` 决定左侧
    显示哪个组, `IndexId` 决定当前用哪个节点 —— 切完组还要点一下节点。
25. **细节的具体程度不是可信度。** 流行的"Claude Code 隐写标记"说法列了
    147 个域名 + XOR 密钥 91 + 三个具体 Unicode 码点, 听起来像深度逆向 ——
    实际反汇编后一个字面量都对不上。**要验证, 不要相信具体感。**
26. **验证必须带阳性对照。** 搜不到目标字符串时, 必须同时确认一个已知存在的
    字符串能搜到, 否则无法排除"方法本身错了"。本项目在 rule-set match 上
    踩过同一个坑(参数顺序错把 qq.com 判成不在国内名单里)。
27. **★★ 任何会重启 sing-box 的操作，动手前先确认 Claude 没在用。★★**
    切换节点、改路由、重装守护都会重启 sing-box，TUN 会被撤掉 1~3 秒，
    那段时间流量走【直连】—— 正在进行的请求会用真实 IP 出去。
    2026-10-27 实测踩过：在 AdsPower 和 Terminal 都跑着 Claude 的情况下
    连着切了好几次节点，每次都是一个直连窗口。
    已固化成 `scripts/_clients_guard.py`，`switch-cn-node.py` 与
    `per-app-routing.py` 的 apply 都会先调它；确实要切加 `--force`。
28. **★★ TUN 起来先用 `route get` 验一遍内网。★★**
    `auto_route` 的 `8.0.0.0/5` 覆盖路由把 `10.0.0.0/8` 整个吃进去了 ——
    校园网、WireGuard 对端、路由器后台全部走 utun。
    尤其 WireGuard 对端被吃掉后，它还能通纯属 `auto_detect_interface`
    兜着，代理一挂隧道就断。
    排除用 `inbounds[tun].route_exclude_address`（`bind_interface` 在 macOS
    上无效），清单放 `~/.v2rayn-tun/tun-exclude.txt`，由守护每次启动合并。
29. **★★ TUN 下 `ping` / `nc` / `curl time_connect` 全是假信号。★★**
    实测过的三种假象：
      `ping <公网IP>` 返回 0.3-1ms（sing-box 直接应答，根本没出网）
      `nc -z <IP> <任意端口>` 一律"成功"（连 59999 和 1 号端口都成功）
      `curl -w '%{time_connect}'` 经 SOCKS 时是 0ms（只反映到本地代理的握手）
    唯一可靠的做法是**起独立客户端走物理网卡**再用它测。
    而且**必须先做阳性对照**：拿一个绝对不存在的目标试一次，
    如果它也"成功"，这个测法就是假的。
    这个坑本项目踩过至少四次，每次都是拿 TUN 下的假数字当证据。
30. **判断 IP 画像看 whois/BGP 和 PTR，别看 `ip-api` 的 ISP 字段。**
    实测：`ip-api` 说某个 IP 是 Comcast，whois 说是 AviationAI 的段，
    而 BGP 显示由 AS7922 宣告 —— 三个源三个说法，只有 BGP 是路由事实。
    `hosting=false` / `proxy=false` 只说明它不在已知的机房名单里，
    **不能证明是住宅**。真正区分「住宅 / 企业专线 / 机房」的是 **PTR**：
    空 PTR 多半是家宽，`xxx.company.com` 是企业专线，云厂商域名是机房。
31. **★★ 多条隧道共存时，谁赢看最长前缀，不看谁网段大。★★**
    机器上同时有 EasyConnect（`10.103/16` → utun5）、WireGuard
    （`192.168.99/24` → utun6）、本项目的 TUN（`1/8`、`2/7`… → utun7）。
    早期判断「TUN 的 /8 能压过 VPN 的 /1 所以不冲突」是错的 ——
    EasyConnect 插的是 /16，比我们的 /8 更具体，所以它赢。
    **接口编号（utun5/6/7）每次都会变，别写死进脚本。**
32. **★ 所有常写的日志都要有体积上限。★**
    2026-11-13 一次 DNS 环路把 `/var/log/v2rayn-tun.log` 顶到 4.1 GB，
    磁盘可用空间从 35 GB 掉到 31 GB。用 `/etc/newsyslog.conf` 设
    「50MB 触发、保留 3 份、bzip2」。**日志出问题时要先留证据再截断**，
    否则事后无从定位。
33. **★ "HTTP 401/200" 不等于业务恢复。★**
    401 只证明 TLS 和 HTTP 链路通，不证明账号可用、模型能调、对话能跑。
    报「已修复」之前必须区分三层：**预检通过 / 配置已应用 / 真实业务恢复**。
    拿不到真实凭据时，明说"只验到链路层"，不要用 401 冒充业务可用。
34. **★★ 间歇性故障要在【两个时刻】取数，并逐项对比环境。★★**
    原则 2 说「故障发生时取数」，不够。恢复之后必须再取一次，
    然后对比两次的 en0 / 网关 / 进程 / 路由 —— 只改一个变量的才叫对照。
    2026-11-13 那次 TLS 被 RST：两次"恢复"都恰好发生在换网络之后，
    于是先后误判成「EasyConnect 引起的」「新疆电信宽带在封」，
    而真相是同一个网络 30 分钟后自己恢复，故障和正常时 en0 完全相同。
    **密集重试本身可能是触发器**（DPI 阈值）—— 排障间隔拉到 30 秒以上。

35. **★★ 「目标连不上」要换一个网络验证，才知道是谁的问题。★★**
    2026-11-21 全部代理入口同时不通：从本机 `nc` 全 closed，
    但从跳板机（另一张网络）测同样 4 个 IP 全 OPEN —— 是本地网络的封锁，
    不是节点坏了、也不是全网断开。**同一目标、两个源点，才能定性。**
    当天还有两个假信号：`ping` 到 `72.249.203.1` 只有 0.3 ms（sing-box 本地回包，
    见原则 29），而真正的入口 `.81` 是 100% 丢包。
    受限网络里的应急通道是 `scripts/residential-relay.sh`：SSH 只做 TCP 中继，
    **出口 IP 不变**（仍是住宅），代价是跳板机带宽。

36. **★★ 验收必须去「对端」看，本地状态一句都不算。★★**
    2026-11-21 公网 SSH 挂了半小时没人发现：`launchctl` 说 running、本机 sshd
    在听，但跳板机上根本没有 22001 —— `remote port forwarding failed` 刷了 424 次。
    **`state = running` 是进程状态，不是服务状态。**
    反向隧道要在跳板机抓 `SSH-2.0-` banner；中转要在对端连一次；
    端口监听也要用真实连接验（`nc -z` 对 TUN 目标是假信号，见原则 29）。

37. **★★ 「这条线能用」要按目标说，不能笼统说。★★**
    2026-11-21 住宅线访问 Cloudflare/Google/Anthropic 全正常，唯独
    `140.82.x:443` 发出 ClientHello 后没有任何回包（换 SNI 也一样）。
    **同一条出口对不同目标可以完全不同的结论。** 定向不通时先做「目标 × 出口」矩阵，
    再决定是按域名分流还是换线 —— 不要笼统断言「代理坏了」。

38. **★★ 被封的是「哪一跳」，就在那一跳上做手脚。★★**
    2026-12-04 校园网把住宅入口全封了，但跳板机能连。第一次的解法是改 v2rayN 的
    Address 指向本地端口 —— 能用，但那是假地址，用户明确反对。
    正确做法是在 sing-box 里加一条「目标=节点 IP → socks 跳板」的规则：
    **配置里保持真实地址，只在被卡住的那一跳加一层中继。**

39. **★★ 绝不对带内核黑洞的 TUN 做自动 `bootout` / fail-open。★★**
    2026-12-07 实测踩坑：`dnsguard.sh` 在切 Wi-Fi 后 14 秒触发自动 `bootout`，
    撤掉 `sing-box` 却把 `route-guard.py` 的 4 条 `/1` 黑洞留在内核，导致全网永久死锁
    （重启 TUN 无效、退出 v2rayN 无效，只有关机重启才能恢复），且违背原则 11。
    正确做法：`run-tun.sh` 3 秒原地切网重建（黑洞全程武装、零泄漏），`dnsguard.sh`
    只负责修 DNS 与拉起意外卸载的守护；手动撤 TUN 统一走 `scripts/tun-toggle.sh off`。
    详见 [docs/02](docs/02-network-switch-and-tun-stability.md)。

## 常用命令

```bash
# 服务端：横向比对多台服务器的一致性（差异行标 ⚠）
skills/deploy-us-proxy/scripts/vps-compare.sh <server1> <server2>

# 客户端：Claude 家宽 6 层核验 & TUN 安全控制
python3 scripts/harden-claude-residential.py check
./scripts/tun-toggle.sh status
sudo ./scripts/tun-toggle.sh restart

# 客户端：TUN 健康检查与三层定位
skills/macos-tun-no-proxy/scripts/diagnose.sh --node-ip <IP> --node-port 8443 --sni <SNI>

# 客户端：两个免 sudo 开关
touch "$HOME/Library/Application Support/v2rayN/tun-disabled"    # 临时关 TUN
echo 1500 > "$HOME/Library/Application Support/v2rayN/tun-mtu"   # 临时改 MTU

# 客户端：Cmd+Q 拦截器的日志与身份核对
tail -f "$HOME/Library/Logs/v2rayn-quitguard.log"
codesign -d -r- /usr/local/libexec/v2rayn-tun/quit-guard   # 应显示 certificate root, 不是 cdhash

# 排查 TCC 授权问题（比在设置界面反复点有用得多）
log show --last 20m --predicate 'subsystem == "com.apple.TCC"' --style compact | grep -i quit-guard
killall universalAccessAuthWarn        # 关掉卡住的授权对话框
```

## 扩展阅读

**遇到技能里没覆盖的问题，先去 [`docs/`](docs/README.md) 翻记录。**
技能是从那份实战记录提炼的压缩版，`docs/` 保留了三倍的上下文，
包括每次误判的完整推理过程 —— 排查没思路时，误判的模式比结论更有用。

> 当前风险清单见 [docs/risk-register.md](docs/risk-register.md)。
> 完整清单见 [docs/README.md](docs/README.md) —— 9 篇按主题封装，每篇一句话定位。
> **如果只读两份**：读 [02 切网自愈与黑洞死锁教训](docs/02-network-switch-and-tun-stability.md) 与 [03 Claude 家宽防线](docs/03-claude-residential-and-ip-leak.md)。


## 维护提示

- **技能包内的脚本是自包含副本**，便于单独分发。改动时两边都要更新，
  用 `diff -rq scripts/ skills/macos-tun-no-proxy/scripts/` 校验一致性。
- **`config/` `daemon/` `launchd/` 是 TUN 守护进程的安装源**，
  `skills/macos-tun-no-proxy/` 下是同样内容的副本。`install.sh` 读的是根目录这份。
- **技能包独有的两个文件**（根目录没有对应物，属正常）：
  `install-tun.sh`（技能包自己那套布局的安装脚本，根目录用 `install.sh`）
  与 `proxy-toggle.sh`（终端代理开关）。
