#!/usr/bin/env python3
"""Relays, deliberate errors and a DHT router for Swirl's closed interop network.

Roles, chosen by the first argument:

  gateway     The only door between the computer that runs the driver and the network. It relays the clients' interfaces and
              peer ports to ports that are published on the computer's loopback, and gives Swirl a face inside the network: a
              listener on the gateway's own addresses that leads to Swirl's listening port on the computer. It can make
              deliberate errors in what Swirl sends, and break connections on purpose. Driven through a small HTTP interface.
  dht-router  A DHT node that only helps others find each other (BEP 5, with BEP 32 for IPv6). The well-known router names
              point to it inside the network, so every client finds it by itself.

Only the standard library, and everything that comes in has a size limit and a time limit.
"""

import asyncio
import hashlib
import ipaddress
import json
import os
import secrets
import socket
import struct
import sys
import time

MAX_CONTROL_BODY = 64 * 1024
MAX_DATAGRAM = 2048
READ_SIZE = 64 * 1024
# A plain BitTorrent message is never larger: 16 KiB blocks, and metadata pieces of the same size.
MAX_MESSAGE = 1 << 20
UDP_IDLE = 120
CONNECT_TIMEOUT = 10


def log(event, **fields):
    fields["event"] = event
    fields["time"] = round(time.time(), 3)
    print(json.dumps(fields, sort_keys=True), flush=True)


def split_address(text):
    """'10.66.0.11:6881', '[fd66::11]:6881' or 'name:6881' -> (host, port)."""
    host, _, port = text.rpartition(":")
    host = host.strip("[]")
    if not host or not port.isdigit() or not 0 < int(port) < 65536:
        raise ValueError(f"not an address: {text}")
    return host, int(port)


# Deliberate errors ---------------------------------------------------------------------------------------------------


class Corrupter:
    """Changes what Swirl sends in one direction of one connection, so that the run has to fail.

    handshake  one byte of the info hash in the handshake
    length     the length of the first message after the handshake
    piece-data one bit in every block
    request    every request asks for 128 KiB, which no client hands out
    stream     one byte in every 4 KiB after the first 1 KiB, which breaks encrypted connections too

    All but `stream` read the messages, which they can only do on a plain connection. On another one they change nothing,
    and the count stays at zero, which tells the driver that the error never happened.
    """

    def __init__(self, mode, counter):
        self.mode = mode
        self.counter = counter
        self.buffer = bytearray()
        self.passthrough = mode == "none"
        self.handshake_done = False
        self.offset = 0

    def feed(self, data):
        if self.passthrough:
            return data
        if self.mode == "stream":
            return self.stream(data)
        self.buffer += data
        out = bytearray()
        if not self.handshake_done:
            if self.buffer[:1] and self.buffer[0] != 19:
                # Not a plain handshake: an encrypted connection.
                self.passthrough = True
                out += self.buffer
                self.buffer.clear()
                return bytes(out)
            if len(self.buffer) < 68:
                return b""
            handshake = bytearray(self.buffer[:68])
            del self.buffer[:68]
            if self.mode == "handshake":
                handshake[28] ^= 0xFF
                self.counted()
                self.passthrough = True
            self.handshake_done = True
            out += handshake
            if self.passthrough:
                out += self.buffer
                self.buffer.clear()
                return bytes(out)
        while len(self.buffer) >= 4:
            (length,) = struct.unpack(">I", self.buffer[:4])
            if self.mode == "length":
                self.buffer[:4] = struct.pack(">I", 0x7FFFFFF0)
                self.counted()
                self.passthrough = True
                out += self.buffer
                self.buffer.clear()
                break
            if length > MAX_MESSAGE:
                # Something that isn't BitTorrent; leave it alone.
                self.passthrough = True
                out += self.buffer
                self.buffer.clear()
                break
            if len(self.buffer) < 4 + length:
                break
            message = bytearray(self.buffer[: 4 + length])
            del self.buffer[: 4 + length]
            if length > 0:
                kind = message[4]
                if self.mode == "piece-data" and kind == 7 and length > 9:
                    message[13] ^= 0x01
                    self.counted()
                elif self.mode == "request" and kind == 6 and length == 13:
                    message[13:17] = struct.pack(">I", 128 * 1024)
                    self.counted()
            out += message
        return bytes(out)

    def stream(self, data):
        out = bytearray(data)
        for index in range(len(out)):
            position = self.offset + index
            if position >= 1024 and position % 4096 == 0:
                out[index] ^= 0x5A
                self.counted()
        self.offset += len(out)
        return bytes(out)

    def counted(self):
        self.counter["corrupted"] = self.counter.get("corrupted", 0) + 1


