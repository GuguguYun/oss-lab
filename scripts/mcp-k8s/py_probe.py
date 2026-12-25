# Python SDK client against an HTTP MCP server (Streamable HTTP at .../mcp, SSE at .../sse).
# usage: python py_probe.py URL ROUNDS   -> one JSON line
# Each round sends tools/list, prompts/list, resources/list, 2x tools/call ping, tools/list at once.
import asyncio, json, sys
from datetime import timedelta
from mcp import ClientSession

url, rounds = sys.argv[1], int(sys.argv[2])
ok, failed, samples = {}, {}, []

def transport():
    if url.endswith("/sse"):
        from mcp.client.sse import sse_client
        return sse_client(url)
    try:
        from mcp.client.streamable_http import streamable_http_client as c
    except ImportError:
        from mcp.client.streamable_http import streamablehttp_client as c
    return c(url)

async def note(name, coro):
    try:
        await asyncio.wait_for(coro, 15)
        ok[name] = ok.get(name, 0) + 1
    except BaseException as e:
        failed[name] = failed.get(name, 0) + 1
        if len(samples) < 3:
            samples.append(f"{type(e).__name__}: {str(e)[:100]}")

async def main():
    async with transport() as streams:
        r, w = streams[0], streams[1]
        try:
            session = ClientSession(r, w, read_timeout_seconds=timedelta(seconds=15))
        except TypeError:
            session = ClientSession(r, w)
        async with session as s:
            await asyncio.wait_for(s.initialize(), 10)
            for _ in range(rounds):
                await asyncio.gather(
                    note("tools/list", s.list_tools()),
                    note("prompts/list", s.list_prompts()),
                    note("resources/list", s.list_resources()),
                    note("tools/call ping", s.call_tool("ping", {})),
                    note("tools/call ping", s.call_tool("ping", {})),
                    note("tools/list", s.list_tools()),
                )

try:
    asyncio.run(asyncio.wait_for(main(), 240))
except BaseException as e:
    samples.append(f"session: {type(e).__name__}: {str(e)[:100]}")
print(json.dumps({"ok": sum(ok.values()), "failed": sum(failed.values()), "failedBy": failed, "samples": samples[:3]}))
