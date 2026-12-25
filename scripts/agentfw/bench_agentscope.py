"""agentscope ReAct agent against fake_openai.py.
usage: python bench_agentscope.py PORT  (env: ROUNDS, TOOL_BYTES, TOOL_SLEEP_MS, STREAM)"""
import asyncio
import os
import sys
import time

from agentscope.agent import Agent, ReActConfig
from agentscope.credential import OpenAICredential
from agentscope.message import UserMsg
from agentscope.model import OpenAIChatModel
from agentscope.permission import PermissionMode
from agentscope.tool import FunctionTool, Toolkit

PORT = os.environ["PORT"]
ROUNDS = int(os.environ.get("ROUNDS", "50"))
TOOL_BYTES = int(os.environ.get("TOOL_BYTES", "2000"))
SLEEP = float(os.environ.get("TOOL_SLEEP_MS", "0")) / 1000


async def lookup(index: int) -> str:
    """Look up a record by its index.

    Args:
        index (int): The record index.
    """
    if SLEEP:
        await asyncio.sleep(SLEEP)
    return f"record {index}: " + "x" * TOOL_BYTES


def toolkit():
    if os.environ.get("AS_TOOLS") == "builtin":
        # the coding-agent set from agentscope's README
        from agentscope.tool import Bash, Edit, Glob, Grep, Read, Write
        return Toolkit(tools=[Bash(), Grep(), Glob(), Read(), Write(), Edit()])
    return Toolkit(tools=[FunctionTool(lookup, is_read_only=True)])


async def main():
    model = OpenAIChatModel(
        credential=OpenAICredential(api_key="sk-fake", base_url=f"http://127.0.0.1:{PORT}/v1"),
        model="gpt-4o-mini",
        stream=os.environ.get("STREAM", "1") == "1",
        max_retries=0,
    )
    agent = Agent(
        name="bench",
        system_prompt="You are a benchmark agent.",
        model=model,
        toolkit=toolkit(),
        react_config=ReActConfig(max_iters=ROUNDS + 5),
    )
    agent.state.permission_context.mode = PermissionMode.BYPASS
    t0 = time.perf_counter()
    out = await agent.reply(UserMsg(name="user", content="Look up records until told to stop."))
    dt = time.perf_counter() - t0
    import resource
    print(f"agentscope done in {dt:.3f}s, maxrss {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1024:.0f} MB, reply: {str(out.get_text_content() if hasattr(out, 'get_text_content') else out)[:80]!r}")


asyncio.run(main())
