// TS SDK v1 stdio client: start a port_forward, check it answers, then quit the SDK's own way
// (StdioClientTransport.close: end stdin, wait, SIGTERM). usage: node ts-pf.mjs PORT CMD ARGS...
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
const [port, cmd, ...args] = process.argv.slice(2);
const client = new Client({ name: 'ts-pf', version: '0' });
let out;
try {
    await client.connect(new StdioClientTransport({ command: cmd, args, stderr: 'ignore' }));
    const r = await client.callTool({ name: 'port_forward', arguments: { resourceType: 'pod', resourceName: 'web', localPort: Number(port), targetPort: 80, namespace: 'default' } }, undefined, { timeout: 30000 });
    const text = r.content?.[0]?.text ?? '';
    let reach = 'no';
    try { reach = (await fetch(`http://127.0.0.1:${port}/`)).status === 200 ? 'yes' : 'no'; } catch {}
    out = `port_forward ${r.isError ? 'ERROR' : 'ok'}${r.isError ? ': ' + text.slice(0, 90) : ''}; reachable during session: ${reach}`;
} catch (e) {
    out = `FAILED: ${String(e?.message ?? e).replace(/\s+/g, ' ').slice(0, 140)}`;
}
const t0 = Date.now();
await client.close().catch(() => {});
console.log(`${out}; close took ${Date.now() - t0} ms`);
process.exit(0);
