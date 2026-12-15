"""Carry the benchmark's real daemon connection over a simulated slow link."""

import asyncio
import json
import socket
import struct
import sys


class SaveTrace:
    """Time File exchanges at both ends of the simulated link. Never log file contents."""

    def __init__(self, path):
        self.path = path
        self.requests = {}

    def observer(self, client):
        # Both peers send WRA1, a two-byte version and a length-prefixed build.
        hello = True
        buffer = bytearray()
        start = 0

        def observe(data, received, forwarded):
            nonlocal hello, start
            if not buffer:
                start = received
            buffer.extend(data)
            if hello:
                if len(buffer) < 7 or len(buffer) < 7 + buffer[6]:
                    return
                del buffer[:7 + buffer[6]]
                hello = False
            while len(buffer) >= 9:
                service, stream, length = struct.unpack_from(">BII", buffer)
                end = 9 + length
                if len(buffer) < end:
                    break
                if service == 3 and stream:
                    if client:
                        # Only writes are chunked. Never parse the file content as JSON.
                        header = {"method": "write"} if buffer[9] == 2 else json.loads(
                            buffer[9:end].split(b"\0", 1)[0])
                        row = self.requests.setdefault(
                            stream, dict(method=header["method"], payload=header.get("payload"),
                                         start=start, size=0))
                        row.update(sent=forwarded, size=row["size"] + end)
                    elif buffer[9] == 1:
                        row = self.requests.pop(stream)
                        row.update(reply=start, delivered=forwarded)
                        # A save may overlap its config lookup. Record each independently.
                        if row["method"] in ("read_configs", "write"):
                            with open(self.path, "a", encoding="utf8") as log:
                                print(json.dumps(row), file=log)
                del buffer[:end]
                start = received

        return observe


async def forward(source, target, latency, bytes_per_second, observe=None):
    # Pipeline the chunks: concurrent requests pay one round trip together.
    loop = asyncio.get_running_loop()
    # macOS socketpairs often deliver just 8 KiB per read. Queue more than one
    # bandwidth-delay product even when the echo path charges the full RTT.
    pending = asyncio.Queue(maxsize=128)

    async def receive():
        deadline = 0
        while True:
            data = await loop.sock_recv(source, 65536)
            received = loop.time()
            deadline = max(deadline, received + latency) + len(data) / bytes_per_second
            await pending.put((received, deadline, data))
            if not data:
                return

    reader = asyncio.create_task(receive())
    try:
        while True:
            received, deadline, data = await pending.get()
            if not data:
                return
            await asyncio.sleep(max(0, deadline - loop.time()))
            if observe:
                observe(data, received, loop.time())
            await loop.sock_sendall(target, data)
    finally:
        reader.cancel()


async def main(path, rtt_ms, mbps, trace_path=None):
    rate = float(mbps) * 125000
    latency = float(rtt_ms) / 2000
    with socket.socket(fileno=0) as client, socket.socket(socket.AF_UNIX) as daemon:
        client.setblocking(False)
        if path == "--echo":
            # One bulk payload and a negligible reply: pay bandwidth once and one RTT.
            await forward(client, client, 2 * latency, rate)
            return
        daemon.connect(path)
        daemon.setblocking(False)
        trace = SaveTrace(trace_path) if trace_path else None
        tasks = [
            asyncio.create_task(forward(a, b, latency, rate, trace.observer(a is client) if trace else None))
            for a, b in [(client, daemon), (daemon, client)]
        ]
        _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()


if __name__ == "__main__":
    asyncio.run(main(*sys.argv[1:]))
