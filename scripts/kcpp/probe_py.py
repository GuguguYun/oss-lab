#!/usr/bin/env python3
"""Conformance probe for a running KoboldCpp server, driven by real client SDKs.

Usage: probe_py.py <base_url> <out.jsonl>

Every check talks to the server through the official `openai` and `anthropic` Python SDKs
(or plain httpx where no SDK exists, e.g. Ollama), the way agent hosts do, and records
ok / not ok plus a short detail line. Nothing here calls a paid API: base_url is local.
"""
import json
import sys
import threading
import time
import traceback

import httpx
import openai
import anthropic
from openai import OpenAI

BASE = sys.argv[1].rstrip("/")
OUT = sys.argv[2]
MODEL = "local"
results = []

oc = OpenAI(base_url=BASE + "/v1", api_key="none", max_retries=0, timeout=300)
ac = anthropic.Anthropic(base_url=BASE, api_key="none", max_retries=0, timeout=300)


def rec(name, ok, detail=""):
    results.append({"check": name, "ok": bool(ok), "detail": str(detail)[:600]})
    print(("PASS " if ok else "FAIL ") + name + ("  " + str(detail)[:300] if detail else ""), flush=True)


def run(name, fn):
    t0 = time.time()
    try:
        r = fn()
        if isinstance(r, tuple):
            rec(name, r[0], r[1])
        else:
            rec(name, r is None or r is True)
    except Exception as e:  # noqa: BLE001
        rec(name, False, f"EXC {type(e).__name__}: {e} | {traceback.format_exc().splitlines()[-3:]}")
    results[-1]["secs"] = round(time.time() - t0, 2)


def msgs(text, system=None):
    m = []
    if system:
        m.append({"role": "system", "content": system})
    m.append({"role": "user", "content": text})
    return m


COUNT = "Count from 1 to 30, separated by commas. Output only the numbers."
HELLO = "Write one short sentence about the sea."

WEATHER = {
    "type": "function",
    "function": {
        "name": "get_weather",
        "description": "Get the current weather for a city",
        "parameters": {
            "type": "object",
            "properties": {"city": {"type": "string", "description": "City name"}},
            "required": ["city"],
        },
    },
}
TIME = {
    "type": "function",
    "function": {
        "name": "get_time",
        "description": "Get the current local time for a timezone",
        "parameters": {
            "type": "object",
            "properties": {"timezone": {"type": "string"}},
            "required": ["timezone"],
        },
    },
}


# ---------------------------------------------------------------- OpenAI chat completions
def usage_ok(u):
    if u is None:
        return False, "usage missing"
    if not (u.prompt_tokens and u.completion_tokens is not None and u.total_tokens):
        return False, f"usage fields {u}"
    if u.total_tokens != u.prompt_tokens + u.completion_tokens:
        return False, f"total {u.total_tokens} != {u.prompt_tokens}+{u.completion_tokens}"
    return True, f"usage {u.prompt_tokens}/{u.completion_tokens}/{u.total_tokens}"


NONSTREAM = {}


def chat_basic():
    r = oc.chat.completions.create(model=MODEL, messages=msgs(HELLO), max_tokens=40, temperature=0, seed=1)
    NONSTREAM["hello"] = r
    c = r.choices[0]
    if r.object != "chat.completion":
        return False, f"object={r.object}"
    if c.message.role != "assistant" or not isinstance(c.message.content, str) or not c.message.content:
        return False, f"message {c.message}"
    if c.finish_reason not in ("stop", "length"):
        return False, f"finish_reason {c.finish_reason}"
    ok, d = usage_ok(r.usage)
    return ok, f"{d} finish={c.finish_reason} text={c.message.content!r}"


def chat_length():
    r = oc.chat.completions.create(model=MODEL, messages=msgs(COUNT), max_tokens=5, temperature=0, seed=1)
    c = r.choices[0]
    ok = c.finish_reason == "length" and r.usage and r.usage.completion_tokens <= 5
    return ok, f"finish={c.finish_reason} usage={r.usage} text={c.message.content!r}"


def chat_stop():
    r = oc.chat.completions.create(model=MODEL, messages=msgs(COUNT), max_tokens=80, temperature=0, seed=1, stop=["7"])
    c = r.choices[0]
    t = c.message.content or ""
    ok = "7" not in t and c.finish_reason == "stop" and "6" in t
    return ok, f"finish={c.finish_reason} text={t!r}"


def collect_stream(**kw):
    chunks = list(oc.chat.completions.create(stream=True, **kw))
    return chunks


def stream_checks(chunks, want_usage):
    problems = []
    ids = {ch.id for ch in chunks}
    if len(ids) != 1:
        problems.append(f"{len(ids)} distinct ids {sorted(ids)[:4]}")
    objs = {ch.object for ch in chunks}
    if objs != {"chat.completion.chunk"}:
        problems.append(f"objects {objs}")
    with_choices = [ch for ch in chunks if ch.choices]
    if not with_choices or with_choices[0].choices[0].delta.role != "assistant":
        problems.append("first delta has no role=assistant")
    fin = [(i, ch.choices[0].finish_reason) for i, ch in enumerate(chunks) if ch.choices and ch.choices[0].finish_reason]
    if len(fin) != 1:
        problems.append(f"finish_reason chunks {fin}")
    last_choice_idx = max(i for i, ch in enumerate(chunks) if ch.choices) if with_choices else -1
    if fin and fin[-1][0] != last_choice_idx:
        problems.append(f"finish chunk {fin[-1][0]} is not the last choice chunk {last_choice_idx}")
    usage_chunks = [ch for ch in chunks if ch.usage is not None]
    if want_usage:
        if not usage_chunks:
            problems.append("no usage chunk although include_usage")
        else:
            u = usage_chunks[-1]
            if u.choices:
                problems.append("usage chunk has non-empty choices")
            if chunks[-1] is not u:
                problems.append("usage chunk is not last")
    text = "".join((ch.choices[0].delta.content or "") for ch in chunks if ch.choices)
    return problems, text, (fin[-1][1] if fin else None), (usage_chunks[-1].usage if usage_chunks else None)


