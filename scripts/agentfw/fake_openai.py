#!/usr/bin/env python3
"""Offline OpenAI-compatible chat completions server for framework-overhead
benchmarks. Standard library only; no real model, no API key.

usage: fake_openai.py PORT LOG_JSONL

Environment:
  ROUNDS      tool-call rounds before the final answer (default 50)
  PARALLEL    tool calls per assistant turn (default 1)
  DELAY_MS    artificial latency per request (default 0)
  STYLE       "tools" (OpenAI tool calls, default) or "bash" (a ```bash block
              in plain text, for text-action agents such as mini-swe-agent)
  BASH_CMD    command used in STYLE=bash (default "echo step")

The reply depends only on how many tool results the request already carries,
so every framework sees the same conversation. Each request is logged as one
JSON line: arrival / done time (time.time()), body size, message count, tool
results so far, stream flag and path. Overhead per round = arrival of request
k+1 minus done of request k (includes the framework's own tool execution).
"""
import itertools
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
LOG = open(sys.argv[2], "a", buffering=1)
ROUNDS = int(os.environ.get("ROUNDS", "50"))
PARALLEL = int(os.environ.get("PARALLEL", "1"))
DELAY = float(os.environ.get("DELAY_MS", "0")) / 1000
STYLE = os.environ.get("STYLE", "tools")
BASH_CMD = os.environ.get("BASH_CMD", "echo step")
MODEL = "gpt-4o-mini"
seq = itertools.count(1)
lock = threading.Lock()


def fill(schema, i):
    t = (schema or {}).get("type")
    if "enum" in (schema or {}):
        return schema["enum"][0]
    if t == "integer":
        return i
    if t == "number":
        return float(i)
    if t == "boolean":
        return True
    if t == "array":
        return []
    if t == "object":
        props = schema.get("properties") or {}
        req = schema.get("required") or list(props)
        return {k: fill(props.get(k, {}), i) for k in req}
    return f"item-{i}"


def count_results(messages):
    n = 0
    for m in messages:
        if m.get("role") == "tool":
            n += 1
        elif STYLE == "bash" and m.get("role") == "user" and "returncode" in json.dumps(m.get("content")):
            n += 1
    return n


def tool_calls(body, done):
    tools = body.get("tools") or []
    fn = None
    for t in tools:
        f = t.get("function") or t
        if os.environ.get("TOOL") in (None, "", f.get("name")):
            fn = f
            break
    if fn is None:
        return None
    calls = []
    for j in range(PARALLEL):
        k = done + j
        calls.append({
            "index": j,
            "id": f"call_{k:04d}",
            "type": "function",
            "function": {"name": fn["name"], "arguments": (os.environ.get("TOOL_ARGS") or "").replace("{k}", str(k)) or json.dumps(fill(fn.get("parameters"), k))},
        })
    return calls


def schema_tool_reply(body, turn):
    """beeai-style fallback: tools offered as a JSON schema in response_format
    ({"item": anyOf[{name: const, parameters: {...}}]}); answer in content."""
    rf = body.get("response_format") or {}
    schema = ((rf.get("json_schema") or {}).get("schema")) or {}
    options = (((schema.get("properties") or {}).get("item") or {}).get("anyOf")) or []
    by_name = {}
    for o in options:
        name = (((o.get("properties") or {}).get("name") or {}).get("const"))
        if name:
            by_name[name] = (o.get("properties") or {}).get("parameters") or {}
    if not by_name:
        return None
    want = os.environ.get("TOOL") if turn < ROUNDS else os.environ.get("FINAL_TOOL", "final_answer")
    if want not in by_name:
        want = next(iter(by_name))
    params = fill(by_name[want], turn)
    if turn >= ROUNDS:
        params = {k: (f"All {turn} rounds finished." if isinstance(v, str) else v) for k, v in params.items()}
    return {"role": "assistant", "content": json.dumps({"item": {"name": want, "parameters": params}})}, "stop"


