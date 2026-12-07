# 06 · 公网 SSH 反向隧道运维（`expose-ssh`）

> **一句话**：`launchctl` 显示 `state = running` 只代表进程活着，不代表跳板机端口真在监听 —— 验收必须去**对端**抓 `SSH-2.0-` banner。

*(原 docs 26)*

## 结构

```
外部 ── ssh -p 22001 winbeau@1.92.76.152 ──▶ huawei1:22001
                                              │ 反向隧道（router 用户，端口池 22001-22007）
                                              └──▶ 本机 127.0.0.1:22
```

## 踩过的坑与自愈

- **半死状态（2026-11-21）**：`remote port forwarding failed` 重试风暴中，某次进程 TCP 连上了但远端转发未生效，导致本地 `running` 而跳板机根本没有监听 22001。
- **验收标准**：必须从跳板机通过 `/dev/tcp/127.0.0.1/22001` 读出 8 字节 `SSH-2.0-` banner（注意用 `head -c 8`，banner 仅 21 字节，`head -c 30` 会卡超时）；公网侧用 `ssh -o PreferredAuthentications=none` 收到 `Permission denied (publickey)` 才算真正打通。
- **日常命令**（`heal` 已集成对端探测，只在对端不通时重建，由 `com.local.expose-ssh-heal` 定时巡检）：
  ```bash
  ./scripts/expose-ssh.sh status
  ./scripts/expose-ssh.sh heal
  ```
- 跳板机 `90-router.conf` 的 `PermitListen` 是端口池唯一依据，改端口需两边同步。
