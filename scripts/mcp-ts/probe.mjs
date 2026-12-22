// Raw JSON-RPC probe of an MCP server (2025-11-25 era) over stdio or HTTP.
// usage: node probe.mjs stdio CMD ARGS...     |   node probe.mjs http URL
// Prints one markdown row per probe: what was sent, what came back, and the
// behaviour the spec asks for. No SDK code on this side.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';

const [, , mode, ...rest] = process.argv;
const PV = process.env.PV ?? '2025-11-25';
const GENERIC = !!process.env.GENERIC; // server is not probe-server.ts: skip probes that use its tools
const rows = [];
const say = (name, sent, got, expect) => rows.push(`| ${name} | \`${trim(sent)}\` | \`${trim(got)}\` | ${expect} |`);
const trim = s => String(s).replace(/\|/g, '\\|').replace(/\n/g, ' ').slice(0, 260);

// ---------------- stdio ----------------
async function stdioSession() {
    const child = spawn(rest[0], rest.slice(1), { stdio: ['pipe', 'pipe', 'pipe'] });
    let stderr = '';
    child.stderr.on('data', d => (stderr += d));
    const inbox = [];
    let waiters = [];
    const rl = createInterface({ input: child.stdout });
    rl.on('line', l => {
        let m;
        try {
            m = JSON.parse(l);
        } catch {
            m = { __raw: l };
        }
        inbox.push(m);
        waiters.forEach(w => w());
        waiters = [];
    });
    let exited = null;
    child.on('exit', (c, s) => (exited = `exit ${c} ${s ?? ''}`));
    const send = obj => child.stdin.write((typeof obj === 'string' ? obj : JSON.stringify(obj)) + '\n');
    const collect = async (ms, pred) => {
        const end = Date.now() + ms;
        for (;;) {
            const i = inbox.findIndex(pred ?? (() => true));
            if (i >= 0) return inbox.splice(i, 1)[0];
            const left = end - Date.now();
            if (left <= 0) return null;
            await new Promise(r => {
                waiters.push(r);
                setTimeout(r, left);
            });
        }
    };
    const drain = async ms => {
        await new Promise(r => setTimeout(r, ms));
        return inbox.splice(0);
    };
    const byId = id => m => m && m.id === id;
    return { child, send, collect, drain, byId, get exited() { return exited; }, get stderr() { return stderr; } };
}

