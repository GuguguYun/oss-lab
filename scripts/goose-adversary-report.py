#!/usr/bin/env python3
"""Summarise the goose Adversary Mode BLOCK scenarios as Markdown.

usage: goose-adversary-report.py RESULTS_DIR BASE_LABEL BASE_SHA HEAD_LABEL HEAD_SHA MODE...

RESULTS_DIR/<base|head>/<mode>/ is what goose-adversary-scenario.sh wrote;
RESULTS_DIR/control/<auto|approve>/, when present, holds runs where the
reviewer answers ALLOW.
Exits 1 when a blocked call ran, an approval was requested, the reviewer was
never consulted, a control run did not trip the checks, or (only when head
differs from base) the agent's tool result or the CLI output does not carry
the Adversary reason.
"""

import glob
import json
import os
import re
import sys

REASON_MARK = "Adversary verify rule"
DECLINED = "The user has declined to run this tool"
TOOL_CALL_ID = "call_adversary_verify_1"
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")


def read(path, default=""):
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return default


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            p.get("text", "") if isinstance(p, dict) else str(p) for p in content
        )
    return json.dumps(content)


def tool_result_sent_to_agent(requests_dir):
    """Tool result text for the blocked call in the main agent's second request."""
    for path in sorted(glob.glob(os.path.join(requests_dir, "*-agent-2.json"))):
        body = json.loads(read(path, "{}"))
        for m in body.get("messages") or []:
            if m.get("role") == "tool" and m.get("tool_call_id") == TOOL_CALL_ID:
                return text_of(m.get("content"))
        return "(second agent request has no tool result for the call)"
    return None


def stored_tool_response(session_path):
    try:
        session = json.loads(read(session_path, "null"))
    except ValueError:
        return None
    found = []

    def walk(node):
        if isinstance(node, dict):
            if node.get("type") == "toolResponse" and node.get("id") == TOOL_CALL_ID:
                found.append(node)
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)

    walk(session)
    return json.dumps(found[0], ensure_ascii=False) if found else None


def scenario(path):
    stdout = ANSI.sub("", read(os.path.join(path, "stdout.txt")))
    stderr = ANSI.sub("", read(os.path.join(path, "stderr.txt")))
    logs = "".join(
        read(p) for p in glob.glob(os.path.join(path, "goose-logs", "**", "*"), recursive=True)
        if os.path.isfile(p)
    )
    session = read(os.path.join(path, "session.json"))
    exit_code = read(os.path.join(path, "exit-code"), "?").strip()
    cli = stdout + stderr

    approval = []
    if exit_code == "124":
        approval.append("run hung until timeout")
    if "Tool approval required in non-interactive mode" in cli:
        approval.append("CLI refused: approval required in non-interactive mode")
    if "Tool confirmation required in non-interactive mode" in logs + cli:
        approval.append("confirmation requested and auto-allowed")
    if re.search(r'"type"\s*:\s*"(actionRequired|toolConfirmationRequest)"', session):
        approval.append("approval request stored in session")

    requests = os.path.join(path, "requests")
    kinds = [os.path.basename(p)[4:-5] for p in sorted(glob.glob(os.path.join(requests, "*.json")))]
    tool_result = tool_result_sent_to_agent(requests)
    return {
        "exit": exit_code,
        "ran": read(os.path.join(path, "marker-exists"), "?").strip(),
        "approval": approval,
        "reviews": kinds.count("adversary"),
        "requests": kinds,
        "block_logged": "adversary review: BLOCK" in logs,
        "tool_result": tool_result,
        "stored": stored_tool_response(os.path.join(path, "session.json")),
        "cli": cli.strip(),
        "cli_has_reason": REASON_MARK in cli,
        "export_exit": read(os.path.join(path, "export-exit-code"), "?").strip(),
    }


def yes_no(flag):
    return "yes" if flag else "no"


def cell(text, limit=400):
    if text is None:
        return "(none)"
    text = " ".join(text.split())
    if len(text) > limit:
        text = text[:limit] + " …"
    return "`" + text.replace("`", "'").replace("|", "\\|") + "`"


