#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = ["aiortc==1.18.0", "aioice==0.15.1", "dnspython==2.9.2"]
# ///
"""Offline WebRTC acceptance against an unprivileged GoConnect Mihomo binary.

All listeners are loopback-only. The mock SOCKS relay gives each association
a different port at one documentation IP and forwards only between its own
two peers. No host routing, system DNS, subscriptions or VPN service required.
Use --with-transport to also exercise the packaged subscription-session
process with a synthetic localhost SOCKS5 node. It uses only its stdin lease.
"""
import argparse
import asyncio
import contextlib
import errno
import ipaddress
import json
import logging
import os
from pathlib import Path
import secrets
import socket
import struct
import tempfile
import time

from aioice import ice
from aiortc import RTCConfiguration, RTCIceServer, RTCPeerConnection, RTCSessionDescription
import dns.message
import dns.rrset

from request_probe import socks_open

LOCAL = "127.0.0.1"
EXIT = "203.0.113.42"
STUN = (EXIT, 3478)
HOST = "stun.webrtc.invalid"
COOKIE = 0x2112A442


def header(peer):
    return b"\0\0\0\1" + socket.inet_aton(peer[0]) + struct.pack("!H", peer[1])


def unpack(datagram):
    if len(datagram) < 10 or datagram[:4] != b"\0\0\0\1":
        raise ValueError("expected IPv4 SOCKS datagram")
    return (socket.inet_ntoa(datagram[4:8]), int.from_bytes(datagram[8:10], "big")), datagram[10:]


class DNS(asyncio.DatagramProtocol):
    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, peer):
        query = dns.message.from_wire(data)
        answer = dns.message.make_response(query)
        if query.question[0].name.to_text() == HOST + "." and query.question[0].rdtype == 1:
            answer.answer.append(dns.rrset.from_text(HOST + ".", 30, "IN", "A", EXIT))
        self.transport.sendto(answer.to_wire(), peer)


class Association(asyncio.DatagramProtocol):
    def __init__(self, lab):
        self.lab = lab
        self.endpoint = None

    def connection_made(self, transport):
        self.transport = transport
        self.port = transport.get_extra_info("sockname")[1]
        self.lab.ports[self.port] = self

    def connection_lost(self, exc):
        if self.lab.ports.get(self.port) is self:
            self.lab.ports.pop(self.port)
            self.lab.discovered.discard(self.port)

    def datagram_received(self, data, client):
        if client[0] != LOCAL or self.endpoint not in (None, client):
            return
        self.endpoint = client
        target, body = unpack(data)
        if target == STUN:
            if len(body) < 20 or body[:2] != b"\0\1" or body[4:8] != COOKIE.to_bytes(4, "big"):
                return
            mapped = struct.pack("!HHHHI", 32, 8, 1, self.port ^ (COOKIE >> 16),
                                 int(ipaddress.ip_address(EXIT)) ^ COOKIE)
            response = struct.pack("!HHI", 0x101, len(mapped), COOKIE) + body[8:20] + mapped
            self.lab.discovered.add(self.port)
            self.transport.sendto(header(STUN) + response, client)
            return
        if target[0] != EXIT or target[1] not in self.lab.ports:
            return
        # Emulate a peer which accepts traffic only from the advertised port.
        if self.port not in self.lab.discovered:
            self.lab.unadvertised += 1
            return
        other = self.lab.ports[target[1]]
        if other.endpoint is not None:
            other.transport.sendto(header((EXIT, self.port)) + body, other.endpoint)


