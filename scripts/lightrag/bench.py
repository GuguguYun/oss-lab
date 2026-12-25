"""LightRAG ingestion overhead with a fake LLM and a fake embedding function.

Usage: python bench.py WORKDIR MODE N [llm_delay_s]
  MODE  seq    insert N documents one by one (ainsert(text) per document)
        batch  insert N documents with one ainsert(list)
Prints per-document insert time (seq), bytes written to the working directory,
LLM / embedding call counts, peak concurrent LLM calls and query latency.
No network, no API key: the LLM returns deterministic extraction rows built
from the words in the chunk, the embedding is a hash of the text.
"""
import asyncio
import hashlib
import json
import os
import random
import re
import resource
import statistics
import sys
import time
from collections import Counter

import numpy as np

from lightrag import LightRAG, QueryParam
from lightrag.utils import EmbeddingFunc

WORDS = ("agent retrieval document chunk index memory vector pipeline parser token context window "
         "graph entity relation summary query answer source page table figure section paragraph "
         "heading list item model latency throughput cache batch stream request response server "
         "client storage write read file").split()
STATS = Counter()
INFLIGHT = {"now": 0, "max": 0}
DELAY = 0.0
TD, CD = "<|#|>", "<|COMPLETE|>"


def make_doc(i, rng):
    # ~3 KB: a few shared concepts plus document-specific named things
    names = [f"Project{i}x{k}" for k in range(4)]
    sents = []
    for _ in range(40):
        ws = [rng.choice(WORDS) for _ in range(rng.randint(8, 14))]
        if rng.random() < 0.3:
            ws.insert(rng.randrange(len(ws)), rng.choice(names))
        sents.append(" ".join(ws).capitalize() + ".")
    return " ".join(sents)


def extraction(text):
    toks = re.findall(r"[A-Za-z][A-Za-z0-9]+", text)
    seen, ents = set(), []
    for t in toks:
        k = t.lower()
        if k in seen:
            continue
        seen.add(k)
        ents.append(t[0].upper() + t[1:])
        if len(ents) >= 10:
            break
    rows = [f"entity{TD}{e}{TD}Concept{TD}{e} is mentioned in the text in relation to " + ", ".join(ents[:3]) + "." for e in ents]
    for a, b in zip(ents, ents[1:]):
        rows.append(f"relation{TD}{a}{TD}{b}{TD}co-occurrence{TD}{a} and {b} appear together in the text.")
    return "\n".join(rows) + "\n" + CD


async def fake_llm(prompt, system_prompt=None, history_messages=None, keyword_extraction=False, **kwargs):
    INFLIGHT["now"] += 1
    INFLIGHT["max"] = max(INFLIGHT["max"], INFLIGHT["now"])
    try:
        if DELAY:
            await asyncio.sleep(DELAY)
        if keyword_extraction or "high_level_keywords" in (prompt + (system_prompt or "")):
            STATS["llm_keywords"] += 1
            return json.dumps({"high_level_keywords": ["pipeline"], "low_level_keywords": ["Agent", "Index"]})
        m = re.search(r"---Input Text---\s*```\s*(.*?)```", prompt, re.S)
        if m:
            if history_messages:
                STATS["llm_gleaning"] += 1
                return CD
            STATS["llm_extract"] += 1
            return extraction(m.group(1))
        if "---Input Text---" in (system_prompt or "") or "Description List" in (prompt + (system_prompt or "")):
            STATS["llm_summary"] += 1
            return "A merged description of the entity across documents."
        STATS["llm_other"] += 1
        return "Answer."
    finally:
        INFLIGHT["now"] -= 1


async def fake_embed(texts, **kwargs):
    STATS["embed_calls"] += 1
    STATS["embed_texts"] += len(texts)
    out = np.empty((len(texts), 64), dtype=np.float32)
    for i, t in enumerate(texts):
        h = hashlib.sha256(t.encode()).digest() * 8
        out[i] = np.frombuffer(h[:256], dtype=np.uint8)[:64].astype(np.float32) / 255.0
    return out


def dir_bytes(d):
    return sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(d) for f in fs)


