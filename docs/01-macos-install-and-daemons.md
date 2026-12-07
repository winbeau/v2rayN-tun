# 01 · macOS 安装、守护进程与 Cmd+Q 保护

> **一句话**：v2rayN 7.x 把「每次必须输密码开 TUN」写死在内存变量里 —— 本仓库用独立 root 守护接管 TUN，并解决签名、IPv6 泄漏、`launchctl` 异步竞态与 TCC 辅助功能授权坑。

*(合并自原 docs 01 / 02 / 03 / 07 / 12)*

## 1. v2rayN 报「已损坏」与 Dock 常驻

- **隔离标记与签名损坏是两件独立的事**，只去 quarantine 仍可能因 adhoc 签名损坏打不开：
  ```bash
  xattr -dr com.apple.quarantine /Applications/v2rayN.app
  codesign --force --deep --sign - /Applications/v2rayN.app
  ```
- **macOS 26.4+ 覆盖二进制陷阱**：直接 `cp` 覆盖 adhoc 签名的 `sing-box` 后，内核 `taskgated` 会静默 `SIGKILL`（退出码 137，而 `codesign -v` 仍谎称 valid）。`install.sh` 先 `rm` 换 inode 再 `cp` 并重新 `codesign --force --sign -`。
- **Dock 常驻**：`v2rayN` 默认以 `UIElement` 后台运行无 Dock 图标，在 `guiNConfig.json` 或 GUI 开关里配置即可；登录自启由 `v2rayN-LaunchAgent.plist` 负责（仅改应用内设置有时不生效）。

## 2. 为什么必须用独立 root 守护接管 TUN

v2rayN 源码里 `AllowEnableTun()` 只检查纯内存字段 `AppManager.Instance.LinuxSudoPwd`（不持久化），每次启动必重置 `EnableTun = false` 并重写 `run_as_sudo.sh`。

- **严禁 `sudoers` NOPASSWD**：那等于给用户可写目录下的 `sing-box` / 脚本开免密 root 提权通道。
- **正确方案**：`install.sh` 把 `sing-box`、`.srs` 规则集与脚本复制到 `root:wheel` 拥有的 `/usr/local/libexec/v2rayn-tun/`，由 `LaunchDaemon` 托管，v2rayN 只负责运行 `xray` 监听 `127.0.0.1:10808`。
- **防路由自环**：`sing-box` 配置 `auto_detect_interface: true` + `process_path`（xray/sing-box 直连）+ 节点 `/32` 旁路路由。

## 3. IPv6 泄漏与 on-link DNS

- **IPv6 完全泄漏**：仅给 TUN 配 IPv4 地址时，所有 IPv6 流量绕过代理直连出去。必须同时给 TUN 分配 IPv6 地址（`fdfe:dcba:9876::1/126`）并在路由前部加 `::/0 → reject` + DNS `strategy: ipv4_only`，同时由 `route-guard.py` 武装 `::/1` 与 `8000::/1` 黑洞。
- **`hijack-dns` 拦不住同网段 (on-link) DNS**：路由器下发的同网段 IPv4/IPv6 DNS 走链路直连、不进 TUN，导致解析被污染或出现假 AAAA。`dnsguard.sh` 将主接口 DNS 维持在公网地址（`223.5.5.5 119.29.29.29`），让 DNS 查询跟随默认路由进 TUN 劫持；退出 `v2rayN` 后还原原始 DNS。

## 4. `launchctl` 异步竞态与 GUI domain

- **`launchctl bootout` 是异步的**：立刻 `bootstrap` 会报 `Bootstrap failed: 5: Input/output error`。`install.sh` 轮询 `launchctl print` 等待旧实例彻底消失后再重试 `bootstrap`。
- **操作用户 LaunchAgent 必须用 `gui/<uid>`**：root 下 `sudo -u` 无法操作登录用户的 GUI domain，必须用 `launchctl bootstrap gui/$TARGET_UID ...`。
- **占位符检查**：plist 里的 `__USER_HOME__` 若未替换，launchd 会报 `EX_CONFIG (78)`；写完 plist 必跑 `plutil -lint`（XML 注释里含 `--` 会提前截断注释）。

## 5. Cmd+Q 误退出保护（`quit-guard`）与 TCC 签名坑

`daemon/quit-guard.swift` 用 `CGEventTap` 在按键层拦截前台为 `2dust.v2rayN` 的 `Cmd+Q`：全屏毛玻璃 + 进度条，按住满 **8 秒**才退出，松手取消（v2rayN 全程不退出、不断网）。

三条踩血换来的铁律：
1. **先备本地代码签名证书再编译**（一次性 `./scripts/setup-signing-cert.sh`）：macOS TCC 辅助功能授权对 adhoc 签名按 `CDHash` 校验，**每次重编译授权立即失效**；用固定证书签名后绑定 `certificate root`，重编译不失效。
   ```bash
   codesign -d -r- /usr/local/libexec/v2rayn-tun/quit-guard   # 应见 certificate root，非 cdhash
   ```
2. **事件回调严禁阻塞，且绝不调 `AXIsProcessTrustedWithOptions(prompt: true)`**：回调阻塞会冻住整机键盘；`prompt: true` 配合 `KeepAlive` 会造成授权弹窗无限循环（且默认按钮是 Deny）。无权限时静默退出靠 `ThrottleInterval` 限频。
3. **禁止不带标识跑 `tccutil reset Accessibility`**：会清空整机所有应用（含终端）的辅助功能授权。查 TCC 故障看系统日志：
   ```bash
   log show --last 20m --predicate 'subsystem == "com.apple.TCC"' --style compact | grep -i quit-guard
   killall universalAccessAuthWarn   # 关掉卡住的授权框
   ```
