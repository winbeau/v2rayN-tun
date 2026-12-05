> **一句话**：节点入口被本地网络封了，就只把「连节点那一跳」绕到跳板机 —— v2rayN 里仍是真实 IP，出口 IP 也不变。

# 28. 节点入口被本地网络封掉（按 IP 走跳板机）

## 现象（2026-12-04）

- 代理全断，但 `192.168.5.x` 校园网本身正常（`huawei1:22`、CN2 娱乐节点都通）
- 所有住宅入口 TCP 直接 closed：
  `38.189.49.27/.30:443`、`38.58.57.144/.146:10605`、`72.249.203.197/.198:10605`、`154.17.27.236:4561`
- 同一个 IP 从 huawei1 上是通的 → 又是本地网络封锁（和 `docs/25` 同一类）

## 两种解法，选了后者

| | 做法 | 代价 |
|---|---|---|
| 旧（`docs/25`） | 把 v2rayN 的 Address 改成 `127.0.0.1:1944x` | **地址是假的**，用户不接受 |
| 新（本方案） | sing-box 里加 `jump` 出站，目标=节点 IP 的流量走 `ssh -D` | v2rayN 保持真实地址 |

## 结构

```
节点连接（xray → 38.189.49.30:443）
   │  被本地网络封 → 之前走 en0 直接失败
   ▼
sing-box route 规则: ip_cidr=[节点 IP] → outbound jump
   ▼
127.0.0.1:1080 (ssh -D huawei1)  →  huawei1  →  38.189.49.30:443
   ▼
住宅出口 48.47.22.97（不变）
```

## 用法

```bash
./scripts/node-jump.sh on      # 起 ssh -D + 打 sing-box 规则 + 重启 TUN
./scripts/node-jump.sh status  # 跳板在跑 / 规则在生效 / 当前出口
./scripts/node-jump.sh off     # 撤掉，节点 IP 重新回到排除清单
```

节点列表直接从 v2rayN 数据库读（`StreamSecurity='reality'` 的全部地址），订阅换代后不用改脚本。

## 三个必须记住的点

1. **节点 IP 必须从 `route_exclude_address` 里拿掉** —— 否则包根本不进 TUN，跳板规则看不到它们。
   `on`/`off` 会同时改 `config.json` 和 `~/.v2rayn-tun/tun-exclude.txt`。
2. **`per-app-routing.py` / `fix-loop.sh` 会重写配置**（重新把节点 IP 塞回排除清单、并丢掉 `jump` 出站），
   跑完这两者之后要再执行一次 `node-jump.sh on`。
3. **跳板机只中继 TCP**，UDP 不转发；DNS 仍是 sing-box 自己的（`remote-dns-1` 走代理）。

## 补充（2026-12-05）

- 校园网的封锁会自己解除：先按「复发判断」测一遍直连，能通就别开跳板
  （开了等于白绕一趟北京，还吃 1.2 MB/s 的带宽上限）
- `on`/`off` 要改 root 的 `config.json`，脚本会自己 `sudo` 重入；
  重入后要还原 `HOME` 和 `gui/<uid>`（LaunchAgent 属于用户的 gui domain，不是 root）

## 复发判断

先 `nc -z <节点IP> <端口>`：**本机 closed + 跳板通 = 本地封锁**（用本脚本）；
**两边都不通 = provider 故障**（换线或等）。
