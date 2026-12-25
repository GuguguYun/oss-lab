// LangChain.js overhead against a local fake OpenAI-compatible server (no key, no cost).
// Run from a directory where langchain, @langchain/openai, @langchain/langgraph and openai are installed:
//   node bench.mjs <port> <out.md>
import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { performance } from "node:perf_hooks";

const PORT = process.argv[2] || "18080";
const OUT = process.argv[3] || "lc.md";
const BASE = `http://127.0.0.1:${PORT}/v1`;
const md = [];
const med = (xs) => { const s = [...xs].sort((a, b) => a - b); return s[Math.floor(s.length / 2)]; };
const p = (xs, q) => { const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.floor(s.length * q))]; };
const fmt = (xs) => `${med(xs).toFixed(2)} (${p(xs, 0.1).toFixed(2)}–${p(xs, 0.9).toFixed(2)})`;
async function cfg(obj) { await fetch(`http://127.0.0.1:${PORT}/_config`, { method: "POST", body: JSON.stringify(obj) }); }

// A. import cost
const imports = [
  ["node -e 0", "0"],
  ["openai", "await import('openai')"],
  ["@langchain/core chat_models", "await import('@langchain/core/language_models/chat_models')"],
  ["@langchain/openai", "await import('@langchain/openai')"],
  ["langchain (createAgent)", "await import('langchain')"],
  ["@langchain/langgraph", "await import('@langchain/langgraph')"],
];
const imp = {};
for (let r = 0; r < 15; r++) for (const [name, code] of imports) {
  const t = performance.now();
  const res = spawnSync(process.execPath, ["--input-type=module", "-e", code], { stdio: "pipe" });
  if (res.status !== 0) { console.error(name, res.stderr.toString()); }
  (imp[name] ||= []).push(performance.now() - t);
}
md.push("\n## import cost (new node process, wall ms median (p10–p90), 15 runs)\n", "| import | ms |", "|---|---|");
for (const [name] of imports) md.push(`| ${name} | ${fmt(imp[name])} |`);

const { default: OpenAI } = await import("openai");
const { ChatOpenAI } = await import("@langchain/openai");
const { createAgent, tool } = await import("langchain");
const { MemorySaver } = await import("@langchain/langgraph");
const { z } = await import("zod");

const raw = new OpenAI({ apiKey: "fake", baseURL: BASE });
const lc = new ChatOpenAI({ model: "fake-model", apiKey: "fake", configuration: { baseURL: BASE }, useResponsesApi: false, maxRetries: 0 });

// B. per-call overhead, 20-piece reply
await cfg({ chunks: 20, delay_ms: 0, ttft_ms: 0 });
const callRaw = [], callLc = [], strRaw = [], strLc = [];
for (let i = 0; i < 5; i++) { await raw.chat.completions.create({ model: "fake-model", messages: [{ role: "user", content: "hi" }] }); await lc.invoke("hi"); }
for (let i = 0; i < 200; i++) {
  let t = performance.now();
  await raw.chat.completions.create({ model: "fake-model", messages: [{ role: "user", content: "hi" }] });
  callRaw.push(performance.now() - t);
  t = performance.now();
  await lc.invoke("hi");
  callLc.push(performance.now() - t);
  t = performance.now();
  const s = await raw.chat.completions.create({ model: "fake-model", stream: true, messages: [{ role: "user", content: "hi" }] });
  for await (const _ of s) { }
  strRaw.push(performance.now() - t);
  t = performance.now();
  for await (const _ of await lc.stream("hi")) { }
  strLc.push(performance.now() - t);
}
md.push("\n## one call, 20-piece reply, fake answers at once (ms per call, 200 calls)\n", "| | openai SDK | ChatOpenAI | extra |", "|---|---|---|---|");
md.push(`| invoke | ${fmt(callRaw)} | ${fmt(callLc)} | ${(med(callLc) - med(callRaw)).toFixed(2)} |`);
md.push(`| stream | ${fmt(strRaw)} | ${fmt(strLc)} | ${(med(strLc) - med(strRaw)).toFixed(2)} |`);

// C. long streams
md.push("\n## long streamed reply (ms from request to last piece, 5 runs each, fake sends pieces back to back)\n", "| pieces | openai SDK | ChatOpenAI.stream | ChatOpenAI.invoke(streaming) | per extra piece us (stream) |", "|---|---|---|---|---|");
const lcStreaming = new ChatOpenAI({ model: "fake-model", apiKey: "fake", configuration: { baseURL: BASE }, useResponsesApi: false, streaming: true, maxRetries: 0 });
for (const n of [500, 2000, 8000, 20000]) {
  await cfg({ chunks: n, chunk_text: "word " });
  const a = [], b = [], c = [];
  for (let r = 0; r < 5; r++) {
    let t = performance.now();
    const s = await raw.chat.completions.create({ model: "fake-model", stream: true, messages: [{ role: "user", content: "hi" }] });
    for await (const _ of s) { }
    a.push(performance.now() - t);
    t = performance.now();
    for await (const _ of await lc.stream("hi")) { }
    b.push(performance.now() - t);
    t = performance.now();
    await lcStreaming.invoke("hi");
    c.push(performance.now() - t);
  }
  md.push(`| ${n} | ${fmt(a)} | ${fmt(b)} | ${fmt(c)} | ${((med(b) - med(a)) * 1000 / n).toFixed(1)} |`);
}

// D. agent turns with a checkpointer (state kept by LangGraph)
await cfg({ chunks: 40, chunk_text: "lorem ipsum ", delay_ms: 0 });
const echo = tool(async ({ text }) => text, { name: "echo", description: "echo text", schema: z.object({ text: z.string() }) });
for (const [label, opts] of [["MemorySaver", { checkpointer: new MemorySaver() }], ["no checkpointer (caller keeps history)", {}]]) {
  const agent = createAgent({ model: lc, tools: [echo], ...opts });
  const times = [];
  let history = [];
  const heap0 = process.memoryUsage().heapUsed;
  for (let i = 0; i < 300; i++) {
    const msg = { role: "user", content: `turn ${i}: ` + "lorem ipsum ".repeat(40) };
    const t = performance.now();
    if (opts.checkpointer) {
      await agent.invoke({ messages: [msg] }, { configurable: { thread_id: "t1" } });
    } else {
      const r = await agent.invoke({ messages: [...history, msg] });
      history = r.messages;
    }
    times.push(performance.now() - t);
  }
  const heap1 = process.memoryUsage().heapUsed;
  md.push(`\n## agent turns, ${label}: ms per turn\n`, "| turns 1–10 | 141–150 | 291–300 | heap growth MB |", "|---|---|---|---|");
  md.push(`| ${fmt(times.slice(0, 10))} | ${fmt(times.slice(140, 150))} | ${fmt(times.slice(290, 300))} | ${((heap1 - heap0) / 1e6).toFixed(1)} |`);
}

writeFileSync(OUT, md.join("\n") + "\n");
console.log(md.join("\n"));
process.exit(0);