class Lab:
    def __init__(self):
        self.ports = {}
        self.discovered = set()
        self.unadvertised = 0
        self.associations = 0
        self.token = secrets.token_hex(24)

    async def serve(self, reader, writer):
        transport = None
        try:
            hello = await reader.readexactly(2)
            methods = await reader.readexactly(hello[1])
            if hello[0] != 5 or 2 not in methods:
                return
            writer.write(b"\x05\x02")
            await writer.drain()
            credentials = b"\x01\x09goconnect" + bytes([len(self.token)]) + self.token.encode()
            if await reader.readexactly(len(credentials)) != credentials:
                return
            writer.write(b"\x01\x00")
            await writer.drain()
            request = await reader.readexactly(10)
            if request[:4] != b"\5\3\0\1":
                return
            transport, agent = await asyncio.get_running_loop().create_datagram_endpoint(
                lambda: Association(self), local_addr=(LOCAL, 0))
            self.associations += 1
            writer.write(b"\5\0\0\1" + socket.inet_aton(LOCAL) + struct.pack("!H", agent.port))
            await writer.drain()
            await reader.read()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            if transport:
                transport.close()
            writer.close()


def config(port, token, relay, upstream, resolver, pinned, relay_token):
    subrules = {
        "goconnect-udp-destinations": ["MATCH,REJECT"],
        "goconnect-udp-shared-exit": ["MATCH,REJECT"],
        "goconnect-proxy-addresses": ["MATCH,GoConnect"],
    }
    if pinned:
        subrules["goconnect-udp-pinned-exit"] = ["MATCH,REJECT"]
    servers = [f"udp://{LOCAL}:{upstream}"]
    return {
        "socks-port": port, "bind-address": LOCAL, "allow-lan": False,
        "authentication": ["goconnect:" + token], "mode": "rule",
        "ipv6": False, "log-level": "warning", "tun": {"enable": False},
        "profile": {"store-selected": False, "store-fake-ip": False},
        "dns": {"enable": True, "listen": f"{LOCAL}:{resolver}", "ipv6": False,
                "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
                "nameserver": servers, "default-nameserver": servers, "direct-nameserver": servers},
        "proxies": [{"name": "GoConnect", "type": "socks5", "server": LOCAL, "port": relay, "udp": True,
                     "username": "goconnect", "password": relay_token, "goconnect-loopback-udp": True},
                    {"name": "Checked", "type": "rematch", "target-sub-rule": "goconnect-proxy-addresses"}],
        "rules": ["MATCH,Checked"], "sub-rules": subrules,
    }


async def mapped_host(port):
    loop = asyncio.get_running_loop()
    query = dns.message.make_query(HOST + ".", "A")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setblocking(False)
        for _ in range(80):
            await loop.sock_sendto(sock, query.to_wire(), (LOCAL, port))
            try:
                data, remote = await asyncio.wait_for(loop.sock_recvfrom(sock, 4096), .08)
            except TimeoutError:
                continue
            answer = dns.message.from_wire(data)
            if remote == (LOCAL, port) and query.is_response(answer) and answer.answer:
                address = answer.answer[0][0].address
                if ipaddress.ip_address(address) in ipaddress.ip_network("198.18.0.0/16"):
                    return address
                raise RuntimeError("discovery name was not mapped")
    raise TimeoutError("private core DNS listener unavailable")


@contextlib.asynccontextmanager
async def private_core(binary, relay, upstream, pinned, relay_token):
    with tempfile.TemporaryDirectory(prefix="goconnect-rtc-") as path:
        with contextlib.ExitStack() as stack:
            def reserve():
                # A random free TCP port may already be used by a UDP listener.
                for _ in range(12):
                    tcp = stack.enter_context(socket.socket())
                    tcp.bind((LOCAL, 0))
                    udp = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                    try:
                        udp.bind(tcp.getsockname())
                    except OSError as err:
                        if err.errno != errno.EADDRINUSE:
                            raise
                        continue
                    return tcp.getsockname()[1]
                raise RuntimeError("no free loopback port pair")
            port, dns_port = reserve(), reserve()
            token = secrets.token_hex(24)
            data = json.dumps(config(port, token, relay, upstream, dns_port, pinned, relay_token)).encode()
        proc = await asyncio.create_subprocess_exec(str(binary), "-d", path, "-f", "-",
                                                     env={"HOME": path, "PATH": "/usr/bin:/bin"},
                                                     stdin=asyncio.subprocess.PIPE,
                                                     stdout=asyncio.subprocess.DEVNULL)
        try:
            proc.stdin.write(data)
            await proc.stdin.drain()
            proc.stdin.close()
            address = await mapped_host(dns_port)
            yield {"token": token, "socksPort": port}, address
        finally:
            if proc.returncode is None:
                proc.terminate()
                try:
                    await asyncio.wait_for(proc.wait(), 3)
                except TimeoutError:
                    proc.kill()
                    await proc.wait()


