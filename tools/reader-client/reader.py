#!/usr/bin/env python3
"""Reference reader for the KOSync BLE Proxy protocol (docs/protocol.md).

Acts as the BLE central an ereader would be, so the Android app can be tested
from a laptop. Also meant as a readable reference for reader implementers.

    python reader.py scan
    python reader.py hello
    python reader.py auth
    python reader.py get <document>
    python reader.py put <document> <progress> <percentage>

Options: --address to skip scanning, --device / --device-id to identify as a
particular reader, --pair to pair explicitly before talking.
"""

import argparse
import asyncio
import json
import sys

from bleak import BleakClient, BleakScanner

SERVICE = "d9abbe42-d24a-4cd7-9405-20cf4a89e102"
RX = "38b30876-2bfa-44c6-a1fe-2fc97fd66bbd"
TX = "3f49760c-18c6-4266-938e-619d1effe8d8"

PROTOCOL = 1
HEADER = 4
FLAG_LAST = 0x01
MAX_MESSAGE = 4096
REQUEST_TIMEOUT = 35.0


def split(msg_id: int, message: bytes, mtu: int) -> list[bytes]:
    """Frame one message into chunks (protocol.md §2)."""
    if len(message) > MAX_MESSAGE:
        raise ValueError("message too large")
    per = mtu - 3 - HEADER
    count = max(1, -(-len(message) // per))
    chunks = []
    for seq in range(count):
        flags = FLAG_LAST if seq == count - 1 else 0
        header = bytes([(msg_id >> 8) & 0xFF, msg_id & 0xFF, seq, flags])
        chunks.append(header + message[seq * per:(seq + 1) * per])
    return chunks


class Reassembler:
    """Collects chunks into whole messages; drops out-of-order messages."""

    def __init__(self):
        self.partial: dict[int, tuple[int, bytearray]] = {}

    def accept(self, chunk: bytes) -> bytes | None:
        if len(chunk) < HEADER:
            return None
        msg_id = (chunk[0] << 8) | chunk[1]
        seq, flags = chunk[2], chunk[3]
        if seq == 0:
            self.partial[msg_id] = (0, bytearray())
        if msg_id not in self.partial or self.partial[msg_id][0] != seq:
            self.partial.pop(msg_id, None)
            return None
        _, data = self.partial[msg_id]
        data += chunk[HEADER:]
        self.partial[msg_id] = (seq + 1, data)
        if not flags & FLAG_LAST:
            return None
        del self.partial[msg_id]
        return bytes(data)


class ProxyLink:
    def __init__(self, client: BleakClient):
        self.client = client
        self.reassembler = Reassembler()
        self.waiting: dict[int, asyncio.Future] = {}
        self.next_id = 1
        self.next_msg = 0

    async def start(self):
        await self.client.start_notify(TX, self._on_notify)

    def _on_notify(self, _sender, data: bytearray):
        message = self.reassembler.accept(bytes(data))
        if message is None:
            return
        response = json.loads(message)
        future = self.waiting.pop(response.get("id"), None)
        if future and not future.done():
            future.set_result(response)

    async def request(self, op: str, **fields) -> dict:
        request_id = self.next_id
        self.next_id += 1
        body = json.dumps({"id": request_id, "op": op, **fields}).encode()
        future = asyncio.get_running_loop().create_future()
        self.waiting[request_id] = future
        msg_id = self.next_msg
        self.next_msg = (self.next_msg + 1) & 0xFFFF
        for chunk in split(msg_id, body, self.client.mtu_size):
            # Write with response: each chunk is acknowledged before the next.
            await self.client.write_gatt_char(RX, chunk, response=True)
        return await asyncio.wait_for(future, REQUEST_TIMEOUT)


async def find_proxy(timeout: float = 10.0) -> str:
    device = await BleakScanner.find_device_by_filter(
        lambda _d, adv: SERVICE in [u.lower() for u in adv.service_uuids], timeout=timeout
    )
    if device is None:
        sys.exit("No proxy found. Is the service running on the phone?")
    return device.address


async def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["scan", "hello", "auth", "get", "put"])
    p.add_argument("args", nargs="*")
    p.add_argument("--address")
    p.add_argument("--device", default="Reader client")
    p.add_argument("--device-id", default="READERCLIENT0001")
    p.add_argument("--pair", action="store_true", help="pair before talking (BlueZ also pairs on demand)")
    a = p.parse_args()

    address = a.address or await find_proxy()
    if a.command == "scan":
        print(address)
        return

    async with BleakClient(address) as client:
        if a.pair:
            await client.pair()
        print(f"connected to {address}, MTU {client.mtu_size}", file=sys.stderr)
        link = ProxyLink(client)
        await link.start()

        hello = await link.request("hello", protocol=PROTOCOL, device=a.device, device_id=a.device_id)
        if a.command == "hello" or hello["status"] != "ok" or hello.get("access") != "allowed":
            print(json.dumps(hello, indent=2))
            if hello.get("access") == "pending":
                print("Accept the reader on the phone, then run again.", file=sys.stderr)
            return

        if a.command == "auth":
            r = await link.request("auth_check")
        elif a.command == "get":
            (document,) = a.args
            r = await link.request("get_progress", document=document)
        else:
            document, progress, percentage = a.args
            r = await link.request("put_progress", document=document, progress=progress,
                                   percentage=float(percentage))
        print(json.dumps(r, indent=2))


if __name__ == "__main__":
    asyncio.run(main())
