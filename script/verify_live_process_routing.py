#!/usr/bin/env python3
"""Run only the four IPv6/TLS and running-app policy tests, without TUN."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time

from run_live_process_core import CASES

HERE = Path(__file__).resolve().parent
TRANSPORT = HERE.parent / "Transport"
FILTER = ("^(TestLiveIPv6TLSUsesHostnameWithoutBypassingVPN|TestLiveCoreUpdatesAppsWithoutRestartingProcesses)$"
          "/^(whitelist-vpn|direct-app|whitelist|global)$")


def run(binary, work, elevated):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("GOCONNECT_", "MIHOMO_", "CLASH_"))}
    env.update(GOWORK="off", GOFLAGS="", CGO_ENABLED="1", TMPDIR=str(work), GOCONNECT_TEST_RUNTIME=str(binary.parent.parent))
    test = work / "LiveProbe"
    subprocess.run(["go", "test", "-race", "-c", "-o", str(test), "./cmd/goconnect-transport"],
                   cwd=TRANSPORT, env=env, check=True)
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    print("Test core SHA-256", digest, flush=True)
    with socket.socket(socket.AF_UNIX) as listener:
        address = work / "lease"
        listener.bind(str(address))
        listener.listen(1)
        listener.settimeout(.25)
        command = ["/usr/bin/python3", "-I", "-B"]
        if elevated:
            command = ["/usr/bin/osascript", str(HERE / "run_app_child_test_core.applescript")]
        else:
            print("Ordinary user control. No administrator request.", flush=True)
        command += [str(HERE / "run_live_process_core.py"), str(binary), digest, str(address),
                    str(os.getuid()), str(os.getpid())]
        job = subprocess.Popen(command, env=env)
        try:
            deadline = time.monotonic() + 100
            while job.poll() is None and time.monotonic() < deadline:
                try:
                    lease, _ = listener.accept()
                    break
                except socket.timeout:
                    pass
            else:
                raise SystemExit("No isolated core session. No tests accepted.")
            listener.close()
            with lease:
                env["GOCONNECT_TEST_LIVE_FD"] = str(lease.fileno())
                proc = subprocess.run([str(test), "-test.v", "-test.timeout=75s", "-test.run", FILTER],
                                      cwd=TRANSPORT / "cmd/goconnect-transport", env=env,
                                      pass_fds=(lease.fileno(),), stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT, text=True, timeout=85)
            print(proc.stdout, end="", flush=True)
            passed = re.findall(r"^    --- PASS: (\S+) ", proc.stdout, flags=re.MULTILINE)
            if proc.returncode or len(passed) != 4 or set(passed) != CASES or "--- SKIP:" in proc.stdout:
                raise SystemExit("Expected all four subtests to pass without skips.")
        finally:
            try:
                status = job.wait(timeout=8)
            except subprocess.TimeoutExpired:
                job.kill()
                job.wait()
                raise SystemExit("Fixture cleanup not confirmed.")
        if status != 0:
            raise SystemExit("Fixture did not complete cleanly.")
    print("Four process tests passed. Isolated session closed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", required=True, type=Path, help="Runtime from an unpacked, signed test app")
    parser.add_argument("--admin-loopback", action="store_true", help="require explicit macOS authorization for the temporary core")
    args = parser.parse_args()
    if sys.platform != "darwin" or os.geteuid() == 0:
        parser.error("Run as the normal macOS user")
    binary = args.runtime.resolve(strict=True) / "bin/mihomo"
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(binary)], check=True)
    with tempfile.TemporaryDirectory(prefix="gclive-", dir="/private/tmp") as tmp:
        run(binary, Path(tmp), args.admin_loopback)


if __name__ == "__main__":
    main()
