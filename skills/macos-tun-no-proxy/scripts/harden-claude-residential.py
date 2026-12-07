#!/usr/bin/env python3
"""加固与核验「Claude 永远走家宽」的多层防线。

用法:
  python3 scripts/harden-claude-residential.py check     # 只读核验全部 6 层防线
  sudo python3 scripts/harden-claude-residential.py apply  # 清理并加固 sing-box config.json
"""
import argparse
import collections
import ipaddress
import json
import os
import pwd
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

BASE_TUN = Path("/usr/local/libexec/v2rayn-tun")
DEFAULT_CONF = BASE_TUN / "config.json"
SINGBOX = BASE_TUN / "sing-box"
ROUTE_GUARD = BASE_TUN / "route-guard.py"

CLAUDE_DOMAINS = [
    "anthropic.com",
    "anthropic.dev",
    "claude.ai",
    "claude.com",
    "clau.de",
    "claudeusercontent.com",
]

CLAUDE_PROCESS_REGEX = [
    r".*SunBrowser\.app.*",
    r".*/claude(\.exe)?$",
    r".*/Claude\.app/.*",
]

# 明确不应出现在 route_exclude_address 里的网段（如 WireGuard 隧道段）
FORBIDDEN_EXCLUDES = {
    "192.168.99.0/24",
}

RESIDENTIAL_KEYWORDS = ("住宅", "家宽", "residential")


def resolve_user_home() -> Path:
    sudo_user = os.environ.get("SUDO_USER")
    if sudo_user:
        try:
            return Path(pwd.getpwnam(sudo_user).pw_dir)
        except KeyError:
            pass
    if os.geteuid() == 0:
        try:
            console_uid = os.stat("/dev/console").st_uid
            if console_uid:
                return Path(pwd.getpwuid(console_uid).pw_dir)
        except (OSError, KeyError):
            pass
    return Path.home()


def _dedup_rules(rules):
    """移除重复的完全相同规则（保序），并合并早期脚本累积的重复 qq.com 直连规则。"""
    seen = []
    out = []
    # 先找出最全的 qq.com 直连规则集合，避免历史上 4~6 份子集副本并存
    qq_indices = [
        i for i, r in enumerate(rules)
        if isinstance(r.get("domain_suffix"), list) and "qq.com" in r["domain_suffix"]
    ]
    keep_qq_idx = None
    if qq_indices:
        keep_qq_idx = max(qq_indices, key=lambda i: len(rules[i]["domain_suffix"]))
    for i, r in enumerate(rules):
        if i in qq_indices and i != keep_qq_idx:
            continue
        key = json.dumps(r, sort_keys=True, ensure_ascii=False)
        if key in seen:
            continue
        seen.append(key)
        out.append(r)
    return out


def _is_claude_domain_rule(rule) -> bool:
    ds = rule.get("domain_suffix")
    return isinstance(ds, list) and "anthropic.com" in ds and "claude.ai" in ds


def _is_claude_proc_rule(rule) -> bool:
    pr = rule.get("process_path_regex")
    return isinstance(pr, list) and any("SunBrowser" in p for p in pr)


