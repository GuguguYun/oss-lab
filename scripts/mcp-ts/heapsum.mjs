// heapsum.mjs A.heapsnapshot B.heapsnapshot: count of heap nodes per (type, name)
// in each snapshot and the difference, top 40 by growth. Also prints, for the
// grown names, a few retainer chains (edge name <- owner name) from B.
import { readFileSync } from 'node:fs';

function load(p) {
    const s = JSON.parse(readFileSync(p, 'utf8'));
    const m = s.snapshot.meta;
    const nf = m.node_fields.length;
    const types = m.node_types[0];
    const ti = m.node_fields.indexOf('type');
    const ni = m.node_fields.indexOf('name');
    const si = m.node_fields.indexOf('self_size');
    const counts = new Map();
    for (let i = 0; i < s.nodes.length; i += nf) {
        const key = types[s.nodes[i + ti]] + ':' + String(s.strings[s.nodes[i + ni]]).slice(0, 80);
        const c = counts.get(key) ?? [0, 0];
        c[0]++;
        c[1] += s.nodes[i + si];
        counts.set(key, c);
    }
    return { s, counts, nf, types, ti, ni, m };
}

const A = load(process.argv[2]);
const B = load(process.argv[3]);
const rows = [];
for (const [k, [n, sz]] of B.counts) {
    const [na, sa] = A.counts.get(k) ?? [0, 0];
    rows.push([k, n - na, sz - sa, n]);
}
rows.sort((x, y) => y[2] - x[2]);
console.log('| type:name | +count | +bytes | count in B |');
console.log('|---|---|---|---|');
for (const r of rows.slice(0, 40)) console.log(`| \`${r[0].replace(/\|/g, '/')}\` | ${r[1]} | ${r[2]} | ${r[3]} |`);

// retainers for the top grown names in B
const { s, nf, types, ti, ni, m } = B;
const ef = m.edge_fields.length;
const eTypes = m.edge_types[0];
const eti = m.edge_fields.indexOf('type');
const eni = m.edge_fields.indexOf('name_or_index');
const eto = m.edge_fields.indexOf('to_node');
const eci = m.node_fields.indexOf('edge_count');
const retainers = new Map();
let e = 0;
for (let i = 0; i < s.nodes.length; i += nf) {
    const cnt = s.nodes[i + eci];
    for (let j = 0; j < cnt; j++, e += ef) {
        const to = s.edges[e + eto];
        const et = eTypes[s.edges[e + eti]];
        const en = et === 'element' || et === 'hidden' ? '[' + s.edges[e + eni] + ']' : String(s.strings[s.edges[e + eni]]);
        if (!retainers.has(to)) retainers.set(to, []);
        const arr = retainers.get(to);
        if (arr.length < 3) arr.push([i, en]);
    }
}
const nameOf = i => types[s.nodes[i + ti]] + ':' + String(s.strings[s.nodes[i + ni]]).slice(0, 60);
for (const r of rows.slice(0, 8)) {
    console.log('\n#### retainers of ' + r[0]);
    let shown = 0;
    for (let i = 0; i < s.nodes.length && shown < 2; i += nf) {
        if (nameOf(i) !== r[0].slice(0, nameOf(i).length) || types[s.nodes[i + ti]] + ':' + String(s.strings[s.nodes[i + ni]]).slice(0, 80) !== r[0]) continue;
        shown++;
        let cur = i;
        const chain = [];
        for (let d = 0; d < 8; d++) {
            const rs = retainers.get(cur);
            if (!rs || !rs.length) break;
            const [owner, edge] = rs[0];
            chain.push(`${edge} <- ${nameOf(owner)}`);
            cur = owner;
        }
        console.log('- ' + chain.join(' | '));
    }
}
