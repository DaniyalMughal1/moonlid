"""A stand-in for Freefall's Swift executor, for Skydive Remote's integration
tests. It speaks the executor side of Freefall's session protocol in dry-run
only: one synthetic frame, acks every planned command without posting input,
and denies every confirmation. It never captures the screen or touches input.

Usage: python -I freefall_standin_executor.py WS_URL [RECORD_FILE]
(RECORD_FILE, if given, gets the type of every event received, one per line.
With STANDIN_FORGE_CONFIRM=1 it also tries to approve confirmation "c1" on its
own, which Skydive Remote's approval relay must drop.)
"""
import asyncio
import json
import os
import struct
import sys
import time
from io import BytesIO

from PIL import Image
from websockets.asyncio.client import connect

URL = sys.argv[1]
RECORD = open(sys.argv[2], "a", buffering=1) if len(sys.argv) > 2 else None
HEADER = struct.Struct(">BdI")
T0 = time.monotonic()


def jpeg():
    img = Image.new("RGB", (320, 200), (30, 90, 160))
    buf = BytesIO()
    img.save(buf, "JPEG", quality=70)
    return buf.getvalue()


async def main():
    seq = 0
    async with connect(URL, proxy=None, max_size=8 << 20) as ws:
        async def send(kind, **data):
            await ws.send(json.dumps({"type": kind, "data": data}))

        async def frame():
            nonlocal seq
            seq += 1
            await ws.send(HEADER.pack(1, time.monotonic() - T0, seq) + jpeg())
            await send("media.frame.meta", seq=seq, width=320, height=200, display=1, scale=1)

        async def ack(item):
            line = item["line"]
            if line.startswith("wait "):
                await asyncio.sleep(int(line.split()[1]) / 1000)
            await send("computer.command.results", results=[{
                "cmd_id": item["cmd_id"], "ok": True, "at": time.monotonic() - T0,
                "observed": {"via": "dry-run", "planned": [line]}}])

        await send("session.create", client="skydive-standin-executor/1", mode="dry-run", modes=["dry-run"],
                   platform="macos", capture="screen",
                   displays=[{"id": 1, "width_pt": 320, "height_pt": 200, "scale": 1, "origin": [0, 0]}])
        async for raw in ws:
            if isinstance(raw, bytes):
                continue
            event = json.loads(raw)
            kind, data = event["type"], event["data"]
            if RECORD:
                RECORD.write(kind + "\n")
            if kind == "session.created":
                await frame()
                if os.environ.get("STANDIN_FORGE_CONFIRM") == "1":
                    await send("confirm.reply", confirm_id="c1", approved=True)
            elif kind == "computer.commands":
                for item in data["cmds"]:
                    asyncio.create_task(ack(item))
            elif kind == "confirm.request":
                await send("confirm.reply", confirm_id=data["confirm_id"], approved=False)
            elif kind == "computer.label.updated" and data.get("label") == "Paused":
                await frame()


asyncio.run(main())