def only_public(description):
    lines = [s for s in description.sdp.splitlines() if not s.startswith("a=candidate:") or " typ srflx" in s]
    candidates = [line.split() for line in lines if line.startswith("a=candidate:")]
    if len(candidates) != 1 or candidates[0][4] != EXIT:
        raise RuntimeError("missing synthetic server-reflexive candidate")
    return RTCSessionDescription(sdp="\r\n".join(lines) + "\r\n", type=description.type)


@contextlib.asynccontextmanager
async def local_node(transport, relay_port, relay_token):
    token = secrets.token_hex(32)
    proxy = {"type": "socks5", "name": "lab", "udp": True, "server": LOCAL, "port": relay_port,
             "username": "goconnect", "password": relay_token}
    request = {"token": token, "node": {"type": "socks5", "name": "lab", "proxy": proxy}}
    with tempfile.TemporaryDirectory(prefix="goconnect-rtc-node-") as path:
        proc = await asyncio.create_subprocess_exec(
            str(transport), "subscription-session",
            env={"PATH": "/usr/bin:/bin:/sbin:/usr/sbin", "TMPDIR": path, "HOME": path},
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        try:
            proc.stdin.write(json.dumps(request).encode() + b"\n")
            await proc.stdin.drain()
            event = json.loads(await asyncio.wait_for(proc.stdout.readline(), 10))
            if event.get("event") != "ready" or event.get("gateway") != LOCAL:
                raise RuntimeError("loopback test node unavailable")
            yield event["port"], token
        finally:
            proc.stdin.close()
            try:
                await asyncio.wait_for(proc.wait(), 12)
            except TimeoutError:
                proc.terminate()
                await proc.wait()
            if proc.returncode:
                raise RuntimeError("test node did not exit cleanly")


@contextlib.contextmanager
def route_ice(session, mapping):
    original, addresses, event = ice.StunProtocol, ice.get_host_addresses, ice.Connection.get_event
    held = contextlib.ExitStack()

    class ViaSOCKS(original):
        def connection_made(self, transport):
            super().connection_made(transport)
            # Keep the source port allocated until the batch ends. Reusing a
            # previous peer's port can legitimately reuse a cached association,
            # which would invalidate the per-trial two-new-ports assertion.
            held.enter_context(transport.get_extra_info("socket").dup())
            self.control, self.relay = socks_open(session, 3)
            if self.relay[0] != LOCAL:
                raise RuntimeError("non-loopback relay")

        def connection_lost(self, exc):
            if hasattr(self, "control"):
                self.control.close()
            super().connection_lost(exc)

        def datagram_received(self, data, addr):
            if addr == self.relay:
                source, body = unpack(data)
                if source[0] == EXIT or source == (mapping, 3478):
                    super().datagram_received(body, source)

        def emit(self, body, addr):
            if addr[0] not in (mapping, EXIT):
                raise RuntimeError("unexpected test destination")
            self.transport.sendto(header(addr) + body, self.relay)

        def send_stun(self, msg, addr):
            self.emit(bytes(msg), addr)

        async def send_data(self, data, addr):
            self.emit(data, addr)

    async def closing_event(connection):
        result = await event(connection)
        # aioice 0.15 can return None if shutdown has already completed.
        return ice.ConnectionClosed() if result is None and connection._closed else result

    ice.StunProtocol = ViaSOCKS
    ice.get_host_addresses = lambda *a, **kw: [LOCAL]
    ice.Connection.get_event = closing_event
    try:
        yield
    finally:
        ice.StunProtocol, ice.get_host_addresses, ice.Connection.get_event = original, addresses, event
        held.close()


async def exchange(address, timeout):
    cfg = RTCConfiguration(iceServers=[RTCIceServer(urls=f"stun:{address}:3478")])
    a, b = RTCPeerConnection(cfg), RTCPeerConnection(cfg)
    channel = a.createDataChannel("acceptance")
    payload = os.urandom(32768)
    done = asyncio.Event()

    @channel.on("open")
    def send():
        channel.send(payload)

    @b.on("datachannel")
    def listen(remote):
        @remote.on("message")
        def echo(data):
            if data == payload:
                remote.send(data[::-1])

    @channel.on("message")
    def receive(data):
        if data == payload[::-1]:
            done.set()

    try:
        await a.setLocalDescription(await a.createOffer())
        await b.setRemoteDescription(only_public(a.localDescription))
        await b.setLocalDescription(await b.createAnswer())
        start = time.monotonic()
        await a.setRemoteDescription(only_public(b.localDescription))
        try:
            await asyncio.wait_for(done.wait(), timeout)
        except TimeoutError:
            pass
        return done.is_set(), round((time.monotonic() - start) * 1000)
    finally:
        await asyncio.gather(a.close(), b.close())


async def run(binary, pinned, rounds, *, literal=False, transport=None):
    lab = Lab()
    dns_transport, _ = await asyncio.get_running_loop().create_datagram_endpoint(DNS, local_addr=(LOCAL, 0))
    upstream = dns_transport.get_extra_info("sockname")[1]
    try:
        async with contextlib.AsyncExitStack() as stack:
            relay = await stack.enter_async_context(await asyncio.start_server(lab.serve, LOCAL, 0))
            port, token = relay.sockets[0].getsockname()[1], lab.token
            if transport is not None:
                port, token = await stack.enter_async_context(local_node(transport, port, token))
            async with private_core(binary, port, upstream, pinned, token) as (session, address):
                expected = literal or pinned
                if literal:
                    address = EXIT
                with route_ice(session, address):
                    for n in range(rounds):
                        previous = lab.associations
                        sent, elapsed = await exchange(address, 6 if expected else 1.5)
                        count = lab.associations - previous
                        print(json.dumps(dict(twoCores=transport is not None, pinned=pinned, literal=literal,
                                              trial=n + 1, echo=sent, ms=elapsed,
                                              associations=count, unadvertised=lab.unadvertised)), flush=True)
                        if expected and (not sent or count != 2 or lab.unadvertised):
                            raise RuntimeError("WebRTC echo or endpoint continuity failed")
                        if not expected and (sent or not lab.unadvertised or count < 4):
                            raise RuntimeError("the negative control did not reproduce split ports")
    finally:
        dns_transport.close()


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core", type=Path, required=True, help="GoConnect-patched Mihomo executable")
    parser.add_argument("--with-transport", action="store_true", help="include sibling GoConnectTransport and its core")
    parser.add_argument("--rounds", type=int, choices=range(2, 21), default=3)
    args = parser.parse_args()
    binary = args.core.resolve(strict=True)
    transport = None
    if args.with_transport:
        if binary.name != "mihomo":
            parser.error("--with-transport requires the sibling binary to be named mihomo")
        transport = binary.with_name("GoConnectTransport").resolve(strict=True)
        if transport.parent != binary.parent:
            parser.error("transport must use the same core")
    await run(binary, False, 1, transport=transport)
    await run(binary, False, args.rounds, literal=True, transport=transport)
    await run(binary, True, args.rounds, transport=transport)


if __name__ == "__main__":
    logging.getLogger("aioice").setLevel(logging.CRITICAL)
    asyncio.run(main())
