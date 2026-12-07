> **⚠️ 已于 2026-12-07 废止（反向教训）**：自动 `fail-open`（`launchctl bootout`）与 `route-guard.py` 的 4 条内核 `/1` 黑洞路由存在致命冲突，导致校园网切 Wi-Fi 后 14 秒触发永久全网黑洞死锁、只能关机重启恢复，且违背「Claude 宁可断网也不暴露真实 IP」原则。现已彻底移除自动 `fail-open`，改为切网原地重建 + 手动安全开关 `tun-toggle.sh`。详见 [30 校园网切 Wi-Fi 黑洞死锁](30-campus-wifi-blackhole-deadlock.md)。
>
> **原一句话**：TUN 会把国内也一起兜住 —— 代理一挂，连国内都断；所以「代理连续不通」就自动撤 TUN，让系统回到纯直连。

# 29. 断联不许连累国内（fail-open）

## 现象（2026-12-06）

节点挂掉后，**不止国外上不去，国内也打不开**。用户唯一的自救办法是**退出 v2rayN**，
因为 TUN 一撤，所有流量回到系统直连，国内立刻恢复。

## 为什么会这样

```
国内域名 → 进 TUN → sing-box 判定 direct → 从物理网卡出去
                     ↑ 这一步依赖 sing-box 本身
```

「国内直连」从来不是真的直连，而是 **sing-box 的 direct 出站**。
代理挂掉时 sing-box 可能还在跑（TUN 兜着一切），但它的出站/DNS 已经不健康 →
连 direct 的那部分也一起废掉。

## 改法：fail-open 看门狗（在 `dnsguard.sh` 里）

每 30 秒用代理自己的 SOCKS 探一次（不经过 TUN）：

```bash
curl --socks5-hostname 127.0.0.1:10808 https://www.gstatic.com/generate_204
```

- **连续 3 次（≈90 秒）不通** → `launchctl bootout system/com.local.v2rayn-tun`
  → TUN 撤掉、DNS 还原为自动 → 系统回到纯直连，**国内立刻恢复**
- **恢复后探测成功** → 自动 `bootstrap` 把 TUN 挂回来
- 用 `/var/run/v2rayn-failopen` 记状态，避免重复动作

阈值 3 次是为了不被瞬时抖动触发（单次 30 秒）。

## 例外：Claude / 指纹浏览器在跑时**不自动撤**

撤 TUN 会让它们的流量改走直连 —— **真实 IP 直接暴露给目标站**，比"连不上"严重得多。
所以看门狗检测到 `claude` / `SunBrowser` / `AdsPower` 在跑时只记日志，
撤 TUN 必须用户显式执行 `sudo ./scripts/tun-toggle.sh off`。

优先级：**账号安全 > 国内可用性**。

## 取舍

- **fail-open**：代理挂了只牺牲国外，国内不受影响（本项目的选择）
- **fail-closed**：代理挂了全网断，但绝不泄漏真实 IP（`route-guard` 的黑洞就是这一层）

两者不冲突：黑洞负责「TUN 在的时候别漏」，fail-open 负责「TUN 治不好的时候别拖累国内」。

## 验收

逻辑用等价脚本跑过两种场景：连续失败 → 第 3 次撤 TUN；已撤状态下探测成功 → 自动挂回。
真实故障下的表现，以 `/var/log/v2rayn-dnsguard.log` 里出现
「代理连续 N 次不通 -> 撤 TUN」为准。
