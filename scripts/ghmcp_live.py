#!/usr/bin/env python3
"""Drive a github-mcp-server binary over stdio and call read-only tools.

usage: ghmcp_live.py <binary> <cases.json> <protocol> <out.jsonl> [server args...]

protocol: a version for the initialize handshake (e.g. 2025-11-25), or
"2026-07-28" to send every request with the request-scoped _meta triple and
no handshake. Each case is {"tool": name, "args": {...}, "note": "..."}.
The token comes from GITHUB_PERSONAL_ACCESS_TOKEN in the environment.
Writes one JSON line per call and a markdown summary to stdout.
"""
import json
import queue
import subprocess
import sys
import threading
import time

MODERN = "2026-07-28"


def main():
    binary, cases_path, protocol, out_path = sys.argv[1:5]
    server_args = sys.argv[5:]
    cases = json.load(open(cases_path))
    proc = subprocess.Popen([binary, "stdio", *server_args], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=open(out_path + ".stderr", "w"),
                            text=True, bufsize=1)
    lines = queue.Queue()

    def reader():
        for line in proc.stdout:
            lines.put(line)
        lines.put(None)

    threading.Thread(target=reader, daemon=True).start()
    next_id = [0]

    def meta():
        if protocol != MODERN:
            return {}
        return {"_meta": {
            "io.modelcontextprotocol/protocolVersion": MODERN,
            "io.modelcontextprotocol/clientCapabilities": {},
            "io.modelcontextprotocol/clientInfo": {"name": "ghmcp-live", "version": "0"},
        }}

    def call(method, params, timeout=90):
        next_id[0] += 1
        rid = next_id[0]
        msg = {"jsonrpc": "2.0", "id": rid, "method": method, "params": {**params, **meta()}}
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        deadline = time.time() + timeout
        while True:
            try:
                line = lines.get(timeout=max(0.1, deadline - time.time()))
            except queue.Empty:
                return {"timeout": True}
            if line is None:
                return {"eof": True}
            try:
                resp = json.loads(line)
            except ValueError:
                continue
            if resp.get("id") == rid:
                return resp

    if protocol != MODERN:
        init = call("initialize", {"protocolVersion": protocol, "capabilities": {},
                                   "clientInfo": {"name": "ghmcp-live", "version": "0"}})
        negotiated = init.get("result", {}).get("protocolVersion")
        proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        proc.stdin.flush()
    else:
        negotiated = MODERN

    tools, cursor = {}, None
    while True:
        resp = call("tools/list", {"cursor": cursor} if cursor else {})
        result = resp.get("result", {})
        for t in result.get("tools", []):
            tools[t["name"]] = t
        cursor = result.get("nextCursor")
        if not cursor:
            break

    rows = []
    with open(out_path, "w") as out:
        for case in cases:
            name, args = case["tool"], case.get("args", {})
            rec = {"tool": name, "args": args, "note": case.get("note", "")}
            if name not in tools:
                rec["status"] = "not listed"
            else:
                started = time.time()
                resp = call("tools/call", {"name": name, "arguments": args})
                rec["seconds"] = round(time.time() - started, 2)
                if "error" in resp:
                    rec["status"] = "jsonrpc error"
                    rec["detail"] = json.dumps(resp["error"])[:600]
                elif resp.get("timeout") or resp.get("eof"):
                    rec["status"] = "timeout" if resp.get("timeout") else "server exited"
                else:
                    result = resp["result"]
                    texts = [c.get("text", "") for c in result.get("content", []) if c.get("type") == "text"]
                    rec["status"] = "isError" if result.get("isError") else "ok"
                    rec["detail"] = (texts[0] if texts else "")[:600]
                    rec["structured"] = "structuredContent" in result
                    rec["has_output_schema"] = "outputSchema" in tools[name]
            out.write(json.dumps(rec) + "\n")
            rows.append(rec)

    proc.stdin.close()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()

    print(f"protocol requested `{protocol}`, negotiated `{negotiated}`, tools listed: {len(tools)}\n")
    counts = {}
    for r in rows:
        counts[r["status"]] = counts.get(r["status"], 0) + 1
    print("counts: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())) + "\n")
    print("| tool | args | status | detail |")
    print("|---|---|---|---|")
    for r in rows:
        if r["status"] == "ok" and not (r.get("has_output_schema") and not r.get("structured")):
            continue
        detail = (r.get("detail") or "").replace("|", "\\|").replace("\n", " ")[:300]
        args = json.dumps(r["args"]).replace("|", "\\|")[:160]
        flag = r["status"]
        if r["status"] == "ok":
            flag = "ok (no structuredContent despite outputSchema)"
        print(f"| {r['tool']} | `{args}` | {flag} | {detail} |")


if __name__ == "__main__":
    main()