def reply(body):
    messages = body.get("messages") or []
    done = count_results(messages)
    turn = done // PARALLEL
    if body.get("response_format") and not body.get("tools"):
        r = schema_tool_reply(body, turn)
        if r:
            return r
    if STYLE == "bash":
        if turn < ROUNDS:
            return {"role": "assistant", "content": f"Step {turn}.\n\n```bash\n{BASH_CMD}\n```"}, "stop"
        return {"role": "assistant", "content": "Done.\n\n```bash\necho COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\n```"}, "stop"
    if turn < ROUNDS:
        calls = tool_calls(body, done)
        if calls:
            return {"role": "assistant", "content": None, "tool_calls": calls}, "tool_calls"
    if os.environ.get("FINAL_ARGS"):
        calls = tool_calls(body, done)
        if calls:
            calls = calls[:1]
            calls[0]["function"]["arguments"] = os.environ["FINAL_ARGS"]
            calls[0]["id"] = f"call_final_{turn}"
            return {"role": "assistant", "content": None, "tool_calls": calls}, "tool_calls"
    final = os.environ.get("FINAL_TOOL", "final_answer")
    for t in body.get("tools") or []:
        f = t.get("function") or t
        if f.get("name") == final:
            args = fill(f.get("parameters"), turn)
            for k, v in list(args.items()):
                if isinstance(v, str):
                    args[k] = f"All {turn} rounds finished."
            return {"role": "assistant", "content": None, "tool_calls": [{
                "index": 0, "id": f"call_final_{turn}", "type": "function",
                "function": {"name": final, "arguments": json.dumps(args)}}]}, "tool_calls"
    return {"role": "assistant", "content": f"All {turn} rounds finished."}, "stop"


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # headers and body go out in separate writes; without TCP_NODELAY the
    # body can sit behind Nagle + the client's delayed ACK (~20-40 ms)
    disable_nagle_algorithm = True

    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            return self._send(200, {"object": "list", "data": [{"id": MODEL, "object": "model", "owned_by": "fake"}]})
        self._send(404, {"error": {"message": "not found"}})

    def do_POST(self):
        t_arrive = time.time()
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n)
        try:
            body = json.loads(raw or b"{}")
        except Exception:
            body = {}
        if not self.path.rstrip("/").endswith("/chat/completions"):
            entry = {"seq": next(seq), "path": self.path, "arrive": t_arrive, "done": time.time(), "bytes": n}
            LOG.write(json.dumps(entry) + "\n")
            return self._send(404, {"error": {"message": "only chat/completions"}})
        if os.environ.get("DUMP_DIR"):
            k = int(os.environ.get("DUMP_N", "3"))
            os.makedirs(os.environ["DUMP_DIR"], exist_ok=True)
            existing = len(os.listdir(os.environ["DUMP_DIR"]))
            if existing < k:
                with open(os.path.join(os.environ["DUMP_DIR"], f"req-{existing + 1:03d}.json"), "wb") as f:
                    f.write(raw)
        if DELAY:
            time.sleep(DELAY)
        msg, finish = reply(body)
        rid = f"chatcmpl-{next(seq)}"
        usage = {"prompt_tokens": n // 4, "completion_tokens": 8, "total_tokens": n // 4 + 8}
        stream = bool(body.get("stream"))
        if not stream:
            self._send(200, {"id": rid, "object": "chat.completion", "created": int(t_arrive), "model": MODEL,
                             "choices": [{"index": 0, "message": msg, "finish_reason": finish}], "usage": usage})
        else:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            def ev(obj):
                self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")

            base = {"id": rid, "object": "chat.completion.chunk", "created": int(t_arrive), "model": MODEL}
            ev({**base, "choices": [{"index": 0, "delta": {"role": "assistant", "content": ""}, "finish_reason": None}]})
            if msg.get("tool_calls"):
                for c in msg["tool_calls"]:
                    ev({**base, "choices": [{"index": 0, "delta": {"tool_calls": [c]}, "finish_reason": None}]})
            else:
                ev({**base, "choices": [{"index": 0, "delta": {"content": msg["content"]}, "finish_reason": None}]})
            ev({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]})
            if (body.get("stream_options") or {}).get("include_usage"):
                ev({**base, "choices": [], "usage": usage})
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True
        entry = {"seq": int(rid.split("-")[1]), "path": self.path, "arrive": t_arrive, "done": time.time(),
                 "bytes": n, "messages": len(body.get("messages") or []),
                 "tool_results": count_results(body.get("messages") or []), "stream": stream,
                 "tools": len(body.get("tools") or [])}
        with lock:
            LOG.write(json.dumps(entry) + "\n")


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
