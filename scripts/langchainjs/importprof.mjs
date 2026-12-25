// Where does `import X` spend its time? Runs node --cpu-prof on the import and sums
// self time per npm package and per file. Usage: node importprof.mjs <module> [samples-us]
import { spawnSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const mod = process.argv[2];
const dir = mkdtempSync(join(tmpdir(), "prof-"));
const r = spawnSync(process.execPath, ["--cpu-prof", "--cpu-prof-interval", process.argv[3] || "100", "--cpu-prof-dir", dir,
  "--input-type=module", "-e", `await import(${JSON.stringify(mod)})`], { stdio: "inherit" });
if (r.status) process.exit(r.status);
const prof = JSON.parse(readFileSync(join(dir, readdirSync(dir)[0]), "utf8"));
const dt = new Map();
for (let i = 0; i < prof.samples.length; i++) dt.set(prof.samples[i], (dt.get(prof.samples[i]) || 0) + (prof.timeDeltas[i] || 0));
const byPkg = new Map(), byFile = new Map();
let total = 0;
for (const n of prof.nodes) {
  const t = (dt.get(n.id) || 0) / 1000;
  total += t;
  const url = n.callFrame.url || `(${n.callFrame.functionName || "native"})`;
  const m = url.match(/node_modules\/((?:@[^/]+\/)?[^/]+)/);
  const pkg = m ? m[1] : url.startsWith("node:") ? "node:internal" : url.startsWith("(") ? url : "other";
  byPkg.set(pkg, (byPkg.get(pkg) || 0) + t);
  byFile.set(url.replace(/.*node_modules\//, ""), (byFile.get(url.replace(/.*node_modules\//, "")) || 0) + t);
}
const top = (m, n) => [...m.entries()].sort((a, b) => b[1] - a[1]).slice(0, n);
console.log(`\n### import ${mod}: ${total.toFixed(0)} ms sampled\n`);
console.log("| package | self ms |\n|---|---|");
for (const [k, v] of top(byPkg, 15)) console.log(`| ${k} | ${v.toFixed(1)} |`);
console.log("\n| file | self ms |\n|---|---|");
for (const [k, v] of top(byFile, 15)) console.log(`| ${k} | ${v.toFixed(1)} |`);
