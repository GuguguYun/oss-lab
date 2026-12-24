# Python SDK stdio client: connect, tools/list, tools/call test_simple_text; counts the SDK's own warning/error log records.
# usage: python py_client.py CMD ARGS...
import asyncio, logging, os, sys
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

records = []
class Collect(logging.Handler):
    def emit(self, r):
        if r.levelno >= logging.WARNING:
            records.append(r.getMessage()[:120])
logging.getLogger().addHandler(Collect())
logging.getLogger().setLevel(logging.WARNING)

async def main():
    params = StdioServerParameters(command=sys.argv[1], args=sys.argv[2:])
    with open(os.devnull, "w") as devnull:
        async with stdio_client(params, errlog=devnull) as (r, w):
            async with ClientSession(r, w) as s:
                await s.initialize()
                tools = await s.list_tools()
                res = await s.call_tool("test_simple_text", {})
                text = res.content[0].text[:30] if res.content else ""
                return f'connected, {len(tools.tools)} tools, test_simple_text -> "{text}"'

try:
    out = asyncio.run(asyncio.wait_for(main(), 60))
except BaseException as e:
    out = f"FAILED: {type(e).__name__}: {str(e)[:160]}"
print(f"{out}; client log warnings/errors {len(records)}" + (f": {records[0]}" if records else ""))
