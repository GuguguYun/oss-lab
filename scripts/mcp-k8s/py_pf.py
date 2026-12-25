# Python SDK stdio client: start a port_forward, check it answers, then leave the stdio_client
# context (the SDK's own shutdown). usage: python py_pf.py PORT CMD ARGS...
import asyncio, os, sys, time, urllib.request
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

port = int(sys.argv[1])
async def main():
    params = StdioServerParameters(command=sys.argv[2], args=sys.argv[3:], env=dict(os.environ))
    with open(os.devnull, "w") as devnull:
        async with stdio_client(params, errlog=devnull) as (r, w):
            async with ClientSession(r, w) as s:
                await s.initialize()
                res = await s.call_tool("port_forward", {"resourceType": "pod", "resourceName": "web", "localPort": port, "targetPort": 80, "namespace": "default"})
                text = res.content[0].text if res.content else ""
                try:
                    reach = "yes" if urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=5).status == 200 else "no"
                except Exception:
                    reach = "no"
                is_error = getattr(res, "is_error", None)
                if is_error is None:
                    is_error = getattr(res, "isError", False)
                out = f"port_forward {'ERROR: ' + text[:90] if is_error else 'ok'}; reachable during session: {reach}"
            t0 = time.time()
        return out, t0
try:
    out, t0 = asyncio.run(asyncio.wait_for(main(), 90))
    out += f"; close took {int((time.time() - t0) * 1000)} ms"
except BaseException as e:
    while isinstance(e, BaseExceptionGroup) and e.exceptions:
        e = e.exceptions[0]
    out = f"FAILED: {type(e).__name__}: {str(e)[:140]}"
print(out)