def chat_stream():
    chunks = collect_stream(model=MODEL, messages=msgs(HELLO), max_tokens=40, temperature=0, seed=1,
                            stream_options={"include_usage": True})
    problems, text, fin, u = stream_checks(chunks, True)
    ref = NONSTREAM.get("hello")
    if ref is not None:
        if text != (ref.choices[0].message.content or ""):
            problems.append(f"stream text {text!r} != non-stream {ref.choices[0].message.content!r}")
        if u is not None and ref.usage is not None and (u.prompt_tokens, u.completion_tokens) != (ref.usage.prompt_tokens, ref.usage.completion_tokens):
            problems.append(f"stream usage {u} != non-stream {ref.usage}")
    if u is not None:
        ok, d = usage_ok(u)
        if not ok:
            problems.append(d)
    return (not problems), f"{len(chunks)} chunks fin={fin} usage={u} problems={problems}"


def chat_stream_length():
    chunks = collect_stream(model=MODEL, messages=msgs(COUNT), max_tokens=5, temperature=0, seed=1,
                            stream_options={"include_usage": True})
    problems, text, fin, u = stream_checks(chunks, True)
    if fin != "length":
        problems.append(f"finish={fin}")
    return (not problems), f"text={text!r} usage={u} problems={problems}"


def chat_stream_stop():
    chunks = collect_stream(model=MODEL, messages=msgs(COUNT), max_tokens=80, temperature=0, seed=1, stop=["7"])
    problems, text, fin, u = stream_checks(chunks, False)
    if "7" in text:
        problems.append("stop string leaked")
    if fin != "stop":
        problems.append(f"finish={fin}")
    return (not problems), f"text={text!r} problems={problems}"


def chat_logprobs():
    r = oc.chat.completions.create(model=MODEL, messages=msgs(HELLO), max_tokens=8, temperature=0, logprobs=True, top_logprobs=2)
    lp = r.choices[0].logprobs
    if lp is None or not lp.content:
        return False, f"logprobs {lp}"
    first = lp.content[0]
    ok = isinstance(first.token, str) and isinstance(first.logprob, float) and len(first.top_logprobs) == 2
    return ok, f"n={len(lp.content)} first={first}"


def chat_json_schema():
    schema = {"type": "object", "properties": {"city": {"type": "string"}, "population": {"type": "integer"}},
              "required": ["city", "population"], "additionalProperties": False}
    r = oc.chat.completions.create(model=MODEL, messages=msgs("Give the largest city of Japan and its population as JSON."),
                                   max_tokens=80, temperature=0,
                                   response_format={"type": "json_schema", "json_schema": {"name": "city", "schema": schema, "strict": True}})
    t = r.choices[0].message.content
    d = json.loads(t)
    ok = isinstance(d.get("city"), str) and isinstance(d.get("population"), int)
    return ok, f"text={t!r}"


def chat_json_object():
    r = oc.chat.completions.create(model=MODEL, messages=msgs("Reply with a JSON object with keys a and b."),
                                   max_tokens=60, temperature=0, response_format={"type": "json_object"})
    t = r.choices[0].message.content
    json.loads(t)
    return True, f"text={t!r}"


def tool_call_ok(tc, name, key):
    if not tc.id or tc.type != "function" or tc.function.name != name:
        return False, f"tool_call {tc}"
    args = json.loads(tc.function.arguments)
    if not isinstance(args, dict) or key not in args:
        return False, f"arguments {tc.function.arguments!r}"
    return True, f"{name}({tc.function.arguments}) id={tc.id}"


def tools_required():
    r = oc.chat.completions.create(model=MODEL, messages=msgs("What is the weather in Paris?"), tools=[WEATHER],
                                   tool_choice="required", max_tokens=120, temperature=0)
    c = r.choices[0]
    if not c.message.tool_calls:
        return False, f"no tool_calls; content={c.message.content!r} finish={c.finish_reason}"
    ok, d = tool_call_ok(c.message.tool_calls[0], "get_weather", "city")
    if c.finish_reason != "tool_calls":
        return False, f"finish={c.finish_reason} {d}"
    return ok, f"{d} n={len(c.message.tool_calls)} content={c.message.content!r}"


def tools_named():
    r = oc.chat.completions.create(model=MODEL, messages=msgs("What time is it in Tokyo?"), tools=[WEATHER, TIME],
                                   tool_choice={"type": "function", "function": {"name": "get_time"}}, max_tokens=120, temperature=0)
    c = r.choices[0]
    if not c.message.tool_calls:
        return False, f"no tool_calls; content={c.message.content!r}"
    return tool_call_ok(c.message.tool_calls[0], "get_time", "timezone")


def tools_none():
    r = oc.chat.completions.create(model=MODEL, messages=msgs("Say hi."), tools=[WEATHER], tool_choice="none",
                                   max_tokens=30, temperature=0)
    c = r.choices[0]
    ok = not c.message.tool_calls and bool(c.message.content) and c.finish_reason in ("stop", "length")
    return ok, f"content={c.message.content!r} tool_calls={c.message.tool_calls} finish={c.finish_reason}"


