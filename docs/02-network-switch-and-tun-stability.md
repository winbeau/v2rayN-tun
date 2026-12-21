# 02 · 切网自愈、内网排除与黑洞死锁教训

> **一句话**：切 Wi-Fi 后必须「黑洞全程不撤 + 3 秒原地重建 `sing-box` + 同步旁路路由」；**绝不对带内核黑洞的 TUN 做自动 `bootout` / `fail-open`**，否则会永久锁死全网。

*(合并自原 docs 04 / 21 / 23 / 29 / 30)*

## 1. 切网引发的两类经典故障

- **Bug A（DNS 回落到 on-link）**：切网或 DHCP 刷新后若主解析器退回同网段地址（如 `192.168.5.1`、`10.171.117.252`），DNS 绕过 TUN 造成污染。`dnsguard.sh` 按因果判断（是否同网段/为空）而非硬编码白名单。
- **Bug B（`sing-box` 出站停留在旧地址）**：`sing-box` 启动时探测一次接口绑定，切网后继续用旧源地址发包报 `can't assign requested address`，所有直连出站（微信、国内站）挂死。
- **多路由器同网关陷阱**：实验室不同路由器共用 `192.168.5.1`（MAC 不同：`e4:4e:...` vs `74:86:...`），且 `en0` 离线再回连同 IP 时仅比对 IP 不会触发重绑。

### 现役解法（3 秒原地自愈，全程黑洞武装）

- [run-tun.sh](../daemon/run-tun.sh) 每 3 秒监测 `iface + IP + gateway + gateway_mac` 以及 `offline → online` 跳变；检测到变化后等 1 秒收敛，**原地重启 `sing-box` 并执行 `route-guard.py sync`**，4 条内核 `/1` 黑洞全程不撤，零直连窗口；仅在 `TUN 已就绪` 后唤醒 `dnsguard.sh` 复核 DNS。
- [run-tun.sh](../daemon/run-tun.sh) 的 `apply_excludes()` 在未开启跳板模式时自动把 `v2rayN` 当前活跃节点 IP 合并进旁路，订阅换 IP 不会丢路由。
- [route-guard.py](../daemon/route-guard.py) 在切网瞬间若单条 `route add` 暂态失败，回滚该条并继续安装其余旁路，不饿死活跃住宅节点的 `/32` 路由。
- [dnsguard.sh](../daemon/dnsguard.sh) **不再 kickstart TUN**（切网交给 run-tun 的 3 秒原地重建），只在日志里记录变化；并在 `v2rayN` 运行且未手动关闭时自动 `bootstrap` 意外卸载的 TUN 守护。

## 2. 反面教训：为什么废止自动 `fail-open`（2026-12-06 ~ 12-07 事故）

曾尝试在 `dnsguard.sh` 中加入自动 `fail-open`（探测连续失败就 `launchctl bootout system/com.local.v2rayn-tun` 退回直连），结果造成严重事故：

1. **黑洞永久死锁**：`run-tun.sh` 收到 `SIGTERM` 故意不撤 4 条 `/1` 内核黑洞以防重启泄漏；`bootout` 杀掉 `sing-box` 与 `run-tun.sh` 后，`utun` 消失但黑洞留在内核 → 全网丢包、恢复探针 `baidu.com` 永不通、`kickstart` 找不到已卸载服务、退出 v2rayN 无人执行 `route-guard off` → **只有关机重启才好**。
2. **14 秒自杀竞态**：切 Wi-Fi 时 `dnsguard` 先探测失败记 `down 1` 再 `kickstart`；旧版 `stop_tun()` 立刻反踢 `dnsguard`，重建瞬间二次探测超时达到 `N=2`，直接 `bootout` 处死 TUN。
3. **违背账号安全红线**：家宽代理用于 Claude，自动退回直连会暴露真实 IP（且旧版 `pgrep -x AdsPower` 不匹配本机真实进程名 `AdsPower Global`）。

**定论**：彻底删除自动 `fail-open`；需要显式退回直连统一走 `sudo ./scripts/tun-toggle.sh off`（先过 `_clients_guard.py`，写 `/var/run/v2rayn-tun.manual-off` 并确保执行 `route-guard.py off` 撤净 4 条黑洞）。

