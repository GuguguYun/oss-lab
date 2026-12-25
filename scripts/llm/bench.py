#!/usr/bin/env python3
"""llm CLI overhead with a fake OpenAI-compatible server (no real model, no key).

Sides are llm executables (e.g. main checkout and the last release), each in
its own venv. Phases:
  startup   - wall time of common commands, sides alternated, median of runs
  importtime- python -X importtime for `import llm.cli` (top cumulative)
  convo     - one `llm -c` process per turn for N turns: wall ms + SQL count
  chat      - `llm chat` fed N lines on stdin: client gap between requests
  logs      - `llm logs` variants on a big log database
"""
import argparse
import json
import os
import pathlib
import re
import shutil
import statistics as st
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
EXTRA = """- model_id: fake
  model_name: fake-model
  api_base: http://127.0.0.1:{port}/v1
  supports_tools: true
"""


def mkuser(port):
    d = pathlib.Path(tempfile.mkdtemp(prefix="llmuser-"))
    (d / "extra-openai-models.yaml").write_text(EXTRA.format(port=port))
    return d


def env_for(user, sqlout=None):
    e = dict(os.environ)
    e["LLM_USER_PATH"] = str(user)
    e.pop("OPENAI_API_KEY", None)
    if sqlout:
        e["PYTHONPATH"] = str(HERE / "sqlcount")
        e["SQLCOUNT_OUT"] = str(sqlout)
    return e