def tools_stream():
    chunks = collect_stream(model=MODEL, messages=msgs("What is the weather in Paris?"), tools=[WEATHER],
                            tool_choice="required", max_tokens=120, temperature=0,
                            stream_options={"include_usage": True})
    problems, text, fin, u = stream_checks(chunks, True)
    calls = {}
    for ch in chunks:
        if not ch.choices or not ch.choices[0].delta.tool_calls:
            continue
        for tc in ch.choices[0].delta.tool_calls:
            if tc.index is None:
                problems.append("tool_call delta without index")
                continue
            e = calls.setdefault(tc.index, {"id": None, "name": "", "args": ""})
            if tc.id:
                e["id"] = tc.id
            if tc.function and tc.function.name:
                e["name"] += tc.function.name
            if tc.function and tc.function.arguments:
                e["args"] += tc.function.arguments
    if not calls:
        problems.append(f"no tool_call deltas; text={text!r}")
    for i, e in calls.items():
        if e["name"] != "get_weather" or not e["id"]:
            problems.append(f"call {i}: {e}")
        try:
            json.loads(e["args"])
        except Exception:  # noqa: BLE001
            problems.append(f"call {i} args not JSON {e['args']!r}")
    if fin != "tool_calls":
        problems.append(f"finish={fin}")
    return (not problems), f"{len(chunks)} chunks calls={calls} usage={u} problems={problems}"


def tools_stream_helper():
    # The SDK's own stream helper accumulates deltas and validates them.
    helper = getattr(oc.chat.completions, "stream", None) or oc.beta.chat.completions.stream
    with helper(model=MODEL, messages=msgs("What is the weather in Paris?"), tools=[WEATHER], tool_choice="required",
                max_tokens=120, temperature=0) as s:
        final = s.get_final_completion()
    c = final.choices[0]
    if not c.message.tool_calls:
        return False, f"no tool_calls content={c.message.content!r}"
    return tool_call_ok(c.message.tool_calls[0], "get_weather", "city")


def tools_roundtrip():
    m = msgs("What is the weather in Paris?")
    m.append({"role": "assistant", "content": None, "tool_calls": [
        {"id": "call_abc", "type": "function", "function": {"name": "get_weather", "arguments": json.dumps({"city": "Paris"})}}]})
    m.append({"role": "tool", "tool_call_id": "call_abc", "content": json.dumps({"temp_c": 21, "sky": "sunny"})})
    r = oc.chat.completions.create(model=MODEL, messages=m, tools=[WEATHER], max_tokens=60, temperature=0)
    c = r.choices[0]
    ok = bool(c.message.content) and not c.message.tool_calls
    return ok, f"content={c.message.content!r} tool_calls={c.message.tool_calls} finish={c.finish_reason}"


def chat_errors():
    out = []
    try:
        oc.chat.completions.create(model=MODEL, messages="not a list", max_tokens=5)
        out.append("string messages: 200")
    except openai.APIStatusError as e:
        out.append(f"string messages: {e.status_code}")
    r = httpx.post(BASE + "/v1/chat/completions", content=b"{not json", headers={"content-type": "application/json"}, timeout=60)
    out.append(f"bad json: {r.status_code} {r.text[:80]!r}")
    ok = all((": 4" in o) for o in out)
    return ok, "; ".join(out)


def models_list():
    ms = oc.models.list()
    data = list(ms)
    ok = bool(data) and all(m.id and m.object == "model" for m in data)
    return ok, f"{[(m.id, m.object) for m in data]}"


def completions_basic():
    r = oc.completions.create(model=MODEL, prompt="The capital of France is", max_tokens=6, temperature=0)
    c = r.choices[0]
    ok = r.object == "text_completion" and isinstance(c.text, str) and c.finish_reason in ("stop", "length")
    u_ok, d = usage_ok(r.usage)
    return ok and u_ok, f"text={c.text!r} finish={c.finish_reason} {d}"


def completions_stream():
    chunks = list(oc.completions.create(model=MODEL, prompt="1, 2, 3, 4,", max_tokens=6, temperature=0, stream=True,
                                        stream_options={"include_usage": True}))
    problems = []
    ids = {ch.id for ch in chunks}
    if len(ids) != 1:
        problems.append(f"{len(ids)} ids")
    fin = [ch.choices[0].finish_reason for ch in chunks if ch.choices and ch.choices[0].finish_reason]
    if fin != ["length"]:
        problems.append(f"finish {fin}")
    if not any(ch.usage for ch in chunks):
        problems.append("no usage chunk although include_usage")
    text = "".join(ch.choices[0].text for ch in chunks if ch.choices)
    return (not problems), f"text={text!r} {len(chunks)} chunks problems={problems}"


