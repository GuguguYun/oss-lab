/**
 * Probe target for scripts/mcp-ts/probe.mjs: one McpServer with a tool of each
 * kind, a resource, a prompt with a completable argument and logging, served
 * over stdio (serveStdio) or HTTP (createMcpHandler, stateless legacy + modern).
 * Copied into examples/tools/ of the SDK checkout and run with tsx.
 */
import { createServer } from 'node:http';

import { serve } from '@hono/node-server';
import { completable, createMcpHandler, McpServer } from '@modelcontextprotocol/server';
import { serveStdio } from '@modelcontextprotocol/server/stdio';
import * as z from 'zod/v4';

void createServer;

function buildServer(): McpServer {
    const server = new McpServer({ name: 'probe', version: '1.0.0' }, { capabilities: { logging: {}, completions: {} } });
    server.registerTool(
        'add',
        { description: 'add', inputSchema: z.object({ a: z.number(), b: z.number() }), outputSchema: z.object({ sum: z.number() }) },
        async ({ a, b }) => ({ content: [{ type: 'text', text: String(a + b) }], structuredContent: { sum: a + b } })
    );
    server.registerTool('noargs', { description: 'no input schema' }, async () => ({ content: [{ type: 'text', text: 'ok' }] }));
    server.registerTool(
        'badout',
        { description: 'returns structured content that violates its outputSchema', inputSchema: z.object({}), outputSchema: z.object({ n: z.number() }) },
        async () => ({ content: [{ type: 'text', text: 'x' }], structuredContent: { n: 'not a number' } as unknown as { n: number } })
    );
    server.registerTool('throws', { description: 'throws', inputSchema: z.object({}) }, async () => {
        throw new Error('boom');
    });
    server.registerTool(
        'slow',
        { description: 'sleeps, reports progress, honours cancellation', inputSchema: z.object({ ms: z.number().int(), steps: z.number().int().default(5) }) },
        async ({ ms, steps }, ctx) => {
            const token = ctx.mcpReq._meta?.progressToken;
            let done = 0;
            for (let i = 0; i < steps; i++) {
                if (ctx.mcpReq.signal.aborted) break;
                await new Promise(r => setTimeout(r, ms / steps));
                done++;
                if (token !== undefined) {
                    await ctx.mcpReq.notify({ method: 'notifications/progress', params: { progressToken: token, progress: done, total: steps } });
                }
            }
            return { content: [{ type: 'text', text: `done ${done} aborted=${ctx.mcpReq.signal.aborted}` }] };
        }
    );
    server.registerTool('heap', { description: 'gc, then heapUsed', inputSchema: z.object({}) }, async () => {
        const g = (globalThis as { gc?: () => void }).gc;
        g?.();
        g?.();
        return { content: [{ type: 'text', text: String(process.memoryUsage().heapUsed) }] };
    });
    server.registerResource('cfg', 'config://app', { mimeType: 'application/json' }, async uri => ({
        contents: [{ uri: uri.href, mimeType: 'application/json', text: '{}' }]
    }));
    server.registerPrompt(
        'greet',
        { description: 'greet', argsSchema: z.object({ name: completable(z.string(), v => ['alice', 'bob'].filter(n => n.startsWith(v))) }) },
        async ({ name }) => ({ messages: [{ role: 'user', content: { type: 'text', text: `hi ${name}` } }] })
    );
    return server;
}

const mode = process.argv[2] ?? 'stdio';
if (mode === 'stdio') {
    void serveStdio(buildServer);
} else {
    const port = Number(process.argv[3] ?? 18900);
    const handler = createMcpHandler(buildServer);
    serve({ fetch: (req: Request) => handler.fetch(req), hostname: '127.0.0.1', port }, () => {
        console.error(`listening ${port}`);
    });
}