# TCP and UDP relays --------------------------------------------------------------------------------------------------


class TCPRelay:
    """Listens on (host, port) and connects every connection to `target`. `corrupt` applies to what flows towards the target
    when `swirl_side` is 'listener' (Swirl connected to us), and to what flows back when it's 'target' (we lead to Swirl)."""

    def __init__(self, name, hosts, port, target, corrupt="none", swirl_side="listener"):
        self.name = name
        self.hosts = hosts
        self.port = port
        self.target = target
        self.corrupt = corrupt
        self.swirl_side = swirl_side
        self.servers = []
        self.connections = set()
        self.counter = {"connections": 0, "towardTarget": 0, "fromTarget": 0, "corrupted": 0, "failures": 0}

    async def start(self):
        for host in self.hosts:
            server = await asyncio.start_server(self.accept, host, self.port, reuse_address=True)
            self.servers.append(server)

    def describe(self):
        return {"port": self.port, "hosts": self.hosts, "target": self.target, "corrupt": self.corrupt, "swirlSide": self.swirl_side,
                "open": len(self.connections), **self.counter}

    async def accept(self, reader, writer):
        self.counter["connections"] += 1
        host, port = split_address(self.target)
        try:
            target_reader, target_writer = await asyncio.wait_for(asyncio.open_connection(host, port), CONNECT_TIMEOUT)
        except (OSError, asyncio.TimeoutError) as error:
            self.counter["failures"] += 1
            log("connect-failed", relay=self.name, target=self.target, error=str(error))
            writer.transport.abort()
            return
        pair = (writer, target_writer)
        self.connections.add(pair)
        toward = Corrupter(self.corrupt if self.swirl_side == "listener" else "none", self.counter)
        back = Corrupter(self.corrupt if self.swirl_side == "target" else "none", self.counter)
        try:
            await asyncio.gather(self.pipe(reader, target_writer, toward, "towardTarget"),
                                 self.pipe(target_reader, writer, back, "fromTarget"))
        finally:
            self.connections.discard(pair)
            for side in pair:
                side.transport.abort()

    async def pipe(self, reader, writer, corrupter, count):
        try:
            while True:
                data = await reader.read(READ_SIZE)
                if not data:
                    break
                self.counter[count] += len(data)
                out = corrupter.feed(data)
                if out:
                    writer.write(out)
                    await writer.drain()
        except (OSError, asyncio.IncompleteReadError):
            pass
        finally:
            # One side is done: so is the connection, as it would be between two peers.
            writer.transport.abort()

    def sever(self):
        """Resets every connection at once, as a broken line does."""
        for pair in list(self.connections):
            for side in pair:
                side.transport.abort()

    async def stop(self):
        self.sever()
        for server in self.servers:
            server.close()
        for server in self.servers:
            await server.wait_closed()
        self.servers = []


class UDPRelay:
    """Relays datagrams to `target`. Each sender gets a socket of its own, so the target can tell them apart."""

    def __init__(self, name, hosts, port, target):
        self.name = name
        self.hosts = hosts
        self.port = port
        self.target = target
        self.fronts = []
        self.backs = {}
        # Two datagrams of a new sender mustn't make two sockets for it.
        self.creating = asyncio.Lock()
        self.counter = {"datagrams": 0, "fromTarget": 0, "senders": 0}

    async def start(self):
        loop = asyncio.get_running_loop()
        for host in self.hosts:
            transport, _ = await loop.create_datagram_endpoint(lambda: _Front(self), sock=udp_socket(host, self.port))
            self.fronts.append(transport)
        asyncio.get_running_loop().create_task(self.expire())

    def describe(self):
        return {"port": self.port, "hosts": self.hosts, "target": self.target, "protocol": "udp", **self.counter}

    async def forward(self, front, data, sender):
        if len(data) > MAX_DATAGRAM:
            return
        self.counter["datagrams"] += 1
        back = self.backs.get(sender)
        if back is None:
            async with self.creating:
                back = self.backs.get(sender)
                if back is None:
                    if len(self.backs) >= 256:
                        return
                    host, port = split_address(self.target)
                    loop = asyncio.get_running_loop()
                    try:
                        transport, _ = await loop.create_datagram_endpoint(lambda: _Back(self, front, sender), remote_addr=(host, port))
                    except OSError as error:
                        log("udp-failed", relay=self.name, error=str(error))
                        return
                    back = [transport, time.monotonic()]
                    self.backs[sender] = back
                    self.counter["senders"] += 1
        back[1] = time.monotonic()
        back[0].sendto(data)

    async def expire(self):
        while self.fronts:
            await asyncio.sleep(10)
            now = time.monotonic()
            for sender, back in list(self.backs.items()):
                if now - back[1] > UDP_IDLE:
                    back[0].close()
                    del self.backs[sender]

    async def stop(self):
        for transport in self.fronts:
            transport.close()
        self.fronts = []
        for back in self.backs.values():
            back[0].close()
        self.backs = {}

    def sever(self):
        pass


