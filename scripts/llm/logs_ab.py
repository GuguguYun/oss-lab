#!/usr/bin/env python3
"""Compare and time `llm logs` between two llm installs on the same logs.db.

  compare  run every variant on both sides, compare stdout, stderr and exit
           code byte for byte; the database must be unchanged afterwards
  time     wall time of selected variants, sides alternated: R rounds of N
           runs, median per round, then the median of the round medians
           and the min-max of the round medians
  sql      SQL statements per command (scripts/llm/sqlcount), by statement
"""
import argparse
import difflib
import hashlib
import json
import os
import pathlib
import statistics as st
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent


def env_for(user, sqlout=None, detail=None):
    e = dict(os.environ)
    e["LLM_USER_PATH"] = str(user)
    e.pop("OPENAI_API_KEY", None)
    e["PYTHONHASHSEED"] = "0"
    if sqlout:
        e["PYTHONPATH"] = str(HERE / "sqlcount")
        e["SQLCOUNT_OUT"] = str(sqlout)
        if detail:
            e["SQLCOUNT_DETAIL"] = str(detail)
    return e


def run(exe, args, env):
    t = time.perf_counter()
    p = subprocess.run([exe, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL)
    return (time.perf_counter() - t) * 1000, p


def sha(path):
    return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()


def variants(user):
    import sqlite3

    db = sqlite3.connect(user / "logs.db")
    q = lambda sql: [r[0] for r in db.execute(sql)]  # noqa: E731
    threads = q("select thread_id from turns group by thread_id order by count(*) desc, thread_id")
    longest = threads[0]
    short_threads = q("select thread_id from turns group by thread_id having count(*) between 2 and 10 order by thread_id")[:2]
    legacy_cid = (q("select conversation_id from responses where id not in (select id from turns) order by id") or [None])[0]
    frag_hash = q("select hash from fragments where id in (select fragment_id from turn_fragments) order by id")[:1]
    turn_ids = q("select id from turns order by id")
    mid = turn_ids[len(turn_ids) // 2]
    schema = "name, age int, note"
    v = [
        [], ["-n", "0"], ["-n", "5"], ["-n", "50"],
        ["-n", "0", "--json"], ["-n", "5", "--json"],
        ["-n", "0", "-s"], ["-n", "0", "-s", "-u"], ["-n", "0", "-u"],
        ["-n", "0", "-t"], ["-n", "0", "-t", "--json"], ["-n", "0", "-t", "-s"],
        ["-n", "0", "-e"], ["-n", "0", "-e", "--json"],
        ["list", "--short", "-n", "0"], ["list", "-n", "0", "--json"],
        ["-c"], ["-c", "--json"], ["-c", "-s"], ["-r"], ["-c", "-x"], ["-c", "--xl"],
        ["-n", "0", "-x"], ["-n", "0", "--xl"],
        ["--cid", longest, "-n", "0"], ["--cid", longest, "-n", "0", "--json"], ["--cid", longest, "-s"],
        ["-m", "rich", "-n", "0"], ["-m", "rich", "-n", "0", "--json"], ["-m", "echo", "-n", "0", "--json"],
        ["-m", "fake", "-n", "20", "--json"], ["-m", "legacy-model", "-n", "0", "--json"],
        ["-q", "conversation", "-n", "0"], ["-q", "conversation", "-l", "-n", "0", "--json"], ["-q", "otters", "-n", "10", "-s"],
        ["-T", "lab_lookup", "-n", "0"], ["-T", "lab_lookup", "-n", "0", "--json"], ["--tools", "-n", "0", "-s"],
        ["-T", "Folder_list_files", "-n", "0", "--json"],
        ["-f", "longdoc", "-n", "0"], ["-f", "longdoc", "-n", "0", "--json", "-e"],
        ["--schema", schema, "-n", "0"], ["--schema", schema, "--data"], ["--schema", schema, "--data-array"],
        ["--schema", schema, "--data-ids"], ["--schema-multi", schema, "--data", "--data-key", "items"],
        ["--id-gt", mid, "-n", "0", "--json"], ["--id-gte", mid, "-n", "0", "-s"],
    ]
    for t in short_threads:
        v += [["--cid", t], ["--cid", t, "--json"], ["--cid", t, "-s", "-u"]]
    if legacy_cid:
        v += [["--cid", legacy_cid, "--json"], ["--cid", legacy_cid]]
    if frag_hash:
        v += [["-f", frag_hash[0], "-n", "0", "-s"]]
    return [["logs", *x] for x in v]


def compare(sides, user, out):
    before = sha(user / "logs.db")
    vs = variants(user)
    lines, bad = [], 0
    for args in vs:
        res = {}
        for s, exe in sides.items():
            _, p = run(exe, args, env_for(user))
            res[s] = p
        a, b = list(res.values())
        same = a.stdout == b.stdout and a.stderr == b.stderr and a.returncode == b.returncode
        label = " ".join(args)
        lines.append(f"| `llm {label}` | {a.returncode} | {len(a.stdout)} | {hashlib.sha256(a.stdout).hexdigest()[:12]} | {'same' if same else '**DIFFERENT**'} |")
        if not same:
            bad += 1
            names = list(res)
            diff = difflib.unified_diff(
                a.stdout.decode(errors="replace").splitlines(), b.stdout.decode(errors="replace").splitlines(),
                names[0], names[1], lineterm="", n=2)
            print(f"DIFF llm {label} (exit {a.returncode} vs {b.returncode})")
            print("\n".join(list(diff)[:60]))
            print("stderr:", a.stderr.decode()[-500:], "||", b.stderr.decode()[-500:])
    after = sha(user / "logs.db")
    md = [f"\n## compare: {len(vs)} variants, {bad} different; logs.db sha256 before {before[:16]} after {after[:16]}\n",
          "| command | exit | stdout bytes | stdout sha256 | result |", "|---|---|---|---|---|", *lines]
    pathlib.Path(out + "-compare.md").write_text("\n".join(md) + "\n")
    return md, bad + (before != after)


def timing(sides, user, cmds, rounds, runs):
    res = {(s, c): [] for s in sides for c in cmds}
    for s, exe in sides.items():  # warm up
        for c in cmds:
            run(exe, c.split(), env_for(user))
    for _ in range(rounds):
        for c in cmds:
            for s, exe in sides.items():
                xs = [run(exe, c.split(), env_for(user))[0] for _ in range(runs)]
                res[(s, c)].append(st.median(xs))
    md = [f"\n## time: ms, median of {rounds} round medians ({runs} runs each), (min-max of the round medians)\n",
          "| command | " + " | ".join(sides) + " | change |", "|---|" + "---|" * (len(sides) + 1)]
    for c in cmds:
        meds = [st.median(res[(s, c)]) for s in sides]
        cells = [f"{st.median(res[(s, c)]):.1f} ({min(res[(s, c)]):.1f}-{max(res[(s, c)]):.1f})" for s in sides]
        md.append(f"| `llm {c}` | " + " | ".join(cells) + f" | {100 * (meds[-1] - meds[0]) / meds[0]:+.0f}% |")
    return md, {f"{s}|{c}": v for (s, c), v in res.items()}


def sql(sides, user, cmds):
    md = ["\n## sql: statements per command (all connections, incl. SAVEPOINT/RELEASE)\n",
          "| command | " + " | ".join(sides) + " |", "|---|" + "---|" * len(sides)]
    hists = {}
    for c in cmds:
        cells = []
        for s, exe in sides.items():
            f, d = tempfile.mktemp(), tempfile.mktemp()
            _, p = run(exe, c.split(), env_for(user, f, d))
            n = pathlib.Path(f).read_text().split()[-1]
            cells.append(n)
            hists[(s, c)] = json.load(open(d))
        md.append(f"| `llm {c}` | " + " | ".join(cells) + " |")
    for (s, c), h in hists.items():
        if sum(n for _, n in h) >= 1000:
            md.append(f"\n### most frequent statements, `llm {c}` ({s})\n")
            md.append("| count | statement |")
            md.append("|---|---|")
            for k, n in h[:8]:
                md.append(f"| {n} | `{k[:160]}` |")
    return md


def fresh_user(user):
    "A throwaway copy of the user directory, so a run that logs leaves the original alone."
    import shutil

    d = pathlib.Path(tempfile.mkdtemp(prefix="llmrun-"))
    for name in ("logs.db", "extra-openai-models.yaml"):
        shutil.copy(user / name, d / name)
    return d


def cont(sides, user, longest, rounds, runs, fake_log, chat_lines):
    """Continue the longest conversation: `llm --cid X prompt` (one process per turn)
    and `llm chat --cid X` fed several lines (client time between requests), sides
    alternated, every run on a fresh copy of logs.db. Needs the fake server."""
    prompt = ["--cid", longest, "one more question " + "lorem ipsum " * 20]
    walls = {s: [] for s in sides}
    gaps = {s: [] for s in sides}
    sqls, stored = {}, {}
    import sqlite3

    for s, exe in sides.items():
        f = tempfile.mktemp()
        u = fresh_user(user)
        _, p = run(exe, prompt, env_for(u, f))
        assert p.returncode == 0, p.stderr.decode()[-2000:]
        sqls[s] = pathlib.Path(f).read_text().split()[-1]
        db = sqlite3.connect(u / "logs.db")
        stored[s] = (
            db.execute("select hash, parent_hash, role, provider_metadata from messages order by hash").fetchall(),
            db.execute("select message_hash, position, type, tool_name, text, payload from parts order by message_hash, position").fetchall(),
            db.execute("select parent_message_hash, tip_message_hash, model from turns order by id").fetchall(),
        )
    same_store = len({repr(v) for v in stored.values()}) == 1
    lines = "".join(f"chat line {i} " + "lorem ipsum " * 20 + "\n" for i in range(chat_lines)) + "quit\n"
    for _ in range(rounds):
        for s, exe in sides.items():
            xs = []
            for _ in range(runs):
                u = fresh_user(user)
                dt, p = run(exe, prompt, env_for(u))
                assert p.returncode == 0, p.stderr.decode()[-2000:]
                xs.append(dt)
            walls[s].append(st.median(xs))
            u = fresh_user(user)
            offset = pathlib.Path(fake_log).stat().st_size
            p = subprocess.run([exe, "chat", "--cid", longest], env=env_for(u), input=lines.encode(),
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert p.returncode == 0, p.stderr.decode()[-2000:]
            with open(fake_log) as fh:
                fh.seek(offset)
                ts = [json.loads(x)["t"] for x in fh.read().splitlines() if '"/v1/chat/completions"' in x]
            gaps[s].append(st.median([(b - a) * 1000 for a, b in zip(ts, ts[1:])]))
    md = [f"\n## continue the longest conversation ({rounds} rounds, sides alternated, fresh copy of logs.db per run)\n",
          "| measure | " + " | ".join(sides) + " | change |", "|---|" + "---|" * (len(sides) + 1)]
    for label, d in ((f"`llm --cid <longest> ...` wall ms, median of {runs} per round", walls),
                     (f"`llm chat --cid <longest>` fed {chat_lines} lines: ms between requests, median per round", gaps)):
        meds = [st.median(d[s]) for s in sides]
        md.append(f"| {label} | " + " | ".join(f"{st.median(d[s]):.1f} ({min(d[s]):.1f}-{max(d[s]):.1f})" for s in sides)
                  + f" | {100 * (meds[-1] - meds[0]) / meds[0]:+.0f}% |")
    md.append("| `llm --cid <longest> ...` SQL statements | " + " | ".join(sqls[s] for s in sides) + " | |")
    counts = " / ".join(f"{len(stored[s][0])} messages, {len(stored[s][1])} parts, {len(stored[s][2])} turns" for s in sides)
    md.append(f"\nAfter one `llm --cid` turn on each side, messages, parts and turn links are "
              f"{'identical' if same_store else '**DIFFERENT**'} ({counts}).")
    return md, {"walls": walls, "gaps": gaps, "sql": sqls, "same_store": same_store}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--side", action="append", required=True, help="label=path/to/llm (base first)")
    ap.add_argument("--user", required=True)
    ap.add_argument("--phases", default="compare,sql,time")
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--cmds", default="")
    ap.add_argument("--fake-log", default="")
    ap.add_argument("--chat-lines", type=int, default=20)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    sides = dict(x.split("=", 1) for x in a.side)
    user = pathlib.Path(a.user)
    longest = None
    if "{longest}" in a.cmds or "cont" in a.phases:
        import sqlite3

        longest = sqlite3.connect(user / "logs.db").execute(
            "select thread_id from turns group by thread_id order by count(*) desc limit 1").fetchone()[0]
    cmds = [c.replace("{longest}", longest or "") for c in a.cmds.split(";") if c.strip()]
    md, rc = [], 0
    if "compare" in a.phases:
        m, rc = compare(sides, user, a.out)
        md += m
    if "sql" in a.phases:
        md += sql(sides, user, cmds)
    if "time" in a.phases:
        m, raw = timing(sides, user, cmds, a.rounds, a.runs)
        md += m
        pathlib.Path(a.out + "-time.json").write_text(json.dumps(raw))
    if "cont" in a.phases:
        m, raw = cont(sides, user, longest, a.rounds, a.runs, a.fake_log, a.chat_lines)
        md += m
        rc = rc or not raw["same_store"]
        pathlib.Path(a.out + "-cont.json").write_text(json.dumps(raw))
    pathlib.Path(a.out + ".md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    sys.exit(1 if rc else 0)


if __name__ == "__main__":
    main()
