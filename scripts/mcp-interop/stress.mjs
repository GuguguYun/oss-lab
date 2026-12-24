// Real-client stress test of an MCP Streamable HTTP server (a conformance
// server: test_simple_text, test_tool_with_progress, test_sampling,
// test_elicitation). The client side is the official TypeScript SDK v1
// (@modelcontextprotocol/sdk), as used by Claude Desktop, VS Code, Cursor.
//
// env: MCP_URL (http://127.0.0.1:PORT/mcp), SERVER_PID (for /proc stats),
//      SCENARIOS (comma list, default all), N (parallelism, default 20)
// Prints one markdown row per scenario: what was checked, what came back.
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { CreateMessageRequestSchema, ElicitRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { readFileSync, readdirSync } from 'node:fs';

process.on('unhandledRejection', e => console.error('unhandled rejection:', String(e?.message ?? e).slice(0, 200)));
const URL_ = process.env.MCP_URL;
const PID = process.env.SERVER_PID;
const N = +(process.env.N ?? 20);
const ONLY = process.env.SCENARIOS ? process.env.SCENARIOS.split(',') : null;
const sleep = ms => new Promise(r => setTimeout(r, ms));
const rows = [];
const say = (name, checked, got, verdict) => {
    const r = `| ${name} | ${checked} | ${String(got).replace(/\|/g, '\\|').replace(/\n/g, ' ').slice(0, 900)} | ${verdict} |`;
    rows.push(r);
    console.error(r);
};

function stat() {
    if (!PID) return 'n/a';
    try {
        const s = readFileSync(`/proc/${PID}/status`, 'utf8');
        const th = /Threads:\s+(\d+)/.exec(s)?.[1];
        const rss = /VmRSS:\s+(\d+)/.exec(s)?.[1];
        const fds = readdirSync(`/proc/${PID}/fd`).length;
        return `threads=${th} rss=${Math.round(rss / 1024)}MB fds=${fds}`;
    } catch (e) {
        return 'server gone: ' + e.message;
    }
}

// One client session. `opts.sampling(text, extra)` / `opts.elicit(message, extra)` override the handlers.
async function connect(opts = {}) {
    const client = new Client({ name: 'stress', version: '0' }, { capabilities: { sampling: {}, elicitation: {} } });
    const seen = { samplingAborted: 0, sampling: 0, elicit: 0, elicitAborted: 0 };
    client.setRequestHandler(CreateMessageRequestSchema, async (req, extra) => {
        seen.sampling++;
        extra.signal.addEventListener('abort', () => seen.samplingAborted++);
        const text = req.params.messages?.[0]?.content?.text;
        if (opts.sampling) return opts.sampling(text, extra);
        await sleep(Math.random() * (opts.delay ?? 200));
        return { role: 'assistant', content: { type: 'text', text: 'echo:' + text }, model: 'stress-model', stopReason: 'endTurn' };
    });
    client.setRequestHandler(ElicitRequestSchema, async (req, extra) => {
        seen.elicit++;
        extra.signal.addEventListener('abort', () => seen.elicitAborted++);
        if (opts.elicit) return opts.elicit(req.params.message, extra);
        await sleep(Math.random() * (opts.delay ?? 200));
        return { action: 'accept', content: { username: req.params.message, email: 'stress@example.com' } };
    });
    const transport = new StreamableHTTPClientTransport(new URL(URL_));
    const errors = [];
    client.onerror = e => errors.push(String(e?.message ?? e));
    await client.connect(transport);
    return { client, transport, seen, errors };
}

const text = r => r?.content?.map(c => c.text ?? c.type).join(' ');
const withTimeout = (p, ms, what) => Promise.race([p, sleep(ms).then(() => { throw new Error(`${what}: no answer after ${ms} ms`); })]);

async function health(label, ms = 15000) {
    const t0 = Date.now();
    try {
        const s = await withTimeout(connect(), ms, 'connect');
        const r = await withTimeout(s.client.callTool({ name: 'test_simple_text', arguments: {} }, undefined, { timeout: ms }), ms, 'test_simple_text');
        await s.transport.terminateSession().catch(() => {});
        await s.client.close();
        return `${label}: ok in ${Date.now() - t0} ms (${text(r)?.slice(0, 40)})`;
    } catch (e) {
        return `${label}: FAILED after ${Date.now() - t0} ms: ${e.message}`;
    }
}

const scenarios = {
    // N parallel calls with progress on one session: each must get its own 0/50/100 and its result.
    async parProgress() {
        const s = await connect();
        const res = await Promise.allSettled(
            [...Array(N)].map(async () => {
                const prog = [];
                const r = await s.client.callTool({ name: 'test_tool_with_progress', arguments: {} }, undefined, { onprogress: p => prog.push(p.progress), timeout: 30000 });
                return { prog: prog.join('/'), t: text(r) };
            })
        );
        const tally = {};
        for (const x of res) {
            const k = x.status === 'fulfilled' ? `${x.value.prog} -> ${x.value.t}` : 'ERR ' + x.reason?.message;
            tally[k] = (tally[k] ?? 0) + 1;
        }
        await s.transport.terminateSession().catch(() => {});
        await s.client.close();
        say('parProgress', `${N} parallel test_tool_with_progress on one session`, JSON.stringify(tally) + (s.errors.length ? ' client errors: ' + s.errors.slice(0, 3) : ''), 'each 0/50/100 -> its result');
    },

    // N parallel tool calls that each send sampling/createMessage back; the client answers in random order.
    // Every tool result must carry the answer to its own prompt.
    async parSampling() {
        const s = await connect({ delay: 300 });
        const res = await Promise.allSettled(
            [...Array(N)].map(async (_, i) => {
                const r = await s.client.callTool({ name: 'test_sampling', arguments: { prompt: `p${i}` } }, undefined, { timeout: 30000 });
                return new RegExp(`echo:p${i}(?![0-9])`).test(text(r) ?? '') ? 'own answer' : 'WRONG: ' + text(r);
            })
        );
        const tally = {};
        for (const x of res) {
            const k = x.status === 'fulfilled' ? x.value : 'ERR ' + x.reason?.message;
            tally[k] = (tally[k] ?? 0) + 1;
        }
        await s.transport.terminateSession().catch(() => {});
        await s.client.close();
        say('parSampling', `${N} parallel test_sampling on one session, answers shuffled`, JSON.stringify(tally) + ` sampling requests seen ${s.seen.sampling}`, `${N} x own answer`);
    },

    async parElicit() {
        const s = await connect({ delay: 300 });
        const res = await Promise.allSettled(
            [...Array(N)].map(async (_, i) => {
                const r = await s.client.callTool({ name: 'test_elicitation', arguments: { message: `m${i}` } }, undefined, { timeout: 30000 });
                return new RegExp(`\\bm${i}\\b`).test(text(r) ?? '') ? 'own answer' : 'WRONG: ' + text(r);
            })
        );
        const tally = {};
        for (const x of res) {
            const k = x.status === 'fulfilled' ? x.value : 'ERR ' + x.reason?.message;
            tally[k] = (tally[k] ?? 0) + 1;
        }
        await s.transport.terminateSession().catch(() => {});
        await s.client.close();
        say('parElicit', `${N} parallel test_elicitation on one session, answers shuffled`, JSON.stringify(tally), `${N} x own answer`);
    },

    // M sessions at once, each with K parallel sampling calls: no answer may cross sessions.
    async multiSession() {
        const M = Math.max(2, Math.round(N / 4)), K = 4;
        const all = await Promise.allSettled(
            [...Array(M)].map(async (_, m) => {
                const s = await connect({ delay: 200 });
                const r = await Promise.allSettled(
                    [...Array(K)].map(async (_, k) => {
                        const r = await s.client.callTool({ name: 'test_sampling', arguments: { prompt: `s${m}k${k}` } }, undefined, { timeout: 30000 });
                        return new RegExp(`echo:s${m}k${k}(?![0-9])`).test(text(r) ?? '') ? 'own answer' : 'WRONG: ' + text(r);
                    })
                );
                await s.transport.terminateSession().catch(() => {});
                await s.client.close();
                return r.map(x => (x.status === 'fulfilled' ? x.value : 'ERR ' + x.reason?.message));
            })
        );
        const tally = {};
        for (const x of all) for (const k of x.status === 'fulfilled' ? x.value : ['SESSION ERR ' + x.reason?.message]) tally[k] = (tally[k] ?? 0) + 1;
        say('multiSession', `${M} sessions x ${K} parallel test_sampling`, JSON.stringify(tally), `${M * K} x own answer`);
    },

    // The user cancels a tool call while the server waits for the client's sampling answer (the client never answers).
    // The server should stop waiting (and may cancel its sampling request); afterwards it must still serve.
    async cancelSampling() {
        const R = Math.max(3, Math.round(N / 2));
        const before = stat();
        const s = await connect({ sampling: () => new Promise(() => {}) });
        const outcomes = {};
        for (let i = 0; i < R; i++) {
            const ac = new AbortController();
            const p = s.client.callTool({ name: 'test_sampling', arguments: { prompt: `c${i}` } }, undefined, { signal: ac.signal, timeout: 30000 });
            await sleep(400);
            ac.abort('user cancelled');
            const k = await p.then(r => 'resolved ' + text(r), e => 'rejected ' + String(e?.message ?? e).slice(0, 60));
            outcomes[k] = (outcomes[k] ?? 0) + 1;
        }
        await sleep(2000);
        const mid = stat();
        const h = await health('new session after cancels');
        const aborted = s.seen.samplingAborted;
        await s.transport.terminateSession().catch(() => {});
        await s.client.close();
        await sleep(2000);
        say('cancelSampling', `${R} tool calls cancelled while their sampling request is unanswered`, `${JSON.stringify(outcomes)}; sampling requests ${s.seen.sampling}, of them cancelled by server ${aborted}; ${before} -> ${mid} -> after DELETE ${stat()}; ${h}`, 'server stops waiting; still serves');
    },

    // Same, but the client goes away without cancelling or DELETE (crash, closed laptop).
    async dropSampling() {
        const R = Math.max(3, Math.round(N / 2));
        const before = stat();
        for (let i = 0; i < R; i++) {
            const s = await connect({ sampling: () => new Promise(() => {}) });
            s.client.callTool({ name: 'test_sampling', arguments: { prompt: `d${i}` } }, undefined, { timeout: 30000 }).catch(() => {});
            await sleep(400);
            await s.client.close();
        }
        await sleep(2000);
        const mid = stat();
        const h = await health('new session after drops');
        say('dropSampling', `${R} clients vanish while their tool call waits for sampling`, `${before} -> ${mid}; ${h}`, 'still serves');
    },

    // DELETE the session while a tool call waits for sampling.
    async deleteDuringSampling() {
        const R = Math.max(3, Math.round(N / 4));
        const before = stat();
        const outcomes = {};
        for (let i = 0; i < R; i++) {
            const s = await connect({ sampling: () => new Promise(() => {}) });
            let t0 = Date.now();
            const p = withTimeout(s.client.callTool({ name: 'test_sampling', arguments: { prompt: `x${i}` } }, undefined, { timeout: 20000 }), 25000, 'call').then(r => 'resolved ' + text(r)?.slice(0, 60), e => 'rejected ' + String(e?.message ?? e).slice(0, 70));
            await sleep(400);
            t0 = Date.now();
            await s.transport.terminateSession().catch(e => (outcomes['DELETE failed ' + e.message] = 1));
            const k0 = await p;
            const k = k0 + ` (${Date.now() - t0 < 5000 ? '<5s' : '>=5s'})`;
            outcomes[k] = (outcomes[k] ?? 0) + 1;
            await s.client.close();
        }
        await sleep(1000);
        say('deleteDuringSampling', `${R} sessions DELETEd while a tool call waits for sampling`, `${JSON.stringify(outcomes)}; ${before} -> ${stat()}; ${await health('after')}`, 'pending call ends promptly; still serves');
    },

    // A tool call that needs sampling, made as soon as connect() returns, vs. after a 1 s pause.
    async earlyCall() {
        const R = Math.max(5, N);
        const res = { early: {}, late: {} };
        for (const [kind, pause] of [['early', 0], ['late', 1000]]) {
            for (let i = 0; i < R; i++) {
                const s = await connect({ delay: 0 });
                if (pause) await sleep(pause);
                const prog = [];
                const k = await s.client
                    .callTool({ name: 'test_sampling', arguments: { prompt: `e${i}` } }, undefined, { timeout: 8000 })
                    .then(r => (new RegExp(`echo:e${i}(?![0-9])`).test(text(r) ?? '') ? 'sampling ok' : 'WRONG ' + text(r)), e => 'sampling ERR ' + String(e?.message ?? e).slice(0, 50));
                res[kind][k] = (res[kind][k] ?? 0) + 1;
                const s2 = await connect();
                if (pause) await sleep(pause);
                const k2 = await s2.client
                    .callTool({ name: 'test_tool_with_progress', arguments: {} }, undefined, { onprogress: p => prog.push(p.progress), timeout: 8000 })
                    .then(() => 'progress ' + prog.join('/'), e => 'progress ERR ' + String(e?.message ?? e).slice(0, 50));
                res[kind][k2] = (res[kind][k2] ?? 0) + 1;
                for (const x of [s, s2]) {
                    await x.transport.terminateSession().catch(() => {});
                    await x.client.close();
                }
            }
        }
        say('earlyCall', `${R} x (test_sampling, test_tool_with_progress) on a fresh session, right after connect() vs 1 s later`, JSON.stringify(res), 'same either way');
    },

    // Sessions that open, call and DELETE: the server must give everything back.
    async churn() {
        const S = N * 10;
        await health('warm-up');
        const before = stat();
        let fails = 0;
        for (let i = 0; i < S; i++) {
            try {
                const s = await connect();
                await s.client.callTool({ name: 'test_tool_with_progress', arguments: {} }, undefined, { onprogress: () => {}, timeout: 15000 });
                await s.transport.terminateSession();
                await s.client.close();
            } catch (e) {
                fails++;
            }
        }
        await sleep(3000);
        const mid = stat();
        await sleep(32000);
        const mid2 = stat();
        // and the same number that never send DELETE
        for (let i = 0; i < S; i++) {
            try {
                const s = await connect();
                await s.client.callTool({ name: 'test_simple_text', arguments: {} }, undefined, { timeout: 15000 });
                await s.client.close();
            } catch (e) {
                fails++;
            }
        }
        await sleep(3000);
        const after = stat();
        await sleep(32000);
        say('churn', `${S} sessions open/call/DELETE, then ${S} open/call/close without DELETE`, `failures ${fails}; ${before} -> 3 s after the DELETEs ${mid} -> 35 s after ${mid2} -> 3 s after the abandoned ones ${after} -> 35 s after ${stat()}`, 'flat after DELETE');
    },

    // Many tool calls with progress at once over many sessions, to look for lost or misrouted progress.
    async storm() {
        const M = N, K = 10;
        const t0 = Date.now();
        const all = await Promise.allSettled(
            [...Array(M)].map(async () => {
                const s = await connect();
                const r = await Promise.allSettled(
                    [...Array(K)].map(async () => {
                        const prog = [];
                        const r = await s.client.callTool({ name: 'test_tool_with_progress', arguments: {} }, undefined, { onprogress: p => prog.push(p.progress), timeout: 30000 });
                        return `${prog.join('/')} -> ${text(r)}`;
                    })
                );
                await s.transport.terminateSession().catch(() => {});
                await s.client.close();
                return r.map(x => (x.status === 'fulfilled' ? x.value : 'ERR ' + x.reason?.message));
            })
        );
        const tally = {};
        for (const x of all) for (const k of x.status === 'fulfilled' ? x.value : ['SESSION ERR ' + x.reason?.message]) tally[k] = (tally[k] ?? 0) + 1;
        say('storm', `${M} sessions x ${K} parallel test_tool_with_progress`, `${JSON.stringify(tally)} in ${Date.now() - t0} ms; ${stat()}`, `${M * K} x 0/50/100`);
    },
};

say('server', 'before', stat(), '');
for (const [name, fn] of Object.entries(scenarios)) {
    if (ONLY && !ONLY.includes(name)) continue;
    try {
        await withTimeout(fn(), 240000, name);
    } catch (e) {
        say(name, 'scenario', 'THREW ' + (e?.stack ?? e).toString().slice(0, 400), '');
    }
}
say('server', 'after', stat(), '');
console.log('| scenario | checked | got | expected |');
console.log('|---|---|---|---|');
for (const r of rows) console.log(r);
process.exit(0);
