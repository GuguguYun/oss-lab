// VoltAgent overhead against a local fake OpenAI-compatible server (no key, no cost).
// Run where @voltagent/core, ai, @ai-sdk/openai are installed: node bench.mjs <port> <out.md>
import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { performance } from "node:perf_hooks";

const PORT = process.argv[2] || "18080";
const OUT = process.argv[3] || "volt.md";
const BASE = `http://127.0.0.1:${PORT}/v1`;
const md = [];
const med = (xs) => { const s = [...xs].sort((a, b) => a - b); return s[Math.floor(s.length / 2)]; };
const p = (xs, q) => { const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.floor(s.length * q))]; };
const fmt = (xs) => `${med(xs).toFixed(2)} (${p(xs, 0.1).toFixed(2)}–${p(xs, 0.9).toFixed(2)})`;
async function cfg(obj) { await fetch(`http://127.0.0.1:${PORT}/_config`, { method: "POST", body: JSON.stringify(obj) }); }

const imports = [
  ["node -e 0", "0"],
  ["ai + @ai-sdk/openai", "await import('ai'); await import('@ai-sdk/openai')"],
  ["@voltagent/core", "await import('@voltagent/core')"],
];
const imp = {};
for (let r = 0; r < 15; r++) for (const [name, code] of imports) {
  const t = performance.now();
  const res = spawnSync(process.execPath, ["--input-type=module", "-e", code], { stdio: "pipe" });
  if (res.status !== 0) console.error(name, res.stderr.toString().slice(-2000));
  (imp[name] ||= []).push(performance.now() - t);
}
md.push("\n## import cost (new node process, wall ms median (p10–p90), 15 runs)\n", "| import | ms |", "|---|---|");
for (const [name] of imports) md.push(`| ${name} | ${fmt(imp[name])} |`);

const ai = await import("ai");
const { createOpenAI } = await import("@ai-sdk/openai");
const { Agent, Memory, InMemoryStorageAdapter } = await import("@voltagent/core");
const openai = createOpenAI({ baseURL: BASE, apiKey: "fake" });
const model = openai.chat("fake-model");

await cfg({ chunks: 20, delay_ms: 0, ttft_ms: 0 });
const bare = new Agent({ name: "bare", instructions: "You are helpful.", model, memory: false });
const raw = [], vg = [], rawS = [], vgS = [];
for (let i = 0; i < 5; i++) { await ai.generateText({ model, prompt: "hi" }); await bare.generateText("hi"); }
for (let i = 0; i < 200; i++) {
  let t = performance.now(); await ai.generateText({ model, prompt: "hi" }); raw.push(performance.now() - t);
  t = performance.now(); await bare.generateText("hi"); vg.push(performance.now() - t);
  t = performance.now(); { const r = ai.streamText({ model, prompt: "hi" }); for await (const _ of r.textStream) { } } rawS.push(performance.now() - t);
  t = performance.now(); { const r = await bare.streamText("hi"); for await (const _ of r.textStream) { } } vgS.push(performance.now() - t);
}
md.push("\n## one call, 20-piece reply, no memory (ms per call, 200 calls)\n", "| | ai SDK | VoltAgent Agent | extra |", "|---|---|---|---|");
md.push(`| generateText | ${fmt(raw)} | ${fmt(vg)} | ${(med(vg) - med(raw)).toFixed(2)} |`);
md.push(`| streamText | ${fmt(rawS)} | ${fmt(vgS)} | ${(med(vgS) - med(rawS)).toFixed(2)} |`);

md.push("\n## long streamed reply (ms to last piece, 5 runs)\n", "| pieces | ai streamText | Agent.streamText | per extra piece us |", "|---|---|---|---|");
for (const n of [500, 2000, 8000]) {
  await cfg({ chunks: n, chunk_text: "word " });
  const a = [], b = [];
  for (let r = 0; r < 5; r++) {
    let t = performance.now(); { const s = ai.streamText({ model, prompt: "hi" }); for await (const _ of s.textStream) { } } a.push(performance.now() - t);
    t = performance.now(); { const s = await bare.streamText("hi"); for await (const _ of s.textStream) { } } b.push(performance.now() - t);
  }
  md.push(`| ${n} | ${fmt(a)} | ${fmt(b)} | ${((med(b) - med(a)) * 1000 / n).toFixed(1)} |`);
}

await cfg({ chunks: 40, chunk_text: "lorem ipsum ", delay_ms: 0 });
for (const [label, mem] of [["in-memory Memory", () => new Memory({ storage: new InMemoryStorageAdapter() })], ["default memory", () => undefined]]) {
  const m = mem();
  const agent = new Agent({ name: "mem", instructions: "You are helpful.", model, ...(m ? { memory: m } : {}) });
  const times = [];
  const heap0 = process.memoryUsage().heapUsed;
  for (let i = 0; i < 300; i++) {
    const t = performance.now();
    await agent.generateText(`turn ${i}: ` + "lorem ipsum ".repeat(40), { userId: "u1", conversationId: "c1" });
    times.push(performance.now() - t);
  }
  const heap1 = process.memoryUsage().heapUsed;
  md.push(`\n## same conversation, ${label}: ms per turn\n`, "| turns 1–10 | 141–150 | 291–300 | heap growth MB |", "|---|---|---|---|");
  md.push(`| ${fmt(times.slice(0, 10))} | ${fmt(times.slice(140, 150))} | ${fmt(times.slice(290, 300))} | ${((heap1 - heap0) / 1e6).toFixed(1)} |`);
}
writeFileSync(OUT, md.join("\n") + "\n");
console.log(md.join("\n"));
process.exit(0);
