# 04 · 节点故障、定向不通与本地封锁排查

> **一句话**：先分层证明问题不在本地，再按「目标 × 出口 × 源网络」矩阵定性 —— 商业节点会按 SNI 屏蔽、官方会静默改参数、校园网会封住宅入口，切忌在没坏的配置里盲改。

*(合并自原 docs 05 / 06 / 08 / 14 / 20 / 24 / 25 / 27 / 28)*

## 1. 三层隔离定位法

先查本地，再查网络路径，最后查节点服务：

1. **第 1 层（本地）**：国内 `curl https://www.baidu.com` 能通 → TUN / 路由 / DNS 均健康。
2. **第 2 层（绕过 TUN 直连节点）**：必须用 `--interface en0` + `--resolve`（避免 DNS 污染与伪绕过）：
   ```bash
   curl -vsk -o /dev/null --interface en0 --max-time 12 \
        --resolve <SNI>:443:<节点IP> https://<SNI>/
   ```
3. **第 3 层（节点与核心）**：查 `netstat -an -f inet | grep <节点IP>`（`Send-Q` 积压 = 不通）与 `~/Library/Application Support/v2rayN/guiLogs/$(date +%Y-%m-%d).txt`（出现 `AllowInsecure is enabled` = 核心拒绝不安全节点）。

### 常见排查误判

- **空日志 ≠ 没有事件**：xray `loglevel=warning` 时根本不记访问日志；普通用户 `lsof` 看不到 root `sing-box` 的 fd —— 用 `netstat` 源端口比对法（见 [toolbox](toolbox.md)）。
- **延迟与吞吐要分开查**：握手 0.6s 正常但 100KB 传 15s 传不完 = 流量超限被限速。
- **先看本机负载与网卡吞吐**：`cargo`/`rustc` 满核编译 + 热点满速下载会打爆 `utun6` 队列，表现像全机断网（空载对照可排除节点）；见 [02 §4](02-network-switch-and-tun-stability.md)。
- **节点名不可信**：实测名为 `-HK` 的节点出口在洛杉矶，且多个不同名称的节点可能指向同一台服务器。
- **域名节点在 TUN 运行时切换会触发 DNS 引导死锁**：解析节点域名需要代理、代理连节点前需要先解析域名。

## 2. 四类典型外部故障与现成解法

### A. 节点全挂 / 连不上：先查订阅与官方参数变更

- **官方会静默改端口/UUID/公钥**（实测端口 `443 → 4561`，不通知任何人）。
- 排查顺序：先看 `sub-server.py` 订阅是否正常更新 → 比对上游参数是否变化 → 换对照组节点 → 再动本机配置。
- 注意 v2rayN 里 `SubIndexId` 只管左侧分组显示，`IndexId` 才是当前选中节点。

### B. 单个网站打不开（商业节点按 SNI 屏蔽 / 目标定向不通）

- **商业节点按 SNI 选择性屏蔽**（如 `excalidraw.com`）：固定 IP 只换 SNI 可秒定性：
  ```bash
  curl -k --resolve '<sni>:443:<ip>' https://<sni>
  ```
- **住宅线对 GitHub (`140.82.x:443`) 只完成 TCP 握手无 TLS 回音**：但访问 Cloudflare / Google / Anthropic 均正常。
  - 解法：[github-via-node.sh](../scripts/github-via-node.sh) 独立运行一个 CN2 节点监听 `127.0.0.1:1090`，只给 GitHub 用，不碰 v2rayN 与 TUN：
    ```bash
    ./scripts/github-via-node.sh on|off|status
    ```

### C. TLS 间歇性 RST

- 若 RST 在 **8–10 ms** 返回而到节点 RTT 为 190 ms，说明在半路被掐（非服务端拒绝），且往往会在几十分钟后自行恢复。
- **排障间隔拉到 30 秒以上**（密集重试本身可能触发 DPI 阈值）；恢复前后必须在**两个时刻**对比 en0 / 网关 / 路由，避免把巧合当因果。

### D. 校园网封锁住宅节点入口（双源对照 + 按 IP 走跳板）

- **定性方法（同一目标、两个源点）**：本机 `nc` 到住宅入口全 closed，而从跳板机 `huawei1` 测同样 IP 全 OPEN = 本地网络封锁（非节点故障）。
- **现役解法**：[node-jump.sh](../scripts/node-jump.sh) 在 sing-box 里加 `jump` 出站（经 `ssh -D 127.0.0.1:1080 huawei1`），**只把「连住宅节点那一跳」绕到跳板机** —— v2rayN 保持真实地址，最终出口仍为住宅 IP（取代早期改假地址 `127.0.0.1` 的 `residential-relay.sh`）：
  ```bash
  ./scripts/node-jump.sh on|off|status
  ```
- 注意：开跳板时会把节点 IP 临时从 `route_exclude_address` 移出（否则不进 TUN 看不到 `jump` 规则）；校园网封锁自行解除后记得 `off`，避免白绕北京吃 1.2 MB/s 带宽上限。