def run(cmd, env, stdin=None):
    t = time.perf_counter()
    p = subprocess.run(cmd, env=env, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    dt = (time.perf_counter() - t) * 1000
    if p.returncode != 0:
        raise SystemExit(f"FAILED {cmd}: {p.stderr.decode()[-2000:]}")
    return dt, p.stdout


def q(xs):
    xs = sorted(xs)
    if not xs:
        return "-"
    med = st.median(xs)
    lo = xs[len(xs) // 10]
    hi = xs[(len(xs) * 9) // 10]
    return f"{med:.1f} ({lo:.1f}–{hi:.1f})"


def sqlcount(path):
    try:
        v = pathlib.Path(path).read_text().split()
        return int(v[-1]) if v else -1
    except FileNotFoundError:
        return -1


def startup(sides, port, rounds, runs, md):
    cmds = [
        ("--version", ["--version"]),
        ("models list", ["models", "list"]),
        ("prompt, no log", ["-m", "fake", "-n", "hi"]),
        ("prompt, logged", ["-m", "fake", "hi"]),
        ("logs -n 1", ["logs", "-n", "1"]),
    ]
    res = {(s, c): [] for s in sides for c, _ in cmds}
    sqls = {}
    users = {s: mkuser(port) for s in sides}
    for s in sides:  # warm up and create the log db
        for _, a in cmds:
            run([sides[s], *a], env_for(users[s]))
    for r in range(rounds):
        for c, a in cmds:
            for s in sides:
                for _ in range(runs):
                    dt, _ = run([sides[s], *a], env_for(users[s]))
                    res[(s, c)].append(dt)
    for s in sides:
        for c, a in cmds:
            f = tempfile.mktemp()
            run([sides[s], *a], env_for(users[s], f))
            sqls[(s, c)] = sqlcount(f)
    py = {}
    for s in sides:
        pyexe = str(pathlib.Path(sides[s]).parent / "python")
        xs = []
        for _ in range(rounds * runs):
            dt, _ = run([pyexe, "-c", "pass"], env_for(users[s]))
            xs.append(dt)
        py[s] = xs
    md.append("\n## startup: wall ms, median (p10–p90), and SQL statements per run\n")
    md.append("| command | " + " | ".join(f"{s} ms | {s} SQL" for s in sides) + " |")
    md.append("|---|" + "---|---|" * len(sides))
    for c, _ in cmds:
        md.append(f"| `llm {c}` | " + " | ".join(f"{q(res[(s, c)])} | {sqls[(s, c)]}" for s in sides) + " |")
    md.append("| `python -c pass` | " + " | ".join(f"{q(py[s])} | -" for s in sides) + " |")
    return {f"{s}|{c}": v for (s, c), v in res.items()}


def importtime(sides, port, md):
    for s in sides:
        pyexe = str(pathlib.Path(sides[s]).parent / "python")
        p = subprocess.run([pyexe, "-X", "importtime", "-c", "import llm.cli"], env=env_for(mkuser(port)),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        rows = []
        for line in p.stderr.splitlines():
            m = re.match(r"import time:\s+(\d+) \|\s+(\d+) \|(\s*)(\S+)", line)
            if m:
                rows.append((int(m.group(2)), len(m.group(3)), m.group(4)))
        top = [r for r in rows if r[1] <= 3]
        top.sort(reverse=True)
        total = max((r[0] for r in rows), default=0)
        md.append(f"\n## importtime `import llm.cli` ({s}): biggest top-level imports (cumulative us)\n")
        md.append(f"total ≈ {total/1000:.0f} ms\n")
        md.append("| us | module |")
        md.append("|---|---|")
        for cum, depth, name in top[:25]:
            md.append(f"| {cum} | {'  ' * (depth // 2)}{name} |")


def convo(sides, port, turns, md):
    out = {}
    md.append(f"\n## convo: one `llm -c` process per turn, {turns} turns (wall ms, SQL statements)\n")
    md.append("| side | turns 1–10 ms | last 10 ms | turns 1–10 SQL | last 10 SQL | db size |")
    md.append("|---|---|---|---|---|---|")
    for s in sides:
        user = mkuser(port)
        walls, sql = [], []
        for i in range(turns + 1):
            f = tempfile.mktemp()
            args = ["-m", "fake", f"turn {i}: " + "lorem ipsum " * 40] if i == 0 else ["-c", f"turn {i}: " + "lorem ipsum " * 40]
            dt, _ = run([sides[s], *args], env_for(user, f))
            walls.append(dt)
            sql.append(sqlcount(f))
        size = (user / "logs.db").stat().st_size
        out[s] = {"wall": walls, "sql": sql}
        md.append(f"| {s} | {q(walls[1:11])} | {q(walls[-10:])} | {st.median(sql[1:11])} | {st.median(sql[-10:])} | {size//1024} KiB |")
    return out


def chat(sides, port, turns, md, logfile):
    out = {}
    md.append(f"\n## chat: `llm chat -m fake` fed {turns} lines on stdin; client time between requests\n")
    md.append("(gap = next request arrival - previous request arrival; the fake reply itself takes ~0 ms)\n")
    md.append("| side | turns 2–21 gap ms | last 20 gap ms | total s |")
    md.append("|---|---|---|---|")
    for s in sides:
        user = mkuser(port)
        pathlib.Path(logfile).write_text("")
        lines = "".join(f"line {i}: " + "lorem ipsum " * 40 + "\n" for i in range(turns)) + "quit\n"
        t = time.perf_counter()
        run([sides[s], "chat", "-m", "fake"], env_for(user), stdin=lines.encode())
        total = time.perf_counter() - t
        ts = [json.loads(x)["t"] for x in pathlib.Path(logfile).read_text().splitlines() if '"/v1/chat/completions"' in x]
        gaps = [(b - a) * 1000 for a, b in zip(ts, ts[1:])]
        out[s] = gaps
        md.append(f"| {s} | {q(gaps[:20])} | {q(gaps[-20:])} | {total:.1f} |")
    return out


def populate(side_py, user, port, singles, convo_turns):
    code = f"""
import llm, sqlite_utils
from llm.migrations import migrate
db = sqlite_utils.Database({str(user / 'logs.db')!r}); migrate(db)
m = llm.get_model('fake')
for i in range({singles}):
    r = m.prompt('single prompt %d ' % i + 'lorem ipsum ' * 30); r.text(); r.log_to_db(db)
c = m.conversation()
for i in range({convo_turns}):
    r = c.prompt('convo turn %d ' % i + 'lorem ipsum ' * 30); r.text(); r.log_to_db(db)
print(c.id)
"""
    p = subprocess.run([side_py, "-c", code], env=env_for(user), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if p.returncode:
        raise SystemExit(p.stderr[-3000:])
    return p.stdout.strip().splitlines()[-1]


def logs(sides, port, singles, convo_turns, runs, md):
    md.append(f"\n## logs: database with {singles} one-off prompts + one {convo_turns}-turn conversation\n")
    md.append("| command | " + " | ".join(f"{s} ms | {s} SQL" for s in sides) + " |")
    md.append("|---|" + "---|---|" * len(sides))
    rows = {}
    for s in sides:
        user = mkuser(port)
        pyexe = str(pathlib.Path(sides[s]).parent / "python")
        t = time.perf_counter()
        cid = populate(pyexe, user, port, singles, convo_turns)
        print(f"{s}: populated in {time.perf_counter()-t:.1f}s cid={cid}", flush=True)
        cmds = [
            ("logs (default -n 3)", ["logs"]),
            ("logs -n 50", ["logs", "-n", "50"]),
            ("logs -n 0 --json", ["logs", "-n", "0", "--json"]),
            ("logs --cid <convo> -n 0", ["logs", "--cid", cid, "-n", "0"]),
            ("logs -q lorem -n 20", ["logs", "-q", "lorem", "-n", "20"]),
            ("logs list --short -n 0", ["logs", "list", "--short", "-n", "0"]),
            ("-c (continue the long convo)", ["-c", "--cid", cid, "one more"]),
        ]
        for c, a in cmds:
            xs = []
            for _ in range(runs):
                dt, _ = run([sides[s], *a], env_for(user))
                xs.append(dt)
            f = tempfile.mktemp()
            run([sides[s], *a], env_for(user, f))
            rows.setdefault(c, {})[s] = (q(xs), sqlcount(f))
    for c, v in rows.items():
        md.append(f"| `llm {c}` | " + " | ".join(f"{v[s][0]} | {v[s][1]}" for s in sides) + " |")


def probe(sides, port, singles, turns, md):
    """Where the time goes: deep importtime, cProfile of one prompt, SQL histograms."""
    s = list(sides)[0]
    exe = sides[s]
    pyexe = str(pathlib.Path(exe).parent / "python")
    user = mkuser(port)
    # importtime, all depths: biggest self times and cumulative times under llm
    p = subprocess.run([pyexe, "-X", "importtime", "-c", "import llm.cli"], env=env_for(user),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    rows = []
    for line in p.stderr.splitlines():
        m = re.match(r"import time:\s+(\d+) \|\s+(\d+) \|(\s*)(\S+)", line)
        if m:
            rows.append((int(m.group(1)), int(m.group(2)), len(m.group(3)), m.group(4)))
    md.append(f"\n## probe ({s}): `import llm.cli` biggest cumulative imports at any depth (us)\n")
    md.append("| cumulative us | self us | depth | module |")
    md.append("|---|---|---|---|")
    for self_us, cum, depth, name in sorted(rows, key=lambda r: -r[1])[:45]:
        md.append(f"| {cum} | {self_us} | {depth // 2} | {name} |")
    # imports done during a prompt but not by `import llm.cli`
    base = {r[3] for r in rows}
    p = subprocess.run([pyexe, "-X", "importtime", exe, "-m", "fake", "-n", "hi"], env=env_for(user),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    extra = []
    for line in p.stderr.splitlines():
        m = re.match(r"import time:\s+(\d+) \|\s+(\d+) \|(\s*)(\S+)", line)
        if m and m.group(4) not in base:
            extra.append((int(m.group(2)), len(m.group(3)) // 2, m.group(4)))
    md.append(f"\n## probe: modules imported by `llm -m fake -n hi` on top of `import llm.cli` (top cumulative)\n")
    md.append("| cumulative us | depth | module |")
    md.append("|---|---|---|")
    for cum, depth, name in sorted(extra, key=lambda r: -r[0])[:25]:
        md.append(f"| {cum} | {depth} | {name} |")
    # cProfile of one prompt
    prof = tempfile.mktemp(suffix=".prof")
    subprocess.run([pyexe, "-m", "cProfile", "-o", prof, exe, "-m", "fake", "-n", "hi"], env=env_for(user),
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = subprocess.run([pyexe, "-c", f"import pstats; pstats.Stats({prof!r}).sort_stats('cumulative').print_stats(35)"],
                         stdout=subprocess.PIPE, text=True).stdout
    md.append("\n## probe: cProfile `llm -m fake -n hi` (top cumulative)\n")
    md.append("```")
    md.extend([l for l in out.splitlines() if l.strip()][:60])
    md.append("```")
    # SQL histograms on a populated db
    cid = populate(pyexe, user, port, singles, turns)
    for label, args in [("logs -n 3", ["logs", "-n", "3"]), ("logs list --short -n 0", ["logs", "list", "--short", "-n", "0"]),
                        ("-c (turn %d)" % (turns + 1), ["-c", "--cid", cid, "one more"])]:
        f, d = tempfile.mktemp(), tempfile.mktemp()
        e = env_for(user, f)
        e["SQLCOUNT_DETAIL"] = d
        subprocess.run([exe, *args], env=e, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        hist = json.load(open(d))
        md.append(f"\n## probe: SQL statements run by `llm {label}` (total {sqlcount(f)}), most frequent\n")
        md.append("| count | statement |")
        md.append("|---|---|")
        for k, v in hist[:12]:
            md.append(f"| {v} | `{k[:200]}` |")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--side", action="append", required=True, help="label=path/to/llm")
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--fake-log", required=True)
    ap.add_argument("--phases", default="startup,importtime,convo,chat,logs")
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--turns", type=int, default=200)
    ap.add_argument("--singles", type=int, default=3000)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    sides = dict(x.split("=", 1) for x in a.side)
    md = []
    raw = {}
    ph = a.phases.split(",")
    if "startup" in ph:
        raw["startup"] = startup(sides, a.port, a.rounds, a.runs, md)
    if "importtime" in ph:
        importtime(sides, a.port, md)
    if "convo" in ph:
        raw["convo"] = convo(sides, a.port, a.turns, md)
    if "chat" in ph:
        raw["chat"] = chat(sides, a.port, a.turns, md, a.fake_log)
    if "logs" in ph:
        logs(sides, a.port, a.singles, a.turns, max(3, a.runs // 2), md)
    if "probe" in ph:
        probe(sides, a.port, a.singles, a.turns, md)
    pathlib.Path(a.out + ".md").write_text("\n".join(md) + "\n")
    pathlib.Path(a.out + ".json").write_text(json.dumps(raw))
    print("\n".join(md))


if __name__ == "__main__":
    main()