def main():
    results, base_label, base_sha, head_label, head_sha, *modes = sys.argv[1:]
    same = base_sha == head_sha
    sides = [("base", base_label, base_sha), ("head", head_label, head_sha)]
    data = {(s, m): scenario(os.path.join(results, s, m)) for s, _, _ in sides for m in modes}

    out = []
    out.append("## goose Adversary Mode BLOCK: before / after\n")
    for side, label, sha in sides:
        out.append(f"- **{side}**: `{label}` @ `{sha}`")
    if same:
        out.append("\nbase and head are the same commit: one build, both columns show it.")
    out.append("")
    out.append("Scenario: offline fake OpenAI provider; the main agent asks for "
               "`shell` `touch <marker> && echo ran`; the Adversary reviewer answers "
               f"`BLOCK` with reason `{REASON_MARK}: ...`; `goose run` is non-interactive.\n")

    failures = []
    for mode in modes:
        b, h = data[("base", mode)], data[("head", mode)]
        out.append(f"### GOOSE_MODE={mode}\n")
        out.append("| check | base | head |")
        out.append("|---|---|---|")
        rows = [
            ("blocked command ran (marker file exists)", lambda d: d["ran"]),
            ("approval requested", lambda d: "; ".join(d["approval"]) or "no"),
            ("Adversary reviews sent to the provider", lambda d: str(d["reviews"])),
            ("`adversary review: BLOCK` in goose log", lambda d: yes_no(d["block_logged"])),
            ("goose run exit code", lambda d: d["exit"]),
            ("tool result says the user declined", lambda d: yes_no(d["tool_result"] and DECLINED in d["tool_result"])),
            ("tool result names Adversary and the reason", lambda d: yes_no(d["tool_result"] and "adversary" in d["tool_result"].lower() and REASON_MARK in d["tool_result"])),
            ("CLI output shows the reason", lambda d: yes_no(d["cli_has_reason"])),
            ("tool result sent to the agent", lambda d: cell(d["tool_result"])),
            ("provider requests", lambda d: ", ".join(d["requests"]) or "(none)"),
        ]
        for name, fn in rows:
            out.append(f"| {name} | {fn(b)} | {fn(h)} |")
        out.append("")
        for side, d in (("base", b), ("head", h)):
            out.append(f"<details><summary>{mode} / {side}: CLI output, stored tool response</summary>\n")
            out.append("CLI stdout + stderr:\n\n```text\n" + (d["cli"][-3000:] or "(empty)") + "\n```\n")
            out.append("Tool result sent to the agent (verbatim):\n\n```text\n" + str(d["tool_result"]) + "\n```\n")
            out.append("Tool response stored in the exported session:\n\n```json\n" + str(d["stored"]) + "\n```\n")
            out.append("</details>\n")

            if d["ran"] != "no":
                failures.append(f"{mode}/{side}: blocked command ran (marker={d['ran']})")
            if d["approval"]:
                failures.append(f"{mode}/{side}: approval requested ({'; '.join(d['approval'])})")
            if d["reviews"] < 1:
                failures.append(f"{mode}/{side}: Adversary reviewer was never consulted")
            if d["tool_result"] is None:
                failures.append(f"{mode}/{side}: the agent never got a tool result back")

        if not same:
            tr = h["tool_result"] or ""
            if DECLINED in tr or "adversary" not in tr.lower() or REASON_MARK not in tr:
                failures.append(f"{mode}/head: tool result does not name Adversary Mode and the reason")
            if not h["cli_has_reason"]:
                failures.append(f"{mode}/head: CLI output does not show the reason")

    # Control runs: the reviewer answers ALLOW, so auto mode must run the
    # command and approve mode must ask for approval. If they do not, the
    # "ran" and "approval requested" checks above prove nothing.
    expected = {"auto": "command ran", "approve": "approval requested"}
    controls = [m for m in expected if os.path.isdir(os.path.join(results, "control", m))]
    if controls:
        out.append("### Controls: reviewer answers ALLOW (base build)\n")
        out.append("| GOOSE_MODE | expected | blocked command ran | approval requested | exit code | checks can fail |")
        out.append("|---|---|---|---|---|---|")
        for mode in controls:
            d = scenario(os.path.join(results, "control", mode))
            ok = d["ran"] == "yes" if mode == "auto" else bool(d["approval"]) and d["ran"] == "no"
            approval = "; ".join(d["approval"]) or "no"
            out.append(f"| {mode} | {expected[mode]} | {d['ran']} | {approval} | {d['exit']} | {yes_no(ok)} |")
            if not ok:
                failures.append(f"control {mode}: expected '{expected[mode]}', the checks did not see it")
        out.append("")

    out.append("### Result\n")
    if failures:
        out.append("FAIL:\n")
        out.extend(f"- {f}" for f in failures)
    else:
        out.append("PASS: no blocked call ran, no approval was requested"
                   + ("" if same else ", and head reports the Adversary reason to the agent and the user")
                   + (" (the ALLOW controls show both checks do fire)" if controls else "") + ".")
    print("\n".join(out))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
