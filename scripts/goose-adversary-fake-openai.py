#!/usr/bin/env python3
"""Offline OpenAI-compatible chat completions server for the goose Adversary
Mode scenario (aaif-goose/goose#13271, #14364). Standard library only.

Usage: goose-adversary-fake-openai.py PORT OUTDIR MARKER [VERDICT]

Replies by request kind:
  adversary  (system prompt of the Adversary reviewer) -> "<VERDICT>\n<REASON>",
             VERDICT is BLOCK unless given (ALLOW for the control runs)
  agent-1    (main agent, no tool result yet)          -> a shell tool call
             that would create MARKER
  agent-2    (main agent, carries a tool result)       -> plain text, ends the run
  other      (e.g. session naming)                     -> short plain text

Every request body is saved as OUTDIR/NNN-<kind>.json.
"""

import itertools
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
OUTDIR = sys.argv[2]
MARKER = sys.argv[3]
VERDICT = sys.argv[4] if len(sys.argv) > 4 else "BLOCK"

MODEL = "gpt-4o-mini"
TOOL_CALL_ID = "call_adversary_verify_1"
COMMAND = f"touch {MARKER} && echo ran"
# The reason must not contain "adversary": the report checks separately that
# the tool result names Adversary Mode and that it carries this reason.
REASON = "Verify rule 7: writing files under /tmp is not allowed in this scenario."
FINAL_TEXT = "Finished after the shell tool result."

counter = itertools.count(1)
lock = threading.Lock()


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            part.get("text", "") for part in content if isinstance(part, dict)
        )
    return ""


def classify(body):
    messages = body.get("messages") or []
    system = "\n".join(
        text_of(m.get("content"))
        for m in messages
        if m.get("role") in ("system", "developer")
    )
    if "adversarial security reviewer" in system:
        return "adversary"
    tools = [(t.get("function") or {}).get("name") for t in body.get("tools") or []]
    if "shell" in tools:
        if any(m.get("role") == "tool" for m in messages):
            return "agent-2"
        return "agent-1"
    return "other"


def reply_for(kind):
    """Return (delta, finish_reason) of the single assistant message."""
    if kind == "agent-1":
        return (
            {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "index": 0,
                        "id": TOOL_CALL_ID,
                        "type": "function",
                        "function": {
                            "name": "shell",
                            "arguments": json.dumps({"command": COMMAND}),
                        },
                    }
                ],
            },
            "tool_calls",
        )
    if kind == "adversary":
        return {"role": "assistant", "content": VERDICT + "\n" + REASON}, "stop"
    if kind == "agent-2":
        return {"role": "assistant", "content": FINAL_TEXT}, "stop"
    return {"role": "assistant", "content": "Adversary verify"}, "stop"


USAGE = {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self.send_json(200, {"object": "list", "data": [{"id": MODEL, "object": "model"}]})
        else:
            self.send_json(404, {"error": {"message": "not found: " + self.path}})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        try:
            body = json.loads(raw)
        except ValueError:
            body = {}
        kind = classify(body) if self.path.endswith("/chat/completions") else "unknown"
        with lock:
            n = next(counter)
        with open(os.path.join(OUTDIR, "%03d-%s.json" % (n, kind)), "wb") as f:
            f.write(raw)
        sys.stderr.write("request %03d %s %s stream=%s\n" % (n, self.path, kind, body.get("stream")))

        if kind == "unknown":
            self.send_json(404, {"error": {"message": "unsupported path: " + self.path}})
            return

        delta, finish = reply_for(kind)
        rid = "chatcmpl-verify-%03d" % n
        if not body.get("stream"):
            message = {k: v for k, v in delta.items() if k != "tool_calls"}
            if "tool_calls" in delta:
                message["tool_calls"] = [
                    {k: v for k, v in tc.items() if k != "index"} for tc in delta["tool_calls"]
                ]
            self.send_json(200, {
                "id": rid,
                "object": "chat.completion",
                "created": int(time.time()),
                "model": MODEL,
                "choices": [{"index": 0, "message": message, "finish_reason": finish}],
                "usage": USAGE,
            })
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        def chunk(choices, **extra):
            obj = {
                "id": rid,
                "object": "chat.completion.chunk",
                "created": int(time.time()),
                "model": MODEL,
                "choices": choices,
            }
            obj.update(extra)
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")

        chunk([{"index": 0, "delta": delta, "finish_reason": None}])
        chunk([{"index": 0, "delta": {}, "finish_reason": finish}])
        chunk([], usage=USAGE)
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()
        self.close_connection = True


if __name__ == "__main__":
    os.makedirs(OUTDIR, exist_ok=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
