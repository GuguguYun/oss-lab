// Conformance probe for a running KoboldCpp server through the official `openai` Node SDK.
// Usage: node probe_node.mjs <base_url> <out.jsonl>
// The Node SDK's stream helpers (ChatCompletionStream, ResponseStream) rebuild the final
// object from the deltas and throw on malformed streams, which is what JS agent hosts rely on.
import OpenAI from "openai";
import fs from "node:fs";

const BASE = process.argv[2].replace(/\/$/, "");
const OUT = process.argv[3];
const MODEL = "local";
const client = new OpenAI({ baseURL: BASE + "/v1", apiKey: "none", maxRetries: 0, timeout: 300000 });
const results = [];

function rec(check, ok, detail = "") {
  results.push({ check, ok: !!ok, detail: String(detail).slice(0, 600) });
  console.log((ok ? "PASS " : "FAIL ") + check + (detail ? "  " + String(detail).slice(0, 300) : ""));
}
async function run(name, fn) {
  const t0 = Date.now();
  try {
    const r = await fn();
    if (Array.isArray(r)) rec(name, r[0], r[1]);
    else rec(name, r === undefined || r === true);
  } catch (e) {
    rec(name, false, `EXC ${e?.constructor?.name}: ${e?.message}`);
  }
  results[results.length - 1].secs = (Date.now() - t0) / 1000;
}
const msgs = (t) => [{ role: "user", content: t }];
const HELLO = "Write one short sentence about the sea.";
const COUNT = "Count from 1 to 30, separated by commas. Output only the numbers.";
const WEATHER = {
  type: "function",
  function: {
    name: "get_weather",
    description: "Get the current weather for a city",
    parameters: { type: "object", properties: { city: { type: "string" } }, required: ["city"] },
  },
};

await run("node_chat_stream_usage", async () => {
  const s = await client.chat.completions.create({
    model: MODEL, messages: msgs(HELLO), max_tokens: 40, temperature: 0, stream: true,
    stream_options: { include_usage: true },
  });
  const ids = new Set(); let usage = null; const fins = []; let text = "";
  for await (const ch of s) {
    ids.add(ch.id);
    if (ch.usage) usage = ch.usage;
    for (const c of ch.choices) { if (c.finish_reason) fins.push(c.finish_reason); text += c.delta?.content ?? ""; }
  }
  const ok = ids.size === 1 && fins.length === 1 && usage && usage.total_tokens === usage.prompt_tokens + usage.completion_tokens;
  return [ok, `ids=${ids.size} fins=${JSON.stringify(fins)} usage=${JSON.stringify(usage)} text=${JSON.stringify(text)}`];
});

await run("node_chat_stream_helper", async () => {
  const s = client.chat.completions.stream({ model: MODEL, messages: msgs(COUNT), max_tokens: 5, temperature: 0 });
  const final = await s.finalChatCompletion();
  const c = final.choices[0];
  return [c.finish_reason === "length", `finish=${c.finish_reason} content=${JSON.stringify(c.message.content)}`];
});

await run("node_tools_stream_helper", async () => {
  const s = client.chat.completions.stream({
    model: MODEL, messages: msgs("What is the weather in Paris?"), tools: [WEATHER], tool_choice: "required",
    max_tokens: 120, temperature: 0,
  });
  const final = await s.finalChatCompletion();
  const c = final.choices[0];
  const tc = c.message.tool_calls?.[0];
  let args = null; try { args = JSON.parse(tc?.function?.arguments ?? ""); } catch {}
  const ok = tc && tc.id && tc.function.name === "get_weather" && args && "city" in args && c.finish_reason === "tool_calls";
  return [ok, `finish=${c.finish_reason} tool_calls=${JSON.stringify(c.message.tool_calls)} content=${JSON.stringify(c.message.content)}`];
});

await run("node_completions_stream", async () => {
  const s = await client.completions.create({ model: MODEL, prompt: "1, 2, 3, 4,", max_tokens: 6, temperature: 0, stream: true });
  const fins = []; let text = "";
  for await (const ch of s) for (const c of ch.choices) { if (c.finish_reason) fins.push(c.finish_reason); text += c.text ?? ""; }
  return [fins.length === 1 && fins[0] === "length", `fins=${JSON.stringify(fins)} text=${JSON.stringify(text)}`];
});

await run("node_responses_stream", async () => {
  const s = client.responses.stream({ model: MODEL, input: HELLO, max_output_tokens: 40, temperature: 0 });
  const types = [];
  for await (const ev of s) types.push(ev.type);
  const final = await s.finalResponse();
  return [final.status === "completed" && !!final.output_text, `status=${final.status} last=${types.at(-1)} text=${JSON.stringify(final.output_text)}`];
});

await run("node_abort_stream", async () => {
  const t0 = Date.now();
  await client.chat.completions.create({ model: MODEL, messages: msgs("Say OK."), max_tokens: 4, temperature: 0 });
  const base = (Date.now() - t0) / 1000;
  const s = await client.chat.completions.create({
    model: MODEL, messages: msgs("Write a very long story about a dragon. At least 2000 words."), max_tokens: 600,
    temperature: 0.7, stream: true,
  });
  let n = 0;
  for await (const ch of s) { if (++n >= 5) break; } // breaking out aborts the request in the Node SDK
  const t1 = Date.now();
  await client.chat.completions.create({ model: MODEL, messages: msgs("Say OK."), max_tokens: 4, temperature: 0 });
  const after = (Date.now() - t1) / 1000;
  return [after < Math.max(5, base * 5), `baseline ${base.toFixed(2)}s, next request after breaking out of the stream ${after.toFixed(2)}s`];
});

fs.writeFileSync(OUT, results.map((r) => JSON.stringify(r)).join("\n") + "\n");
console.log(`${results.filter((r) => r.ok).length}/${results.length} passed`);