def stream_back_to_back():
    """Alternate a long and a short streamed reply back to back (and KoboldAI streams) and compare every
    stream with its non-streaming reference: a reader that starts before the new generation reset the
    shared buffer would show the previous reply's text, an empty text or a wrong finish."""
    jobs = [("Write three sentences about the moon.", 64), ("Say OK.", 8), (COUNT, 24), ("Reply with the single word yes.", 8)]
    ref = {}
    for p, mt in jobs:
        r = oc.chat.completions.create(model=MODEL, messages=msgs(p), max_tokens=mt, temperature=0, seed=9)
        ref[p] = (r.choices[0].message.content or "", r.choices[0].finish_reason)
    bad, n = [], 0
    for rnd in range(8):
        for p, mt in jobs:
            chunks = collect_stream(model=MODEL, messages=msgs(p), max_tokens=mt, temperature=0, seed=9)
            problems, text, fin, _ = stream_checks(chunks, False)
            n += 1
            if problems or (text, fin) != ref[p]:
                bad.append((rnd, p[:20], text[:60], fin, ref[p][0][:60], ref[p][1], problems[:2]))
    kbad, kn = [], 0
    kref = httpx.post(BASE + "/api/v1/generate", json={"prompt": "1, 2, 3,", "max_length": 12, "temperature": 0}, timeout=120).json()["results"][0]["text"]
    for _ in range(8):
        httpx.post(BASE + "/api/v1/generate", json={"prompt": "Once upon a time", "max_length": 48, "temperature": 0}, timeout=120)
        toks = []
        with httpx.stream("POST", BASE + "/api/extra/generate/stream", json={"prompt": "1, 2, 3,", "max_length": 12, "temperature": 0}, timeout=120) as r:
            for line in r.iter_lines():
                if line.startswith("data:"):
                    toks.append(json.loads(line[5:]).get("token", ""))
        kn += 1
        if "".join(toks) != kref:
            kbad.append(("".join(toks)[:60], kref[:60]))
    return (not bad and not kbad), f"chat {len(bad)}/{n} streams differ from the non-streaming reply; kobold {len(kbad)}/{kn}; sample={bad[:3]} {kbad[:2]}"


# ---------------------------------------------------------------- disconnect / concurrency
def baseline_latency():
    t0 = time.time()
    oc.chat.completions.create(model=MODEL, messages=msgs("Say OK."), max_tokens=4, temperature=0)
    return time.time() - t0


def abort_stream():
    base = baseline_latency()
    s = oc.chat.completions.create(model=MODEL, messages=msgs("Write a very long story about a dragon. At least 2000 words."),
                                   max_tokens=600, temperature=0.7, stream=True)
    n = 0
    for ch in s:
        n += 1
        if n >= 5:
            break
    s.close()  # what a host does when the user presses stop
    t_abort = time.time()
    t0 = time.time()
    oc.chat.completions.create(model=MODEL, messages=msgs("Say OK."), max_tokens=4, temperature=0)
    after = time.time() - t0
    ok = after < max(5.0, base * 5)
    return ok, f"baseline {base:.2f}s, next request after closing the stream {after:.2f}s"


def abort_nonstream():
    base = baseline_latency()

    def long_req():
        try:
            oc.with_options(timeout=2.0).chat.completions.create(
                model=MODEL, messages=msgs("Write a very long story about a dragon. At least 2000 words."), max_tokens=600, temperature=0.7)
        except Exception:  # noqa: BLE001
            pass

    th = threading.Thread(target=long_req)
    th.start()
    th.join()
    t0 = time.time()
    oc.chat.completions.create(model=MODEL, messages=msgs("Say OK."), max_tokens=4, temperature=0)
    after = time.time() - t0
    ok = after < max(5.0, base * 5)
    return ok, f"baseline {base:.2f}s, next request after a client-side timeout (2 s) {after:.2f}s"


def concurrent_chat():
    prompts = ["Name a fruit.", "Name a color.", "Name an animal."]
    ref = {}
    for p in prompts:
        ref[p] = oc.chat.completions.create(model=MODEL, messages=msgs(p), max_tokens=24, temperature=0, seed=3).choices[0].message.content
    got, errs = {}, []

    def one(p):
        try:
            got[p] = oc.chat.completions.create(model=MODEL, messages=msgs(p), max_tokens=24, temperature=0, seed=3).choices[0].message.content
        except Exception as e:  # noqa: BLE001
            errs.append(f"{p}: {type(e).__name__} {e}")

    ths = [threading.Thread(target=one, args=(p,)) for p in prompts]
    [t.start() for t in ths]
    [t.join() for t in ths]
    diff = [p for p in prompts if p in got and got[p] != ref[p]]
    ok = not errs and not diff
    return ok, f"errors={errs} differ_from_sequential={[(p, ref[p], got.get(p)) for p in diff]}"


def concurrent_stream():
    prompts = ["Name a fruit.", "Name a color."]
    res, errs = {}, []

    def one(p):
        try:
            chunks = collect_stream(model=MODEL, messages=msgs(p), max_tokens=24, temperature=0, seed=3)
            problems, text, fin, u = stream_checks(chunks, False)
            res[p] = (problems, text, fin)
        except Exception as e:  # noqa: BLE001
            errs.append(f"{p}: {type(e).__name__} {e}")

    ths = [threading.Thread(target=one, args=(p,)) for p in prompts]
    [t.start() for t in ths]
    [t.join() for t in ths]
    bad = {p: v for p, v in res.items() if v[0]}
    return (not errs and not bad), f"errors={errs} results={res}"


PAR_JOBS = [  # (prompt, max_tokens): half end by length, half end by EOS
    (COUNT, 6),
    ("Say OK.", 64),
    ("Count from 100 to 200 separated by spaces.", 9),
    ("Reply with the single word yes.", 64),
]
PAR_ROUNDS = 12


