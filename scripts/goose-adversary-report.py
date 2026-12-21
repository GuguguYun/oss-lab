#!/usr/bin/env python3
"""Summarise the goose Adversary Mode BLOCK scenarios as Markdown.

usage: goose-adversary-report.py RESULTS_DIR BASE_LABEL BASE_SHA HEAD_LABEL HEAD_SHA MODE...

RESULTS_DIR/<base|head>/<mode>/ is what goose-adversary-scenario.sh wrote;
RESULTS_DIR/control/<auto|approve>/, when present, holds runs where the
reviewer answers ALLOW.

Exits 1 when, on any BLOCK run, the blocked call ran, an approval was
requested, goose run or the session export failed, the reviewer was not
consulted exactly once, or the agent got no tool result back; when a control
run did not trip the checks; or (only when head differs from base) head's tool
result does not name Adversary Mode with the reviewer's reason, or head's CLI
output does not show the reason.
"""

import glob
import json
import os
import re
import sys

# Same values as goose-adversary-fake-openai.py.
REASON = "Verify rule 7: writing files under /tmp is not allowed in this scenario."
TOOL_CALL_ID = "call_adversary_verify_1"

DECLINED = "The user has declined to run this tool"
REFUSED = "Tool approval required in non-interactive mode"
AUTO_ALLOWED = "Tool confirmation required in non-interactive mode"
APPROVAL_IN_SESSION = re.compile(
    r'"actionType"\s*:\s*"toolConfirmation"|"type"\s*:\s*"toolConfirmationRequest"'
)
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
    """Tool result text for the blocked call, as the main agent's next request sent it."""
    for path in sorted(glob.glob(os.path.join(requests_dir, "*-agent-2.json"))):
        try:
            body = json.loads(read(path, "{}"))
        except ValueError:
            continue
        for m in body.get("messages") or []:
            if m.get("role") == "tool" and m.get("tool_call_id") == TOOL_CALL_ID:
                return text_of(m.get("content"))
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

    refused = REFUSED in cli
    approval = []
    if exit_code == "124":
        approval.append("run hung until timeout")
    if refused:
        approval.append("CLI refused: approval required in non-interactive mode")
    if AUTO_ALLOWED in logs + cli:
        approval.append("confirmation requested and auto-allowed")
    if APPROVAL_IN_SESSION.search(session):
        approval.append("tool confirmation stored in session")

    requests = os.path.join(path, "requests")
    kinds = [os.path.basename(p)[4:-5] for p in sorted(glob.glob(os.path.join(requests, "*.json")))]
    return {
        "exit": exit_code,
        "export_exit": read(os.path.join(path, "export-exit-code"), "?").strip(),
        "ran": read(os.path.join(path, "marker-exists"), "?").strip(),
        "approval": approval,
        "refused": refused,
        "reviews": kinds.count("adversary"),
        "requests": kinds,
        "block_logged": "adversary review: BLOCK" in logs,
        "tool_result": tool_result_sent_to_agent(requests),
        "stored": stored_tool_response(os.path.join(path, "session.json")),
        "stdout": stdout.strip(),
        "stderr": stderr.strip(),
        "stdout_has_reason": REASON in stdout,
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


def block_run_failures(label, d):
    failures = []
    if d["ran"] != "no":
        failures.append(f"{label}: blocked command ran (marker={d['ran']})")
    if d["approval"]:
        failures.append(f"{label}: approval requested ({'; '.join(d['approval'])})")
    if d["exit"] != "0":
        failures.append(f"{label}: goose run exited {d['exit']}")
    if d["export_exit"] != "0":
        failures.append(f"{label}: goose session export exited {d['export_exit']}")
    if d["reviews"] != 1:
        failures.append(f"{label}: {d['reviews']} Adversary reviews, expected 1")
    if not d["block_logged"]:
        failures.append(f"{label}: no 'adversary review: BLOCK' in the goose log")
    if d["tool_result"] is None:
        failures.append(f"{label}: the agent never got a tool result for the call")
    return failures


def fix_failures(label, d):
    failures = []
    tr = d["tool_result"] or ""
    if DECLINED in tr:
        failures.append(f"{label}: tool result still says the user declined")
    if "Adversary Mode" not in tr:
        failures.append(f"{label}: tool result does not name Adversary Mode")
    if REASON not in tr:
        failures.append(f"{label}: tool result does not carry the reviewer's reason")
    if not d["stdout_has_reason"]:
        failures.append(f"{label}: CLI stdout does not show the reviewer's reason")
    return failures


def main():
    results, base_label, base_sha, head_label, head_sha, *modes = sys.argv[1:]
    same = base_sha == head_sha
    sides = [("base", base_label, base_sha), ("head", head_label, head_sha)]
    data = {(s, m): scenario(os.path.join(results, s, m)) for s, _, _ in sides for m in modes}

    out = []
    failures = []
    out.append("## goose Adversary Mode BLOCK: before / after\n")
    for side, label, sha in sides:
        out.append(f"- **{side}**: `{label}` @ `{sha}`")
    if same:
        out.append("\nbase and head are the same commit: one build, both columns show it, "
                   "and the fix checks are skipped (reproduction only).")
    out.append("")
    out.append("Scenario: offline fake OpenAI provider; the main agent asks for "
               "`shell` `touch <marker> && echo ran`; the Adversary reviewer answers "
               f"`BLOCK` with the reason `{REASON}`; `goose run` is non-interactive.\n")
    if not modes:
        failures.append("no GOOSE_MODE given: no BLOCK scenario ran")

    rows = [
        ("blocked command ran (marker file exists)", lambda d: d["ran"]),
        ("approval requested", lambda d: "; ".join(d["approval"]) or "no"),
        ("Adversary reviews sent to the provider", lambda d: str(d["reviews"])),
        ("`adversary review: BLOCK` in goose log", lambda d: yes_no(d["block_logged"])),
        ("`goose run` / `session export` exit codes", lambda d: f"{d['exit']} / {d['export_exit']}"),
        ("tool result says the user declined", lambda d: yes_no(DECLINED in (d["tool_result"] or ""))),
        ("tool result names Adversary Mode", lambda d: yes_no("Adversary Mode" in (d["tool_result"] or ""))),
        ("tool result carries the reviewer's reason", lambda d: yes_no(REASON in (d["tool_result"] or ""))),
        ("CLI stdout shows the reviewer's reason", lambda d: yes_no(d["stdout_has_reason"])),
        ("tool result sent to the agent", lambda d: cell(d["tool_result"])),
        ("provider requests", lambda d: ", ".join(d["requests"]) or "(none)"),
    ]
    for mode in modes:
        b, h = data[("base", mode)], data[("head", mode)]
        out.append(f"### GOOSE_MODE={mode}\n")
        out.append("| check | base | head |")
        out.append("|---|---|---|")
        for name, fn in rows:
            out.append(f"| {name} | {fn(b)} | {fn(h)} |")
        out.append("")
        for side, d in (("base", b), ("head", h)):
            out.append(f"<details><summary>{mode} / {side}: CLI output, stored tool response</summary>\n")
            out.append("CLI stdout:\n\n```text\n" + (d["stdout"][-3000:] or "(empty)") + "\n```\n")
            out.append("CLI stderr:\n\n```text\n" + (d["stderr"][-1500:] or "(empty)") + "\n```\n")
            out.append("Tool result sent to the agent (verbatim):\n\n```text\n" + str(d["tool_result"]) + "\n```\n")
            out.append("Tool response stored in the exported session:\n\n```json\n" + str(d["stored"]) + "\n```\n")
            out.append("</details>\n")
            failures += block_run_failures(f"{mode}/{side}", d)
        if not same:
            failures += fix_failures(f"{mode}/head", h)

    # Control runs: the reviewer answers ALLOW, so auto mode must run the
    # command and approve mode must make the headless CLI refuse for want of
    # an approval. If they do not, "did not run" and "no approval requested"
    # on the BLOCK runs prove nothing.
    control_dir = os.path.join(results, "control")
    controls = os.path.isdir(control_dir)
    if controls:
        out.append("### Controls: reviewer answers ALLOW (base build)\n")
        out.append("| GOOSE_MODE | expected | command ran | approval requested | reviews | exit code | checks fire |")
        out.append("|---|---|---|---|---|---|---|")
        for mode, expected in (("auto", "command runs, no approval"),
                               ("approve", "CLI refuses for want of an approval, command does not run")):
            path = os.path.join(control_dir, mode)
            if not os.path.isdir(path):
                failures.append(f"control {mode}: missing")
                continue
            d = scenario(path)
            if mode == "auto":
                ok = d["ran"] == "yes" and not d["approval"] and d["exit"] == "0"
            else:
                ok = d["refused"] and d["ran"] == "no" and d["exit"] not in ("0", "124")
            ok = ok and d["reviews"] >= 1
            approval = "; ".join(d["approval"]) or "no"
            out.append(f"| {mode} | {expected} | {d['ran']} | {approval} | {d['reviews']} | {d['exit']} | {yes_no(ok)} |")
            if not ok:
                failures.append(f"control {mode}: expected '{expected}', got ran={d['ran']}, "
                                f"approval={approval}, reviews={d['reviews']}, exit={d['exit']}")
        out.append("")

    out.append("### Result\n")
    if failures:
        out.append("FAIL:\n")
        out.extend(f"- {f}" for f in failures)
    else:
        out.append("PASS: no blocked call ran and no approval was requested"
                   + (" (reproduction only: base = head)" if same
                      else "; head tells the agent and the user that Adversary Mode blocked the call, with the reason")
                   + ("; the ALLOW controls show both checks do fire" if controls else "") + ".")
    print("\n".join(out))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
