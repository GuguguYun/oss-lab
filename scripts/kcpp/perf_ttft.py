#!/usr/bin/env python3
"""Time to first token of KoboldCpp's streaming endpoints, next to the non-streaming latency.

Usage: perf_ttft.py <base_url> <label> <out.json> [runs]

For each endpoint the request is sent `runs` times; the time from sending the request to the first
streamed text is recorded (TTFT), plus the time to the end of the body. "warm" requests repeat the
same prompt (the KV cache already holds it, as in a chat that continues), "cold" ones change the
prompt every time. Medians and p90 are written to <out.json> and printed.
"""
import json
import statistics
import sys
import time

import httpx

BASE = sys.argv[1].rstrip("/")
LABEL = sys.argv[2]
OUT = sys.argv[3]
RUNS = int(sys.argv[4]) if len(sys.argv) > 4 else 30
cli = httpx.Client(timeout=120)


def sse_ttft(path, body, has_text):
    t0 = time.perf_counter()
    first = None
    with cli.stream("POST", BASE + path, json=body) as r:
        for line in r.iter_lines():
            if first is None and line.startswith("data:") and has_text(line[5:].strip()):
                first = time.perf_counter() - t0
    end = time.perf_counter() - t0
    return first, end


def oai_chat_text(d):
    if not d or d == "[DONE]":
        return False
    j = json.loads(d)
    return bool(j.get("choices") and (j["choices"][0].get("delta") or {}).get("content"))


def oai_cmpl_text(d):
    if not d or d == "[DONE]":
        return False
    j = json.loads(d)
    return bool(j.get("choices") and j["choices"][0].get("text"))


def kai_text(d):
    return bool(d) and bool(json.loads(d).get("token"))


def nonstream(path, body):
    t0 = time.perf_counter()
    r = cli.post(BASE + path, json=body)
    r.raise_for_status()
    return time.perf_counter() - t0


def stat(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return {"n": 0}
    s = sorted(xs)
    return {"n": len(xs), "median_ms": round(statistics.median(s) * 1000, 1),
            "p90_ms": round(s[int(0.9 * (len(s) - 1))] * 1000, 1), "min_ms": round(s[0] * 1000, 1)}


def chat(prompt, mt, stream):
    return {"messages": [{"role": "user", "content": prompt}], "max_tokens": mt, "temperature": 0, "stream": stream}


cases = {}
# warm-up: load caches, first-request costs
for _ in range(3):
    nonstream("/v1/chat/completions", chat("Say OK.", 4, False))

res = {}
for name, fn in [
    ("chat_stream_warm", lambda i: sse_ttft("/v1/chat/completions", chat("Say OK.", 8, True), oai_chat_text)),
    ("chat_stream_cold", lambda i: sse_ttft("/v1/chat/completions", chat(f"Request {i}: say OK.", 8, True), oai_chat_text)),
    ("completions_stream_warm", lambda i: sse_ttft("/v1/completions", {"prompt": "1, 2, 3,", "max_tokens": 8, "temperature": 0, "stream": True}, oai_cmpl_text)),
    ("kobold_stream_warm", lambda i: sse_ttft("/api/extra/generate/stream", {"prompt": "1, 2, 3,", "max_length": 8, "temperature": 0}, kai_text)),
]:
    firsts, ends = [], []
    for i in range(RUNS):
        f, e = fn(i)
        firsts.append(f)
        ends.append(e)
    res[name] = {"ttft": stat(firsts), "total": stat(ends)}

for name, fn in [
    ("chat_nonstream_1tok_warm", lambda i: nonstream("/v1/chat/completions", chat("Say OK.", 1, False))),
    ("chat_nonstream_8tok_warm", lambda i: nonstream("/v1/chat/completions", chat("Say OK.", 8, False))),
]:
    res[name] = {"total": stat([fn(i) for i in range(RUNS)])}

out = {"label": LABEL, "runs": RUNS, "results": res}
json.dump(out, open(OUT, "w"), indent=1)
print(json.dumps(out, indent=1))