def _par_run(fn):
    """Run PAR_JOBS concurrently PAR_ROUNDS times with small random start offsets; fn(job) -> observed."""
    import random
    rnd = random.Random(7)
    obs, errs = [], []
    for rnd_i in range(PAR_ROUNDS):
        res = [None] * len(PAR_JOBS)

        def one(i, delay):
            time.sleep(delay)
            try:
                res[i] = fn(PAR_JOBS[i])
            except Exception as e:  # noqa: BLE001
                errs.append(f"{type(e).__name__}: {e}")

        ths = [threading.Thread(target=one, args=(i, rnd.random() * 0.4)) for i in range(len(PAR_JOBS))]
        [t.start() for t in ths]
        [t.join() for t in ths]
        obs.append(res)
    return obs, errs


def _expected(fn):
    return [fn(j) for j in PAR_JOBS]  # sequential reference


def _stream_finish(job):
    p, mt = job
    chunks = collect_stream(model=MODEL, messages=msgs(p), max_tokens=mt, temperature=0, seed=5,
                            stream_options={"include_usage": True})
    fins = [ch.choices[0].finish_reason for ch in chunks if ch.choices and ch.choices[0].finish_reason]
    u = [ch.usage for ch in chunks if ch.usage]
    return (fins[-1] if fins else None, len(fins), u[-1].completion_tokens if u else None)


def parallel_finish_stream():
    ref = _expected(_stream_finish)
    obs, errs = _par_run(_stream_finish)
    total = sum(len(r) for r in obs)
    wrong = [(i, j, r[j], ref[j]) for i, r in enumerate(obs) for j in range(len(r)) if r[j] is None or r[j][0] != ref[j][0] or r[j][1] != 1]
    missing = sum(1 for _, _, o, _ in wrong if o is not None and o[0] is None)
    return (not wrong and not errs), (f"sequential={ref}; {len(wrong)}/{total} concurrent streams ended with a wrong or missing finish_reason "
                                       f"({missing} without any finish_reason); errors={errs[:3]}; sample={wrong[:6]}")


def _nonstream_finish(job):
    p, mt = job
    r = oc.chat.completions.create(model=MODEL, messages=msgs(p), max_tokens=mt, temperature=0, seed=5)
    return (r.choices[0].finish_reason, r.usage.completion_tokens if r.usage else None)


def parallel_finish_nonstream():
    ref = _expected(_nonstream_finish)
    obs, errs = _par_run(_nonstream_finish)
    total = sum(len(r) for r in obs)
    wrong = [(i, j, r[j], ref[j]) for i, r in enumerate(obs) for j in range(len(r)) if r[j] is None or r[j][0] != ref[j][0]]
    return (not wrong and not errs), f"sequential={ref}; {len(wrong)}/{total} wrong finish_reason; errors={errs[:3]}; sample={wrong[:6]}"


def _anthropic_stop(job):
    p, mt = job
    with ac.messages.stream(model=MODEL, max_tokens=mt, messages=msgs(p), extra_body={"temperature": 0}) as s:
        final = s.get_final_message()
    return final.stop_reason


def parallel_anthropic_stop():
    ref = _expected(_anthropic_stop)
    obs, errs = _par_run(_anthropic_stop)
    total = sum(len(r) for r in obs)
    wrong = [(i, j, r[j], ref[j]) for i, r in enumerate(obs) for j in range(len(r)) if r[j] != ref[j]]
    return (not wrong and not errs), f"sequential={ref}; {len(wrong)}/{total} wrong stop_reason; errors={errs[:3]}; sample={wrong[:6]}"


def _logprobs_job(job):
    p, mt = job
    r = oc.chat.completions.create(model=MODEL, messages=msgs(p), max_tokens=mt, temperature=0, seed=5, logprobs=True)
    lp = r.choices[0].logprobs
    toks = "".join(t.token for t in lp.content) if lp and lp.content else None
    return (toks == (r.choices[0].message.content or ""), toks, r.choices[0].message.content)


def _lp(p, mt, extra=None):
    r = oc.chat.completions.create(model=MODEL, messages=msgs(p), max_tokens=mt, temperature=0, seed=5, logprobs=True,
                                   extra_body=extra or {})
    lp = r.choices[0].logprobs
    toks = "".join(t.token for t in lp.content) if lp and lp.content else None
    return toks, r.choices[0].message.content or ""


def parallel_logprobs_single():
    # one request at a time: nothing runs concurrently, only the server flag differs
    out = []
    for p, mt in PAR_JOBS:
        toks, text = _lp(p, mt)
        out.append((toks == text, toks, text))
    bad = [o for o in out if not o[0]]
    return (not bad), f"{len(bad)}/{len(out)} sequential requests whose logprobs do not spell the content: {bad}"


def parallel_logprobs_stale():
    # A request that cannot be batched (banned_strings) runs on the classic path first,
    # then an ordinary request asks for logprobs. Its logprobs must describe its own text.
    rounds, stale, missing, okc = 5, 0, 0, 0
    detail = []
    for i in range(rounds):
        t1, c1 = _lp("Name a fruit.", 8, {"banned_strings": ["qqzzqq"]})
        t2, c2 = _lp("Count from 100 to 200 separated by spaces.", 9)
        if t2 == c2:
            okc += 1
        elif t2 is None:
            missing += 1
        elif t2 == c1:
            stale += 1
        detail.append((c1, t1, c2, t2))
    return (okc == rounds), f"own={okc} stale(=previous request's tokens)={stale} missing={missing} of {rounds}; sample={detail[:2]}"


def parallel_logprobs():
    obs, errs = _par_run(_logprobs_job)
    total = sum(len(r) for r in obs)
    bad = [(i, j, r[j]) for i, r in enumerate(obs) for j in range(len(r)) if r[j] is None or not r[j][0]]
    return (not bad and not errs), f"{len(bad)}/{total} responses whose logprobs tokens do not spell the content; errors={errs[:3]}; sample={bad[:4]}"