class _Front(asyncio.DatagramProtocol):
    def __init__(self, relay):
        self.relay = relay
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, sender):
        asyncio.get_running_loop().create_task(self.relay.forward(self.transport, data, sender))


class _Back(asyncio.DatagramProtocol):
    def __init__(self, relay, front, sender):
        self.relay = relay
        self.front = front
        self.sender = sender

    def datagram_received(self, data, _):
        if len(data) <= MAX_DATAGRAM:
            self.relay.counter["fromTarget"] += 1
            self.front.sendto(data, self.sender)


# The gateway ---------------------------------------------------------------------------------------------------------


class Gateway:
    def __init__(self, config):
        self.config = config
        self.door = config.get("door", ["0.0.0.0"])
        self.inside = config["inside"]
        self.relays = {}

    async def start(self):
        for entry in self.config.get("relays", []):
            await self.add(entry, static=True)
        server = await asyncio.start_server(self.control, self.door[0], self.config["controlPort"], reuse_address=True)
        log("ready", relays=sorted(self.relays))
        async with server:
            await server.serve_forever()

    async def add(self, entry, static=False):
        port = int(entry["port"])
        protocol = entry.get("protocol", "tcp")
        if not 1 <= port <= 65535 or protocol not in ("tcp", "udp"):
            raise ValueError("bad relay")
        corrupt = entry.get("corrupt", "none")
        if corrupt not in ("none", "handshake", "length", "piece-data", "request", "stream"):
            raise ValueError("bad corruption")
        # Where it listens: at the door (published on the computer) or on the gateway's addresses inside the network.
        listen = entry.get("listen", "door")
        # Which end Swirl is at: the one that connects to the relay, or the target. What Swirl sends is what gets changed.
        swirl = entry.get("swirl", "listener")
        if listen not in ("door", "inside") or swirl not in ("listener", "target"):
            raise ValueError("bad side")
        hosts = self.inside if listen == "inside" else self.door
        key = f"{protocol}/{port}/{listen}"
        if key in self.relays:
            await self.relays.pop(key).stop()
        if protocol == "udp":
            relay = UDPRelay(key, hosts, port, entry["target"])
        else:
            relay = TCPRelay(key, hosts, port, entry["target"], corrupt, swirl)
        await relay.start()
        relay.static = static
        self.relays[key] = relay
        log("relay", key=key, target=entry["target"], corrupt=corrupt)
        return relay.describe()

    async def control(self, reader, writer):
        status, answer = 200, {}
        try:
            request = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 10)
            if len(request) > 8192:
                raise ValueError("headers too long")
            lines = request.decode("latin-1").split("\r\n")
            method, path, _ = lines[0].split(" ", 2)
            length = 0
            for line in lines[1:]:
                name, _, value = line.partition(":")
                if name.strip().lower() == "content-length":
                    length = int(value.strip())
            if not 0 <= length <= MAX_CONTROL_BODY:
                raise ValueError("body too long")
            body = await asyncio.wait_for(reader.readexactly(length), 10) if length else b""
            answer = await self.route(method, path, json.loads(body) if body else {})
        except (ValueError, KeyError, json.JSONDecodeError, asyncio.IncompleteReadError, asyncio.LimitOverrunError) as error:
            status, answer = 400, {"error": str(error)}
        except (OSError, asyncio.TimeoutError) as error:
            status, answer = 500, {"error": str(error)}
        payload = json.dumps(answer, sort_keys=True).encode()
        reason = "OK" if status == 200 else "Error"
        writer.write(f"HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {len(payload)}\r\n"
                     f"Connection: close\r\n\r\n".encode() + payload)
        try:
            await writer.drain()
        finally:
            writer.close()

    async def route(self, method, path, body):
        parts = [part for part in path.split("?")[0].split("/") if part]
        if method == "GET" and parts == ["relays"]:
            return {"relays": [relay.describe() | {"key": key} for key, relay in sorted(self.relays.items())]}
        if method == "PUT" and parts == ["relays"]:
            return await self.add(body)
        if method == "POST" and parts == ["reset"]:
            # Back to the static relays: everything the cells made goes, with its connections.
            for key in [key for key, relay in self.relays.items() if not relay.static]:
                await self.relays.pop(key).stop()
            return {"relays": sorted(self.relays)}
        if method == "DELETE" and len(parts) == 2 and parts[0] == "relays" and parts[1].isdigit():
            # What one cell made: the others' run on at the same time.
            for key in [key for key, relay in self.relays.items() if not relay.static and key.split("/")[1] == parts[1]]:
                await self.relays.pop(key).stop()
            return {"relays": sorted(self.relays)}
        if method == "POST" and len(parts) == 2 and parts[0] == "sever":
            for key, relay in self.relays.items():
                if key.split("/")[1] == parts[1]:
                    relay.sever()
            return {"severed": parts[1]}
        raise ValueError(f"no such request: {method} {path}")


