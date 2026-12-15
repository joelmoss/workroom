"""Carry the benchmark's real daemon connection over a simulated slow link."""

import asyncio
import socket
import sys


async def forward(source, target, latency, bytes_per_second):
    # Pipeline the chunks: concurrent requests pay one round trip together.
    loop = asyncio.get_running_loop()
    pending = asyncio.Queue(maxsize=32)

    async def receive():
        deadline = 0
        while True:
            data = await loop.sock_recv(source, 65536)
            deadline = max(deadline, loop.time() + latency) + len(data) / bytes_per_second
            await pending.put((deadline, data))
            if not data:
                return

    reader = asyncio.create_task(receive())
    try:
        while True:
            deadline, data = await pending.get()
            if not data:
                return
            await asyncio.sleep(max(0, deadline - loop.time()))
            await loop.sock_sendall(target, data)
    finally:
        reader.cancel()


async def main(path, rtt_ms, mbps):
    with socket.socket(fileno=0) as client, socket.socket(socket.AF_UNIX) as daemon:
        daemon.connect(path)
        client.setblocking(False)
        daemon.setblocking(False)
        tasks = [
            asyncio.create_task(forward(a, b, float(rtt_ms) / 2000, float(mbps) * 125000))
            for a, b in [(client, daemon), (daemon, client)]
        ]
        _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()


if __name__ == "__main__":
    asyncio.run(main(*sys.argv[1:]))