async function runStdio() {
    const s = await stdioSession();
    const req = (id, method, params) => ({ jsonrpc: '2.0', id, method, ...(params === undefined ? {} : { params }) });
    const SPECIFIC = /^(tools\/call (bad args|missing args|throws|output violates|noargs)|resources\/read unknown|resources\/subscribe|prompts\/get (missing|arg not)|completion ok|arguments null|progressToken object)/;
    const probe = async (name, msg, expect, pred, ms = 1500) => {
        if (GENERIC && SPECIFIC.test(name)) return null;
        s.send(msg);
        if (process.env.DRAIN) {
            // Everything that arrives within the window belongs to this probe.
            const all = await s.drain(ms);
            say(name, typeof msg === 'string' ? msg : JSON.stringify(msg), all.length ? all.map(m => JSON.stringify(m)).join(' + ') : '(no response)', expect);
            return all.find(m => pred?.(m)) ?? null;
        }
        const got = await s.collect(ms, pred);
        say(name, typeof msg === 'string' ? msg : JSON.stringify(msg), got === null ? '(no response)' : JSON.stringify(got), expect);
        return got;
    };
    await probe('ping before initialize', req(1, 'ping'), 'result {} (pings are allowed before init)', s.byId(1));
    await probe('tools/list before initialize', req(2, 'tools/list'), 'error or result; server SHOULD NOT process before init', s.byId(2));
    await probe('initialize', req(3, 'initialize', { protocolVersion: PV, capabilities: {}, clientInfo: { name: 'probe', version: '0' } }), 'result', s.byId(3));
    s.send({ jsonrpc: '2.0', method: 'notifications/initialized' });
    await probe('second initialize', req(4, 'initialize', { protocolVersion: PV, capabilities: {}, clientInfo: { name: 'probe', version: '0' } }), 'error (already initialized)', s.byId(4));
    await probe('id null', '{"jsonrpc":"2.0","id":null,"method":"ping"}', 'error -32600, id null (MCP: id MUST NOT be null)', m => m && 'id' in m && m.id === null);
    await probe('id object', '{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}', 'error -32600, id null', m => m && (m.id === null || typeof m.id === 'object'));
    await probe('id 1.5', req(1.5, 'ping'), 'result (id is string|number)', s.byId(1.5));
    await probe('id empty string', req('', 'ping'), 'result', s.byId(''));
    await probe('jsonrpc 1.0', { jsonrpc: '1.0', id: 10, method: 'ping' }, 'error -32600', s.byId(10));
    await probe('no jsonrpc', { id: 11, method: 'ping' }, 'error -32600', s.byId(11));
    await probe('no method', { jsonrpc: '2.0', id: 12 }, 'error -32600', s.byId(12));
    await probe('method not string', { jsonrpc: '2.0', id: 13, method: 7 }, 'error -32600', s.byId(13));
    await probe('params array', req(14, 'tools/list', [1, 2]), 'error -32602/-32600', s.byId(14));
    await probe('unknown method', req(15, 'no/such'), 'error -32601', s.byId(15));
    await probe('unknown notification', { jsonrpc: '2.0', method: 'notifications/nope' }, 'no response', () => true, 500);
    await probe('batch', '[{"jsonrpc":"2.0","id":16,"method":"ping"},{"jsonrpc":"2.0","id":17,"method":"ping"}]', 'batching removed in 2025-06-18: error -32600 (or two results)', () => true);
    await probe('empty batch', '[]', 'error -32600, id null', () => true, 800);
    await probe('not json', 'hello world', 'error -32700, id null (JSON-RPC) or ignored', () => true, 800);
    await probe('json scalar', '42', 'error -32600, id null', () => true, 800);
    await probe('tools/call unknown tool', req(20, 'tools/call', { name: 'nope', arguments: {} }), 'error -32602 (unknown tool)', s.byId(20));
    await probe('tools/call bad args', req(21, 'tools/call', { name: 'add', arguments: { a: 'x', b: 1 } }), 'result isError:true (input validation = tool execution error, SEP-1303)', s.byId(21));
    await probe('tools/call missing args', req(22, 'tools/call', { name: 'add' }), 'result isError:true', s.byId(22));
    await probe('tools/call args not object', req(23, 'tools/call', { name: 'add', arguments: [1, 2] }), 'error -32602', s.byId(23));
    await probe('tools/call name missing', req(24, 'tools/call', { arguments: {} }), 'error -32602', s.byId(24));
    await probe('tools/call throws', req(25, 'tools/call', { name: 'throws', arguments: {} }), 'result isError:true', s.byId(25));
    await probe('tools/call output violates outputSchema', req(26, 'tools/call', { name: 'badout', arguments: {} }), 'error (server MUST provide structured results that conform)', s.byId(26));
    await probe('tools/call noargs with extra args', req(27, 'tools/call', { name: 'noargs', arguments: { x: 1 } }), 'result', s.byId(27));
    await probe('tools/list bad cursor', req(28, 'tools/list', { cursor: 'garbage' }), 'error -32602 (invalid cursor) or result', s.byId(28));
    await probe('resources/read unknown', req(30, 'resources/read', { uri: 'config://nope' }), 'error -32002 (resource not found)', s.byId(30));
    await probe('resources/read bad uri', req(31, 'resources/read', { uri: 'not a uri' }), 'error -32602/-32002', s.byId(31));
    await probe('resources/read uri missing', req(32, 'resources/read', {}), 'error -32602', s.byId(32));
    await probe('resources/subscribe no capability', req(33, 'resources/subscribe', { uri: 'config://app' }), 'error -32601 (capability not declared)', s.byId(33));
    await probe('prompts/get unknown', req(34, 'prompts/get', { name: 'nope' }), 'error -32602', s.byId(34));
    await probe('prompts/get missing arg', req(35, 'prompts/get', { name: 'greet' }), 'error -32602', s.byId(35));
    await probe('prompts/get arg not string', req(36, 'prompts/get', { name: 'greet', arguments: { name: 5 } }), 'error -32602', s.byId(36));
    await probe('logging/setLevel invalid', req(37, 'logging/setLevel', { level: 'verbose' }), 'error -32602', s.byId(37));
    await probe('logging/setLevel ok', req(38, 'logging/setLevel', { level: 'debug' }), 'result {}', s.byId(38));
    await probe('completion unknown prompt', req(39, 'completion/complete', { ref: { type: 'ref/prompt', name: 'nope' }, argument: { name: 'name', value: 'a' } }), 'error -32602', s.byId(39));
    await probe('completion ok', req(40, 'completion/complete', { ref: { type: 'ref/prompt', name: 'greet' }, argument: { name: 'name', value: 'a' } }), 'result values [alice]', s.byId(40));
    await probe('completion bad ref type', req(41, 'completion/complete', { ref: { type: 'ref/nope', name: 'x' }, argument: { name: 'name', value: 'a' } }), 'error -32602', s.byId(41));
    await probe('params null (ping)', '{"jsonrpc":"2.0","id":70,"method":"ping","params":null}', 'result {} (or -32602); a response either way', s.byId(70));
    await probe('params null (tools/list)', '{"jsonrpc":"2.0","id":71,"method":"tools/list","params":null}', 'result (or -32602); a response either way', s.byId(71));
    await probe('arguments null', '{"jsonrpc":"2.0","id":72,"method":"tools/call","params":{"name":"noargs","arguments":null}}', 'result (or -32602); a response either way', s.byId(72));
    await probe('_meta null', '{"jsonrpc":"2.0","id":73,"method":"tools/list","params":{"_meta":null}}', 'result (or -32602); a response either way', s.byId(73));
    await probe('cursor null', '{"jsonrpc":"2.0","id":74,"method":"tools/list","params":{"cursor":null}}', 'result (or -32602); a response either way', s.byId(74));
    await probe('id 2^53+1', '{"jsonrpc":"2.0","id":9007199254740993,"method":"ping"}', 'result with the same id', () => true);
    await probe('progressToken object', req(42, 'tools/call', { name: 'noargs', arguments: {}, _meta: { progressToken: { a: 1 } } }), 'error -32602 (token is string|number)', s.byId(42));
    // response to a request the server never sent
    s.send({ jsonrpc: '2.0', id: 'srv-x', result: {} });
    s.send({ jsonrpc: '2.0', id: 999999, error: { code: -1, message: 'x' } });
    await probe('alive after stray responses', req(43, 'ping'), 'result {}', s.byId(43));
    if (GENERIC) {
        await probe('alive at end', req(60, 'ping'), 'result {}', s.byId(60));
        s.child.stdin.end();
        await new Promise(r => setTimeout(r, 1500));
        say('stdin closed', '(close stdin)', s.exited ?? 'still running', 'server exits');
        if (!s.exited) s.child.kill();
        say('stderr', '', s.stderr.slice(-400), '');
        return;
    }
    // cancellation: no response for the cancelled request
    s.send(req(50, 'tools/call', { name: 'slow', arguments: { ms: 1500, steps: 5 }, _meta: { progressToken: 'p50' } }));
    await new Promise(r => setTimeout(r, 400));
    s.send({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 50, reason: 'probe' } });
    const after = await s.drain(2500);
    say('cancelled request', 'tools/call slow id 50, cancelled after 400 ms', JSON.stringify(after.map(m => m.id ?? m.method)), 'no response for id 50 (SHOULD NOT respond), progress stops');
    // progress after completion
    s.send(req(51, 'tools/call', { name: 'slow', arguments: { ms: 300, steps: 3 }, _meta: { progressToken: 'p51' } }));
    const seq = await s.drain(1500);
    const order = seq.map(m => (m.id === 51 ? 'RESULT' : m.method === 'notifications/progress' ? `p${m.params.progress}` : m.method ?? m.id));
    say('progress order', 'tools/call slow id 51 with progressToken', JSON.stringify(order), 'progress strictly increasing, none after the result');
    // same id twice while the first is in flight
    s.send(req(52, 'tools/call', { name: 'slow', arguments: { ms: 600, steps: 1 } }));
    s.send(req(52, 'tools/call', { name: 'slow', arguments: { ms: 100, steps: 1 } }));
    const dup = await s.drain(1500);
    say('duplicate in-flight id', 'two tools/call with id 52', JSON.stringify(dup.map(m => [m.id, m.result?.content?.[0]?.text ?? m.error?.code])), 'id MUST NOT be reused; either error or two responses');
    // cancel of the initialize? / cancel unknown id
    await probe('cancel unknown id', { jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 12345 } }, 'ignored', () => true, 500);
    await probe('alive at end', req(60, 'ping'), 'result {}', s.byId(60));
    s.child.stdin.end();
    await new Promise(r => setTimeout(r, 1500));
    say('stdin closed', '(close stdin)', s.exited ?? 'still running', 'server exits');
    if (!s.exited) s.child.kill();
    say('stderr', '', s.stderr.slice(0, 400), '');
}

