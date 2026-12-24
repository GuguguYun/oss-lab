// Protocol battery for an MCP bridge, driven by a real client (the TypeScript SDK v1).
// usage: node battery.mjs stdio CMD ARGS...   the bridge speaks stdio to us (its upstream is upstream.mjs over HTTP/SSE)
//        node battery.mjs http URL | sse URL  the bridge serves HTTP / SSE (its upstream is upstream.mjs over stdio)
// env: SCENARIOS (comma list), UPSTREAM_ADMIN (http://127.0.0.1:PORT of an HTTP upstream.mjs, for reset/drop-get/stats),
//      BRIDGE_LABEL (printed), STDERR_DIR (stdio: keep each bridge's stderr there)
// Prints one markdown row per scenario: what was checked, what came back, what the spec / a direct connection gives.
import { spawnSync } from 'node:child_process';
import { mkdirSync, createWriteStream } from 'node:fs';

import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { SSEClientTransport } from '@modelcontextprotocol/sdk/client/sse.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import {
    CreateMessageRequestSchema,
    ElicitRequestSchema,
    LoggingMessageNotificationSchema,
    ToolListChangedNotificationSchema
} from '@modelcontextprotocol/sdk/types.js';

process.on('unhandledRejection', e => console.error('unhandled rejection:', String(e?.message ?? e).slice(0, 200)));
const [, , kind, ...rest] = process.argv;
const ONLY = process.env.SCENARIOS ? process.env.SCENARIOS.split(',').filter(Boolean) : null;
const ADMIN = process.env.UPSTREAM_ADMIN;
const sleep = ms => new Promise(r => setTimeout(r, ms));
const text = r => r?.content?.map(c => c.text ?? c.type).join(' ') ?? '';
const short = (s, n = 160) => String(s).replace(/\s+/g, ' ').slice(0, n);
const rows = [];
const say = (name, checked, got, expect) => {
    const r = `| ${name} | ${checked} | ${String(got).replace(/\|/g, '\\|').replace(/\n/g, ' ').slice(0, 700)} | ${expect} |`;
    rows.push(r);
    console.log(r);
};
let conns = 0;

async function connect(opts = {}) {
    const client = new Client({ name: 'battery', version: '0' }, { capabilities: { sampling: {}, elicitation: {} } });
    const seen = { logs: [], listChanged: 0, errors: [] };
    client.onerror = e => seen.errors.push(short(e?.message ?? e, 120));
    client.setRequestHandler(CreateMessageRequestSchema, async req => {
        if (opts.sampling) return opts.sampling(req);
        await sleep(Math.random() * 200);
        return { role: 'assistant', content: { type: 'text', text: 'echo:' + req.params.messages?.[0]?.content?.text }, model: 'm', stopReason: 'endTurn' };
    });
    client.setRequestHandler(ElicitRequestSchema, async req => {
        await sleep(Math.random() * 200);
        return { action: 'accept', content: { username: req.params.message, email: 'e@example.com' } };
    });
    client.setNotificationHandler(LoggingMessageNotificationSchema, n => seen.logs.push(n.params.data));
    client.setNotificationHandler(ToolListChangedNotificationSchema, () => seen.listChanged++);
    let transport;
    conns++;
    if (kind === 'stdio') {
        transport = new StdioClientTransport({ command: rest[0], args: rest.slice(1), stderr: 'pipe' });
        if (process.env.STDERR_DIR) {
            mkdirSync(process.env.STDERR_DIR, { recursive: true });
            const f = createWriteStream(`${process.env.STDERR_DIR}/conn-${conns}.log`);
            transport.stderr?.pipe(f);
        } else transport.stderr?.resume();
    } else if (kind === 'http') transport = new StreamableHTTPClientTransport(new URL(rest[0]));
    else transport = new SSEClientTransport(new URL(rest[0]));
    await client.connect(transport);
    const close = async () => {
        if (kind === 'http') await transport.terminateSession?.().catch(() => {});
        await client.close().catch(() => {});
    };
    return { client, transport, seen, close };
}
const call = (s, name, args, opts = {}) => s.client.callTool({ name, arguments: args }, undefined, { timeout: 30000, ...opts });
const withTimeout = (p, ms, what) => Promise.race([p, sleep(ms).then(() => { throw new Error(`${what}: no answer after ${ms} ms`); })]);
const admin = async (path, method = 'POST') => {
    if (!ADMIN) return null;
    const r = await fetch(ADMIN + path, { method });
    return r.json();
};