# The DHT router ------------------------------------------------------------------------------------------------------


def bdecode(data, max_depth=16):
    def parse(index, depth):
        if depth > max_depth:
            raise ValueError("too deep")
        lead = data[index:index + 1]
        if lead == b"i":
            end = data.index(b"e", index)
            if end - index > 24:
                raise ValueError("long integer")
            return int(data[index + 1:end]), end + 1
        if lead == b"l":
            index += 1
            items = []
            while data[index:index + 1] != b"e":
                if index >= len(data):
                    raise ValueError("unterminated list")
                value, index = parse(index, depth + 1)
                items.append(value)
            return items, index + 1
        if lead == b"d":
            index += 1
            items = {}
            while data[index:index + 1] != b"e":
                if index >= len(data):
                    raise ValueError("unterminated dictionary")
                key, index = parse(index, depth + 1)
                if not isinstance(key, bytes):
                    raise ValueError("key is not a string")
                items[key], index = parse(index, depth + 1)
            return items, index + 1
        if lead.isdigit():
            colon = data.index(b":", index)
            if colon - index > 8:
                raise ValueError("long string length")
            length = int(data[index:colon])
            start = colon + 1
            if start + length > len(data):
                raise ValueError("short string")
            return data[start:start + length], start + length
        raise ValueError("not bencode")

    value, end = parse(0, 0)
    if end != len(data):
        raise ValueError("trailing bytes")
    return value


def bencode(value):
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, bytes):
        return b"%d:%s" % (len(value), value)
    if isinstance(value, str):
        return bencode(value.encode())
    if isinstance(value, list):
        return b"l" + b"".join(bencode(item) for item in value) + b"e"
    if isinstance(value, dict):
        items = sorted((key.encode() if isinstance(key, str) else key, item) for key, item in value.items())
        return b"d" + b"".join(bencode(key) + bencode(item) for key, item in items) + b"e"
    raise TypeError(type(value))


def udp_socket(host, port):
    """A bound datagram socket. An IPv6 one only takes IPv6, so that IPv4 can have a socket of its own on the same port."""
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    sock = socket.socket(family, socket.SOCK_DGRAM)
    if family == socket.AF_INET6:
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((host, port))
    sock.setblocking(False)
    return sock


def compact(host, port):
    return ipaddress.ip_address(host).packed + struct.pack(">H", port)


