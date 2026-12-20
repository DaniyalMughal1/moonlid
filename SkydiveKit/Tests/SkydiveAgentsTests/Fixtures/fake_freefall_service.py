"""A stand-in for Freefall's service, for testing Skydive Remote's approval
relay. It speaks the service side of Freefall's session protocol just far
enough to ask for confirmations the way freefall/server/dispatch.py does,
and records what reaches it. Like the real service, it refuses a request
that carries an Origin header.

Usage: python -I fake_freefall_service.py RECORD_FILE
Prints the port it listens on (127.0.0.1) as its first line.
"""
import asyncio
import json
import sys

from websockets.asyncio.server import serve
from websockets.http11 import Response
from websockets.datastructures import Headers

RECORD = open(sys.argv[1], "a", buffering=1)


def rec(**item):
    RECORD.write(json.dumps(item) + "\n")


def refuse_origin(connection, request):
    if request.headers.get("Origin") or request.path != "/v1/session":
        rec(event="refused", path=request.path)
        return Response(403, "Forbidden", Headers(), b"")
    return None


async def handler(ws):
    async def send(kind, **data):
        await ws.send(json.dumps({"type": kind, "data": data}))

    async def wait_reply(confirm_id, timeout):
        loop = asyncio.get_running_loop()
        end = loop.time() + timeout
        while (left := end - loop.time()) > 0:
            try:
                msg = await asyncio.wait_for(ws.recv(), left)
            except TimeoutError:
                break
            if isinstance(msg, bytes):
                rec(event="binary", size=len(msg))
                continue
            event = json.loads(msg)
            if event["type"] == "confirm.reply":
                rec(event="reply", confirm_id=event["data"]["confirm_id"], approved=event["data"]["approved"])
                if event["data"]["confirm_id"] == confirm_id:
                    return event["data"]["approved"]
            else:
                rec(event="text", type=event["type"])
        rec(event="no-reply", confirm_id=confirm_id)
        return None

    first = json.loads(await ws.recv())
    rec(event="text", type=first["type"])
    await send("session.created", session_id="fake")
    await send("computer.label.updated", label="Working")
    await send("confirm.request", confirm_id="c1", cmd_id="k1",
               summary="press cmd+delete (deletes: cmd+delete)", countdown_s=60)
    await wait_reply("c1", 20)
    await send("confirm.request", confirm_id="c2", cmd_id="k2", summary="the second action", countdown_s=1.5)
    await wait_reply("c2", 3)
    await send("confirm.request", confirm_id="c3", cmd_id="k3", summary="the third action", countdown_s=60)
    await wait_reply("c3", 20)
    await send("confirm.request", confirm_id="c4", cmd_id="k4", summary="the fourth action", countdown_s=60)
    await wait_reply("c4", 20)
    rec(event="done")
    await ws.wait_closed()


async def main():
    async with serve(handler, "127.0.0.1", 0, process_request=refuse_origin, max_size=8 << 20) as server:
        port = next(iter(server.sockets)).getsockname()[1]
        print(port, flush=True)
        await server.serve_forever()


asyncio.run(main())
