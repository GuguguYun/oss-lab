#!/usr/bin/env python3
"""Small OpenAI-compatible fake LLM server for client overhead measurements.

No real model and no API key: every reply is fixed text. Endpoints:
  GET  /v1/models                 (optional delay: --models-delay-ms)
  POST /v1/chat/completions       (stream or not)
  POST /v1/responses              (stream or not, minimal Responses API events)
Each request is appended to --log as one JSON line (arrival time, path, body
size, message count) so a driver can compute client-side gaps between calls.
Reply shape is set with --chunks (stream pieces), --chunk-text, --newline-every,
--ttft-ms (wait before the first piece) and --delay-ms (wait between pieces).
Values can be changed while running: POST /_config with a JSON object.
"""
import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CFG = {}
LOCK = threading.Lock()


def reply_pieces():
    n = int(CFG["chunks"])
    text = CFG["chunk_text"]
    every = int(CFG["newline_every"])
    out = []
    for i in range(n):
        piece = text
        if every and (i + 1) % every == 0:
            piece = piece.rstrip() + "\n"
        out.append(piece)
    return out


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # headers and body go out in separate writes; without this, Nagle + delayed ACK
    # can hold the body back ~40 ms and show up as fake client overhead
    disable_nagle_algorithm = True

    def log_message(self, *a):
        pass

    def _log(self, body):
        rec = {"t": time.time(), "path": self.path, "bytes": len(body)}
        try:
            j = json.loads(body) if body else {}
            if isinstance(j.get("messages"), list):
                rec["messages"] = len(j["messages"])
            if isinstance(j.get("input"), list):
                rec["messages"] = len(j["input"])
            rec["stream"] = bool(j.get("stream"))
            rec["model"] = j.get("model")
        except Exception:
            pass
        if CFG.get("log"):
            with LOCK, open(CFG["log"], "a") as f:
                f.write(json.dumps(rec) + "\n")

    def _send_json(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self._log(b"")
        if self.path.rstrip("/").endswith("/models") or self.path.startswith("/api/tags"):
            time.sleep(float(CFG["models_delay_ms"]) / 1000)
            ids = CFG["model_ids"].split(",")
            self._send_json(200, {"object": "list", "data": [{"id": m, "object": "model", "created": 0, "owned_by": "fake"} for m in ids]})
            return
        self._send_json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if self.path == "/_config":
            CFG.update(json.loads(body))
            self._send_json(200, CFG)
            return
        self._log(body)
        try:
            req = json.loads(body) if body else {}
        except Exception:
            req = {}
        model = req.get("model") or "fake-model"
        stream = bool(req.get("stream"))
        if self.path.rstrip("/").endswith("/chat/completions"):
            return self._chat(model, stream)
        if self.path.rstrip("/").endswith("/responses"):
            return self._responses(model, stream)
        self._send_json(404, {"error": {"message": "not found"}})

    def _stream_start(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def _sse(self, obj, event=None):
        s = ""
        if event:
            s += f"event: {event}\n"
        s += "data: " + (obj if isinstance(obj, str) else json.dumps(obj)) + "\n\n"
        self.wfile.write(s.encode())
        self.wfile.flush()

    def _chat(self, model, stream):
        pieces = reply_pieces()
        time.sleep(float(CFG["ttft_ms"]) / 1000)
        usage = {"prompt_tokens": 10, "completion_tokens": len(pieces), "total_tokens": 10 + len(pieces)}
        if not stream:
            self._send_json(200, {"id": "chatcmpl-fake", "object": "chat.completion", "created": int(time.time()), "model": model,
                                  "choices": [{"index": 0, "message": {"role": "assistant", "content": "".join(pieces)}, "finish_reason": "stop"}],
                                  "usage": usage})
            return
        self._stream_start()
        base = {"id": "chatcmpl-fake", "object": "chat.completion.chunk", "created": int(time.time()), "model": model}
        self._sse(dict(base, choices=[{"index": 0, "delta": {"role": "assistant", "content": ""}, "finish_reason": None}]))
        d = float(CFG["delay_ms"]) / 1000
        for i, p in enumerate(pieces):
            if d and i:
                time.sleep(d)
            self._sse(dict(base, choices=[{"index": 0, "delta": {"content": p}, "finish_reason": None}]))
        self._sse(dict(base, choices=[{"index": 0, "delta": {}, "finish_reason": "stop"}]))
        self._sse(dict(base, choices=[], usage=usage))
        self._sse("[DONE]")

    def _responses(self, model, stream):
        pieces = reply_pieces()
        time.sleep(float(CFG["ttft_ms"]) / 1000)
        text = "".join(pieces)
        msg = {"id": "msg_fake", "type": "message", "status": "completed", "role": "assistant",
               "content": [{"type": "output_text", "text": text, "annotations": []}]}
        usage = {"input_tokens": 10, "output_tokens": len(pieces), "total_tokens": 10 + len(pieces)}
        full = {"id": "resp_fake", "object": "response", "created_at": int(time.time()), "status": "completed", "model": model,
                "output": [msg], "usage": usage}
        if not stream:
            self._send_json(200, full)
            return
        self._stream_start()
        seq = 0

        def ev(t, **kw):
            nonlocal seq
            kw["type"] = t
            kw["sequence_number"] = seq
            seq += 1
            self._sse(kw, event=t)
        ev("response.created", response=dict(full, status="in_progress", output=[]))
        ev("response.output_item.added", output_index=0, item=dict(msg, status="in_progress", content=[]))
        ev("response.content_part.added", item_id="msg_fake", output_index=0, content_index=0, part={"type": "output_text", "text": "", "annotations": []})
        d = float(CFG["delay_ms"]) / 1000
        for i, p in enumerate(pieces):
            if d and i:
                time.sleep(d)
            ev("response.output_text.delta", item_id="msg_fake", output_index=0, content_index=0, delta=p)
        ev("response.output_text.done", item_id="msg_fake", output_index=0, content_index=0, text=text)
        ev("response.content_part.done", item_id="msg_fake", output_index=0, content_index=0, part=msg["content"][0])
        ev("response.output_item.done", output_index=0, item=msg)
        ev("response.completed", response=full)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--chunks", type=int, default=20)
    ap.add_argument("--chunk-text", default="word ")
    ap.add_argument("--newline-every", type=int, default=0)
    ap.add_argument("--ttft-ms", type=float, default=0)
    ap.add_argument("--delay-ms", type=float, default=0)
    ap.add_argument("--models-delay-ms", type=float, default=0)
    ap.add_argument("--model-ids", default="fake-model")
    ap.add_argument("--log", default="")
    a = ap.parse_args()
    CFG.update({k: v for k, v in vars(a).items() if k != "port"})
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), H)
    srv.daemon_threads = True
    print(f"fake openai on 127.0.0.1:{a.port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