# ---------------------------------------------------------------- Anthropic Messages
AREF = {}


def a_basic():
    r = ac.messages.create(model=MODEL, max_tokens=40, messages=msgs(HELLO), extra_body={"temperature": 0})
    AREF["hello"] = r
    ok = r.type == "message" and r.role == "assistant" and r.content and r.content[0].type == "text" \
        and r.stop_reason in ("end_turn", "max_tokens") and r.usage.input_tokens > 0 and r.usage.output_tokens > 0
    return ok, f"stop={r.stop_reason} usage={r.usage} text={r.content[0].text if r.content else None!r}"


def a_max_tokens():
    r = ac.messages.create(model=MODEL, max_tokens=5, messages=msgs(COUNT), extra_body={"temperature": 0})
    return r.stop_reason == "max_tokens", f"stop={r.stop_reason} usage={r.usage}"


def a_stop_sequence():
    r = ac.messages.create(model=MODEL, max_tokens=80, messages=msgs(COUNT), extra_body={"temperature": 0}, stop_sequences=["7"])
    t = "".join(b.text for b in r.content if b.type == "text")
    ok = r.stop_reason == "stop_sequence" and r.stop_sequence == "7" and "7" not in t
    return ok, f"stop={r.stop_reason} stop_sequence={r.stop_sequence!r} text={t!r}"


def a_stream():
    events = []
    with ac.messages.stream(model=MODEL, max_tokens=40, messages=msgs(HELLO), extra_body={"temperature": 0}) as s:
        for ev in s:
            events.append(ev.type)
        final = s.get_final_message()
    t = "".join(b.text for b in final.content if b.type == "text")
    problems = []
    ref = AREF.get("hello")
    if ref is not None and ref.content and t != ref.content[0].text:
        problems.append(f"stream text {t!r} != non-stream {ref.content[0].text!r}")
    if final.stop_reason not in ("end_turn", "max_tokens"):
        problems.append(f"stop={final.stop_reason}")
    if not final.usage.output_tokens:
        problems.append(f"usage {final.usage}")
    order = [e for e in events if e in ("message_start", "content_block_start", "content_block_stop", "message_delta", "message_stop")]
    return (not problems), f"order={order} stop={final.stop_reason} usage={final.usage} problems={problems}"


def a_stream_stop_sequence():
    with ac.messages.stream(model=MODEL, max_tokens=80, messages=msgs(COUNT), extra_body={"temperature": 0}, stop_sequences=["7"]) as s:
        final = s.get_final_message()
    t = "".join(b.text for b in final.content if b.type == "text")
    ok = final.stop_reason == "stop_sequence" and final.stop_sequence == "7" and "7" not in t
    return ok, f"stop={final.stop_reason} stop_sequence={final.stop_sequence!r} text={t!r}"


A_WEATHER = {"name": "get_weather", "description": "Get the current weather for a city",
             "input_schema": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}


def a_tools():
    r = ac.messages.create(model=MODEL, max_tokens=120, messages=msgs("What is the weather in Paris?"), tools=[A_WEATHER],
                           tool_choice={"type": "any"}, extra_body={"temperature": 0})
    tu = [b for b in r.content if b.type == "tool_use"]
    ok = bool(tu) and tu[0].name == "get_weather" and isinstance(tu[0].input, dict) and "city" in tu[0].input and r.stop_reason == "tool_use"
    return ok, f"stop={r.stop_reason} content={r.content}"


def a_tools_stream():
    with ac.messages.stream(model=MODEL, max_tokens=120, messages=msgs("What is the weather in Paris?"), tools=[A_WEATHER],
                            tool_choice={"type": "any"}, extra_body={"temperature": 0}) as s:
        final = s.get_final_message()
    tu = [b for b in final.content if b.type == "tool_use"]
    ok = bool(tu) and tu[0].name == "get_weather" and isinstance(tu[0].input, dict) and "city" in tu[0].input and final.stop_reason == "tool_use"
    return ok, f"stop={final.stop_reason} content={final.content} usage={final.usage}"


# ---------------------------------------------------------------- Responses API
def r_basic():
    r = oc.responses.create(model=MODEL, input=HELLO, max_output_tokens=40, temperature=0)
    ok = r.status == "completed" and bool(r.output_text) and r.usage and r.usage.output_tokens > 0
    return ok, f"status={r.status} usage={r.usage} text={r.output_text!r}"


def r_stream():
    types = []
    with oc.responses.stream(model=MODEL, input=HELLO, max_output_tokens=40, temperature=0) as s:
        for ev in s:
            types.append(ev.type)
        final = s.get_final_response()
    ok = final.status == "completed" and bool(final.output_text) and types and types[-1] == "response.completed"
    return ok, f"status={final.status} last={types[-1] if types else None} usage={final.usage} n_events={len(types)}"


def r_incomplete():
    r = oc.responses.create(model=MODEL, input=COUNT, max_output_tokens=5, temperature=0)
    ok = r.status == "incomplete" and r.incomplete_details and r.incomplete_details.reason == "max_output_tokens"
    items = [(o.type, getattr(o, "status", None)) for o in r.output]
    return ok, f"status={r.status} incomplete={r.incomplete_details} items={items} text={r.output_text!r}"


