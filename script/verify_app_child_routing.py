#!/usr/bin/env python3
"""Compare child routing policy with native cross-process socket ownership on macOS."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import build_mihomo
import signing

SCRIPTS = Path(__file__).resolve().parent
TRANSPORT = SCRIPTS.parent / "Transport"
TEAM = "RX44JC39GB"


def build_control(work, env):
    # Keep the core's pinned dependency graph separate from Transport's go.mod.
    source = work / "source"
    lock, _ = build_mihomo.load_lock(SCRIPTS / "mihomo.lock.json")
    subprocess.run([sys.executable, SCRIPTS / "build_mihomo.py", "--work", source,
                    "--output", source / "mihomo"], check=True, env=env)
    upstream = source / ("mihomo-" + lock["version"])
    package = upstream / "cmd/goconnect-owner-control"
    package.mkdir(parents=True)
    for path in (SCRIPTS / "testdata/app_child_owner_test.go",
                 TRANSPORT / "cmd/goconnect-transport/app_child_socket_test.go"):
        shutil.copy2(path, package / path.name)
    client = work / "child-control"
    subprocess.run(["go", "test", "-c", "-trimpath", "-tags", ",".join(lock["tags"]),
                    "-o", client, "./cmd/goconnect-owner-control"], cwd=upstream, env=env, check=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", env["GOCONNECT_APP_CHILD_SIGN_IDENTITY"],
                    "--options", "runtime", "--timestamp=none", "--identifier",
                    "com.willhsu.GoConnect.NativeChildFixture", client], check=True)
    return client


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--same-process", action="store_true", help="ordinary-user control only")
    group.add_argument("--runtime", type=Path, help="packaged Runtime directory for the cross-process test")
    parser.add_argument("--direct-app-dns", action="store_true",
                        help="test resolver selection and address rematching with signed processes")
    parser.add_argument("--admin-loopback", action="store_true",
                        help="explicitly request macOS authorization for the isolated core only")
    args = parser.parse_args()
    if sys.platform != "darwin" or os.geteuid() == 0:
        parser.error("Run the test driver as a normal macOS user")
    if args.admin_loopback and not args.runtime:
        parser.error("--admin-loopback requires a packaged --runtime")
    if args.direct_app_dns and not args.runtime:
        parser.error("--direct-app-dns requires a packaged --runtime")
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("GOCONNECT_", "CLASH_", "MIHOMO_"))}
    env.update(CGO_ENABLED="1", GOWORK="off", GOFLAGS="", PYTHONDONTWRITEBYTECODE="1",
               GOCONNECT_REQUIRE_CHILD_MATRIX="1",
               GOCONNECT_APP_CHILD_SIGN_IDENTITY=signing.resolve_configuration(
                   dict(os.environ, GOCONNECT_SIGN_TEAM=TEAM)).identity)
    with tempfile.TemporaryDirectory(prefix="goconnect-child-test-", dir="/private/tmp") as scratch:
        work = Path(scratch)
        env["TMPDIR"] = scratch
        if args.same_process:
            test = "TestSameProcessAppChildRouting"
            print("Same-process control only. Cross-process ownership remains unverified.", flush=True)
            env["GOCONNECT_TEST_CHILD_CLIENT"] = str(build_control(work, env))
        else:
            test = "TestNativeDirectAppDNSRouting" if args.direct_app_dns else "TestLiveNativeAppChildRouting"
            runtime = args.runtime.resolve(strict=True)
            binary = runtime / "bin/mihomo"
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
            details = signing.output("/usr/bin/codesign", "-dvv", binary)
            if ("TeamIdentifier=" + TEAM not in details.splitlines() or "(runtime)" not in details
                    or "Identifier=mihomo" not in details.splitlines()):
                parser.error("Expected the team's hardened, signed candidate core")
            env["GOCONNECT_TEST_RUNTIME"] = str(runtime)
            if args.admin_loopback:
                env["GOCONNECT_APP_CHILD_ROOT_LAUNCHER"] = str(SCRIPTS / "run_app_child_test_core.py")
            print("Cross-process test, isolated core SHA-256", build_mihomo.digest(binary), flush=True)
        result = subprocess.run(["go", "test", "-v", "-count=1", "-timeout=600s",
                                 "-run", "^" + test + "$", "./cmd/goconnect-transport"],
                                cwd=TRANSPORT, env=env)
        return result.returncode


if __name__ == "__main__":
    sys.exit(main())
