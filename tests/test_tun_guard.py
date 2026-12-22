import importlib.util
import ipaddress
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = load("guard", "daemon/route-guard.py")
perapp = load("perapp", "scripts/per-app-routing.py")
harden = load("harden", "scripts/harden-claude-residential.py")
clients_guard = load("clients_guard", "scripts/_clients_guard.py")
net = ipaddress.ip_network


class Routes(unittest.TestCase):
    def test_dnsguard_never_bootouts_tun(self):
        source = (ROOT/"daemon/dnsguard.sh").read_text()
        self.assertNotIn("launchctl bootout", source)
        self.assertNotIn("v2rayn-failopen", source.replace("/bin/rm -f /var/run/v2rayn-failopen", ""))

    def test_dnsguard_logs_network_change_but_does_not_kickstart(self):
        """切网交给 run-tun 的原地重建；dnsguard 只记录，不再 kickstart 整个守护。"""
        source = (ROOT/"daemon/dnsguard.sh").read_text()
        self.assertNotIn('kickstart -k "$TUN_LABEL"', source)
        logic = source[source.index("BOUND=$("):source.index("# ================= 问题 1: DNS 回落到 on-link =================")]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"bound").write_text("en0 A 192.168.5.1 aa:bb:cc:dd:ee:01")
            (root/"log").write_text("")
            env = {"BOUND_STATE": str(root/"bound"), "PRIMARY_IF": "en0",
                   "CUR_ADDR": "B", "CUR_GW": "192.168.5.1", "CUR_MAC": "aa:bb:cc:dd:ee:01",
                   "LOGFILE": str(root/"log")}
            script = "log() { echo \"$*\" >> \"$LOGFILE\"; }\n" + logic
            subprocess.run(["/bin/bash", "-uc", script], check=True, env={**env})
            recorded = (root/"log").read_text()
            self.assertIn("网络变化", recorded)
            self.assertNotIn("kickstart", recorded)

    def test_route_guard_partial_failure_does_not_starve_other_routes(self):
        table = {net("0.0.0.0/0"): ("192.168.5.1", "UG", "en0")}
        scoped = {}
        def snapshot(defaults):
            defaults.update(scoped)
            return table.copy()

        def flaky_change(action, dest, gw, *flags):
            if "-ifscope" in flags:
                iface = flags[flags.index("-ifscope") + 1]
                key = (dest.version, iface)
                if action == "delete":
                    scoped.pop(key, None)
                else:
                    scoped[key] = (gw, "UG1I", iface)
                return
            if action == "add" and dest == net("10.0.0.0/8"):
                raise RuntimeError("transient route add failure")
            if action == "delete":
                table.pop(dest, None)
            else:
                table[dest] = (gw, "U1B" if "-blackhole" in flags else "U1", "lo0" if "-blackhole" in flags else "en0")

        holes = [net("10.0.0.0/8"), net("38.189.49.29/32")]
        with tempfile.TemporaryDirectory() as tmp, patch.object(guard, "STATE", Path(tmp)/"owned"), \
                patch.object(guard, "routes", snapshot), patch.object(guard, "change", flaky_change):
            guard.reconcile("arm")
            with self.assertRaises(RuntimeError):
                guard.reconcile("sync", holes)
            # 38.189.49.29/32 MUST still have been installed even though 10.0.0.0/8 failed
            self.assertIn(net("38.189.49.29/32"), table)
            self.assertEqual(table[net("38.189.49.29/32")][0], "192.168.5.1")
            # Failed key must be rolled back from owned state
            owned = __import__("json").loads((Path(tmp)/"owned").read_text())
            self.assertNotIn("10.0.0.0/8", owned)
            self.assertIn("38.189.49.29/32", owned)

    def test_harden_claude_residential_config_and_singbox_check(self):
        base_cfg = __import__("json").loads((ROOT/"config/sing-box.json").read_text())
        # Inject legacy issues: info log, WireGuard 192.168.99.0/24, duplicate qq.com rules
        base_cfg["log"]["level"] = "info"
        base_cfg["inbounds"][0]["route_exclude_address"] = ["10.0.0.0/8", "192.168.99.0/24"]
        base_cfg["dns"]["rules"].append({"server": "direct-dns-1", "domain_suffix": ["qq.com"]})
        base_cfg["dns"]["rules"].append({"server": "direct-dns-1", "domain_suffix": ["qq.com", "edu.cn"]})
        out = harden.transform_config(base_cfg, active_node_ips=["38.189.49.29"])
        self.assertEqual(out["log"]["level"], "warn")
        excl = out["inbounds"][0]["route_exclude_address"]
        self.assertNotIn("192.168.99.0/24", excl)
        self.assertIn("38.189.49.29/32", excl)
        # Only one qq.com rule survives (the superset)
        qq_dns = [r for r in out["dns"]["rules"] if "qq.com" in (r.get("domain_suffix") or [])]
        self.assertEqual(len(qq_dns), 1)
        self.assertIn("edu.cn", qq_dns[0]["domain_suffix"])
        # Claude domain & process rules come BEFORE geosite-cn / geoip-cn
        r_rules = out["route"]["rules"]
        idx_claude = next(i for i, r in enumerate(r_rules) if "claude.ai" in (r.get("domain_suffix") or []))
        idx_proc = next(i for i, r in enumerate(r_rules) if any("SunBrowser" in p for p in (r.get("process_path_regex") or [])))
        idx_cn = next(i for i, r in enumerate(r_rules) if r.get("rule_set") == ["geoip-cn"])
        self.assertLess(idx_claude, idx_cn)
        self.assertLess(idx_proc, idx_cn)
        # Validate against live sing-box & route-guard if present
        if Path("/usr/local/libexec/v2rayn-tun/sing-box").exists():
            harden.validate_config(out, Path("/usr/local/libexec/v2rayn-tun/sing-box"), ROOT/"daemon/route-guard.py")

    def test_clients_guard_patterns(self):
        names = {p for p, _ in clients_guard.WATCH}
        for required in ("SunBrowser", "AdsPower Global", "claude", "claude.exe", "Claude"):
            self.assertIn(required, names)

    def test_no_catchall(self):
        config = {"route": {"rules": [{"process_name": [], "outbound": perapp.NODE_TAG},
                                      {"ip_is_private": True, "outbound": "direct"}]}}
        out, _ = perapp.patch(config, None)
        self.assertEqual(out["route"]["rules"], config["route"]["rules"][1:])
        self.assertEqual(perapp.patch(out, None)[0], out)

    def test_capture_preserves_coverage(self):
        tun = {"address": ["172.19.0.1/30", "fdfe::1/126"], "auto_route": True,
               "route_exclude_address": ["10.0.0.0/8", "198.51.100.42/32", "2001:db8::2/128"]}
        excluded = guard.prefixes(tun["route_exclude_address"])
        guard.split_capture(tun)
        ranges = guard.prefixes(tun["route_address"])
        self.assertTrue(all(n.prefixlen > 1 for n in ranges))
        for version, zero in ((4, "0.0.0.0/8"), (6, "::/8")):
            original_holes = [net(zero)] + [n for n in excluded if n.version == version]
            family = [n for n in ranges if n.version == version]
            self.assertFalse(any(n.overlaps(h) for n in family for h in original_holes))
            total = sum(n.num_addresses for n in ipaddress.collapse_addresses(family + original_holes))
            self.assertEqual(total, 1 << net(zero).max_prefixlen)

    def test_guard_lifecycle(self):
        table = {net("0.0.0.0/0"): ("192.168.1.1", "UG", "en0"),
                 net("192.168.99.0/24"): ("link#10", "U", "utun2")}
        scoped = {(6, "utun3"): ("fe80::1%utun3", "UGI", "utun3")}
        def snapshot(defaults):
            defaults.update(scoped)
            return table.copy()

        def change(action, dest, gw, *flags):
            if "-ifscope" in flags:
                iface = flags[flags.index("-ifscope") + 1]
                key = (dest.version, iface)
                if action == "delete":
                    del scoped[key]
                else:
                    self.assertNotIn(key, scoped)
                    scoped[key] = (gw, "UG1I", iface)
                return
            if action == "delete":
                del table[dest]
            else:
                self.assertNotIn(dest, table)
                table[dest] = (gw, "U1B" if "-blackhole" in flags else "U1", "lo0" if "-blackhole" in flags else "en0")
        holes = [net("198.51.100.42"), net("192.168.99.0/24")]
        with tempfile.TemporaryDirectory() as tmp, patch.object(guard, "STATE", Path(tmp)/"owned"), \
                patch.object(guard, "routes", snapshot), patch.object(guard, "change", change):
            guard.reconcile("arm")
            guard.reconcile("sync", holes)
            guard.reconcile("sync", holes)
            self.assertEqual(scoped[4, "en0"][0], "192.168.1.1")
            del table[net("0.0.0.0/0")]
            guard.reconcile("sync", holes)
            self.assertNotIn((4, "en0"), scoped)
            self.assertTrue(all(n in table for n in guard.HALVES))
            self.assertNotIn(holes[0], table)
            table[net("0.0.0.0/0")] = ("192.168.2.1", "UG", "en1")
            guard.reconcile("sync", holes)
            self.assertEqual(table[holes[0]][0], "192.168.2.1")
            self.assertEqual(scoped[4, "en1"][0], "192.168.2.1")
            table[net("::/0")] = ("fe80::1%utun3", "UG", "utun3")
            guard.reconcile("sync", holes)
            del table[net("::/0")]
            guard.reconcile("off")
            guard.reconcile("off")
            self.assertEqual(set(table), {net("0.0.0.0/0"), holes[1]})
            self.assertEqual(scoped, {(6, "utun3"): ("fe80::1%utun3", "UGI", "utun3")})
            table[guard.HALVES[-1]] = ("fe80::1", "UG", "utun3")
            before = table.copy()
            with self.assertRaises(RuntimeError):
                guard.reconcile("arm")
            self.assertEqual(table, before)

    def test_run_tun_apply_excludes_filters_wireguard_segment(self):
        """run-tun.sh 合并排除清单时，必须丢掉与 WireGuard 段冲突的网段。"""
        source = (ROOT / "daemon/run-tun.sh").read_text()
        func = source[source.index("apply_excludes()"):]
        start = func.index("<<'PYEOF'")
        start = func.index("\n", start) + 1
        script = func[start:func.index("\nPYEOF", start)]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = json.loads((ROOT / "config/sing-box.json").read_text())
            cfg["inbounds"][0]["route_exclude_address"] = ["10.0.0.0/8", "192.168.99.0/24"]
            conf = root / "config.json"
            conf.write_text(json.dumps(cfg))
            excl_file = root / "tun-exclude.txt"
            excl_file.write_text("# comment\n192.168.99.0/24\n10.0.0.0/8\n192.168.99.128/25\n")
            log = root / "run.log"
            subprocess.run(
                [sys.executable, "-", str(conf), str(excl_file), str(root / "xray.json"), str(log)],
                input=script, check=True, text=True, capture_output=True)
            out = json.loads(conf.read_text())
            excl = out["inbounds"][0]["route_exclude_address"]
            self.assertNotIn("192.168.99.0/24", excl)
            self.assertNotIn("192.168.99.128/25", excl)
            self.assertIn("10.0.0.0/8", excl)   # 校园网必须保留
            for r in out["route"]["rules"]:
                if r.get("outbound") == "direct" and "ip_cidr" in r:
                    self.assertNotIn("192.168.99.0/24", r["ip_cidr"])
                    self.assertNotIn("192.168.99.128/25", r["ip_cidr"])

    def test_run_tun_probe_debounces_and_avoids_spurious_dns_flush(self):
        """探针连续失败 2 次才告警；单次抖动与单国外目标异常不误清 DNS 缓存。"""
        source = (ROOT / "daemon/run-tun.sh").read_text()
        start = source.index("probe_net() {")
        end = source.index("\n}\n", start) + 3
        func = (source[start:end].replace("/usr/bin/curl", "curl")
                .replace("/sbin/route", "true")
                .replace("/usr/sbin/scutil", "true"))
        self.assertIn("--max-time 7", func)
        with tempfile.TemporaryDirectory() as tmp:
            logf = Path(tmp) / "log"
            flushf = Path(tmp) / "flush"
            logf.write_text("")
            flushf.write_text("")
            harness = (
                'log() { echo "$*" >> "$LOGFILE"; }\n'
                'flush_dns_cache() { echo flush >> "$FLUSHFILE"; }\n'
                'curl() {\n'
                '  case "$*" in\n'
                '    *baidu*)    printf "%s" "$R_CN" ;;\n'
                '    *google*)   printf "%s" "$R_NET" ;;\n'
                '    *deepseek*) printf "%s" "$R_DS" ;;\n'
                '  esac\n'
                '}\n' + func +
                '\nPROBE_STATE=\nPROBE_TICK=0\nPROBE_BAD_SINCE=0\nPROBE_FAIL_STREAK=0\n'
                # 1) 单次全挂后立刻恢复 -> 不告警、不清缓存
                'R_CN=000 R_NET=000 R_DS=000; probe_net\n'
                'R_CN=200 R_NET=204 R_DS=405; probe_net\n'
                # 2) 仅国外单目标连续 2 次超时 -> 第 2 次告警，但跳过清 DNS 缓存
                'R_CN=200 R_NET=000 R_DS=405; probe_net\n'
                'R_CN=200 R_NET=000 R_DS=405; probe_net\n'
                'R_CN=200 R_NET=204 R_DS=405; probe_net\n'
                # 3) 国内+国外连续 3 次失败 -> 第 2 次告警并清缓存 1 次，恢复时记恢复
                'R_CN=000 R_NET=000 R_DS=000; probe_net\n'
                'R_CN=000 R_NET=000 R_DS=000; probe_net\n'
                'R_CN=000 R_NET=000 R_DS=000; probe_net\n'
                'R_CN=200 R_NET=204 R_DS=405; probe_net\n'
            )
            subprocess.run(["/bin/bash", "-c", harness], check=True,
                           env={**__import__("os").environ, "LOGFILE": str(logf), "FLUSHFILE": str(flushf)})
            lines = logf.read_text().splitlines()
            flushes = flushf.read_text().splitlines()
            self.assertEqual(len(lines), 4, lines)
            self.assertIn("跳过清 DNS 缓存", lines[0])
            self.assertIn("恢复", lines[1])
            self.assertIn("已清 DNS 缓存", lines[2])
            self.assertIn("恢复", lines[3])
            self.assertEqual(len(flushes), 1, flushes)

    def test_domestic_dns_uses_plain_tcp_not_doh(self):
        """国内 DNS 走 TCP 53 的 AliDNS，不再走 DoH（avoid HTTP/2 keepalive 断连）。"""
        fx = load("fixdns", "scripts/fix-easyconnect-dns.py")
        base = json.loads((ROOT / "config/sing-box.json").read_text())
        out = fx.candidate(base)
        for s in out["dns"]["servers"]:
            if s.get("tag") in ("local-local", "direct-dns-1"):
                self.assertEqual(s.get("type"), "tcp", s)
                self.assertNotIn("path", s)

    def test_proxy_plists_and_priority_boost(self):
        """TUN/DNS plist 必须为 Interactive（不能是 Background PRI=4），且 boost_proxy_priority 幂等提权。"""
        import plistlib
        tun_plist = ROOT / "launchd/com.local.v2rayn-tun.plist"
        dns_plist = ROOT / "launchd/com.local.v2rayn-dnsguard.plist"
        for p in (tun_plist, dns_plist):
            subprocess.run(["/usr/bin/plutil", "-lint", str(p)], check=True, capture_output=True)
            data = plistlib.loads(p.read_bytes())
            self.assertEqual(data.get("ProcessType"), "Interactive", p)
        self.assertEqual(plistlib.loads(tun_plist.read_bytes()).get("Nice"), -10)

        source = (ROOT / "daemon/run-tun.sh").read_text()
        start = source.index("boost_pid() {")
        end = source.index("sync_routes() {", start)
        func = (source[start:end]
                .replace("/bin/ps", "ps_stub")
                .replace("/usr/bin/pgrep", "pgrep_stub")
                .replace("/usr/bin/renice", "renice_stub")
                .replace("/usr/sbin/taskpolicy", "taskpolicy_stub"))
        with tempfile.TemporaryDirectory() as tmp:
            calls = Path(tmp) / "calls"
            calls.write_text("")
            harness = (
                'ps_stub() {\n'
                '  case "$4" in\n'
                '    101) echo "0 4" ;;\n'
                '    202) echo "0 31" ;;\n'
                '    303) echo "-10 46" ;;\n'
                '    404) echo "0 20" ;;\n'
                '  esac\n'
                '}\n'
                'pgrep_stub() {\n'
                '  case "$2" in\n'
                '    xray) echo "202 303" ;;\n'
                '    wireguard-go) echo "404" ;;\n'
                '  esac\n'
                '}\n'
                'renice_stub() { echo "renice $*" >> "$CALLS"; }\n'
                'taskpolicy_stub() { echo "taskpolicy $*" >> "$CALLS"; }\n'
                + func +
                '\nSB_PID=101\nboost_proxy_priority\n'
            )
            subprocess.run(["/bin/bash", "-c", harness], check=True,
                           env={**__import__("os").environ, "CALLS": str(calls)})
            got = calls.read_text().splitlines()
            self.assertEqual(got, [
                "renice -n -10 -p 101",
                "taskpolicy -B -t 0 -l 0 -p 101",
                "renice -n -10 -p 202",
                "taskpolicy -B -t 0 -l 0 -p 202",
                "renice -n -10 -p 404",
                "taskpolicy -B -t 0 -l 0 -p 404",
            ])