class Router(asyncio.DatagramProtocol):
    """Answers ping, find_node, get_peers and announce_peer, and remembers who asked, so that it can introduce them."""

    MAX_NODES = 4096
    MAX_PEERS = 512

    def __init__(self, shared):
        self.shared = shared
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, sender):
        if len(data) > MAX_DATAGRAM:
            return
        host, port = sender[0], sender[1]
        try:
            message = bdecode(data)
            if not isinstance(message, dict) or message.get(b"y") != b"q":
                return
            transaction = message.get(b"t", b"")
            query = message.get(b"q", b"")
            arguments = message.get(b"a", {})
            node = arguments.get(b"id", b"") if isinstance(arguments, dict) else b""
            if not isinstance(transaction, bytes) or len(transaction) > 32 or not isinstance(query, bytes) or not isinstance(node, bytes) \
                    or len(node) != 20:
                return
        except (ValueError, IndexError):
            self.shared.counts["unreadable"] = self.shared.counts.get("unreadable", 0) + 1
            return
        self.shared.learn(node, host, port)
        self.shared.counts[query.decode("latin-1")] = self.shared.counts.get(query.decode("latin-1"), 0) + 1
        reply = {b"id": self.shared.node_id}
        if query == b"ping":
            pass
        elif query in (b"find_node", b"get_peers"):
            target = arguments.get(b"target" if query == b"find_node" else b"info_hash", b"")
            if not isinstance(target, bytes) or len(target) != 20:
                return self.error(transaction, sender, 203, b"bad target")
            nodes4, nodes6 = self.shared.closest(target)
            want = arguments.get(b"want", [])
            want = want if isinstance(want, list) else []
            ipv6 = ":" in host
            if b"n4" in want or (not want and not ipv6):
                reply[b"nodes"] = nodes4
            if b"n6" in want or (not want and ipv6):
                reply[b"nodes6"] = nodes6
            if query == b"get_peers":
                reply[b"token"] = self.shared.token(host)
                peers = [compact(*peer) for peer in self.shared.peers.get(target, {}) if (":" in peer[0]) == ipv6]
                if peers:
                    reply[b"values"] = peers[:50]
                # Who asked about which torrent, so that the driver sees a private one that was asked about (BEP 27).
                log("swarm", query="get_peers", info_hash=target.hex(), host=host)
        elif query == b"announce_peer":
            info_hash = arguments.get(b"info_hash", b"")
            token = arguments.get(b"token", b"")
            announced = port if arguments.get(b"implied_port") == 1 else arguments.get(b"port", 0)
            if not isinstance(info_hash, bytes) or len(info_hash) != 20 or token != self.shared.token(host):
                return self.error(transaction, sender, 203, b"bad token")
            if not isinstance(announced, int) or not 0 < announced < 65536:
                return self.error(transaction, sender, 203, b"bad port")
            self.shared.remember(info_hash, host, announced)
            log("swarm", query="announce_peer", info_hash=info_hash.hex(), host=host)
        else:
            return self.error(transaction, sender, 204, b"unknown method")
        self.transport.sendto(bencode({b"t": transaction, b"y": b"r", b"r": reply}), sender)

    def error(self, transaction, sender, code, text):
        self.transport.sendto(bencode({b"t": transaction, b"y": b"e", b"e": [code, text]}), sender)


class RouterState:
    def __init__(self):
        self.node_id = secrets.token_bytes(20)
        self.secret = secrets.token_bytes(16)
        self.nodes = {}
        self.peers = {}
        self.counts = {}

    def learn(self, node, host, port):
        if len(self.nodes) >= Router.MAX_NODES and node not in self.nodes:
            oldest = min(self.nodes, key=lambda key: self.nodes[key][2])
            del self.nodes[oldest]
        self.nodes[node] = (host, port, time.monotonic())

    def closest(self, target):
        ranked = sorted(self.nodes.items(), key=lambda item: bytes(a ^ b for a, b in zip(item[0], target)))
        nodes4 = b"".join(node + compact(host, port) for node, (host, port, _) in ranked if ":" not in host)[: 26 * 8]
        nodes6 = b"".join(node + compact(host, port) for node, (host, port, _) in ranked if ":" in host)[: 38 * 8]
        return nodes4, nodes6

    def token(self, host):
        return hashlib.sha1(host.encode() + self.secret).digest()[:8]

    def remember(self, info_hash, host, port):
        if len(self.peers) >= Router.MAX_PEERS and info_hash not in self.peers:
            return
        swarm = self.peers.setdefault(info_hash, {})
        if len(swarm) < 200:
            swarm[(host, port)] = time.monotonic()


async def run_router(ports):
    shared = RouterState()
    loop = asyncio.get_running_loop()
    for port in ports:
        for host in ("0.0.0.0", "::"):
            await loop.create_datagram_endpoint(lambda: Router(shared), sock=udp_socket(host, port))
    log("ready", ports=ports, node=shared.node_id.hex())
    while True:
        await asyncio.sleep(30)
        log("router", nodes=len(shared.nodes), swarms=len(shared.peers), counts=shared.counts)


def main():
    role = sys.argv[1] if len(sys.argv) > 1 else ""
    if role == "gateway":
        with open(sys.argv[2], encoding="utf-8") as file:
            config = json.load(file)
        asyncio.run(Gateway(config).start())
    elif role == "dht-router":
        asyncio.run(run_router([int(port) for port in sys.argv[2:]] or [6881]))
    else:
        sys.exit("usage: relay.py gateway CONFIG.json | dht-router [PORT ...]")


if __name__ == "__main__":
    main()
