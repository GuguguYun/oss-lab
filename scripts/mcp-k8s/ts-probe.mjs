// TS SDK v1 client against an HTTP MCP server (Streamable HTTP at .../mcp, SSE at .../sse).
// usage: node ts-probe.mjs SCENARIO URL ROUNDS     prints one JSON line
//   burst: one client; each round sends tools/list, prompts/list, resources/list, 2x resources/read
//          (these await the Kubernetes API), 2x tools/call ping and tools/list at once (what hosts do
//          after initialize, or for parallel tool calls)
//   two:   two clients at the same time, each ROUNDS x (tools/list, tools/call ping, resources/read) in sequence
//   join:  client 1 connects and lists; client 2 connects; both list; client 1 leaves; client 2 lists 3 times
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { SSEClientTransport } from '@modelcontextprotocol/sdk/client/sse.js';

const [scenario, url, roundsArg] = process.argv.slice(2);
const rounds = Number(roundsArg || 10);
const opts = { timeout: 15000 };
const ok = {}, failed = {}, samples = new Set();
const note = (name, p) => p.then(
    r => { ok[name] = (ok[name] ?? 0) + 1; return r; },
    e => { failed[name] = (failed[name] ?? 0) + 1; samples.add(String(e?.message ?? e).replace(/\s+/g, ' ').slice(0, 110)); });
const deadline = (p, ms, what) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(`${what}: no answer in ${ms} ms`)), ms))]);

async function connect() {
    const u = new URL(url);
    const transport = u.pathname.endsWith('/sse') ? new SSEClientTransport(u) : new StreamableHTTPClientTransport(u);
    const client = new Client({ name: 'ts-probe', version: '0' });
    client.onerror = e => samples.add('onerror: ' + String(e?.message ?? e).replace(/\s+/g, ' ').slice(0, 100));
    await deadline(client.connect(transport), 10000, 'connect');
    return client;
}
const ping = c => c.callTool({ name: 'ping', arguments: {} }, undefined, opts);
const read = (c, uri) => c.readResource({ uri }, opts);
const steps = [];
const step = async (name, fn) => {
    try { await fn(); steps.push(`${name}:ok`); } catch (e) { steps.push(`${name}:FAIL`); samples.add(`${name}: ` + String(e?.message ?? e).replace(/\s+/g, ' ').slice(0, 100)); }
};

const clients = [];
try {
    if (scenario === 'burst') {
        const c = await connect(); clients.push(c);
        for (let r = 0; r < rounds; r++) {
            await Promise.all([
                note('tools/list', c.listTools(undefined, opts)),
                note('prompts/list', c.listPrompts(undefined, opts)),
                note('resources/list', c.listResources(undefined, opts)),
                note('resources/read', read(c, 'k8s://default/pods')),
                note('resources/read', read(c, 'k8s://namespaces')),
                note('tools/call ping', ping(c)),
                note('tools/call ping', ping(c)),
                note('tools/list', c.listTools(undefined, opts)),
            ]);
        }
    } else if (scenario === 'two') {
        const [a, b] = await Promise.all([connect(), connect()]); clients.push(a, b);
        const loop = async c => { for (let r = 0; r < rounds; r++) {
            await note('tools/list', c.listTools(undefined, opts));
            await note('tools/call ping', ping(c));
            await note('resources/read', read(c, 'k8s://namespaces'));
        } };
        await Promise.all([loop(a), loop(b)]);
    } else if (scenario === 'join') {
        let a, b;
        await step('c1 connect', async () => { a = await connect(); clients.push(a); });
        await step('c1 list', () => a.listTools(undefined, opts));
        await step('c2 connect', async () => { b = await connect(); clients.push(b); });
        await step('c1 list', () => a.listTools(undefined, opts));
        await step('c2 list', () => b.listTools(undefined, opts));
        await step('c1 leaves', () => a.close());
        for (let i = 0; i < 3; i++) await step('c2 list', () => b.listTools(undefined, opts));
    }
} catch (e) {
    samples.add('scenario: ' + String(e?.message ?? e).replace(/\s+/g, ' ').slice(0, 110));
}
const sum = o => Object.values(o).reduce((x, y) => x + y, 0);
console.log(JSON.stringify({ ok: sum(ok), failed: sum(failed), failedBy: failed, steps, samples: [...samples].slice(0, 3) }));
await Promise.all(clients.map(c => deadline(c.close(), 3000, 'close').catch(() => {})));
process.exit(0);