def transform_config(cfg: dict, active_node_ips=()) -> dict:
    """返回加固后的 sing-box 配置副本（纯函数，便于单测）。"""
    d = json.loads(json.dumps(cfg), object_pairs_hook=collections.OrderedDict)

    # 1. 日志级别改为 warn，避免 v2rayn-tun.log 暴涨至数 GB
    log_cfg = d.setdefault("log", collections.OrderedDict())
    log_cfg["level"] = "warn"
    log_cfg["timestamp"] = True

    # 2. 清理 TUN route_exclude_address：去掉 WireGuard 段、去重、补齐当前节点 IP（未开 jump 时）
    tun = next((i for i in d.get("inbounds", []) if i.get("type") == "tun"), None)
    if tun is not None:
        jump_active = any(o.get("tag") == "jump" for o in d.get("outbounds", []))
        excl = []
        for cidr in (tun.get("route_exclude_address") or []):
            if cidr in FORBIDDEN_EXCLUDES:
                continue
            if cidr not in excl:
                excl.append(cidr)
        if not jump_active:
            for ip_str in active_node_ips:
                try:
                    ip = ipaddress.ip_address(ip_str.strip())
                except ValueError:
                    continue
                if ip.is_loopback or ip.is_private:
                    continue
                cidr = f"{ip}/{ip.max_prefixlen}"
                if cidr not in excl:
                    excl.append(cidr)
        tun["route_exclude_address"] = excl

    # 3. DNS 规则：去重 + 在 geosite-private 之后、所有国内直连规则之前插入 Claude 专属远端 DoH 规则
    dns_rules = _dedup_rules(d.setdefault("dns", {}).setdefault("rules", []))
    dns_rules = [r for r in dns_rules if not _is_claude_domain_rule(r) and not _is_claude_proc_rule(r)]
    dns_pos = next(
        (i + 1 for i, r in enumerate(dns_rules) if r.get("rule_set") == ["geosite-private"]),
        0,
    )
    dns_rules.insert(dns_pos, collections.OrderedDict([
        ("server", "remote-dns-1"),
        ("domain_suffix", list(CLAUDE_DOMAINS)),
    ]))
    dns_rules.insert(dns_pos + 1, collections.OrderedDict([
        ("server", "remote-dns-1"),
        ("process_path_regex", list(CLAUDE_PROCESS_REGEX)),
    ]))
    d["dns"]["rules"] = dns_rules

    # 4. Route 规则：去重 + 在 geosite-private 之后、所有国内直连规则之前插入 Claude/SunBrowser 强制 proxy 规则
    route_rules = _dedup_rules(d.setdefault("route", {}).setdefault("rules", []))
    route_rules = [r for r in route_rules if not _is_claude_domain_rule(r) and not _is_claude_proc_rule(r)]
    # 清理历史遗留的、包含 WireGuard 192.168.99.0/24 的旧 ip_cidr direct 规则
    for r in route_rules:
        if r.get("outbound") == "direct" and isinstance(r.get("ip_cidr"), list):
            r["ip_cidr"] = [c for c in r["ip_cidr"] if c not in FORBIDDEN_EXCLUDES]
    route_rules = [r for r in route_rules if not (isinstance(r.get("ip_cidr"), list) and not r["ip_cidr"])]

    route_pos = next(
        (i + 1 for i, r in enumerate(route_rules) if r.get("rule_set") == ["geosite-private"]),
        0,
    )
    route_rules.insert(route_pos, collections.OrderedDict([
        ("outbound", "proxy"),
        ("domain_suffix", list(CLAUDE_DOMAINS)),
    ]))
    route_rules.insert(route_pos + 1, collections.OrderedDict([
        ("outbound", "proxy"),
        ("process_path_regex", list(CLAUDE_PROCESS_REGEX)),
    ]))
    d["route"]["rules"] = route_rules

    return d


def read_v2rayn_nodes(home: Path):
    db_p = home / "Library/Application Support/v2rayN/guiConfigs/guiNDB.db"
    cfg_p = home / "Library/Application Support/v2rayN/guiConfigs/guiNConfig.json"
    active = None
    all_ips = []
    if db_p.exists():
        con = sqlite3.connect(str(db_p))
        for (addr,) in con.execute(
            "SELECT DISTINCT Address FROM ProfileItem WHERE StreamSecurity='reality' AND Address NOT LIKE '127.%'"
        ):
            if addr:
                all_ips.append(addr)
        if cfg_p.exists():
            idx = json.load(open(cfg_p, encoding="utf-8")).get("IndexId")
            active = con.execute(
                "SELECT Remarks, Address, Port, StreamSecurity FROM ProfileItem WHERE IndexId=?",
                (idx,),
            ).fetchone()
    return active, all_ips


