"""Burr chat-with-tools application against fake_openai.py (the pattern of
Burr's own chatbot examples: chat_history in state, state.append per message).
usage: python bench_burr.py   (env: PORT, ROUNDS, TOOL_BYTES, BURR_MODE=plain|tracker|persister)
Also times State.append alone on a growing history (no model calls)."""
import json
import os
import resource
import time

import openai
from burr.core import ApplicationBuilder, State, action, default, when

PORT = os.environ["PORT"]
ROUNDS = int(os.environ.get("ROUNDS", "50"))
TOOL_BYTES = int(os.environ.get("TOOL_BYTES", "2000"))
MODE = os.environ.get("BURR_MODE", "plain")
client = openai.OpenAI(base_url=f"http://127.0.0.1:{PORT}/v1", api_key="sk-fake", max_retries=0)
TOOLS = [{"type": "function", "function": {"name": "lookup", "description": "Look up a record.",
          "parameters": {"type": "object", "properties": {"index": {"type": "integer"}}, "required": ["index"]}}}]


@action(reads=["chat_history"], writes=["chat_history", "pending"])
def ai(state: State) -> State:
    r = client.chat.completions.create(model="gpt-4o-mini", messages=state["chat_history"], tools=TOOLS)
    msg = r.choices[0].message.model_dump(exclude_none=True)
    return state.append(chat_history=msg).update(pending=[c["id"] for c in msg.get("tool_calls") or []])


@action(reads=["chat_history", "pending"], writes=["chat_history", "pending"])
def tool(state: State) -> State:
    for call_id in state["pending"]:
        state = state.append(chat_history={"role": "tool", "tool_call_id": call_id,
                                           "content": "record: " + "x" * TOOL_BYTES})
    return state.update(pending=[])


@action(reads=["chat_history"], writes=[])
def done(state: State) -> State:
    return state


b = (ApplicationBuilder()
     .with_actions(ai=ai, tool=tool, done=done)
     .with_transitions(("ai", "tool", ~when(pending=[])), ("ai", "done", default), ("tool", "ai", default))
     .with_state(chat_history=[{"role": "system", "content": "You are a benchmark agent."},
                               {"role": "user", "content": "Look up records until told to stop."}], pending=[])
     .with_entrypoint("ai"))
if MODE == "tracker":
    b = b.with_tracker("local", project="bench", params={"storage_dir": "/tmp/burr-track"})
elif MODE == "persister":
    from burr.core.persistence import SQLLitePersister
    p = SQLLitePersister(db_path="/tmp/burr-bench.db", table_name="burr_state")
    p.initialize()
    b = b.with_state_persister(p)
app = b.build()
t0 = time.perf_counter()
act, res, st = app.run(halt_after=["done"])
dt = time.perf_counter() - t0
print(f"burr[{MODE}] done in {dt:.3f}s, {len(st['chat_history'])} messages, maxrss {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1024:.0f} MB")

# State.append alone: the cost of appending message k to a history of k messages
hist = State({"chat_history": [dict(m) for m in st["chat_history"]]})
for n in (50, 100, 200):
    s = State({"chat_history": [json.loads(json.dumps(m)) for m in (st["chat_history"] * 3)[:n]]})
    t = time.perf_counter()
    for _ in range(20):
        s.append(chat_history={"role": "user", "content": "hi"})
    print(f"State.append on a {n}-message history: {(time.perf_counter() - t) / 20 * 1000:.2f} ms per call")
