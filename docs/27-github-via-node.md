> **一句话**：一条线通不通要看**目标**——住宅线对 `140.82.x:443` 只完成 TCP 握手就没了回音，换 CN2 节点立刻 200；按域名给 GitHub 单开一个出口即可。

# 27. GitHub 只在住宅线上不通（按域名单独出口）

## 现象（2026-11-21）

```
$ git fetch
fatal: unable to access 'https://github.com/winbeau/linger/':
LibreSSL SSL_connect: SSL_ERROR_SYSCALL in connection to github.com:443
```

- `curl -v`：`Connected to github.com (140.82.114.4) port 443` → `Client hello (OUT)` → 之后**没有任何回包**
- 所有 GitHub 域名一样：`api.github.com` / `raw.githubusercontent.com` / `codeload.github.com` 全 000
- 同一条线访问 Cloudflare、Google、Anthropic 都正常
- **换 SNI 也没用**：用 `www.google.com` 的 SNI 打 GitHub 的 IP，同样卡在 ClientHello
  → 不是按域名封的，是这条路径到 GitHub 就废
- `github.com:22` 能收到 SSH banner（但抖动），`ssh.github.com:443` 直接被关

## 对照

| 出口 | github.com |
|---|---|
| 住宅线（72.249.203.x → Comcast） | 000（ClientHello 无响应） |
| (赠送)德国CN2 | **200 / 1.9 s** |
| (赠送)美国CN2 | 200 / 2.9 s，650 KB/s |
| (赠送)日本CN2-3 | 200 / 5.2 s，302 KB/s |
| huawei1（北京云） | 000（境内直连 GitHub 本来就不稳） |

## 修法：`scripts/github-via-node.sh`

```bash
./scripts/github-via-node.sh on       # 起 127.0.0.1:1090（SOCKS，走德国CN2）+ 给 git 配好
./scripts/github-via-node.sh status   # 实测 github 能否 200
./scripts/github-via-node.sh off      # 停 + 摘掉 git 配置
```

- **不动 v2rayN、不动 sing-box** —— Claude 正在跑时也能装（不需要重启 TUN）
- 只给 `git config --global http.https://github.com/.proxy socks5h://127.0.0.1:1090`
- launchd 托管（`com.local.github-proxy`），崩溃自动拉起
- 节点名可用 `GITHUB_NODE` 覆盖，默认 `(赠送)德国CN2专线娱乐节点`

实测：`git fetch` 成功，`git clone` 一个仓库成功。

## 坑

1. **订阅服务返回的是 base64**（`dmxlc3M6...`），不是链接文本 —— 要自己解。
2. **`python3 - <<EOF` 会占掉 stdin**，不能再把订阅内容用管道喂给它 —— 改成写文件传路径。
3. 中文全角括号紧跟变量会炸：`$PORT（` → 必须写 `${PORT}（`，否则 `set -u` 报 unbound variable。
4. 这个代理只覆盖 **git**。浏览器打开 github.com 仍然走住宅线、仍然打不开；
   要全局生效得在 sing-box 里加一条 github 域名 → 该节点出站的规则（需重启 TUN）。
