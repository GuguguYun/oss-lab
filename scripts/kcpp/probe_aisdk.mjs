// What the Vercel AI SDK (`ai` + `@ai-sdk/openai`) reports as finishReason against a KoboldCpp server.
// Usage: node probe_aisdk.mjs <base_url> <out.jsonl>
// The same truncated request (max 5 output tokens) goes through the Responses provider and the
// Chat Completions provider; an agent loop built on the AI SDK decides "the answer was cut off"
// only when finishReason is "length".
import { generateText, streamText } from "ai";
import { createOpenAI } from "@ai-sdk/openai";
import fs from "node:fs";

const BASE = process.argv[2].replace(/\/$/, "");
const OUT = process.argv[3];
const provider = createOpenAI({ baseURL: BASE + "/v1", apiKey: "none" });
const results = [];
const COUNT = "Count from 1 to 30, separated by commas. Output only the numbers.";

function rec(check, ok, detail = "") {
  results.push({ check, ok: !!ok, detail: String(detail).slice(0, 600) });
  console.log((ok ? "PASS " : "FAIL ") + check + (detail ? "  " + String(detail).slice(0, 300) : ""));
}
const unified = (fr) => (typeof fr === "object" && fr !== null ? fr.unified ?? JSON.stringify(fr) : fr);

for (const [label, model] of [["responses", provider.responses("local")], ["chat", provider.chat("local")]]) {
  try {
    const r = await generateText({ model, prompt: COUNT, maxOutputTokens: 5, temperature: 0, maxRetries: 0 });
    rec(`aisdk_${label}_generate_truncated`, unified(r.finishReason) === "length",
      `finishReason=${JSON.stringify(r.finishReason)} raw=${JSON.stringify(r.rawFinishReason ?? null)} text=${JSON.stringify(r.text)}`);
  } catch (e) {
    rec(`aisdk_${label}_generate_truncated`, false, `EXC ${e?.constructor?.name}: ${e?.message}`);
  }
  try {
    const s = streamText({ model, prompt: COUNT, maxOutputTokens: 5, temperature: 0, maxRetries: 0 });
    let text = "";
    for await (const t of s.textStream) text += t;
    const fr = await s.finishReason;
    rec(`aisdk_${label}_stream_truncated`, unified(fr) === "length", `finishReason=${JSON.stringify(fr)} text=${JSON.stringify(text)}`);
  } catch (e) {
    rec(`aisdk_${label}_stream_truncated`, false, `EXC ${e?.constructor?.name}: ${e?.message}`);
  }
  try {
    const r = await generateText({ model, prompt: "Say OK.", maxOutputTokens: 64, temperature: 0, maxRetries: 0 });
    rec(`aisdk_${label}_generate_complete`, unified(r.finishReason) === "stop", `finishReason=${JSON.stringify(r.finishReason)} text=${JSON.stringify(r.text)}`);
  } catch (e) {
    rec(`aisdk_${label}_generate_complete`, false, `EXC ${e?.constructor?.name}: ${e?.message}`);
  }
}

// Tool call over a stream: does streamText finish (finishReason resolves) once the server sent the final event?
const { tool, jsonSchema } = await import("ai");
for (const [label, model] of [["responses", provider.responses("local")], ["chat", provider.chat("local")]]) {
  const t0 = Date.now();
  try {
    const tools = {
      get_weather: tool({
        description: "Get the current weather for a city",
        inputSchema: jsonSchema({ type: "object", properties: { city: { type: "string" } }, required: ["city"] }),
      }),
    };
    const s = streamText({ model, prompt: "What is the weather in Paris?", tools, toolChoice: "required",
      maxOutputTokens: 200, temperature: 0, maxRetries: 0 });
    const timeout = new Promise((res) => setTimeout(() => res("__pending__"), 60000));
    const consume = (async () => { for await (const _ of s.fullStream) {} return await s.finishReason; })();
    const fr = await Promise.race([consume, timeout]);
    const secs = ((Date.now() - t0) / 1000).toFixed(1);
    if (fr === "__pending__") {
      rec(`aisdk_${label}_tools_stream_finishes`, false, `streamText still waiting after ${secs} s (finishReason not resolved)`);
    } else {
      const calls = await Promise.race([s.toolCalls, new Promise((res) => setTimeout(() => res(null), 2000))]);
      rec(`aisdk_${label}_tools_stream_finishes`, true, `finished after ${secs} s finishReason=${JSON.stringify(fr)} toolCalls=${JSON.stringify(calls)?.slice(0, 200)}`);
    }
  } catch (e) {
    rec(`aisdk_${label}_tools_stream_finishes`, false, `EXC ${e?.constructor?.name}: ${e?.message}`);
  }
}

fs.writeFileSync(OUT, results.map((r) => JSON.stringify(r)).join("\n") + "\n");
console.log(`${results.filter((r) => r.ok).length}/${results.length} passed`);
process.exit(0); // do not wait for sockets a hung server keeps open
