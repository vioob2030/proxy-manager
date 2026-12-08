import datetime as dt
import hashlib
import http.client
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from unittest import mock

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, REPO_ROOT)
import hy2ctl  # noqa: E402


class StaticSyntaxTests(unittest.TestCase):
    def test_shell_and_python_syntax(self):
        subprocess.run([sys.executable, "-m", "py_compile", os.path.join(REPO_ROOT, "hy2ctl.py")], check=True)
        subprocess.run(["sh", "-n", os.path.join(REPO_ROOT, "install.sh")], check=True)
        for script in ("hy2.sh", "proxyctl.sh", "anytls-manager.sh", "ssrmu-modern.sh"):
            subprocess.run(["bash", "-n", os.path.join(REPO_ROOT, script)], check=True)

    def test_cli_help_exits_zero(self):
        for script in ("proxyctl.sh", "anytls-manager.sh", "ssrmu-modern.sh"):
            res = subprocess.run(
                ["bash", os.path.join(REPO_ROOT, script), "--help"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=True,
            )
            self.assertTrue(len(res.stdout.strip()) > 0)


class Hy2CtlTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.etc_dir = os.path.join(self.root, "etc-hy2")
        self.backup_dir = os.path.join(self.etc_dir, "backups")
        self.hy_dir = os.path.join(self.root, "etc-hysteria")
        self.source_env = os.path.join(self.root, "source.env")

        self.patches = [
            mock.patch.object(hy2ctl, "APP_DIR", os.path.join(self.root, "app")),
            mock.patch.object(hy2ctl, "ETC_DIR", self.etc_dir),
            mock.patch.object(hy2ctl, "BACKUP_DIR", self.backup_dir),
            mock.patch.object(hy2ctl, "PENDING_TRAFFIC_SPOOL", os.path.join(self.etc_dir, "pending_traffic.json")),
            mock.patch.object(hy2ctl, "HYSTERIA_DIR", self.hy_dir),
            mock.patch.object(hy2ctl, "DB_PATH", os.path.join(self.etc_dir, "users.db")),
            mock.patch.object(hy2ctl, "CONFIG_PATH", os.path.join(self.hy_dir, "config.yaml")),
            mock.patch.object(hy2ctl, "CERT_PATH", os.path.join(self.etc_dir, "server.crt")),
            mock.patch.object(hy2ctl, "KEY_PATH", os.path.join(self.etc_dir, "server.key")),
            mock.patch.object(hy2ctl, "LOG_PATH", os.path.join(self.root, "hy2-manager.log")),
            mock.patch.object(hy2ctl, "SOURCE_ENV_PATH", self.source_env),
            mock.patch.object(hy2ctl, "public_host_default", return_value="198.51.100.10"),
        ]
        for p in self.patches:
            p.start()
        hy2ctl.init_db()

    def tearDown(self):
        for p in reversed(self.patches):
            p.stop()
        self.tmp.cleanup()

    def _add_test_user(self, username="alice", password="secret!@#", max_devices=0, expire_at="", traffic_limit=0):
        t = hy2ctl.now_iso()
        with hy2ctl.db() as con:
            con.execute(
                """
                INSERT INTO users(username,password,enabled,max_devices,speed_down_bps,
                  speed_up_bps,traffic_limit_bytes,reset_cycle,expire_at,last_reset,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                (username, password, 1, max_devices, 12500000, 0, traffic_limit, "none", expire_at, t, t, t),
            )
        return hy2ctl.get_user(username)

    def test_source_config_priority(self):
        with open(self.source_env, "w", encoding="utf-8") as f:
            f.write('PROXY_MANAGER_REPO="https://github.com/example/custom.git"\nPROXY_MANAGER_BRANCH="dev"\n')
        with mock.patch.dict(os.environ, {}, clear=True):
            repo, branch = hy2ctl.load_source_config()
        self.assertEqual(repo, "https://github.com/example/custom.git")
        self.assertEqual(branch, "dev")

        with mock.patch.dict(os.environ, {"PROXY_MANAGER_REPO": "https://github.com/override/repo.git"}, clear=True):
            repo, branch = hy2ctl.load_source_config()
        self.assertEqual(repo, "https://github.com/override/repo.git")
        self.assertEqual(branch, "dev")

    def test_official_hysteria2_uri_and_cert_pin(self):
        row = self._add_test_user()
        hy2ctl.ensure_cert()
        uri = hy2ctl.client_uri(row)
        parsed = urllib.parse.urlparse(uri)
        qs = urllib.parse.parse_qs(parsed.query)

        self.assertEqual(parsed.scheme, "hysteria2")
        self.assertEqual(parsed.hostname, "198.51.100.10")
        self.assertEqual(parsed.port, 443)
        self.assertEqual(parsed.fragment, "alice")
        self.assertNotIn("peer", qs)
        self.assertNotIn("upmbps", qs)
        self.assertNotIn("downmbps", qs)
        self.assertEqual(qs.get("sni"), ["www.bing.com"])
        self.assertEqual(qs.get("insecure"), ["1"])
        self.assertIn("pinSHA256", qs)
        self.assertEqual(len(qs["pinSHA256"][0]), 64)

        # IPv6 + IP SNI + obfs + port hopping
        hy2ctl.set_setting("public_host", "2001:0db8::1")
        hy2ctl.set_setting("listen_port", "8443")
        hy2ctl.set_setting("client_sni", "1.1.1.1")
        hy2ctl.set_setting("obfs_mode", "salamander")
        hy2ctl.set_setting("obfs_password", "obfs-pw")
        hy2ctl.set_setting("port_hopping", "20000-40000")
        uri6 = hy2ctl.client_uri(row)
        self.assertTrue(uri6.startswith("hysteria2://alice:secret%21%40%23@[2001:db8::1]:8443/?"))
        qs6 = urllib.parse.parse_qs(urllib.parse.urlparse(uri6).query)
        self.assertNotIn("sni", qs6)
        self.assertEqual(qs6.get("obfs"), ["salamander"])
        self.assertEqual(qs6.get("obfs-password"), ["obfs-pw"])
        self.assertEqual(qs6.get("mport"), ["20000-40000"])

        # ACME mode omits insecure=1
        hy2ctl.set_setting("tls_mode", "acme")
        hy2ctl.set_setting("acme_domain", "hy.example.com")
        uri_acme = hy2ctl.client_uri(row)
        qs_acme = urllib.parse.parse_qs(urllib.parse.urlparse(uri_acme).query)
        self.assertNotIn("insecure", qs_acme)
        self.assertEqual(qs_acme.get("sni"), ["hy.example.com"])

    def test_render_hysteria_config_modes(self):
        cfg_default = hy2ctl.render_hysteria_config()
        self.assertIn("listen: :443", cfg_default)
        self.assertIn("tls:", cfg_default)
        self.assertIn("type: string", cfg_default)

        hy2ctl.set_setting("listen_port", "8443")
        hy2ctl.set_setting("tls_mode", "acme")
        hy2ctl.set_setting("acme_domain", "hy.example.com")
        hy2ctl.set_setting("acme_email", "admin@example.com")
        hy2ctl.set_setting("masquerade_mode", "proxy")
        hy2ctl.set_setting("masquerade_proxy_url", "https://example.org/")
        hy2ctl.set_setting("obfs_mode", "salamander")
        hy2ctl.set_setting("obfs_password", "s-pass")
        cfg_adv = hy2ctl.render_hysteria_config()
        self.assertIn("listen: :8443", cfg_adv)
        self.assertIn("acme:", cfg_adv)
        self.assertNotIn("\ntls:\n", cfg_adv)
        self.assertIn("type: proxy", cfg_adv)
        self.assertIn("rewriteHost: true", cfg_adv)
        self.assertIn("type: salamander", cfg_adv)

    def test_nft_dedup_and_dynamic_port(self):
        targets = [
            {"mark": 0x1201, "endpoints": [(4, "203.0.113.5", 50000), (6, "2001:db8::9", 50001)]},
            {"mark": 0x1202, "endpoints": [(4, "203.0.113.5", 50000), (4, "203.0.113.6", 50002)]},
        ]
        script = hy2ctl.nft_script_for_targets(targets, sport=8443)
        self.assertIn("udp sport 8443 meta mark set", script)
        self.assertEqual(script.count("203.0.113.5 . 50000"), 1)
        self.assertIn("203.0.113.6 . 50002 : 0x1202", script)

    def test_verify_sha256_and_core_backup_rotation(self):
        sample = os.path.join(self.root, "bin.tmp")
        with open(sample, "wb") as f:
            f.write(b"hysteria-test-payload")
        digest = hashlib.sha256(b"hysteria-test-payload").hexdigest()
        hy2ctl.verify_file_sha256(sample, digest)
        with self.assertRaises(SystemExit):
            hy2ctl.verify_file_sha256(sample, "0" * 64)

        for i in range(5):
            p = os.path.join(self.backup_dir, f"hysteria-2026120{i}-000000")
            with open(p, "wb") as f:
                f.write(b"old")
        hy2ctl.set_setting("core_backup_keep", "3")
        hy2ctl.rotate_core_backups()
        remaining = sorted(n for n in os.listdir(self.backup_dir) if n.startswith("hysteria-"))
        self.assertEqual(len(remaining), 3)
        self.assertEqual(remaining[0], "hysteria-20261202-000000")

    def test_monitor_spool_recovery_and_utc_expiry(self):
        yesterday = (dt.datetime.now(dt.timezone.utc).date() - dt.timedelta(days=1)).isoformat()
        self._add_test_user("alice", traffic_limit=1000)
        self._add_test_user("bob", expire_at=yesterday)

        # Simulate prior crashed monitor having spooled 300 bytes for alice
        hy2ctl.save_pending_spool({"alice": 300})
        with mock.patch.object(
            hy2ctl,
            "stats_get",
            side_effect=lambda path: {"alice": {"tx": 500, "rx": 250}} if "traffic" in path else {},
        ):
            hy2ctl.monitor()

        alice = hy2ctl.get_user("alice")
        bob = hy2ctl.get_user("bob")
        self.assertEqual(alice["traffic_used_bytes"], 1050)
        self.assertEqual(alice["enabled"], 0)
        self.assertEqual(bob["enabled"], 0)
        self.assertFalse(os.path.exists(hy2ctl.PENDING_TRAFFIC_SPOOL))

    def test_auth_http_server(self):
        self._add_test_user("alice", password="pw1", max_devices=1)
        server = hy2ctl.AuthHTTPServer(("127.0.0.1", 0), hy2ctl.AuthHandler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            def post(body_bytes, content_length=None):
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                headers = {"Content-Type": "application/json"}
                if content_length is not None:
                    headers["Content-Length"] = str(content_length)
                conn.request("POST", "/auth", body=body_bytes, headers=headers)
                resp = conn.getresponse()
                data = json.loads(resp.read().decode())
                conn.close()
                return resp.status, data

            with mock.patch.object(hy2ctl, "stats_get", return_value={"alice": 0}):
                code, data = post(json.dumps({"auth": "alice:pw1", "addr": "1.2.3.4:5555", "tx": 0}).encode())
                self.assertEqual((code, data), (200, {"ok": True, "id": "alice"}))

                code, data = post(json.dumps({"auth": "alice:wrong", "addr": "1.2.3.4:5555", "tx": 0}).encode())
                self.assertEqual(data, {"ok": False, "msg": "invalid user"})

            with mock.patch.object(hy2ctl, "stats_get", return_value={"alice": 1}):
                code, data = post(json.dumps({"auth": "alice:pw1", "addr": "5.6.7.8:5555", "tx": 0}).encode())
                self.assertEqual(data, {"ok": False, "msg": "device limit"})

            # Negative Content-Length check
            raw_sock = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
            raw_sock.connect()
            raw_sock.sock.sendall(
                b"POST /auth HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: -5\r\nConnection: close\r\n\r\n"
            )
            chunks = []
            while True:
                chunk = raw_sock.sock.recv(4096)
                if not chunk:
                    break
                chunks.append(chunk)
            raw_resp = b"".join(chunks).decode(errors="ignore")
            raw_sock.close()
            self.assertIn('"bad json"', raw_resp)
        finally:
            server.shutdown()
            server.server_close()


class ShellScriptsTests(unittest.TestCase):
    def test_anytls_client_info_omits_ip_sni(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            env_file = os.path.join(tmpdir, "config.env")
            ver_file = os.path.join(tmpdir, "version")
            with open(ver_file, "w", encoding="utf-8") as f:
                f.write("v0.0.13\n")
            with open(env_file, "w", encoding="utf-8") as f:
                f.write(
                    'LISTEN_ADDR="0.0.0.0:8443"\n'
                    'LISTEN_PORT="8443"\n'
                    'PASSWORD="pass$word"\n'
                    'PUBLIC_HOST="2001:db8::2"\n'
                    'SNI="198.51.100.9"\n'
                    'NODE_NAME="My AnyTLS"\n'
                    'PADDING_SCHEME_FILE=""\n'
                )
            script = os.path.join(REPO_ROOT, "anytls-manager.sh")
            cmd = (
                f'sed "s|^ANYTLS_DIR=.*|ANYTLS_DIR=\\"{tmpdir}\\"|; '
                f's|^ANYTLS_ENV=.*|ANYTLS_ENV=\\"{env_file}\\"|; '
                f's|^ANYTLS_VER_FILE=.*|ANYTLS_VER_FILE=\\"{ver_file}\\"|" '
                f'"{script}" > "{tmpdir}/anytls.sh" && '
                f'bash "{tmpdir}/anytls.sh" info'
            )
            res = subprocess.run(["bash", "-c", cmd], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True)
            out = res.stdout
            self.assertIn("anytls://pass%24word@[2001:db8::2]:8443/?insecure=1#My%20AnyTLS", out)
            # Mihomo snippet must NOT contain sni: when SNI was IP
            mihomo_block = out.split("[2] Mihomo")[1].split("[3] sing-box")[0]
            self.assertNotIn("sni:", mihomo_block)
            # sing-box JSON must be valid and tls must NOT contain server_name
            sb_json_text = out.split("节点配置片段:")[2].strip()
            sb = json.loads(sb_json_text)
            self.assertEqual(sb["server"], "2001:db8::2")
            self.assertNotIn("server_name", sb["tls"])

    def test_proxyctl_bbr_tuning_render_and_help(self):
        script = os.path.join(REPO_ROOT, "proxyctl.sh")
        res = subprocess.run(
            ["bash", script, "--help"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=True,
        )
        self.assertIn("proxyctl tune", res.stdout)
        self.assertIn("proxyctl bbr", res.stdout)

        with tempfile.TemporaryDirectory() as tmpdir:
            cmd = (
                f'sed \'$d\' "{script}" > "{tmpdir}/proxyctl_lib.sh" && '
                f'source "{tmpdir}/proxyctl_lib.sh" && '
                f'render_tuning_sysctl full'
            )
            res_full = subprocess.run(["bash", "-c", cmd], stdout=subprocess.PIPE, text=True, check=True)
            self.assertIn("net.core.default_qdisc = fq", res_full.stdout)
            self.assertIn("net.ipv4.tcp_congestion_control = bbr", res_full.stdout)
            self.assertIn("net.core.rmem_max = 16777216", res_full.stdout)
            self.assertIn("net.ipv4.tcp_fastopen = 3", res_full.stdout)

    def test_ssrmu_patch_original_preserves_comments_and_fixes_jq(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            orig = os.path.join(tmpdir, "ssrmu-origin.sh")
            patched = os.path.join(tmpdir, "ssrmu.sh")
            with open(orig, "w", encoding="utf-8") as f:
                f.write(
                    "#!/bin/bash\n"
                    "PATH=/bin\n"
                    "#python_ver=python\n"
                    'python_ver="python"\n'
                    'python_ver=`python -h`\n'
                    'match_add=$(python mujson_mgr.py -a -u "alice" -p 12345)\n'
                    "grep 'python' /dev/null\n"
                    'mv "jq-linux32" "jq"\n'
                    '\techo -e "\n'
                    ' ${Green_font_prefix}15.${Font_color_suffix} 升级脚本\n'
                    ' "\n'
                    '\techo && read -e -p "请输入数字 [1-15]：" num\n'
                    'case "$num" in\n'
                    '\t1)\n'
                    '\techo "one"\n'
                    '\t;;\n'
                    '\t*)\n'
                    '\techo -e "${Error} 请输入正确的数字 [1-15]"\n'
                    '\t;;\n'
                    'esac\n'
                )
            script = os.path.join(REPO_ROOT, "ssrmu-modern.sh")
            # Source functions cleanly by stripping final main "$@"
            cmd = (
                f'sed \'$d\' "{script}" > "{tmpdir}/lib.sh" && '
                f'source "{tmpdir}/lib.sh" && '
                f'ORIGINAL_SCRIPT="{orig}" PATCHED_SCRIPT="{patched}" patch_original'
            )
            subprocess.run(["bash", "-c", cmd], check=True)
            with open(patched, "r", encoding="utf-8") as f:
                content = f.read()
            self.assertIn("#python_ver=python\n", content)
            self.assertIn('python_ver="/usr/local/bin/ssrmu-python2"', content)
            self.assertIn("`/usr/local/bin/ssrmu-python2 -h`", content)
            self.assertIn("$(/usr/local/bin/ssrmu-python2 mujson_mgr.py -a", content)
            self.assertIn("grep 'python' /dev/null\n", content)
            self.assertIn('command -v jq', content)
            self.assertIn("0.${Font_color_suffix} 返回 / 退出", content)
            self.assertIn("请输入数字 [0-15]：", content)
            self.assertIn("请输入正确的数字 [0-15]", content)
            subprocess.run(["bash", "-n", patched], check=True)
            # Verify entering 0 exits cleanly with code 0
            run_zero = subprocess.run(
                ["bash", patched],
                input="0\n",
                cwd=tmpdir,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=True,
            )
            self.assertIn("已退出", run_zero.stdout)


if __name__ == "__main__":
    unittest.main()
