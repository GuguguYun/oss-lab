"""openlit SDK overhead on OpenAI client calls, against fakellm (OpenAI API + OTLP sink on one port).

python bench.py calls  <none|openlit> <n> <stream:0|1> <max_tokens> [pricing_json]
python bench.py init   <pricing: default|local> [pricing_json]
Prints one JSON line.
"""
import json, os, statistics as st, sys, time

BASE = os.environ.get("FAKE", "http://127.0.0.1:9100")


def pct(v, p):
    v = sorted(v)
    return v[int((len(v) - 1) * p)] if v else 0


def calls(mode, n, stream, max_tokens, pricing=None):
    t0 = time.perf_counter()
    if mode == "openlit":
        import openlit
        t_imp = time.perf_counter() - t0
        t1 = time.perf_counter()
        openlit.init(otlp_endpoint=BASE, pricing_json=pricing, application_name="bench", environment="ci")
        t_init = time.perf_counter() - t1
    else:
        t_imp = t_init = 0.0
    import openai
    cl = openai.OpenAI(base_url=BASE + "/v1", api_key="sk-fake", max_retries=0)
    msgs = [{"role": "system", "content": "You are a helpful assistant."}, {"role": "user", "content": "hello " * 50}]

    def one():
        s = time.perf_counter()
        first = None
        if stream:
            r = cl.chat.completions.create(model="gpt-4o-mini", messages=msgs, max_tokens=max_tokens, stream=True,
                                           stream_options={"include_usage": True})
            nchunk = 0
            for ch in r:
                if first is None and ch.choices and ch.choices[0].delta.content:
                    first = time.perf_counter() - s
                nchunk += 1
        else:
            r = cl.chat.completions.create(model="gpt-4o-mini", messages=msgs, max_tokens=max_tokens)
            assert r.choices[0].message.content
        return time.perf_counter() - s, first

    for _ in range(min(50, n // 10 + 5)):
        one()
    lat, ttft = [], []
    for _ in range(n):
        a, b = one()
        lat.append(a * 1000)
        if b is not None:
            ttft.append(b * 1000)
    if mode == "openlit":
        import openlit  # noqa
        from opentelemetry import trace
        t2 = time.perf_counter()
        try:
            trace.get_tracer_provider().force_flush()
        except Exception:
            pass
        flush = time.perf_counter() - t2
    else:
        flush = 0.0
    return {"mode": mode, "n": n, "stream": stream, "max_tokens": max_tokens,
            "lat_p50": st.median(lat), "lat_mean": st.mean(lat), "lat_p99": pct(lat, .99),
            "ttft_p50": st.median(ttft) if ttft else 0, "import_s": t_imp, "init_s": t_init, "flush_s": flush}


def init_only(pricing, path=None):
    t0 = time.perf_counter()
    import openlit
    t1 = time.perf_counter()
    openlit.init(otlp_endpoint=BASE, pricing_json=path if pricing == "local" else None,
                 application_name="bench", environment="ci")
    t2 = time.perf_counter()
    return {"pricing": pricing, "import_s": t1 - t0, "init_s": t2 - t1}


if __name__ == "__main__":
    if sys.argv[1] == "calls":
        r = calls(sys.argv[2], int(sys.argv[3]), sys.argv[4] == "1", int(sys.argv[5]), sys.argv[6] if len(sys.argv) > 6 else None)
    else:
        r = init_only(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
    print(json.dumps(r))
    sys.stdout.flush()
    os._exit(0)  # do not let exporter shutdown hooks add to the wall time of the step
