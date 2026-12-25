"""One cold openlit.init() in this process; print timing, which libraries got wrapped, and how many
openlit.instrumentation modules were imported.  usage: initab.py <label> <pricing_json> [profile_out]"""
import json, os, sys, time

label, pricing = sys.argv[1], sys.argv[2]
prof = sys.argv[3] if len(sys.argv) > 3 else None
t0 = time.perf_counter()
import openlit  # noqa: E402
t1 = time.perf_counter()
if prof:
    import cProfile, pstats, io
    pr = cProfile.Profile()
    pr.enable()
openlit.init(otlp_endpoint=os.environ.get("FAKE", "http://127.0.0.1:9100"), pricing_json=pricing,
             application_name="bench", environment="ci")
t2 = time.perf_counter()
if prof:
    pr.disable()
    s = io.StringIO()
    pstats.Stats(pr, stream=s).sort_stats("cumulative").print_stats(40)
    open(prof, "w").write(s.getvalue())
mods = sorted(m for m in sys.modules if m.startswith("openlit.instrumentation."))
top = sorted({".".join(m.split(".")[:3]) for m in mods})
# which client methods are wrapped (wrapt FunctionWrapper) — must be the same before and after
wrapped = []
try:
    import openai.resources.chat.completions as occ
    for cls in ("Completions", "AsyncCompletions"):
        f = getattr(getattr(occ, cls), "create")
        wrapped.append(f"openai.{cls}.create:{type(f).__name__}")
except Exception as e:
    wrapped.append(f"openai: {e}")
try:
    import httpx
    wrapped.append(f"httpx.Client.send:{type(httpx.Client.send).__name__}")
except Exception as e:
    wrapped.append(f"httpx: {e}")
try:
    import requests
    wrapped.append(f"requests.Session.send:{type(requests.Session.send).__name__}")
except Exception as e:
    wrapped.append(f"requests: {e}")
print(json.dumps({"label": label, "import_s": t1 - t0, "init_s": t2 - t1, "instr_modules": len(mods),
                  "instr_packages": len(top), "wrapped": wrapped}))
sys.stdout.flush()
os._exit(0)
