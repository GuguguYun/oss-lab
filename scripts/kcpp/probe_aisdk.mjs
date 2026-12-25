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

fs.writeFileSync(OUT, results.map((r) => JSON.stringify(r)).join("\n") + "\n");
console.log(`${results.filter((r) => r.ok).length}/${results.length} passed`);
