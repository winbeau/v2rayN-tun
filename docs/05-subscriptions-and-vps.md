# 05 · 订阅自动更新与自建 VPS 节点

> **一句话**：「粘贴节点」是一次性的，只有走订阅才会自动更新；自建 VPS 同时部署 **Hysteria2（首选低延迟）+ REALITY（TCP 备用）** 才能兼顾速度与抗封锁。

*(合并自原 docs 09 / 10 / 11 / 15)*

## 1. Clash 订阅转 v2rayN 自动更新（`sub-server.py`）

机场只提供 Clash YAML 订阅时，在 v2rayN 里手动粘贴 `vless://` 会变成孤儿节点，机场一换 IP 就全挂。

```
v2rayN (SubItem 自动更新) ─► http://127.0.0.1:18080/sub[2|3] ─► sub-server.py ─► 上游 Clash YAML
```

- **核心脚本**：[clash-sub-to-v2rayn.py](../scripts/clash-sub-to-v2rayn.py)（零外部依赖解析 YAML）+ [sub-server.py](../scripts/sub-server.py)（LaunchAgent `com.local.v2rayn-subserver`，带本地缓存兜底 `~/.v2rayn-tun/subcache/`）。
- **订阅地址存放**：`~/.v2rayn-tun/sub-url`、`-2`、`-3`（权限 `600`）。
- **踩过的坑**：
  1. 本地 HTTP 服务必须**先 listen 再拉上游**，且线程锁不能覆盖网络 IO，否则客户端直接拿到 HTTP `000`。
  2. 改缓存/超时策略必须测失败路径（把上游改坏 + 清缓存，确认能快速退回旧缓存不卡死客户端）。
  3. YAML 行内注释不能当字段值（会生成非法 `vless://` 链接）。

## 2. 自建 Linux VPS 节点（REALITY + Hysteria2 双链路）

完整自动化部署入口见技能包 [deploy-us-proxy](../skills/deploy-us-proxy/SKILL.md) 与脚本 [vps-tune.sh](../scripts/vps-tune.sh)、[add-reality-inbound.py](../scripts/add-reality-inbound.py)、[hysteria-real-cert.sh](../scripts/hysteria-real-cert.sh)、[vps-compare.sh](../scripts/vps-compare.sh)。

| 链路 | 协议 | 定位 | 关键坑 |
|---|---|---|---|
| **Hysteria2** | QUIC/UDP | **首选**（实测 0.21s vs TCP 1.2s，无 TCP-in-TCP） | QUIC 不能躲在 Cloudflare CDN 后；**必须用真实 Let's Encrypt 证书**（Cloudflare Origin 证书客户端不认） |
| **REALITY + Vision** | TCP/TLS | **备用**（UDP 受限或强抗封锁场景） | Xray 新版把配置字段 `dest` **静默改名为 `target`**（`xray run -test` 仍谎称 OK 但实际不可用）；`target` 站点表面同为 Akamai + TLS 1.3 仍可能不可用，**必须实测** |

- **VPS 调优**：`vps-tune.sh` 开启 BBR + FQ 与合理 TCP 缓冲，部署后务必核对实际写出的 sysctl 持久化文件，避免重启后静默失效；多机一致性用 `vps-compare.sh <s1> <s2>` 核对。
- **CDN 前置节点**：延迟突增或断连时故障点可能在 CDN 边缘而不在 VPS，可测 Cloudflare 优选 IP。