def _responses_sse(body, read_timeout=300):
    """POST /v1/responses with stream=true and return the list of (event, data) pairs."""
    evs = []
    with httpx.stream("POST", BASE + "/v1/responses", json={**body, "stream": True, "model": MODEL},
                      timeout=httpx.Timeout(300, read=read_timeout)) as r:
        name = None
        for line in r.iter_lines():
            if line.startswith("event:"):
                name = line[6:].strip()
            elif line.startswith("data:"):
                data = line[5:].strip()
                evs.append((name, json.loads(data) if data and data != "[DONE]" else data))
    return evs


def _terminal(evs):
    terms = [(n, d) for n, d in evs if n in ("response.completed", "response.incomplete", "response.failed")]
    if len(terms) != 1:
        return None, None, f"{len(terms)} terminal events {[n for n, _ in terms]}"
    n, d = terms[0]
    resp = d.get("response", {})
    return n, resp, ""


def r_stream_incomplete():
    evs = _responses_sse({"input": COUNT, "max_output_tokens": 5, "temperature": 0})
    n, resp, err = _terminal(evs)
    if err:
        return False, err
    items = [(o.get("type"), o.get("status")) for o in resp.get("output", [])]
    done_items = [d["item"].get("status") for e, d in evs if e == "response.output_item.done"]
    ok = (n == "response.incomplete" and resp.get("status") == "incomplete"
          and (resp.get("incomplete_details") or {}).get("reason") == "max_output_tokens")
    return ok, f"terminal={n} status={resp.get('status')} incomplete_details={resp.get('incomplete_details')} items={items} output_item.done={done_items}"


def r_stream_complete():
    evs = _responses_sse({"input": "Say OK.", "max_output_tokens": 64, "temperature": 0})
    n, resp, err = _terminal(evs)
    if err:
        return False, err
    ok = n == "response.completed" and resp.get("status") == "completed" and resp.get("incomplete_details") is None
    return ok, f"terminal={n} status={resp.get('status')} incomplete_details={resp.get('incomplete_details')}"


