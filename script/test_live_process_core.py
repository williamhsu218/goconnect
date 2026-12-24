import copy
import unittest

from run_live_process_core import APPS_TEST, PROVIDER, TLS_TEST, check_request, fixture_config


class LiveProcessScopeTests(unittest.TestCase):
    def setUp(self):
        self.cfg = {
            "mode": "rule", "find-process-mode": "always", "ipv6": True, "allow-lan": False,
            "geo-auto-update": False, "socks-port": 55000, "secret": "a" * 40,
            "external-controller": "127.0.0.1:55001", "tun": {"enable": False}, "dns": {"enable": False},
            "hosts": {"direct.test": "127.0.0.1"},
            "proxies": [{"name": "GoConnect", "type": "socks5", "server": "127.0.0.1", "port": 55002,
                         "username": "goconnect", "password": "a" * 40, "udp": True, "goconnect-loopback-udp": True}],
            "rules": ["DOMAIN,direct.test,DIRECT", "RULE-SET,goconnect-apps,DIRECT", "MATCH,GoConnect"],
            "rule-providers": {"goconnect-apps": {"type": "file", "behavior": "classical",
                                                  "format": "yaml", "path": "./app-rules.yaml"}},
            "sniffer": {"enable": True, "parse-pure-ip": True, "force-dns-mapping": True,
                        "override-destination": True, "sniff": {"HTTP": {"ports": ["1-65535"]},
                        "TLS": {"ports": ["1-65535"]}, "QUIC": {"ports": [443, 8443]}}}}
        self.rules = ("payload:\n    - PROCESS-PATH-REGEX,^/private/tmp/test/Alpha App\\.app/.*\n"
                      "    - PROCESS-PATH-REGEX,^/private/tmp/test/agy-service$\n")

    def test_private_controller_only(self):
        safe = fixture_config(APPS_TEST + "global", self.cfg, self.rules)
        self.assertNotIn("external-controller", safe)
        self.assertEqual(safe["external-controller-unix"], "control.sock")
        self.assertEqual(safe["bind-address"], "127.0.0.1")
        self.assertFalse(safe["allow-lan"])
        for k in ("dns", "tun"):
            self.assertEqual(safe[k], {"enable": False})

    def test_unsafe_or_wrong_fixture_rejected(self):
        for path, value in [(("tun", "enable"), True), (("tun", "dns-hijack"), ["any:53"]),
                            (("tun", "auto-route"), True), (("dns", "enable"), True),
                            (("allow-lan",), True), (("socks-port",), 53), (("listeners",), [{}]),
                            (("external-controller-unix",), "/tmp/other"), (("proxies", 0, "server"), "192.0.2.1"),
                            (("rule-providers", "goconnect-apps", "path"), "../other"),
                            (("hosts", "direct.test"), "192.0.2.1"), (("rules",), ["MATCH,DIRECT"])]:
            cfg = copy.deepcopy(self.cfg)
            target = cfg
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            with self.subTest(path=path), self.assertRaises(ValueError):
                fixture_config(APPS_TEST + "global", cfg, self.rules)
        for case, rules in [(TLS_TEST + "direct-app", self.rules), ("other", self.rules),
                            (APPS_TEST + "global", self.rules + "    - MATCH,DIRECT\n")]:
            with self.assertRaises(ValueError):
                fixture_config(case, self.cfg, rules)

    def test_readonly_and_update_scopes(self):
        close_one = "/connections/01234567-89ab-cdef-0123-456789abcdef"
        for mutable in (False, True):
            for path in ("/connections", "/providers/rules"):
                check_request("GET", path, mutable)
            for method, path in [("DELETE", "/connections"), ("PUT", "/configs"), ("PUT", PROVIDER + "/.."),
                                 ("POST", "/restart"), ("GET", "/version"), ("DELETE", "/connections/not-an-id")]:
                with self.subTest(method=method, path=path), self.assertRaises(ValueError):
                    check_request(method, path, mutable)
        for method, path in [("PUT", PROVIDER), ("DELETE", close_one)]:
            check_request(method, path, True)
            with self.assertRaises(ValueError):
                check_request(method, path, False)


if __name__ == "__main__":
    unittest.main()
