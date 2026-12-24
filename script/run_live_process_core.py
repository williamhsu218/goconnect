#!/usr/bin/env python3
"""One bounded, private session for the four live process-routing fixtures.

No TCP control listener. The caller passes only fixture rules and the existing
test's four controller operations over a private, single-use Unix connection.
"""
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time

TLS_TEST = "TestLiveIPv6TLSUsesHostnameWithoutBypassingVPN/"
APPS_TEST = "TestLiveCoreUpdatesAppsWithoutRestartingProcesses/"
CASES = {TLS_TEST + "whitelist-vpn", TLS_TEST + "direct-app",
         APPS_TEST + "whitelist", APPS_TEST + "global"}
PROVIDER = "/providers/rules/goconnect-apps"
EMPTY = "payload:\n    - PROCESS-PATH-REGEX,a^\n"
FILE = "app-rules.yaml"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def valid_port(value):
    return type(value) is int and 1024 < value < 65536


def fixture_config(name, cfg, initial):
    """Accept only these tests' file provider, loopback proxy and local hosts."""
    require(name in CASES, "unknown test")
    changes = name.startswith(APPS_TEST)
    whitelist = name.endswith(("whitelist-vpn", "/whitelist"))
    allowed = {"mode", "find-process-mode", "ipv6", "allow-lan", "log-level", "geo-auto-update",
               "external-controller", "secret", "profile", "dns", "sniffer", "tun", "proxies",
               "rules", "rule-providers", "hosts", "socks-port"}
    require(not set(cfg).difference(allowed), "unexpected fixture option")
    tun = cfg["tun"]
    require(tun.get("enable") is False and not any(tun.get(k) for k in
            ("auto-route", "auto-detect-interface", "dns-hijack")), "network interception forbidden")
    require(cfg["dns"].get("enable") is False and cfg["allow-lan"] is False and
            cfg["geo-auto-update"] is False, "only offline local fixtures are allowed")
    require(valid_port(cfg["socks-port"]) and cfg["find-process-mode"] == "always" and
            cfg["mode"] == "rule" and cfg["ipv6"] is True, "unexpected routing mode or port")
    expected = ["DOMAIN,direct.test,DIRECT"] if changes else []
    if whitelist:
        expected += ["RULE-SET,goconnect-apps,GoConnect", "PROCESS-PATH-REGEX,^.+$,DIRECT", "MATCH,REJECT"]
    else:
        expected += ["RULE-SET,goconnect-apps,DIRECT", "MATCH,GoConnect"]
    require(cfg["rules"] == expected, "routing rules changed")
    hosts = {"direct.test": "127.0.0.1"} if changes else ({} if whitelist else {"example.com": "127.0.0.1"})
    require(cfg.get("hosts", {}) == hosts, "non-fixture hosts")
    require(cfg["rule-providers"] == {"goconnect-apps": {"type": "file", "behavior": "classical",
            "format": "yaml", "path": "./" + FILE}}, "non-fixture rule provider")
    proxy, = cfg["proxies"]
    require(valid_port(proxy["port"]) and proxy == {
        "name": "GoConnect", "type": "socks5", "server": "127.0.0.1", "port": proxy["port"],
        "username": "goconnect", "password": cfg["secret"], "udp": True, "goconnect-loopback-udp": True
    } and cfg["secret"] == ("a" if changes else "v") * 40, "unexpected proxy")
    # The signed core reads only copies inside its private directory. Never
    # accept a path for the rules file, an alternate provider or a broad rule.
    prefix = r"    - PROCESS-PATH-REGEX,\^/private/tmp/[A-Za-z0-9_\\./-]+/"
    patterns = [r"Alpha App\\\.app/\.\*", r"agy-service\$"] if changes else [r"LiveProbe\$"]
    lines = initial.splitlines()
    require(len(lines) == len(patterns) + 1 and lines[0] == "payload:" and
            all(re.fullmatch(prefix + pat, line) for line, pat in zip(lines[1:], patterns)),
            "invalid initial application list")
    require(cfg["sniffer"] == {"enable": True, "parse-pure-ip": True, "force-dns-mapping": True,
            "override-destination": True, "sniff": {"HTTP": {"ports": ["1-65535"]},
            "TLS": {"ports": ["1-65535"]}, "QUIC": {"ports": [443, 8443]}}}, "unexpected sniffer")
    safe = {k: cfg[k] for k in ("rules", "proxies", "socks-port", "sniffer", "rule-providers",
                                "mode", "find-process-mode", "ipv6")}
    safe.update({"bind-address": "127.0.0.1", "allow-lan": False, "hosts": hosts, "log-level": "debug",
                 "geo-auto-update": False, "tun": {"enable": False}, "dns": {"enable": False},
                 "profile": {"store-selected": False, "store-fake-ip": False},
                 "external-controller-unix": "control.sock"})
    return safe


def check_request(method, path, mutable):
    if method == "GET" and path in ("/connections", "/providers/rules"):
        return
    if mutable and method == "PUT" and path == PROVIDER:
        return
    if mutable and method == "DELETE" and re.fullmatch(r"/connections/[a-fA-F0-9-]{36}", path):
        return
    raise ValueError("unsupported test controller request")


def controller(folder, method, path):
    # Ignore all user-supplied destinations and headers. There is no fallback
    # to the installed service if the fixture has exited.
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(2)
        sock.connect(str(folder / "control.sock"))
        conn = http.client.HTTPConnection("localhost", timeout=2)
        conn.sock = sock
        try:
            conn.request(method, path, headers={"Connection": "close"})
            response = conn.getresponse()
            return response.status, response.read(1 << 20).decode()
        finally:
            conn.close()