// ---------------- HTTP (stateless legacy entry) ----------------
async function runHttp() {
    const url = rest[0];
    const H = { 'content-type': 'application/json', accept: 'application/json, text/event-stream', 'mcp-protocol-version': PV };
    const post = async (name, body, headers, expect, method = 'POST') => {
        let got;
        try {
            const r = await fetch(url, { method, headers: headers ?? H, body: method === 'POST' ? (typeof body === 'string' ? body : JSON.stringify(body)) : undefined });
            const t = await r.text();
            got = `${r.status} ${r.headers.get('content-type') ?? ''} ${t}`;
        } catch (e) {
            got = 'fetch error ' + e.message;
        }
        say(name, typeof body === 'string' ? body : JSON.stringify(body ?? ''), got, expect);
    };
    const init = { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: PV, capabilities: {}, clientInfo: { name: 'p', version: '0' } } };
    await post('initialize', init, undefined, '200');
    await post('ping', { jsonrpc: '2.0', id: 2, method: 'ping' }, undefined, '200 result {}');
    await post('no accept', { jsonrpc: '2.0', id: 3, method: 'ping' }, { 'content-type': 'application/json' }, '406');
    await post('accept json only', { jsonrpc: '2.0', id: 4, method: 'ping' }, { 'content-type': 'application/json', accept: 'application/json' }, '406 (client MUST accept both)');
    await post('accept */*', { jsonrpc: '2.0', id: 5, method: 'ping' }, { 'content-type': 'application/json', accept: '*/*' }, '200 (wildcard)');
    await post('content-type text/plain', { jsonrpc: '2.0', id: 6, method: 'ping' }, { ...H, 'content-type': 'text/plain' }, '415');
    await post('content-type with charset', { jsonrpc: '2.0', id: 7, method: 'ping' }, { ...H, 'content-type': 'application/json; charset=utf-8' }, '200');
    await post('invalid json', '{not json', undefined, '400 -32700');
    await post('empty body', '', undefined, '400');
    await post('notification only', { jsonrpc: '2.0', method: 'notifications/initialized' }, undefined, '202, no body');
    await post('response only', { jsonrpc: '2.0', id: 'x', result: {} }, undefined, '202, no body');
    await post('batch', [{ jsonrpc: '2.0', id: 8, method: 'ping' }], undefined, '400 (batching removed) or 200');
    await post('bad protocol version header', { jsonrpc: '2.0', id: 9, method: 'ping' }, { ...H, 'mcp-protocol-version': '1999-01-01' }, '400');
    await post('GET', undefined, { accept: 'text/event-stream', 'mcp-protocol-version': PV }, '405 for a stateless server', 'GET');
    await post('DELETE', undefined, { 'mcp-protocol-version': PV }, '405 for a stateless server', 'DELETE');
    await post('PUT', undefined, H, '405', 'PUT');
    await post('unknown method', { jsonrpc: '2.0', id: 10, method: 'no/such' }, undefined, '200 with -32601 (or 404?)');
    await post('tools/call bad args', { jsonrpc: '2.0', id: 11, method: 'tools/call', params: { name: 'add', arguments: { a: 'x', b: 1 } } }, undefined, '200 isError');
    await post('id null', '{"jsonrpc":"2.0","id":null,"method":"ping"}', undefined, '400 -32600');
    await post('params null', '{"jsonrpc":"2.0","id":13,"method":"tools/list","params":null}', undefined, '200 result or 200 -32602');
    await post('arguments null', '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"noargs","arguments":null}}', undefined, '200 result or -32602');
    await post('huge body 30MB', JSON.stringify({ jsonrpc: '2.0', id: 12, method: 'ping', params: { _meta: { pad: 'x'.repeat(30 << 20) } } }), undefined, '413 or 400');
}

if (mode === 'stdio') await runStdio();
else await runHttp();
console.log('| probe | sent | got | spec |');
console.log('|---|---|---|---|');
for (const r of rows) console.log(r);
process.exit(0);
