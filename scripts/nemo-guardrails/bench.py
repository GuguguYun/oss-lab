"""NeMo Guardrails framework overhead against fakellm (OpenAI compatible, no key).

python bench.py import
python bench.py init <engine: llmrails|guardrails> <config dir>
python bench.py gen <engine> <config dir> <n> <concurrency> [profile_out]
python bench.py direct <n> <concurrency>
Prints one JSON line.
"""
import asyncio, json, os, statistics as st, sys, time

BASE = os.environ.get("FAKE", "http://127.0.0.1:9100")
MSG = [{"role": "user", "content": "Hello there, how are you today? " * 4}]


def pct(v, p):
    v = sorted(v)
    return v[int((len(v) - 1) * p)] if v else 0


async def run_many(fn, n, c):
    lat = []
    sem = asyncio.Semaphore(c)

    async def one():
        async with sem:
            s = time.perf_counter()
            await fn()
            lat.append((time.perf_counter() - s) * 1000)

    t0 = time.perf_counter()
    await asyncio.gather(*(one() for _ in range(n)))
    wall = time.perf_counter() - t0
    return {"lat_p50": st.median(lat), "lat_p99": pct(lat, .99), "rps": n / wall}


def main():
    mode = sys.argv[1]
    if mode == "import":
        t = time.perf_counter()
        from nemoguardrails import LLMRails, RailsConfig  # noqa
        print(json.dumps({"import_s": time.perf_counter() - t}))
        return
    if mode == "direct":
        import openai
        cl = openai.AsyncOpenAI(base_url=BASE + "/v1", api_key="sk-fake", max_retries=0)
        n, c = int(sys.argv[2]), int(sys.argv[3])

        async def fn():
            await cl.chat.completions.create(model="gpt-4o-mini", messages=MSG, max_tokens=16)

        async def go():
            await run_many(fn, 20, 1)
            return await run_many(fn, n, c)
        r = asyncio.run(go())
        r.update(mode="direct", n=n, c=c)
        print(json.dumps(r))
        return
    engine, cfg_dir = sys.argv[2], sys.argv[3]
    t0 = time.perf_counter()
    import warnings
    warnings.simplefilter("ignore")
    from nemoguardrails import LLMRails, RailsConfig, Guardrails
    from nemoguardrails.guardrails.guardrails import Guardrails as _G
    t1 = time.perf_counter()
    config = RailsConfig.from_path(cfg_dir)
    t2 = time.perf_counter()
    if engine == "guardrails":
        rails = _G(config, require_iorails=True)
    else:
        rails = _G(config, use_iorails=False)
    t3 = time.perf_counter()
    if mode == "init":
        print(json.dumps({"mode": "init", "engine": engine, "cfg": os.path.basename(cfg_dir), "import_s": t1 - t0, "config_s": t2 - t1, "llmrails_s": t3 - t2}))
        return
    n, c = int(sys.argv[4]), int(sys.argv[5])
    prof = sys.argv[6] if len(sys.argv) > 6 else None
    stats = {}

    async def fn():
        r = await rails.generate_async(messages=MSG)
        stats["last"] = r

    async def go():
        await run_many(fn, 20, 1)
        if prof:
            import cProfile, pstats, io
            pr = cProfile.Profile()
            pr.enable()
            res = await run_many(fn, n, c)
            pr.disable()
            s = io.StringIO()
            pstats.Stats(pr, stream=s).sort_stats("cumulative").print_stats(45)
            s2 = io.StringIO()
            pstats.Stats(pr, stream=s2).sort_stats("tottime").print_stats(30)
            open(prof, "w").write(s.getvalue() + "\n\n==== tottime ====\n" + s2.getvalue())
            return res
        return await run_many(fn, n, c)
    r = asyncio.run(go())
    last = stats.get("last")
    r.update(mode="gen", engine=engine, cfg=os.path.basename(cfg_dir), n=n, c=c, reply=str(last)[:120])
    print(json.dumps(r))


if __name__ == "__main__":
    main()
    sys.stdout.flush()
    os._exit(0)
