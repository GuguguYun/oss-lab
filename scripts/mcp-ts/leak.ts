/**
 * Retained-heap probe for the MCP TypeScript SDK. Runs N requests of one kind
 * and prints the heap used after a forced GC, on the client and (via the
 * `heap` tool) on the server, at each checkpoint. A count that keeps growing
 * with N is retained per request.
 *
 * usage (from examples/tools, NODE_OPTIONS=--expose-gc):
 *   tsx leak.ts stdio KIND N...        client over stdio to probe-server.ts
 *   tsx leak.ts http KIND N...         createMcpHandler in process, fetch() per request
 * KIND: ok | progress | iserror | unknown | abort | timeout | list | ping
 */
import { writeHeapSnapshot } from 'node:v8';

import { Client } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { createMcpHandler, McpServer } from '@modelcontextprotocol/server';
import * as z from 'zod/v4';

const [, , mode, kind, ...ns] = process.argv;
const checkpoints = ns.map(Number);
const gc = (globalThis as { gc?: () => void }).gc ?? (() => {});
const heap = () => {
    gc();
    gc();
    return process.memoryUsage().heapUsed;
};

async function one(client: Client, i: number) {
    switch (kind) {
        case 'ok':
            return client.callTool({ name: 'add', arguments: { a: i, b: 1 } });
        case 'progress':
            return client.callTool({ name: 'slow', arguments: { ms: 0, steps: 2 } }, { onprogress: () => {} });
        case 'iserror':
            return client.callTool({ name: 'add', arguments: { a: 'x', b: 1 } });
        case 'unknown':
            return client.callTool({ name: 'nope', arguments: {} }).catch(() => {});
        case 'abort': {
            const ac = new AbortController();
            const p = client.callTool({ name: 'slow', arguments: { ms: 50, steps: 1 } }, { signal: ac.signal }).catch(() => {});
            setTimeout(() => ac.abort(), 1);
            return p;
        }
        case 'timeout':
            return client.callTool({ name: 'slow', arguments: { ms: 30, steps: 1 } }, { timeout: 5 }).catch(() => {});
        case 'list':
            return client.listTools();
        case 'ping':
            return client.ping();
    }
}

async function serverHeap(client: Client): Promise<number> {
    const r = await client.callTool({ name: 'heap', arguments: {} });
    return Number((r.content?.[0] as { text: string }).text);
}

if (mode === 'stdio') {
    const client = new Client({ name: 'leak', version: '0' }, { versionNegotiation: { mode: process.env.ERA === 'modern' ? 'auto' : 'legacy' } });
    await client.connect(
        new StdioClientTransport({
            command: './node_modules/.bin/tsx',
            args: ['probe-server.ts', 'stdio'],
            env: { ...process.env, NODE_OPTIONS: '--expose-gc' } as Record<string, string>
        })
    );
    let done = 0;
    console.log(`| ${kind} | requests | client heap MB | server heap MB |`);
    console.log('|---|---|---|---|');
    for (const target of checkpoints) {
        while (done < target) {
            const batch = [];
            for (let k = 0; k < 50 && done < target; k++, done++) batch.push(one(client, done));
            await Promise.all(batch);
        }
        await new Promise(r => setTimeout(r, 200));
        console.log(`| ${kind} | ${done} | ${(heap() / 1e6).toFixed(2)} | ${((await serverHeap(client)) / 1e6).toFixed(2)} |`);
    }
    if (process.env.SNAPSHOT) console.error('client snapshot ' + writeHeapSnapshot());
    await client.close();
} else {
    // In-process: every request is a fresh fetch() through createMcpHandler (stateless legacy path).
    const build = () => {
        const s = new McpServer({ name: 'p', version: '1' });
        s.registerTool('add', { inputSchema: z.object({ a: z.number(), b: z.number() }) }, async ({ a, b }) => ({
            content: [{ type: 'text', text: String(a + b) }]
        }));
        return s;
    };
    const handler = createMcpHandler(build);
    const H = { 'content-type': 'application/json', accept: 'application/json, text/event-stream', 'mcp-protocol-version': '2025-11-25' };
    const body = (i: number) =>
        kind === 'list'
            ? { jsonrpc: '2.0', id: i, method: 'tools/list' }
            : kind === 'iserror'
              ? { jsonrpc: '2.0', id: i, method: 'tools/call', params: { name: 'add', arguments: { a: 'x' } } }
              : { jsonrpc: '2.0', id: i, method: 'tools/call', params: { name: 'add', arguments: { a: i, b: 1 } } };
    let done = 0;
    console.log(`| http ${kind} | requests | heap MB |`);
    console.log('|---|---|---|');
    for (const target of checkpoints) {
        while (done < target) {
            const batch = [];
            for (let k = 0; k < 50 && done < target; k++, done++) {
                batch.push(
                    handler
                        .fetch(new Request('http://127.0.0.1/mcp', { method: 'POST', headers: H, body: JSON.stringify(body(done)) }))
                        .then(r => r.text())
                );
            }
            await Promise.all(batch);
        }
        await new Promise(r => setTimeout(r, 200));
        console.log(`| http ${kind} | ${done} | ${(heap() / 1e6).toFixed(2)} |`);
    }
    if (process.env.SNAPSHOT) console.error('snapshot ' + writeHeapSnapshot());
}
process.exit(0);
