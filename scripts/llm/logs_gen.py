#!/usr/bin/env python3
"""Build an llm logs.db with varied content, for comparing `llm logs` output.

Run with the python of a venv that has llm, llm-echo and scripts/llm/rich_plugin
installed, with LLM_USER_PATH pointing at an empty directory and the fake
OpenAI server (scripts/client11/fake_openai.py) listening on --port.

Contents:
  --rich K   K rounds of CLI prompts covering system prompts, options,
             attachments (path, stdin content), fragments with an alias and
             system fragments, schemas, local tool chains (function tools,
             a failing tool, a tool returning an attachment, toolbox instances),
             server-executed tool calls, reasoning, two-message responses,
             usage details, resolved models, multi-turn conversations, echo
             --functions tools, the OpenAI plugin with a fake server
  --singles N   one-off prompts through the OpenAI plugin (fake server)
  --turns T     one conversation of T turns through the OpenAI plugin
  --legacy L    rows written straight into the pre-0.3x responses tables
"""
import argparse
import json
import os
import pathlib
import sys

ap = argparse.ArgumentParser()
ap.add_argument("--user", required=True)
ap.add_argument("--port", type=int, default=18080)
ap.add_argument("--rich", type=int, default=6)
ap.add_argument("--singles", type=int, default=0)
ap.add_argument("--turns", type=int, default=0)
ap.add_argument("--legacy", type=int, default=5)
a = ap.parse_args()

user = pathlib.Path(a.user)
user.mkdir(parents=True, exist_ok=True)
os.environ["LLM_USER_PATH"] = str(user)
os.environ.pop("OPENAI_API_KEY", None)
(user / "extra-openai-models.yaml").write_text(
    f"- model_id: fake\n  model_name: fake-model\n  api_base: http://127.0.0.1:{a.port}/v1\n  supports_tools: true\n"
)

import llm  # noqa: E402
import sqlite_utils  # noqa: E402
from click.testing import CliRunner  # noqa: E402
from llm.cli import cli  # noqa: E402
from llm.migrations import migrate  # noqa: E402
from llm_lab_rich import PNG  # noqa: E402

