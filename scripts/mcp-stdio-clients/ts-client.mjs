// TypeScript SDK v1 stdio client: connect, tools/list, tools/call test_simple_text.
// usage: node ts-client.mjs CMD ARGS...   prints one line: outcome; client errors
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
const [cmd, ...args] = process.argv.slice(2);
const errors = [];
const transport = new StdioClientTransport({ command: cmd, args, stderr: 'ignore' });
const client = new Client({ name: 'ts-probe', version: '0' });
client.onerror = e => errors.push(String(e?.message ?? e).slice(0, 120));
const timer = setTimeout(() => { console.log(`FAILED: no answer after 60 s; client errors ${errors.length}: ${errors[0] ?? ''}`); process.exit(0); }, 60000);
try {
    await client.connect(transport);
    const tools = await client.listTools();
    const r = await client.callTool({ name: 'test_simple_text', arguments: {} });
    console.log(`connected, ${tools.tools.length} tools, test_simple_text -> "${r.content?.[0]?.text?.slice(0, 30)}"; client errors ${errors.length}${errors.length ? ': ' + errors[0] : ''}`);
} catch (e) {
    console.log(`FAILED: ${String(e?.message ?? e).slice(0, 160)}; client errors ${errors.length}${errors.length ? ': ' + errors[0] : ''}`);
}
clearTimeout(timer);
await client.close().catch(() => {});
process.exit(0);