const scenarios = {
    async basic() {
        const s = await connect();
        const tools = await s.client.listTools();
        const r = await call(s, 'test_simple_text', {});
        await s.client.ping();
        say('basic', 'initialize, tools/list, tools/call, ping', `${tools.tools.length} tools; "${short(text(r), 50)}"; ping ok; client errors ${s.seen.errors.length} ${s.seen.errors[0] ?? ''}`, '11 tools, the text, no errors');
        await s.close();
    },

    async unicode() {
        const s = await connect();
        const cases = {
            newline: 'a\nb',
            crlf: 'a\r\nb',
            lsep: 'a b c',
            emoji: '😀🇨🇳中文',
            nul: 'a\u0000b',
            quotes: '"q" \\ \t',
            lone_surrogate_free: 'é'.normalize('NFD'),
            json_like: '{"jsonrpc":"2.0","id":1}\n{"x":1}'
        };
        const bad = [];
        for (const [k, v] of Object.entries(cases)) {
            try {
                const r = await call(s, 'echo', { text: v });
                if (text(r) !== v) bad.push(`${k}: got ${JSON.stringify(text(r)).slice(0, 40)}`);
            } catch (e) {
                bad.push(`${k}: ${short(e.message, 80)}`);
            }
        }
        say('unicode', `echo of ${Object.keys(cases).length} strings (newlines, U+2028/9, emoji, NUL, quotes)`, bad.length ? 'MISMATCH ' + bad.join('; ') : 'all equal', 'all equal');
        await s.close();
    },

    async big() {
        // TypeScript SDK v1 limits: its stdio ReadBuffer takes at most 10 MiB, its HTTP server reads POST bodies up to 4 MB.
        const out = [];
        for (const n of [65536, 1 << 20, 4 << 20, 8 << 20]) {
            const s = await connect();
            const t0 = Date.now();
            try {
                const r = await call(s, 'big', { bytes: n }, { timeout: 60000 });
                const t = text(r);
                out.push(`${n >> 10} KiB result: ${t.length === n && t.endsWith('END') ? 'ok' : 'BAD len ' + t.length} ${Date.now() - t0} ms`);
            } catch (e) {
                out.push(`${n >> 10} KiB result: ERR ${short(e.message, 90)} after ${Date.now() - t0} ms`);
            }
            await s.close();
        }
        for (const n of [1 << 20, 3 << 20]) {
            const s = await connect();
            const t0 = Date.now();
            const v = '\u00e9'.repeat(n / 2);
            try {
                const r = await call(s, 'echo', { text: v }, { timeout: 60000 });
                out.push(`${n >> 10} KiB argument: ${text(r) === v ? 'ok' : 'BAD len ' + text(r).length} ${Date.now() - t0} ms`);
            } catch (e) {
                out.push(`${n >> 10} KiB argument: ERR ${short(e.message, 90)} after ${Date.now() - t0} ms`);
            }
            await s.close();
        }
        say('big', 'results of 64 KiB..8 MiB, arguments of 1 and 3 MiB (UTF-8), each on a fresh connection', out.join('; '), 'all ok');
    },

    async progressOrder() {
        const s = await connect();
        const got = [];
        const r = await call(s, 'progress_burst', { n: 50 }, { onprogress: p => got.push(p.progress) });
        await sleep(500);
        const inOrder = got.every((v, i) => i === 0 || v > got[i - 1]);
        say('progressOrder', '50 progress notifications, then the result', `${got.length} before the result, ${inOrder ? 'in order' : 'OUT OF ORDER ' + got.slice(0, 12).join(',')}; result "${short(text(r), 40)}"; client errors ${s.seen.errors.length} ${s.seen.errors[0] ?? ''}`, '50, in order');
        await s.close();
    },

    async parallel() {
        const s = await connect();
        const t0 = Date.now();
        const res = await Promise.allSettled([...Array(50)].map((_, i) => call(s, 'echo', { text: `p${i}` }).then(r => (text(r) === `p${i}` ? 'own' : 'WRONG ' + text(r)))));
        const tally = {};
        for (const x of res) {
            const k = x.status === 'fulfilled' ? x.value : 'ERR ' + short(x.reason?.message, 60);
            tally[k] = (tally[k] ?? 0) + 1;
        }
        const slow = call(s, 'slow', { ms: 3000, tag: 'hol' });
        await sleep(200);
        const t1 = Date.now();
        await call(s, 'test_simple_text', {});
        const hol = Date.now() - t1;
        await slow;
        say('parallel', '50 parallel echo; a quick call while a 3 s call runs', `${JSON.stringify(tally)} in ${t1 - 200 - t0} ms; quick call took ${hol} ms`, '50 own; quick call not blocked');
        await s.close();
    },

    async logs() {
        const s = await connect();
        let lvl = 'ok';
        try {
            await s.client.setLoggingLevel('debug');
        } catch (e) {
            lvl = 'ERR ' + short(e.message, 60);
        }
        await call(s, 'log_burst', { n: 5, tag: 'L' });
        await sleep(1500);
        say('logs', 'logging/setLevel, then a tool that sends 5 notifications/message', `setLevel ${lvl}; ${s.seen.logs.length} log messages: ${short(s.seen.logs.join(','), 80)}`, '5 messages');
        await s.close();
    },

    async listChanged() {
        const s = await connect();
        const before = (await s.client.listTools()).tools.length;
        await call(s, 'add_tool', { name: 'late_tool' });
        await sleep(3000);
        const after = (await s.client.listTools()).tools.map(t => t.name);
        say('listChanged', 'a tool added at runtime', `notifications/tools/list_changed received ${s.seen.listChanged}x; tools ${before} -> ${after.length}${after.includes('late_tool') ? ' (late_tool listed)' : ''}`, '1x; late_tool listed');
        await s.close();
    },

    async cancel() {
        const s = await connect();
        const tag = 'c' + Date.now();
        const ac = new AbortController();
        const t0 = Date.now();
        const p = call(s, 'slow', { ms: 6000, tag }, { signal: ac.signal });
        await sleep(800);
        ac.abort('user pressed stop');
        const outcome = await p.then(r => 'resolved ' + text(r), e => 'rejected after ' + (Date.now() - t0) + ' ms');
        await sleep(1500);
        let ev = 'n/a';
        try {
            ev = text(await call(s, 'events', { tag }));
        } catch (e) {
            ev = 'ERR ' + e.message;
        }
        say('cancel', 'tools/call of a 6 s tool, cancelled after 0.8 s (notifications/cancelled)', `client: ${outcome}; upstream saw ${short(ev, 200)}`, 'upstream tool aborted within ~1 s');
        await s.close();
    },

    async sampling() {
        const s = await connect();
        let a, b;
        try {
            a = text(await call(s, 'test_sampling', { prompt: 'hello' }));
        } catch (e) {
            a = 'ERR ' + short(e.message, 100);
        }
        try {
            b = text(await call(s, 'test_elicitation', { message: 'who' }));
        } catch (e) {
            b = 'ERR ' + short(e.message, 100);
        }
        say('sampling', 'tool that asks for sampling; tool that asks for elicitation', `sampling: ${short(a, 120)}; elicitation: ${short(b, 120)}`, 'echo:hello; username "who"');
        await s.close();
    },

    async errors() {
        const s = await connect();
        const out = [];
        try {
            const r = await call(s, 'no_such_tool', {});
            out.push(`unknown tool: result isError=${r.isError} "${short(text(r), 60)}"`);
        } catch (e) {
            out.push(`unknown tool: error ${e.code} "${short(e.message, 60)}"`);
        }
        try {
            const r = await call(s, 'echo', { text: 5 });
            out.push(`bad args: result isError=${r.isError} "${short(text(r), 60)}"`);
        } catch (e) {
            out.push(`bad args: error ${e.code} "${short(e.message, 60)}"`);
        }
        try {
            const r = await s.client.request({ method: 'no/such/method', params: {} }, (await import('zod')).z.any());
            out.push(`unknown method: result ${short(JSON.stringify(r), 60)}`);
        } catch (e) {
            out.push(`unknown method: error ${e.code} "${short(e.message, 60)}"`);
        }
        say('errors', 'unknown tool, wrong argument type, unknown method', out.join('; '), 'as a direct connection');
        await s.close();
    },

    async sessionReset() {
        if (!ADMIN) return;
        const s = await connect();
        await call(s, 'test_simple_text', {});
        const st0 = await admin('/stats', 'GET');
        const d = await admin('/admin/reset');
        const out = [];
        for (let i = 0; i < 3; i++) {
            const t0 = Date.now();
            try {
                const r = await withTimeout(call(s, 'test_simple_text', {}, { timeout: 20000 }), 22000, 'call');
                out.push(`call ${i + 1}: ok ${Date.now() - t0} ms`);
            } catch (e) {
                out.push(`call ${i + 1}: ERR ${short(e.message, 80)} after ${Date.now() - t0} ms`);
            }
        }
        const st1 = await admin('/stats', 'GET');
        say('sessionReset', 'upstream forgets the session (next request gets HTTP 404), then 3 calls', `${out.join('; ')}; upstream sessions opened ${st0.opened}->${st1.opened}, 404s ${st0.notFound}->${st1.notFound} (dropped ${d.dropped})`, 'bridge starts a new session; calls succeed');
        await s.close();
    },

    async dropGet() {
        if (!ADMIN) return;
        const s = await connect();
        await call(s, 'test_simple_text', {});
        await sleep(500);
        const g0 = await admin('/stats', 'GET');
        const d = await admin('/admin/drop-get');
        await sleep(3000);
        const g1 = await admin('/stats', 'GET');
        await call(s, 'add_tool', { name: 'after_drop' });
        await sleep(3000);
        say('dropGet', 'upstream ends the GET stream (proxy idle timeout), then a tool is added', `GET streams open ${g0.getsOpen} -> dropped ${d.dropped} -> 3 s later ${g1.getsOpen}; list_changed received ${s.seen.listChanged}x`, 'GET reopened; 1x');
        await s.close();
    },

    async clientGone() {
        if (kind !== 'stdio') return;
        const s = await connect();
        const tag = 'g' + Date.now();
        await call(s, 'test_simple_text', {});
        const st0 = ADMIN ? await admin('/stats', 'GET') : null;
        call(s, 'slow', { ms: 8000, tag }).catch(() => {});
        await sleep(800);
        // The SDK ends stdin, waits up to 2 s for the process to exit, then SIGTERM, 2 s more, then SIGKILL.
        const t0 = Date.now();
        await s.client.close();
        const dt = Date.now() - t0;
        const how = dt < 1900 ? `exited on stdin EOF in ${dt} ms` : dt < 3900 ? `did NOT exit on stdin EOF; SIGTERM after 2 s (closed in ${dt} ms)` : `did NOT exit on EOF or SIGTERM; SIGKILL (${dt} ms)`;
        await sleep(2000);
        const st1 = ADMIN ? await admin('/stats', 'GET') : null;
        const s2 = await connect();
        const ev = text(await call(s2, 'events', { tag }));
        await s2.close();
        say(
            'clientGone',
            'the client closes stdin while a 8 s tool call runs',
            `bridge ${how}; upstream: ${short(ev, 160)}${st1 ? `; upstream sessions open ${st0.open} -> ${st1.open}, DELETEs ${st0.deleted} -> ${st1.deleted}` : ''}`,
            'bridge exits on EOF; upstream call cancelled, session ended'
        );
    }
};

console.log(`\n**${process.env.BRIDGE_LABEL ?? kind}** \`${rest.join(' ')}\`\n`);
console.log('| scenario | checked | got | expected |');
console.log('|---|---|---|---|');
for (const [name, fn] of Object.entries(scenarios)) {
    if (ONLY && !ONLY.includes(name)) continue;
    try {
        await withTimeout(fn(), 120000, name);
    } catch (e) {
        say(name, 'scenario', 'THREW ' + short(e?.stack ?? e, 300), '');
    }
}
process.exit(0);