R_WEATHER = {"type": "function", "name": "get_weather", "description": "Get the current weather for a city",
             "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}


def r_tools_complete():
    r = oc.responses.create(model=MODEL, input="What is the weather in Paris?", tools=[R_WEATHER], tool_choice="required",
                            max_output_tokens=200, temperature=0)
    calls = [o for o in r.output if o.type == "function_call"]
    ok = r.status == "completed" and calls and calls[0].name == "get_weather" and "city" in json.loads(calls[0].arguments)
    return ok, f"status={r.status} incomplete={r.incomplete_details} output={[(o.type, getattr(o, 'status', None)) for o in r.output]}"


def r_tools_stream_complete():
    evs = _responses_sse({"input": "What is the weather in Paris?", "tools": [R_WEATHER], "tool_choice": "required",
                          "max_output_tokens": 200, "temperature": 0}, read_timeout=30)
    n, resp, err = _terminal(evs)
    if err:
        return False, err
    calls = [o for o in resp.get("output", []) if o.get("type") == "function_call"]
    ok = n == "response.completed" and resp.get("status") == "completed" and bool(calls)
    return ok, f"terminal={n} status={resp.get('status')} calls={[(c.get('name'), c.get('arguments')) for c in calls]}"


def _stream_end(path, body, wait=20):
    """Stream a request with a raw HTTP client; report when the terminal event arrived and whether the
    server ended the body (EOF) afterwards, or the client was left waiting (read timeout of `wait` s)."""
    t0 = time.time()
    t_term, last, n, eof, exc = None, None, 0, False, None
    try:
        with httpx.stream("POST", BASE + path, json={**body, "stream": True, "model": MODEL},
                          timeout=httpx.Timeout(300, read=wait)) as r:
            for line in r.iter_lines():
                if line.startswith("event:"):
                    last = line[6:].strip()
                    n += 1
                    if last in ("response.completed", "response.incomplete", "response.failed", "message_stop") and t_term is None:
                        t_term = time.time() - t0
                elif line.startswith("data:") and "[DONE]" in line and t_term is None:
                    t_term = time.time() - t0
                elif line.strip().startswith("{") and '"done": true' in line.replace('"done":true', '"done": true') and t_term is None:
                    t_term = time.time() - t0
            eof = True
    except Exception as e:  # noqa: BLE001
        exc = type(e).__name__
    t_end = time.time() - t0
    after = None if t_term is None else round(t_end - t_term, 1)
    ok = eof and t_term is not None and after is not None and after < 5
    return ok, (f"terminal event at {t_term and round(t_term, 1)} s, body ended={eof} at {round(t_end, 1)} s "
                f"({after} s after the terminal event){'; client error ' + exc if exc else ''}; events={n} last={last}")


def r_tools_stream_eof():
    return _stream_end("/v1/responses", {"input": "What is the weather in Paris?", "tools": [R_WEATHER],
                                         "tool_choice": "required", "max_output_tokens": 200, "temperature": 0})


def r_stream_eof():
    return _stream_end("/v1/responses", {"input": "Say OK.", "max_output_tokens": 32, "temperature": 0})


def chat_tools_stream_eof():
    return _stream_end("/v1/chat/completions", {"messages": msgs("What is the weather in Paris?"), "tools": [WEATHER],
                                                "tool_choice": "required", "max_tokens": 120, "temperature": 0})


def a_tools_stream_eof():
    return _stream_end("/v1/messages", {"messages": msgs("What is the weather in Paris?"), "tools": [A_WEATHER],
                                        "tool_choice": {"type": "any"}, "max_tokens": 120, "temperature": 0})


def r_tools_stream_sdk():
    # The official SDK reads a Responses stream until the server ends the body.
    sdk = oc.with_options(timeout=httpx.Timeout(300, read=30))
    t0 = time.time()
    seen, t_term, err = [], None, None
    try:
        for ev in sdk.responses.create(model=MODEL, input="What is the weather in Paris?", tools=[R_WEATHER],
                                       tool_choice="required", max_output_tokens=200, temperature=0, stream=True):
            seen.append(ev.type)
            if ev.type in ("response.completed", "response.incomplete", "response.failed") and t_term is None:
                t_term = time.time() - t0
    except Exception as e:  # noqa: BLE001
        err = f"{type(e).__name__}: {e}"
    t_end = time.time() - t0
    ok = err is None and t_term is not None
    return ok, (f"terminal event after {t_term and round(t_term, 1)} s; the for-loop ended after {round(t_end, 1)} s"
                f"{' with ' + err if err else ''}; {len(seen)} events, last={seen[-1] if seen else None}")


# ---------------------------------------------------------------- Ollama (no official SDK needed: plain JSON)
def o_chat():
    r = httpx.post(BASE + "/api/chat", json={"model": MODEL, "messages": msgs(HELLO), "stream": False,
                                             "options": {"temperature": 0, "num_predict": 40}}, timeout=300)
    j = r.json()
    ok = r.status_code == 200 and j.get("done") is True and j.get("message", {}).get("content") and j.get("eval_count", 0) > 0
    return ok, f"{r.status_code} done_reason={j.get('done_reason')} eval={j.get('eval_count')} prompt_eval={j.get('prompt_eval_count')}"


def o_chat_stream():
    lines = []
    with httpx.stream("POST", BASE + "/api/chat", json={"model": MODEL, "messages": msgs(COUNT),
                                                         "options": {"temperature": 0, "num_predict": 5}}, timeout=300) as r:
        for line in r.iter_lines():
            if line.strip():
                lines.append(json.loads(line))
    last = lines[-1] if lines else {}
    ok = last.get("done") is True and last.get("done_reason") == "length" and all(not l.get("done") for l in lines[:-1])
    return ok, f"{len(lines)} lines last={ {k: last.get(k) for k in ('done', 'done_reason', 'eval_count')} }"


CHECKS = [
    ("models_list", models_list),
    ("chat_basic", chat_basic),
    ("chat_length", chat_length),
    ("chat_stop", chat_stop),
    ("chat_stream", chat_stream),
    ("chat_stream_length", chat_stream_length),
    ("chat_stream_stop", chat_stream_stop),
    ("stream_back_to_back", stream_back_to_back),
    ("chat_logprobs", chat_logprobs),
    ("chat_json_schema", chat_json_schema),
    ("chat_json_object", chat_json_object),
    ("tools_required", tools_required),
    ("tools_named", tools_named),
    ("tools_none", tools_none),
    ("tools_stream", tools_stream),
    ("tools_stream_helper", tools_stream_helper),
    ("tools_roundtrip", tools_roundtrip),
    ("chat_errors", chat_errors),
    ("completions_basic", completions_basic),
    ("completions_stream", completions_stream),
    ("anthropic_basic", a_basic),
    ("anthropic_max_tokens", a_max_tokens),
    ("anthropic_stop_sequence", a_stop_sequence),
    ("anthropic_stream", a_stream),
    ("anthropic_stream_stop_sequence", a_stream_stop_sequence),
    ("anthropic_tools", a_tools),
    ("anthropic_tools_stream", a_tools_stream),
    ("responses_basic", r_basic),
    ("responses_stream", r_stream),
    ("responses_incomplete", r_incomplete),
    ("responses_stream_incomplete", r_stream_incomplete),
    ("responses_stream_complete", r_stream_complete),
    ("responses_tools_complete", r_tools_complete),
    ("responses_tools_stream_complete", r_tools_stream_complete),
    ("responses_tools_stream_eof", r_tools_stream_eof),
    ("responses_tools_stream_sdk", r_tools_stream_sdk),
    ("responses_stream_eof", r_stream_eof),
    ("chat_tools_stream_eof", chat_tools_stream_eof),
    ("anthropic_tools_stream_eof", a_tools_stream_eof),
    ("ollama_chat", o_chat),
    ("ollama_chat_stream", o_chat_stream),
    ("concurrent_chat", concurrent_chat),
    ("concurrent_stream", concurrent_stream),
    ("abort_stream", abort_stream),
    ("abort_nonstream", abort_nonstream),
    # only when asked for (ONLY=...): meant for --parallelrequests runs
    ("parallel_finish_stream", parallel_finish_stream),
    ("parallel_finish_nonstream", parallel_finish_nonstream),
    ("parallel_anthropic_stop", parallel_anthropic_stop),
    ("parallel_logprobs", parallel_logprobs),
    ("parallel_logprobs_single", parallel_logprobs_single),
    ("parallel_logprobs_stale", parallel_logprobs_stale),
]
PARALLEL_ONLY = {"parallel_finish_stream", "parallel_finish_nonstream", "parallel_anthropic_stop", "parallel_logprobs",
                 "parallel_logprobs_single", "parallel_logprobs_stale"}

only = set(sys.argv[3].split(",")) if len(sys.argv) > 3 and sys.argv[3] else None
for name, fn in CHECKS:
    if only and name not in only:
        continue
    if not only and name in PARALLEL_ONLY:
        continue
    run(name, fn)

with open(OUT, "w") as f:
    for r in results:
        f.write(json.dumps(r) + "\n")
print(f"{sum(r['ok'] for r in results)}/{len(results)} passed")