## 3. TUN 吃内网、WireGuard 与 EasyConnect 共存

- **TUN 覆盖路由吃掉 `10/8`**：`auto_route` 下发的 `8.0.0.0/5` 覆盖了整个 `10.0.0.0/8`，导致校园网、路由器后台、WireGuard 对端全进 TUN。
  - 排除网段写在 `~/.v2rayn-tun/tun-exclude.txt`（目前保留 `10.0.0.0/8`），`run-tun.sh` 每次启动合并进 `route_exclude_address` 并交给 `route-guard.py` 维护旁路。
- **⚠️ 严禁把 WireGuard 隧道段 `192.168.99.0/24` 放进排除清单**：排除清单的语义是「走物理网卡 `en0` 直连」，与 `wg-quick` 的 `192.168.99.0/24 → utun*` 同前缀互相覆盖，会把整个 NAS 隧道踢出 WireGuard。
  - **运行期守卫（2026-12-19）**：`apply_excludes()` 合并 `route_exclude_address` 时会丢掉任何与 `192.168.99.0/24` 重叠的网段（来源不限：`config.json` / `tun-exclude.txt` / 自动节点 IP）；TUN 就绪后再用 `route -n get 192.168.99.1` 自检，非 `utun*` 只记 warning、不改路由。
- **EasyConnect DNS 环路 & 日志爆盘防护**：
  - 国内 DNS 统一走 **AliDNS TCP 53**（`dns.alidns.com`，经 `hosts-dns` 预解析），避免传统 UDP 53 与 EasyConnect 形成环路。
  - **2026-12-21 从 DoH 改成 TCP 53**：校园网下 DoH 的 HTTP/2 长连接每 ~10 分钟就断一次（日志 `unexpected EOF` / `tls: bad record MAC`，单次卡 9–16 秒），一次解析失败还会被 macOS 负缓存，
    表现就是「全电脑断网」。切 TCP 后不再有 TLS 层连接复用的问题；`local-local` 与 `direct-dns-1` 一起改（脚本 `fix-easyconnect-dns.py` 负责改+校验+探针验证）。
  - 环路与 `log.level = info` 曾先后把 `/var/log/v2rayn-tun.log` 撑到 4.1 GB 和 1.8 GB（且 `/etc/newsyslog.conf` 会被 macOS 更新覆盖）。现线上统一 `log.level = warn`，轮转规则固定写入 `/etc/newsyslog.d/v2rayn-tun.conf`（50MB × 3，bzip2）。

## 4. 抖动/假断网：本机编译打满热点 + 探针过敏（2026-12-21）

- **先做空载对照**：节点 `38.58.57.146:10605` 直连 TCP 200~230ms，SOCKS/TUN 访问 `google/204` 0.90~1.08s —— 节点和热点本身没坏。
- **现场**：`cargo` / `rustc` 满核编译把 `load average` 顶到 33~41（峰值 57）；同时 `en0` RX 16~18 MB/s 打爆手机热点缓冲与 `utun6` 队列（Send-Q 积压 573 KB），新连接连本地 TUN 握手都超时。
- **探针把抖动放大**：原 `--max-time 4` 且单次超时就 `killall -HUP mDNSResponder` 清空整机 DNS 缓存（当天上午误触发 8 次）→ 偶发抖动变成全机冷解析卡顿。
- **已修**（`67d08c8`，已部署）：
  - 单次 `curl` 超时 `4s → 7s`；`PROBE_FAIL_STREAK` **连续失败 2 次**才记故障并动作；
  - 全机正常、仅单条国外目标失败时**跳过清 DNS 缓存**（仅国内异常或 ≥2 目标同时失败才清）；
  - 未改 DNS 设置（国内仍 AliDNS TCP 53，国外仍 DoH）。
- **Cargo 并发硬限 4**（本机 12 核）：`~/.cargo/config.toml` 写 `[build] jobs = 4`；各 agent 全局指令要求 `-j 4` / `CARGO_BUILD_JOBS=4`、`nice -n 10`、禁止并发多个 `cargo`、`--test-threads=4`。
- **探针日志（`96b1357`）**：三个目标 `baidu` / `google` / `api.deepseek.com`；首次失败带三个状态码 + 默认出口接口 + 系统 DNS；TUN 重建后自动清一次 DNS 缓存。
