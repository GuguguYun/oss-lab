"""Test-only llm plugin used to build varied log databases (no network, no key).

Model "rich": the last line of the prompt may be a JSON spec:
  {"text": ..., "reasoning": ..., "tool_calls": [{"name", "arguments"}],
   "server_tools": [{"name", "arguments", "output"}], "two_messages": true,
   "details": true, "resolved": true, "code": true, "data": {...}}
It streams reasoning, server-executed tool calls with their results, local
tool calls and text, sets usage (optionally with details), a resolved model
id and a response_json payload that echoes the text and the tool
descriptions, so stored payloads are condensed against both.

Tools: lab_lookup, lab_fail (raises), lab_snapshot (returns an attachment),
toolboxes Notebook() and Folder(path).
"""

import json
import pathlib
from typing import Optional

import llm
from llm.parts import StreamEvent
from pydantic import Field

PNG = bytes.fromhex(
    "89504e470d0a1a0a0000000d4948445200000001000000010806000000"
    "1f15c4890000000d49444154789c6360f8cfc0f01f0005000201e2"
    "21bc330000000049454e44ae426082"
)


def _spec(text):
    last = (text or "").strip().splitlines()[-1:] or [""]
    if last[0].startswith("{"):
        try:
            return json.loads(last[0])
        except ValueError:
            pass
    return {}


class Rich(llm.Model):
    model_id = "rich"
    can_stream = True
    supports_schema = True
    supports_tools = True
    attachment_types = frozenset({"image/png", "audio/wav", "application/pdf"})

    class Options(llm.Options):
        temperature: Optional[float] = Field(default=None, description="Sampling temperature")
        level: Optional[int] = Field(default=None, description="Level of detail")

    def execute(self, prompt, stream, response, conversation):
        spec = _spec(prompt.prompt)
        if prompt.schema:
            reply = json.dumps(spec.get("data") or {"name": "Cleo", "age": 3, "note": "x" * 70})
        elif prompt.tool_results:
            reply = "Tool results: " + "; ".join(
                f"{r.name}={str(r.output)[:40]}" for r in prompt.tool_results
            )
        else:
            reply = spec.get("text") or "Answer to: " + " ".join((prompt.prompt or "").split())[-120:]
        if spec.get("code"):
            reply += "\n\n```python\nprint('first')\n```\n\nand\n\n```sh\necho last\n```\n"
        if spec.get("reasoning"):
            yield StreamEvent(type="reasoning", chunk=spec["reasoning"])
        for i, tool in enumerate(spec.get("server_tools") or []):
            call_id = f"srv_{i}"
            yield StreamEvent(type="tool_call_name", chunk=tool["name"], tool_call_id=call_id, server_executed=True)
            yield StreamEvent(
                type="tool_call_args",
                chunk=json.dumps(tool.get("arguments") or {}),
                tool_call_id=call_id,
                server_executed=True,
            )
            yield StreamEvent(
                type="tool_result",
                chunk=tool.get("output", "done"),
                tool_name=tool["name"],
                tool_call_id=call_id,
                server_executed=True,
            )
        for call in spec.get("tool_calls") or []:
            response.add_tool_call(llm.ToolCall(name=call["name"], arguments=call.get("arguments") or {}))
        yield StreamEvent(type="text", chunk=reply, message_index=1 if spec.get("two_messages") else 0)
        response.set_usage(
            input=len((prompt.prompt or "").split()) + 3,
            output=len(reply.split()),
            details={"cached_tokens": 2, "reasoning_tokens": 5} if spec.get("details") else None,
        )
        if spec.get("resolved"):
            response.set_resolved_model("rich-2026-12-01")
        response.response_json = {
            "id": "resp_lab",
            "model": "rich",
            "output": [{"type": "message", "content": [{"type": "output_text", "text": reply}]}],
            "tools": [{"name": t.name, "description": t.description} for t in (prompt.tools or [])],
            "usage": {"input_tokens": 3, "output_tokens": len(reply.split())},
        }


def lab_lookup(query: str) -> str:
    "Look a term up in the lab glossary and return a one line definition of the term found."
    return f"{query}: a word from the glossary, " + "defined at some length. " * 4


def lab_fail(reason: str) -> str:
    "Always fails, so the log records a tool result that carries an exception message."
    raise ValueError(f"lab_fail was asked to fail: {reason}")


def lab_snapshot() -> llm.ToolOutput:
    "Take a snapshot of the lab bench and return it as a PNG image attachment with a caption."
    return llm.ToolOutput(output="snapshot taken", attachments=[llm.Attachment(content=PNG)])


class Notebook(llm.Toolbox):
    "A notebook that keeps short notes in memory for the duration of one conversation."

    _notes = None

    def add(self, key: str, value: str):
        "Store a note under a key, replacing whatever was stored under that key before."
        if self._notes is None:
            self._notes = {}
        self._notes[key] = value
        return "stored"

    def read(self, key: str):
        "Return the note stored under a key, or an empty string when nothing is stored."
        return (self._notes or {}).get(key, "")


class Folder(llm.Toolbox):
    "Lists the files in one folder on disk, given its path when the toolbox is configured."

    def __init__(self, path: str):
        self.path = path

    def list_files(self):
        "Return the names of the files in the configured folder, sorted alphabetically."
        return sorted(p.name for p in pathlib.Path(self.path).glob("*"))


@llm.hookimpl
def register_models(register):
    register(Rich())


@llm.hookimpl
def register_tools(register):
    register(lab_lookup)
    register(lab_fail)
    register(lab_snapshot)
    register(Notebook)
    register(Folder)