files = user / "files"
files.mkdir(exist_ok=True)
(files / "img.png").write_bytes(PNG)
(files / "sound.wav").write_bytes(b"RIFF\x24\x00\x00\x00WAVEfmt " + b"\x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x00\x00\x00\x00")
(files / "doc.pdf").write_bytes(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n")
(files / "frag_long.txt").write_text("The long document. " + "It goes on and on about otters. " * 80)
(files / "frag_short.txt").write_text("A short fragment about badgers.")
(files / "sys_frag.txt").write_text("System fragment: answer like a pirate, briefly, and never mention the weather.")

runner = CliRunner()


def run(*args, input=None):
    result = runner.invoke(cli, list(args), input=input, catch_exceptions=False)
    if result.exit_code != 0:
        sys.exit(f"FAILED llm {' '.join(args)}\n{result.output[-3000:]}")
    return result.output


def spec(**kw):
    return json.dumps(kw)


run("fragments", "set", "longdoc", str(files / "frag_long.txt"))
fn_code = (
    "def demo(x: int) -> str:\n"
    "    'Demo function defined with --functions, its docstring long enough to be condensed.'\n"
    "    return 'demo says ' + str(x * 2)\n"
)
for i in range(a.rich):
    run("-m", "echo", f"plain echo prompt {i}")
    run("-m", "rich", "-s", "Be brief and answer in one line.", "-o", "temperature", "0.5", "-o", "level", str(i), f"system and options {i}")
    run("-m", "rich", "-a", str(files / "img.png"), "-a", str(files / "sound.wav"), f"describe these attachments {i}")
    run("-m", "rich", "-a", str(files / "doc.pdf"), "--at", "-", "image/png", f"a pdf and stdin content {i}", input=PNG)
    run("-m", "rich", "-f", "longdoc", "-f", str(files / "frag_short.txt"), "--sf", str(files / "sys_frag.txt"), f"fragments {i}")
    run("-m", "rich", "--sf", str(files / "sys_frag.txt"), "-s", "And be polite.", f"system fragment again {i}")
    run("-m", "rich", "--schema", "name, age int, note", f"invent a dog {i}")
    run("-m", "rich", "--schema-multi", "name, age int, note", spec(data={"items": [{"name": "a", "age": 1, "note": "n" * 70}, {"name": "b", "age": 2, "note": "m"}]}))
    run("-m", "rich", "-T", "lab_lookup", "-T", "lab_fail",
        spec(tool_calls=[{"name": "lab_lookup", "arguments": {"query": f"term {i}"}}, {"name": "lab_fail", "arguments": {"reason": f"r{i}"}}]))
    run("-m", "rich", "-T", "lab_snapshot", "-T", f'Folder("{files}")', "-T", "Notebook",
        spec(tool_calls=[{"name": "lab_snapshot"}, {"name": "Folder_list_files"}, {"name": "Notebook_add", "arguments": {"key": f"k{i}", "value": "v"}}]))
    run("-m", "rich", "-T", "Notebook", "-T", "lab_lookup", "-T", "lab_snapshot", spec(text=f"tools offered, none called {i}"))
    run("-m", "rich", "-u",
        spec(reasoning="First I think about it, then I answer.", server_tools=[{"name": "web_search", "arguments": {"q": f"otters {i}"}, "output": "Otters are semiaquatic mammals. " * 3}],
             two_messages=True, details=True, resolved=True, code=True))
    run("-m", "rich", "-T", "lab_lookup", spec(server_tools=[{"name": "shell", "arguments": {"cmd": "ls"}, "output": "a\nb"}],
                                               tool_calls=[{"name": "lab_lookup", "arguments": {"query": "mixed"}}]))
    # A conversation, with a tool chain in the middle
    run("-m", "rich", "-s", "Conversation system prompt.", f"conversation {i} starts")
    run("-c", f"conversation {i} second turn")
    run("-c", "-T", "lab_lookup", spec(tool_calls=[{"name": "lab_lookup", "arguments": {"query": f"conv {i}"}}]))
    run("-c", "-f", str(files / "frag_short.txt"), f"conversation {i} with a fragment")
    run("-c", spec(text=f"conversation {i} ends", code=True))
    run("-m", "echo", "--functions", fn_code, spec(tool_calls=[{"name": "demo", "arguments": {"x": i}}]))
    run("-m", "fake", f"through the OpenAI plugin {i}")

db = sqlite_utils.Database(user / "logs.db")
migrate(db)

if a.singles or a.turns:
    m = llm.get_model("fake")
    for i in range(a.singles):
        r = m.prompt(f"single prompt {i} " + "lorem ipsum " * 30)
        r.text()
        r.log_to_db(db)
    c = m.conversation()
    for i in range(a.turns):
        r = c.prompt(f"convo turn {i} " + "lorem ipsum " * 30)
        r.text()
        r.log_to_db(db)

# Legacy rows: what versions before the message store wrote
import ulid  # noqa: E402

for i in range(a.legacy):
    rid = str(ulid.ULID()).lower()
    cid = f"legacyconv{i:02d}"
    db["conversations"].insert({"id": cid, "name": f"legacy conversation {i}", "model": "legacy-model"}, ignore=True)
    db["responses"].insert(
        {
            "id": rid,
            "model": "legacy-model",
            "prompt": f"legacy prompt {i}",
            "system": "legacy system" if i % 2 else None,
            "prompt_json": None,
            "options_json": json.dumps({"temperature": 0.1}) if i % 2 else "{}",
            "response": f"legacy response {i}\n\n```\ncode {i}\n```",
            "response_json": json.dumps({"id": f"chatcmpl-{i}"}),
            "conversation_id": cid,
            "duration_ms": 100 + i,
            "datetime_utc": f"2024-01-0{1 + i % 9}T00:00:00.000000",
            "input_tokens": 5,
            "output_tokens": 7,
        },
        alter=True,
    )
    if i % 2 == 0:
        db["attachments"].insert({"id": f"legacyatt{i}", "type": "image/png", "path": f"/tmp/legacy{i}.png", "url": None, "content": None}, ignore=True)
        db["prompt_attachments"].insert({"response_id": rid, "attachment_id": f"legacyatt{i}", "order": 0})

print("rows:", {t: db[t].count for t in ("turns", "messages", "parts", "responses", "threads", "turn_tools", "turn_fragments", "tool_instantiations")})
for thread in db.query("select thread_id, count(*) n from turns group by thread_id order by n desc limit 3"):
    print("thread", thread["thread_id"], thread["n"])
