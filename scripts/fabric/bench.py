#!/usr/bin/env python3
"""Fabric CLI overhead against local fake OpenAI-compatible servers (no key, no cost).

Three vendors are configured like a typical user who set up more than one:
OpenAI (default, port A), Groq (port B) and Mistral (port C), all pointing at
fake servers. For each command we record wall time and how many requests each
fake server received per run (model-list calls vs chat calls). The /models
delay is varied to show what a real network round trip adds.
"""
import argparse
import json
import os
import pathlib
import shutil
import statistics as st
import subprocess
import time
import urllib.request

PORTS = {"OpenAI": 18080, "Groq": 18081, "Mistral": 18082}


def q(xs):
    xs = sorted(xs)
    med = st.median(xs)
    return f"{med:.1f} ({xs[len(xs)//10]:.1f}–{xs[(len(xs)*9)//10]:.1f})"


def setcfg(port, **kw):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/_config", data=json.dumps(kw).encode(), method="POST")
    urllib.request.urlopen(req).read()


def logcount(logs):
    out = {}
    for v, p in logs.items():
        n_models = n_chat = 0
        for line in pathlib.Path(p).read_text().splitlines():
            r = json.loads(line)
            if r["path"].rstrip("/").endswith("/models"):
                n_models += 1
            else:
                n_chat += 1
        out[v] = (n_models, n_chat)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--side", action="append", required=True, help="label=path/to/fabric")
    ap.add_argument("--repo", required=True, help="checkout with data/patterns")
    ap.add_argument("--logdir", required=True)
    ap.add_argument("--delays", default="0:0:0,300:300:300", help="per-vendor /models delay ms OpenAI:Groq:Mistral, comma separated")
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    sides = dict(x.split("=", 1) for x in a.side)

    home = pathlib.Path("/tmp/fhome")
    shutil.rmtree(home, ignore_errors=True)
    cfg = home / ".config/fabric"
    cfg.mkdir(parents=True)
    shutil.copytree(pathlib.Path(a.repo) / "data/patterns", cfg / "patterns")
    if (pathlib.Path(a.repo) / "data/strategies").exists():
        shutil.copytree(pathlib.Path(a.repo) / "data/strategies", cfg / "strategies")
    (cfg / ".env").write_text(
        "DEFAULT_VENDOR=OpenAI\nDEFAULT_MODEL=fake-model\n"
        f"OPENAI_API_KEY=fake\nOPENAI_API_BASE_URL=http://127.0.0.1:{PORTS['OpenAI']}/v1\n"
        f"GROQ_API_KEY=fake\nGROQ_API_BASE_URL=http://127.0.0.1:{PORTS['Groq']}/v1\n"
        f"MISTRAL_API_KEY=fake\nMISTRAL_API_BASE_URL=http://127.0.0.1:{PORTS['Mistral']}/v1\n"
    )
    env = dict(os.environ, HOME=str(home))
    for k in list(env):
        if k.endswith("_API_KEY") or k.startswith("OPENAI"):
            env.pop(k)
    logs = {v: os.path.join(a.logdir, f"{v}.log") for v in PORTS}

    cmds = [
        ("--version", ["--version"]),
        ("-l (list patterns)", ["-l"]),
        ("-p summarize (saved default model)", ["-p", "summarize"]),
        ("-p summarize --stream", ["-p", "summarize", "--stream"]),
        ("-p summarize -m fake-model", ["-p", "summarize", "-m", "fake-model"]),
        ("-p summarize -V OpenAI -m fake-model", ["-p", "summarize", "-V", "OpenAI", "-m", "fake-model"]),
        ("-p summarize -V groq -m GROQ-A", ["-p", "summarize", "-V", "groq", "-m", "GROQ-A"]),
        ("-p summarize -V OpenAI -m groq-a (wrong vendor)", ["-p", "summarize", "-V", "OpenAI", "-m", "groq-a"]),
        ("-L (list models)", ["-L"]),
    ]
    md = []
    outs = {}
    for s, exe in sides.items():
        for c, args in cmds:  # sanity + per-run request counts
            for p in logs.values():
                pathlib.Path(p).write_text("")
            r = subprocess.run([exe, *args], env=env, input=b"hello world", stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            outs[(s, c)] = (r.returncode, r.stdout, r.stderr)
            if r.returncode:
                print(f"[{s}] {c}: rc={r.returncode}\n{r.stderr.decode()[-1500:]}")
    if len(sides) > 1:
        md.append("\n## same exit code and output on every side?\n")
        names = list(sides)
        for c, _ in cmds:
            ref = outs[(names[0], c)]
            same = all(outs[(x, c)][:2] == ref[:2] for x in names[1:])
            errs = " / ".join(outs[(x, c)][2].decode(errors="replace").strip().splitlines()[-1][:120] if outs[(x, c)][2].strip() else "-" for x in names)
            md.append(f"- `fabric {c}`: rc {[outs[(x, c)][0] for x in names]}, stdout {'same' if same else 'DIFFERENT'}; last stderr line: {errs}")
    md.append("\n## requests each fabric run sends (per vendor: model-list calls / chat calls)\n")
    md.append("| command | " + " | ".join(f"{s}" for s in sides) + " |")
    md.append("|---|" + "---|" * len(sides))
    counts = {}
    for c, args in cmds:
        row = []
        for s, exe in sides.items():
            for p in logs.values():
                pathlib.Path(p).write_text("")
            subprocess.run([exe, *args], env=env, input=b"hello world", stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            n = logcount(logs)
            counts[(s, c)] = n
            row.append(", ".join(f"{v} {m}/{ch}" for v, (m, ch) in n.items()))
        md.append(f"| `fabric {c}` | " + " | ".join(row) + " |")

    for spec in a.delays.split(","):
        ds = [float(x) for x in spec.split(":")]
        for (v, port), d in zip(PORTS.items(), ds):
            setcfg(port, models_delay_ms=d)
        delay = spec
        res = {(s, c): [] for s in sides for c, _ in cmds}
        for _ in range(a.rounds):
            for c, args in cmds:
                for s, exe in sides.items():
                    for _ in range(a.runs):
                        t = time.perf_counter()
                        subprocess.run([exe, *args], env=env, input=b"hello world", stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                        res[(s, c)].append((time.perf_counter() - t) * 1000)
        md.append(f"\n## wall ms, median (p10–p90); /models answer delay OpenAI:Groq:Mistral = {delay} ms\n")
        md.append("| command | " + " | ".join(sides) + " |")
        md.append("|---|" + "---|" * len(sides))
        for c, _ in cmds:
            md.append(f"| `fabric {c}` | " + " | ".join(q(res[(s, c)]) for s in sides) + " |")
    for port in PORTS.values():
        setcfg(port, models_delay_ms=0)
    pathlib.Path(a.out).write_text("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    main()
