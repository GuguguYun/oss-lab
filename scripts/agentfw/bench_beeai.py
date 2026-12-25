"""beeai-framework RequirementAgent against fake_openai.py.
usage: python bench_beeai.py PORT  (env: ROUNDS, TOOL_BYTES, TOOL_SLEEP_MS)"""
import asyncio
import os
import resource
import sys
import time

from beeai_framework.adapters.openai import OpenAIChatModel
from beeai_framework.agents.requirement import RequirementAgent
from beeai_framework.memory import UnconstrainedMemory
from beeai_framework.tools import tool

PORT = os.environ["PORT"]
ROUNDS = int(os.environ.get("ROUNDS", "50"))
TOOL_BYTES = int(os.environ.get("TOOL_BYTES", "2000"))
SLEEP = float(os.environ.get("TOOL_SLEEP_MS", "0")) / 1000


@tool
async def lookup(index: int) -> str:
    """Look up a record by its index.

    Args:
        index: The record index.
    """
    if SLEEP:
        await asyncio.sleep(SLEEP)
    return f"record {index}: " + "x" * TOOL_BYTES


async def main():
    llm = OpenAIChatModel("gpt-4o-mini", api_key="sk-fake", base_url=f"http://127.0.0.1:{PORT}/v1")
    agent = RequirementAgent(llm=llm, tools=[lookup], memory=UnconstrainedMemory(),
                             instructions="You are a benchmark agent.")
    t0 = time.perf_counter()
    out = await agent.run("Look up records until told to stop.", max_iterations=ROUNDS + 5,
                          total_max_retries=0, max_retries_per_step=0)
    dt = time.perf_counter() - t0
    print(f"beeai done in {dt:.3f}s, maxrss {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1024:.0f} MB, reply: {out.last_message.text[:80]!r}")


asyncio.run(main())