def validate_config(cfg: dict, singbox_bin: Path = SINGBOX, guard_script: Path = ROUTE_GUARD):
    with tempfile.TemporaryDirectory() as tmp:
        raw = Path(tmp) / "raw.json"
        prepared = Path(tmp) / "prepared.json"
        raw.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")
        if singbox_bin.exists():
            r = subprocess.run([str(singbox_bin), "check", "-c", str(raw)], capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"sing-box check(raw) 失败: {r.stderr.strip() or r.stdout.strip()}")
        if guard_script.exists():
            shutil.copy2(raw, prepared)
            r = subprocess.run(["/usr/bin/python3", str(guard_script), "prepare", str(prepared)],
                               capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"route-guard prepare 失败: {r.stderr.strip() or r.stdout.strip()}")
            if singbox_bin.exists():
                r = subprocess.run([str(singbox_bin), "check", "-c", str(prepared)], capture_output=True, text=True)
                if r.returncode != 0:
                    raise RuntimeError(f"sing-box check(prepared) 失败: {r.stderr.strip() or r.stdout.strip()}")


def cmd_apply(args):
    conf_path = Path(args.config)
    if not conf_path.exists():
        raise SystemExit(f"✗ 找不到配置: {conf_path}")
    home = resolve_user_home()
    _, node_ips = read_v2rayn_nodes(home)
    orig = json.loads(conf_path.read_text(encoding="utf-8"), object_pairs_hook=collections.OrderedDict)
    new_cfg = transform_config(orig, active_node_ips=node_ips)
    validate_config(new_cfg)

    stamp = time.strftime("%Y%m%d-%H%M%S")
    bak = conf_path.with_name(f"{conf_path.name}.bak-harden-{stamp}")
    shutil.copy2(conf_path, bak)
    tmp = conf_path.with_name(f"{conf_path.name}.tmp-{os.getpid()}")
    tmp.write_text(json.dumps(new_cfg, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o644)
    tmp.replace(conf_path)
    print(f"✓ 已备份至 {bak}")
    print(f"✓ 已加固 {conf_path}:")
    print(f"  - log.level = {new_cfg['log']['level']}")
    print(f"  - dns.rules = {len(new_cfg['dns']['rules'])} 条（已置顶 Claude 域名与进程规则）")
    print(f"  - route.rules = {len(new_cfg['route']['rules'])} 条（已置顶 Claude 域名与 SunBrowser/claude 进程规则）")
    tun = next(i for i in new_cfg["inbounds"] if i.get("type") == "tun")
    print(f"  - route_exclude_address = {len(tun.get('route_exclude_address', []))} 条（已剔除 WireGuard 冲突段）")


def cmd_check(args):
    home = resolve_user_home()
    conf_path = Path(args.config)
    ok_all = True

    def report(ok, title, detail):
        nonlocal ok_all
        if not ok:
            ok_all = False
        icon = "✓" if ok else "✗"
        print(f"  {icon} {title:<22} {detail}")

    print("=== Claude 家宽防线 6 层核验 ===")

    # 1. v2rayN 活跃节点
    active, _ = read_v2rayn_nodes(home)
    if active:
        remarks, addr, port, sec = active
        is_res = any(k in (remarks or "").lower() for k in RESIDENTIAL_KEYWORDS)
        report(is_res, "1. v2rayN 活跃节点", f"{remarks} ({addr}:{port})")
    else:
        report(False, "1. v2rayN 活跃节点", "未读到活跃节点")

    # 2. Layer 2 xray 路由（禁国内直连）
    xray_p = home / "Library/Application Support/v2rayN/binConfigs/config.json"
    if xray_p.exists():
        xc = json.loads(xray_p.read_text(encoding="utf-8"))
        cn_direct = [
            r for r in xc.get("routing", {}).get("rules", [])
            if r.get("outboundTag") == "direct"
            and any("cn" in str(x) for x in (r.get("ip") or []) + (r.get("domain") or []))
        ]
        report(not cn_direct, "2. xray 第2层路由",
               "无 geoip:cn/geosite:cn 直连 (fail-closed)" if not cn_direct else f"存在国内直连规则: {cn_direct}")
    else:
        report(False, "2. xray 第2层路由", f"找不到 {xray_p}")

    # 3. Layer 1 sing-box 配置
    if conf_path.exists():
        sc = json.loads(conf_path.read_text(encoding="utf-8"))
        has_dns_dom = any(_is_claude_domain_rule(r) and r.get("server") == "remote-dns-1" for r in sc.get("dns", {}).get("rules", []))
        has_rt_dom = any(_is_claude_domain_rule(r) and r.get("outbound") == "proxy" for r in sc.get("route", {}).get("rules", []))
        has_rt_proc = any(_is_claude_proc_rule(r) and r.get("outbound") == "proxy" for r in sc.get("route", {}).get("rules", []))
        tun = next((i for i in sc.get("inbounds", []) if i.get("type") == "tun"), {})
        has_wg_bug = bool(FORBIDDEN_EXCLUDES & set(tun.get("route_exclude_address") or []))
        lvl = sc.get("log", {}).get("level")
        ok_sb = has_dns_dom and has_rt_dom and has_rt_proc and not has_wg_bug and lvl in ("warn", "error")
        report(ok_sb, "3. sing-box 第1层规则",
               f"claude域名DNS={has_dns_dom} 路由={has_rt_dom} 进程={has_rt_proc} wg冲突={has_wg_bug} log={lvl}")
    else:
        report(False, "3. sing-box 第1层规则", f"找不到 {conf_path}")

    # 4. 内核黑洞与 TUN 守护
    rg = subprocess.run(["/usr/bin/python3", str(ROUTE_GUARD), "status"], capture_output=True, text=True)
    gap = Path("/var/run/v2rayn-tun.gap-check").read_text().strip() if Path("/var/run/v2rayn-tun.gap-check").exists() else "?"
    tun_up = "172.19.0.1" in subprocess.run(["/sbin/ifconfig", "-a"], capture_output=True, text=True).stdout
    failopen_left = Path("/var/run/v2rayn-failopen").exists()
    report(rg.returncode == 0 and tun_up and gap == "blocked" and not failopen_left,
           "4. 内核黑洞与 TUN",
           f"blackhole={'4/4' if rg.returncode == 0 else '残缺'} tun={'UP' if tun_up else 'DOWN'} gap={gap} failopen残留={failopen_left}")

    # 5. 系统代理 / DNS / 日志轮转
    proxy_out = subprocess.run(["/usr/sbin/scutil", "--proxy"], capture_output=True, text=True).stdout
    proxy_clean = ("HTTPEnable : 0" in proxy_out) and ("SOCKSEnable : 0" in proxy_out)
    rot_ok = Path("/etc/newsyslog.d/v2rayn-tun.conf").exists()
    report(proxy_clean and rot_ok, "5. 系统代理与日志轮转",
           f"系统代理关闭={proxy_clean} newsyslog.d={rot_ok}")

    # 6. 实测出口一致性（TUN == SOCKS 10808）
    if not args.no_net:
        tun_ip = subprocess.run(["/usr/bin/curl", "-s", "--max-time", "10", "https://api.ipify.org"],
                                capture_output=True, text=True).stdout.strip()
        socks_ip = subprocess.run(
            ["/usr/bin/curl", "-s", "--max-time", "10", "--socks5-hostname", "127.0.0.1:10808", "https://api.ipify.org"],
            capture_output=True, text=True).stdout.strip()
        report(bool(tun_ip) and tun_ip == socks_ip, "6. 实测出口一致性",
               f"TUN={tun_ip or '?'}  SOCKS={socks_ip or '?'}")

    sys.exit(0 if ok_all else 1)


def main():
    p = argparse.ArgumentParser(description="加固与核验 Claude 家宽防线")
    sub = p.add_subparsers(dest="cmd", required=True)
    p_chk = sub.add_parser("check", help="只读核验全部 6 层防线")
    p_chk.add_argument("--config", default=str(DEFAULT_CONF))
    p_chk.add_argument("--no-net", action="store_true", help="跳过联网出口实测")
    p_app = sub.add_parser("apply", help="备份、校验并加固 sing-box config.json")
    p_app.add_argument("--config", default=str(DEFAULT_CONF))
    args = p.parse_args()
    if args.cmd == "check":
        cmd_check(args)
    else:
        cmd_apply(args)


if __name__ == "__main__":
    main()
