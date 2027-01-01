"""Tests of the gateway's deliberate errors and the DHT router, with damaged input too. Run: python3 -m unittest test_relay"""

import struct
import unittest

import relay


def handshake(info_hash=b"\x11" * 20):
    return bytes([19]) + b"BitTorrent protocol" + bytes(8) + info_hash + b"-SW0001-abcdefghijkl"


def message(kind, payload=b""):
    return struct.pack(">I", 1 + len(payload)) + bytes([kind]) + payload


def piece(index, begin, block):
    return message(7, struct.pack(">II", index, begin) + block)


def request(index, begin, length):
    return message(6, struct.pack(">III", index, begin, length))


class CorrupterTests(unittest.TestCase):
    def feed(self, mode, data, chunk=None):
        counter = {}
        corrupter = relay.Corrupter(mode, counter)
        if chunk is None:
            return corrupter.feed(data), counter.get("corrupted", 0)
        out = b"".join(corrupter.feed(data[i:i + chunk]) for i in range(0, len(data), chunk))
        return out, counter.get("corrupted", 0)

    def test_none_changes_nothing(self):
        data = handshake() + piece(0, 0, b"x" * 100)
        self.assertEqual(self.feed("none", data), (data, 0))

    def test_handshake_changes_the_info_hash(self):
        out, count = self.feed("handshake", handshake() + message(2))
        self.assertEqual(count, 1)
        self.assertNotEqual(out[28:48], b"\x11" * 20)
        self.assertEqual(out[48:], (b"-SW0001-abcdefghijkl" + message(2)))

    def test_length_breaks_the_first_message(self):
        out, count = self.feed("length", handshake() + message(2) + message(3))
        self.assertEqual(count, 1)
        self.assertEqual(struct.unpack(">I", out[68:72])[0], 0x7FFFFFF0)
        self.assertEqual(len(out), 68 + 10)

    def test_piece_data_changes_every_block_and_nothing_else(self):
        block = bytes(range(256)) * 64
        data = handshake() + message(2) + piece(1, 0, block) + message(4, struct.pack(">I", 1)) + piece(1, 16384, block)
        out, count = self.feed("piece-data", data)
        self.assertEqual(count, 2)
        self.assertEqual(len(out), len(data))
        differences = [i for i in range(len(data)) if out[i] != data[i]]
        self.assertEqual(len(differences), 2)

    def test_request_asks_for_too_much(self):
        out, count = self.feed("request", handshake() + request(0, 0, 16384) + request(0, 16384, 16384))
        self.assertEqual(count, 2)
        self.assertEqual(struct.unpack(">I", out[68 + 13:68 + 17])[0], 128 * 1024)

    def test_pieces_in_small_chunks_come_out_the_same(self):
        data = handshake() + piece(3, 0, b"\xAB" * 5000) + request(0, 0, 16384)
        whole, whole_count = self.feed("piece-data", data)
        chunked, chunked_count = self.feed("piece-data", data, chunk=7)
        self.assertEqual(whole, chunked)
        self.assertEqual(whole_count, chunked_count)

    def test_encrypted_connections_are_left_to_stream(self):
        data = bytes([0x8F]) + bytes(range(256)) * 40
        self.assertEqual(self.feed("piece-data", data), (data, 0))
        out, count = self.feed("stream", data)
        self.assertGreater(count, 0)
        self.assertEqual(out[:1024], data[:1024])

    def test_nonsense_lengths_are_passed_through(self):
        data = handshake() + struct.pack(">I", 0x40000000) + b"\x07garbage"
        out, count = self.feed("piece-data", data)
        self.assertEqual((out, count), (data, 0))


class BencodeTests(unittest.TestCase):
    def test_round_trip(self):
        value = {b"a": [1, b"two", {b"c": -3}], b"t": b"\x00\xff"}
        self.assertEqual(relay.bdecode(relay.bencode(value)), value)

    def test_damaged_input(self):
        for data in [b"", b"d", b"l", b"i12", b"5:abc", b"d1:ai1e", b"di1ei2ee", b"x", b"i1ei2e", b"999999999999:a",
                     b"l" * 40 + b"e" * 40, b"i" + b"9" * 40 + b"e"]:
            with self.assertRaises(ValueError, msg=data):
                relay.bdecode(data)


class FakeTransport:
    def __init__(self):
        self.sent = []

    def sendto(self, data, address):
        self.sent.append((relay.bdecode(data), address))


class RouterTests(unittest.TestCase):
    def setUp(self):
        self.state = relay.RouterState()
        self.router = relay.Router(self.state)
        self.transport = FakeTransport()
        self.router.connection_made(self.transport)

    def query(self, method, arguments, sender=("10.66.0.11", 6881)):
        arguments = {b"id": b"N" * 20, **arguments}
        self.router.datagram_received(relay.bencode({b"t": b"aa", b"y": b"q", b"q": method, b"a": arguments}), sender)
        return self.transport.sent.pop() if self.transport.sent else None

    def test_introduces_nodes_and_keeps_announced_peers(self):
        answer, _ = self.query(b"ping", {})
        self.assertEqual(answer[b"r"][b"id"], self.state.node_id)
        self.query(b"ping", {b"id": b"M" * 20}, ("10.66.0.12", 6881))
        answer, _ = self.query(b"find_node", {b"target": b"M" * 20})
        self.assertIn(b"M" * 20, answer[b"r"][b"nodes"])
        answer, _ = self.query(b"get_peers", {b"info_hash": b"H" * 20})
        token = answer[b"r"][b"token"]
        answer, _ = self.query(b"announce_peer", {b"info_hash": b"H" * 20, b"port": 6881, b"token": token})
        self.assertIn(b"r", answer)
        answer, _ = self.query(b"get_peers", {b"info_hash": b"H" * 20}, ("10.66.0.13", 6881))
        self.assertEqual(answer[b"r"][b"values"], [bytes([10, 66, 0, 11]) + struct.pack(">H", 6881)])

    def test_refuses_wrong_tokens_and_targets(self):
        answer, _ = self.query(b"announce_peer", {b"info_hash": b"H" * 20, b"port": 6881, b"token": b"guess"})
        self.assertEqual(answer[b"y"], b"e")
        answer, _ = self.query(b"find_node", {b"target": b"short"})
        self.assertEqual(answer[b"y"], b"e")
        answer, _ = self.query(b"unknown", {})
        self.assertEqual(answer[b"y"], b"e")

    def test_ignores_damaged_datagrams(self):
        for data in [b"", b"garbage", b"d1:y1:qe", relay.bencode({b"y": b"q", b"t": b"x" * 100, b"a": {b"id": b"N" * 20}}),
                     relay.bencode({b"y": b"q", b"t": b"aa", b"q": b"ping", b"a": {b"id": b"short"}}),
                     relay.bencode({b"y": b"q", b"t": b"aa", b"q": 5, b"a": {b"id": b"N" * 20}}), b"d" * 3000]:
            self.router.datagram_received(data, ("10.66.0.11", 6881))
        self.assertEqual(self.transport.sent, [])


class AddressTests(unittest.TestCase):
    def test_addresses(self):
        self.assertEqual(relay.split_address("10.66.0.11:6881"), ("10.66.0.11", 6881))
        self.assertEqual(relay.split_address("[fd66::11]:6881"), ("fd66::11", 6881))
        for text in ["nothing", "host:", ":80", "host:99999", "host:http"]:
            with self.assertRaises(ValueError):
                relay.split_address(text)


if __name__ == "__main__":
    unittest.main()