def write_bytes():
    try:
        for line in open("/proc/self/io"):
            if line.startswith("wchar:"):
                return int(line.split()[1])
    except OSError:
        pass
    return 0


TIMERS = Counter()


def _install_store_timers():
    """Measure wall time spent inside the store snapshot writers (they run in worker threads)."""
    import functools
    import importlib

    def wrap(owner, name, key, static=False):
        orig = getattr(owner, name)
        fn = orig.__func__ if isinstance(orig, staticmethod) else orig

        @functools.wraps(fn)
        def timed(*a, **kw):
            t = time.perf_counter()
            try:
                return fn(*a, **kw)
            finally:
                dt = time.perf_counter() - t
                TIMERS[key] += dt
                TIMERS[key + "_n"] += 1
                if key == "write_json_s" and len(a) > 1:
                    TIMERS["write_json:" + os.path.basename(str(a[1]))] += dt
        setattr(owner, name, staticmethod(timed) if static else timed)

    for mod in ("lightrag.kg.json_kv_impl", "lightrag.kg.json_doc_status_impl"):
        m = importlib.import_module(mod)
        if hasattr(m, "write_json"):
            wrap(m, "write_json", "write_json_s")
    nx = importlib.import_module("lightrag.kg.networkx_impl")
    wrap(nx.NetworkXStorage, "write_nx_graph", "write_graphml_s", static=True)
    try:
        import nano_vectordb
        wrap(nano_vectordb.NanoVectorDB, "save", "nano_save_s")
    except Exception:  # noqa: BLE001
        pass


async def main():
    global DELAY
    _install_store_timers()
    wd, mode, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
    DELAY = float(sys.argv[4]) if len(sys.argv) > 4 else 0.0
    os.makedirs(wd, exist_ok=True)
    rng = random.Random(7)
    docs = [make_doc(i, rng) for i in range(n)]
    rag = LightRAG(working_dir=wd, llm_model_func=fake_llm,
                   embedding_func=EmbeddingFunc(embedding_dim=64, max_token_size=8192, func=fake_embed))
    await rag.initialize_storages()
    res = {"mode": mode, "n": n, "delay": DELAY}
    t0 = time.perf_counter()
    w0 = write_bytes()
    if mode == "seq":
        per = []
        for i, d in enumerate(docs):
            t = time.perf_counter()
            await rag.ainsert(d)
            per.append(time.perf_counter() - t)
            if (i + 1) in (1, 10, 50, 100, 200, 400, 800, 1600):
                print(json.dumps({"after": i + 1, "last_s": round(per[-1], 4), "dir_bytes": dir_bytes(wd),
                                  "wchar_total": write_bytes() - w0}), flush=True)
        k = max(1, n // 10)
        res["first10pct_median_s"] = statistics.median(per[:k])
        res["last10pct_median_s"] = statistics.median(per[-k:])
        res["per_doc_s"] = [round(x, 4) for x in per]
    else:
        await rag.ainsert(docs)
    res["insert_total_s"] = time.perf_counter() - t0
    res["wchar_bytes"] = write_bytes() - w0
    res["dir_bytes"] = dir_bytes(wd)
    res["files"] = {f: os.path.getsize(os.path.join(wd, f)) for f in sorted(os.listdir(wd)) if os.path.isfile(os.path.join(wd, f))}
    res["max_inflight_llm"] = INFLIGHT["max"]
    res["stats"] = dict(STATS)
    res["store_write_timers"] = {k: (round(v, 3) if isinstance(v, float) else v) for k, v in TIMERS.items()}
    qs = []
    for q in ("how does the agent use the index", "what is Project3x1"):
        t = time.perf_counter()
        await rag.aquery(q, param=QueryParam(mode="hybrid", only_need_context=True))
        qs.append(time.perf_counter() - t)
    res["query_s"] = qs
    res["maxrss_mb"] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024
    await rag.finalize_storages()
    out = {k: v for k, v in res.items() if k != "per_doc_s"}
    print("RESULT " + json.dumps(out), flush=True)
    json.dump(res, open(os.path.join(os.path.dirname(wd.rstrip('/')) or ".", f"lightrag-{mode}-{n}.json"), "w"))


if __name__ == "__main__":
    asyncio.run(main())
