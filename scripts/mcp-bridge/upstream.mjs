// Upstream MCP server for bridge tests (the TypeScript SDK v1, @modelcontextprotocol/sdk).
// usage: node upstream.mjs stdio            serve one session on stdin/stdout
//        node upstream.mjs http PORT        stateful Streamable HTTP at /mcp, legacy SSE at /sse + /messages,
//                                           GET /stats, POST /admin/reset (drop every session: the next request
//                                           on an old session id gets 404), POST /admin/drop-get (end open GET streams)
// env: EVENTS_LOG=file  append one JSON line per event (tool start/abort/finish, session open/close)
import { randomUUID } from 'node:crypto';
import { appendFileSync } from 'node:fs';
import { createServer } from 'node:http';

import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { SSEServerTransport } from '@modelcontextprotocol/sdk/server/sse.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { StreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/streamableHttp.js';
import { CreateMessageResultSchema, ElicitResultSchema, isInitializeRequest } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';

const events = [];
function event(e) {
    const rec = { t: Date.now(), pid: process.pid, ...e };
    events.push(rec);
    if (events.length > 5000) events.shift();
    if (process.env.EVENTS_LOG) {
        try {
            appendFileSync(process.env.EVENTS_LOG, JSON.stringify(rec) + '\n');
        } catch {}
    }
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
const txt = text => ({ content: [{ type: 'text', text }] });

function buildServer(label) {
    const server = new McpServer({ name: 'bridge-upstream', version: '1.0.0' }, { capabilities: { logging: {} } });
    server.registerTool('test_simple_text', { description: 'simple text' }, async () => txt('This is a simple text response for testing.'));
    server.registerTool('test_tool_with_progress', { description: 'progress 0/50/100' }, async (_a, extra) => {
        const token = extra._meta?.progressToken;
        for (const p of [0, 50, 100]) {
            if (token !== undefined) await extra.sendNotification({ method: 'notifications/progress', params: { progressToken: token, progress: p, total: 100 } });
            await sleep(50);
        }
        return txt('Progress tool completed');
    });
    server.registerTool('test_sampling', { description: 'asks the client to sample', inputSchema: { prompt: z.string() } }, async ({ prompt }, extra) => {
        const r = await extra.sendRequest(
            { method: 'sampling/createMessage', params: { messages: [{ role: 'user', content: { type: 'text', text: prompt } }], maxTokens: 50 } },
            CreateMessageResultSchema
        );
        return txt(`LLM response: ${r.content?.text ?? JSON.stringify(r.content)}`);
    });
    server.registerTool('test_elicitation', { description: 'asks the client for input', inputSchema: { message: z.string() } }, async ({ message }, extra) => {
        const r = await extra.sendRequest(
            {
                method: 'elicitation/create',
                params: { message, requestedSchema: { type: 'object', properties: { username: { type: 'string' }, email: { type: 'string' } }, required: ['username'] } }
            },
            ElicitResultSchema
        );
        return txt(`User response: action=${r.action}, content=${JSON.stringify(r.content ?? {})}`);
    });
    server.registerTool('echo', { description: 'returns its text unchanged', inputSchema: { text: z.string() } }, async ({ text }) => txt(text));
    server.registerTool('big', { description: 'returns a text of the given size', inputSchema: { bytes: z.number().int() } }, async ({ bytes }) => {
        const unit = '0123456789abcdef';
        return txt(unit.repeat(Math.ceil(bytes / unit.length)).slice(0, Math.max(0, bytes - 3)) + 'END');
    });
    server.registerTool('progress_burst', { description: 'n progress notifications, then the result', inputSchema: { n: z.number().int() } }, async ({ n }, extra) => {
        const token = extra._meta?.progressToken;
        for (let i = 1; i <= n; i++) {
            if (token !== undefined) await extra.sendNotification({ method: 'notifications/progress', params: { progressToken: token, progress: i, total: n } });
        }
        return txt(`sent ${n} progress, token ${JSON.stringify(token)}`);
    });
    server.registerTool('log_burst', { description: 'n log messages, then the result', inputSchema: { n: z.number().int(), tag: z.string() } }, async ({ n, tag }, extra) => {
        for (let i = 1; i <= n; i++) {
            await extra.sendNotification({ method: 'notifications/message', params: { level: 'info', logger: 'upstream', data: `${tag} log ${i}` } });
        }
        return txt(`sent ${n} logs`);
    });
    server.registerTool('slow', { description: 'waits, honours cancellation', inputSchema: { ms: z.number().int(), tag: z.string() } }, async ({ ms, tag }, extra) => {
        event({ kind: 'start', tag, label, requestId: extra.requestId });
        let aborted = false;
        extra.signal.addEventListener('abort', () => {
            aborted = true;
            event({ kind: 'aborted', tag, label, reason: String(extra.signal.reason?.message ?? extra.signal.reason ?? '') });
        });
        const end = Date.now() + ms;
        while (Date.now() < end && !aborted) await sleep(25);
        event({ kind: aborted ? 'stopped' : 'finished', tag, label });
        return txt(`slow ${tag} ${aborted ? 'aborted' : 'finished'}`);
    });
    server.registerTool('events', { description: 'events seen for a tag', inputSchema: { tag: z.string() } }, async ({ tag }) =>
        txt(JSON.stringify(events.filter(e => e.tag === tag).map(e => ({ kind: e.kind, reason: e.reason, dt: e.t - events.find(x => x.tag === tag).t }))))
    );
    server.registerTool('add_tool', { description: 'registers a new tool (tools/list_changed)', inputSchema: { name: z.string() } }, async ({ name }) => {
        setTimeout(() => {
            try {
                server.registerTool(name, { description: 'added at runtime' }, async () => txt(`hello from ${name}`));
            } catch (e) {
                event({ kind: 'add_tool_error', tag: name, reason: String(e) });
            }
        }, 100);
        return txt(`adding ${name}`);
    });
    return server;
}

const mode = process.argv[2] ?? 'stdio';
if (mode === 'stdio') {
    const server = buildServer('stdio');
    const transport = new StdioServerTransport();
    transport.onclose = () => event({ kind: 'stdio-closed' });
    await server.connect(transport);
    event({ kind: 'stdio-started' });
} else {
    const port = Number(process.argv[3] ?? 18080);
    const http = new Map(); // session id -> { transport, server }
    const sse = new Map();
    const gets = new Set();
    const stats = { opened: 0, closed: 0, deleted: 0, notFound: 0, sseOpened: 0, sseClosed: 0, resets: 0 };
    const readBody = req =>
        new Promise((resolve, reject) => {
            const chunks = [];
            req.on('data', c => chunks.push(c));
            req.on('end', () => {
                const s = Buffer.concat(chunks).toString('utf8');
                if (!s) return resolve(undefined);
                try {
                    resolve(JSON.parse(s));
                } catch (e) {
                    resolve({ __unparsable: s.slice(0, 100) });
                }
            });
            req.on('error', reject);
        });
    const json = (res, code, obj) => {
        res.writeHead(code, { 'content-type': 'application/json' });
        res.end(JSON.stringify(obj));
    };
    createServer(async (req, res) => {
        const url = new URL(req.url, `http://${req.headers.host}`);
        try {
            if (url.pathname === '/stats') return json(res, 200, { ...stats, open: http.size, sseOpen: sse.size, getsOpen: gets.size });
            if (url.pathname === '/admin/reset' && req.method === 'POST') {
                stats.resets++;
                const all = [...http.values()];
                http.clear();
                for (const s of all) await s.server.close().catch(() => {});
                for (const s of sse.values()) await s.server.close().catch(() => {});
                sse.clear();
                return json(res, 200, { dropped: all.length });
            }
            if (url.pathname === '/admin/drop-get' && req.method === 'POST') {
                const n = gets.size;
                for (const r of gets) r.destroy();
                gets.clear();
                return json(res, 200, { dropped: n });
            }
            if (url.pathname === '/mcp') {
                const sid = req.headers['mcp-session-id'];
                if (req.method === 'POST') {
                    const body = await readBody(req);
                    if (sid) {
                        const s = http.get(sid);
                        if (!s) {
                            stats.notFound++;
                            return json(res, 404, { jsonrpc: '2.0', error: { code: -32001, message: 'Session not found' }, id: null });
                        }
                        return await s.transport.handleRequest(req, res, body);
                    }
                    if (!isInitializeRequest(body)) return json(res, 400, { jsonrpc: '2.0', error: { code: -32000, message: 'Bad Request: no session id' }, id: null });
                    const server = buildServer('http');
                    const transport = new StreamableHTTPServerTransport({
                        sessionIdGenerator: () => randomUUID(),
                        onsessioninitialized: id => {
                            http.set(id, { transport, server });
                            stats.opened++;
                            event({ kind: 'session-open', session: id });
                        }
                    });
                    transport.onclose = () => {
                        if (transport.sessionId && http.delete(transport.sessionId)) {
                            stats.closed++;
                            event({ kind: 'session-closed', session: transport.sessionId });
                        }
                    };
                    await server.connect(transport);
                    return await transport.handleRequest(req, res, body);
                }
                if (req.method === 'GET' || req.method === 'DELETE') {
                    const s = sid && http.get(sid);
                    if (!s) {
                        stats.notFound++;
                        return json(res, 404, { jsonrpc: '2.0', error: { code: -32001, message: 'Session not found' }, id: null });
                    }
                    if (req.method === 'DELETE') stats.deleted++;
                    if (req.method === 'GET') {
                        gets.add(res);
                        res.on('close', () => gets.delete(res));
                    }
                    return await s.transport.handleRequest(req, res);
                }
                res.writeHead(405).end();
                return;
            }
            if (url.pathname === '/sse' && req.method === 'GET') {
                const server = buildServer('sse');
                const transport = new SSEServerTransport('/messages', res);
                sse.set(transport.sessionId, { transport, server });
                stats.sseOpened++;
                res.on('close', () => {
                    if (sse.delete(transport.sessionId)) stats.sseClosed++;
                });
                await server.connect(transport);
                return;
            }
            if (url.pathname === '/messages' && req.method === 'POST') {
                const s = sse.get(url.searchParams.get('sessionId'));
                const body = await readBody(req);
                if (!s) return json(res, 404, { error: 'unknown session' });
                return await s.transport.handlePostMessage(req, res, body);
            }
            res.writeHead(404).end();
        } catch (e) {
            console.error('upstream error', e);
            if (!res.headersSent) json(res, 500, { error: String(e) });
        }
    }).listen(port, '127.0.0.1', () => console.error(`upstream listening on ${port}`));
}