def serve_case(binary, folder, start, receive, reply):
    name, initial = start["path"], start["rules"]
    cfg = fixture_config(name, start["config"], initial)
    folder.mkdir(mode=0o700)
    rules = folder / FILE
    rules.write_text(initial)
    config = folder / "config.json"
    config.write_text(json.dumps(cfg))
    log = folder / "core.log"
    with log.open("wb") as output:
        child = subprocess.Popen([str(binary), "-d", str(folder), "-f", str(config)], cwd=folder,
                                 env={"HOME": str(folder), "TMPDIR": str(folder), "GOMAXPROCS": "2",
                                      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"},
                                 stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
    try:
        for _ in range(200):
            if (folder / "control.sock").is_socket() or child.poll() is not None:
                break
            time.sleep(.02)
        require(child.poll() is None and (folder / "control.sock").is_socket(), "private core startup failed")
        reply(200, "")
        changes = name.startswith(APPS_TEST)
        affected, stable = set(), set()
        loads = []
        preserved = 0
        while True:
            msg = receive()
            method, path = msg["method"], msg["path"]
            require(child.poll() is None, "test core exited unexpectedly")
            if method == "stop":
                break
            check_request(method, path, changes)
            if method == "PUT":
                # handleLiveCommand writes the provider, then issues the PUT.
                # Copy its exact payload before forwarding that same request.
                require(msg["rules"] in (initial, EMPTY), "only remove and restore are allowed")
                new = folder / "next.yaml"
                new.write_text(msg["rules"])
                new.replace(rules)
            if method == "DELETE":
                require(path.split("/")[-1] in affected, "not an affected fixture connection")
            status, body = controller(folder, method, path)
            if method == "PUT" and status == 204:
                loads.append("remove" if msg["rules"] == EMPTY else "restore")
            if changes and path == "/connections" and status == 200:
                flows = json.loads(body).get("connections") or []
                affected = {f["id"] for f in flows if f["metadata"].get("processPath", "").endswith(
                    ("/Alpha App.app/Contents/MacOS/Probe", "/agy-service"))}
                other = {(f["id"], f["metadata"]["network"]) for f in flows
                         if f["metadata"].get("processPath", "").endswith("/Bravo.app/Contents/MacOS/Probe")}
                if not stable and not loads and {n for _, n in other} == {"tcp", "udp"}:
                    stable = other
                if stable and loads:
                    require(stable <= other, "unaffected TCP or UDP connection changed")
                    preserved = len(loads)
            reply(status, body)
        if changes:
            print(name, "provider updates", ",".join(loads) or "none",
                  "TCP+UDP preserved across", preserved, "updates", flush=True)
            if loads:
                require(loads == ["remove", "restore"] and preserved == 2,
                        "incomplete rule reload or missing unaffected TCP/UDP proof")
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
    reply(200, log.read_text(errors="replace")[-32768:])


def run(binary, digest, address, uid, owner):
    require(uid > 0 and owner > 1 and os.geteuid() in (0, uid), "invalid test owner")
    require(int(subprocess.check_output(["/bin/ps", "-p", str(owner), "-o", "uid="])) == uid,
            "test owner changed")
    address = Path(address).resolve(strict=True)
    info = address.parent.stat()
    require(address.parent.parent == Path("/private/tmp") and address.parent.name.startswith("gclive-")
            and address.name == "lease" and address.is_socket() and address.stat().st_uid == uid
            and info.st_uid == uid and not info.st_mode & 0o077, "private test channel required")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="goconnect-live-root-", dir="/private/tmp") as tmp:
        job = Path(tmp)
        frozen = job / "mihomo"
        with os.fdopen(os.open(binary, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as src:
            st = os.fstat(src.fileno())
            require(stat.S_ISREG(st.st_mode) and st.st_uid == uid and 0 < st.st_size < 128 << 20,
                    "expected a user-owned test core")
            data = src.read(128 << 20)
        require(hashlib.sha256(data).hexdigest() == digest, "test binary changed")
        frozen.write_bytes(data)
        del data
        frozen.chmod(0o700)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(frozen)], check=True)
        identity = subprocess.check_output(["/usr/bin/codesign", "-dvv", str(frozen)],
                                           stderr=subprocess.STDOUT, text=True)
        require("TeamIdentifier=RX44JC39GB" in identity.splitlines() and
                "Identifier=mihomo" in identity.splitlines() and "(runtime)" in identity,
                "wrong team, binary, or hardened runtime")
        with socket.socket(socket.AF_UNIX) as channel:
            channel.settimeout(5)
            channel.connect(str(address))
            deadline = time.monotonic() + 90
            with channel.makefile("rb") as stream:
                def receive():
                    remaining = deadline - time.monotonic()
                    require(remaining > 0, "session expired")
                    channel.settimeout(min(12, remaining))
                    os.kill(owner, 0)
                    line = stream.readline(65537)
                    if not line:
                        raise EOFError("test session closed")
                    require(len(line) <= 65536 and line.endswith(b"\n"), "invalid test request")
                    return json.loads(line)

                def reply(status, body):
                    channel.sendall((json.dumps({"status": status, "body": body}) + "\n").encode())

                seen = set()
                try:
                    for i in range(4):
                        msg = receive()
                        require(msg["method"] == "start" and msg["path"] not in seen, "duplicate fixture")
                        seen.add(msg["path"])
                        serve_case(frozen, job / str(i), msg, receive, reply)
                    require(seen == CASES, "incomplete process tests")
                except (EOFError, BrokenPipeError, ConnectionResetError):
                    raise SystemExit("process test did not complete")
                except Exception as exc:
                    reply(0, str(exc))
                    raise


if __name__ == "__main__":
    run(*sys.argv[1:4], int(sys.argv[4]), int(sys.argv[5]))
