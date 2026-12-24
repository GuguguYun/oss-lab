// One stdio bridge run, measured on an HTTP upstream.mjs: spawn the bridge, handshake, list tools,
// read the upstream's /stats while connected, optionally start an 8 s `slow` call, then close the
// bridge's stdin (no signal) and time its exit, wait 1 s and read /stats again.
// usage: ADMIN=http://127.0.0.1:18080 node hold-quit.mjs [--slow] CMD ARGS...
// prints one JSON line
import { spawn } from 'node:child_process';

const args = process.argv.slice(2);
const slow = args[0] === '--slow';
if (slow) args.shift();
const [cmd, ...rest] = args;
const admin = process.env.ADMIN ?? 'http://127.0.0.1:18080';
const sleep = ms => new Promise(r => setTimeout(r, ms));
const stats = async () => (await fetch(admin + '/stats')).json();

const before = await stats();
const child = spawn(cmd, rest, { stdio: ['pipe', 'pipe', 'pipe'] });
let stderr = '';
child.stderr.on('data', c => (stderr += c));
const waiting = new Map();
let buf = '';
const nonJson = [];
child.stdout.on('data', c => {
    buf += c;
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i);
        buf = buf.slice(i + 1);
        try {
            const m = JSON.parse(line);
            if (m.id !== undefined && waiting.has(m.id)) {
                waiting.get(m.id)(m);
                waiting.delete(m.id);
            }
        } catch {
            nonJson.push(line.slice(0, 80));
        }
    }
});
const exited = new Promise(r => child.once('exit', (code, signal) => r({ code, signal, at: Date.now() })));
const send = m => child.stdin.write(JSON.stringify(m) + '\n');
const request = (id, method, params) =>
    Promise.race([
        new Promise(resolve => {
            waiting.set(id, resolve);
            send({ jsonrpc: '2.0', id, method, params });
        }),
        sleep(30000).then(() => ({ timeout: true }))
    ]);

const init = await request(1, 'initialize', {
    protocolVersion: '2025-11-25',
    capabilities: {},
    clientInfo: { name: 'hold-quit', version: '0' }
});
send({ jsonrpc: '2.0', method: 'notifications/initialized' });
const list = await request(2, 'tools/list', {});
await sleep(500);
const during = await stats();
if (slow) {
    request(3, 'tools/call', { name: 'slow', arguments: { ms: 8000, tag: `hq-${process.pid}` } });
    await sleep(500);
}
const t0 = Date.now();
child.stdin.end();
const ex = await Promise.race([exited, sleep(10000).then(() => null)]);
if (!ex) child.kill('SIGKILL');
await sleep(1000);
const after = await stats();
console.log(
    JSON.stringify({
        ok: Boolean(init.result && list.result),
        exitMs: ex ? ex.at - t0 : null,
        exitCode: ex ? ex.code : null,
        signal: ex ? ex.signal : null,
        openedByRun: after.opened - before.opened,
        openWhileConnected: during.open - before.open,
        getsWhileConnected: during.getsOpen - before.getsOpen,
        deletes: after.deleted - before.deleted,
        stillOpenAfter: after.open - before.open,
        nonJsonStdout: nonJson.length,
        stderrTail: ok(init) ? '' : stderr.slice(-300)
    })
);
process.exit(0);

function ok(m) {
    return Boolean(m && m.result);
}
