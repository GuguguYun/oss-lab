"""
Profile typical agent-memory / RAG operations on a txtai embeddings database.

usage: python explore.py <corpus.jsonl> <label> <outdir> [sizes] [model]

For each corpus size: index (content + hybrid BM25 + dense), single searches (dense, hybrid, SQL),
single-document upserts and deletes into the full index, save and load. Every phase is timed and
the slow ones are profiled with cProfile (top functions by cumulative and own time).
"""

import cProfile
import io
import json
import os
import pstats
import statistics
import sys
import tempfile
import time

from txtai import Embeddings


def load(path, limit):
    docs = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            row = json.loads(line)
            text = ((row.get("title") or "") + " " + (row.get("text") or "")).strip()
            if text:
                docs.append((str(row.get("_id", len(docs))), text))
            if len(docs) >= limit:
                break
    return docs


def profile(fn, out, title, top=25):
    pr = cProfile.Profile()
    pr.enable()
    start = time.perf_counter()
    result = fn()
    elapsed = time.perf_counter() - start
    pr.disable()
    s = io.StringIO()
    st = pstats.Stats(pr, stream=s)
    st.sort_stats("cumulative").print_stats(top)
    st.sort_stats("tottime").print_stats(top)
    out.write(f"\n===== {title}: {elapsed:.3f} s (profiled) =====\n{s.getvalue()}\n")
    return result, elapsed


def timed(fn, runs):
    times = []
    for i in range(runs):
        start = time.perf_counter()
        fn(i)
        times.append((time.perf_counter() - start) * 1000)
    times.sort()
    return {"p50": statistics.median(times), "p95": times[int(0.95 * (len(times) - 1))], "min": times[0], "max": times[-1], "n": len(times)}


def main():
    corpus, label, outdir = sys.argv[1], sys.argv[2], sys.argv[3]
    sizes = [int(x) for x in (sys.argv[4] if len(sys.argv) > 4 else "10000,50000").split(",")]
    model = sys.argv[5] if len(sys.argv) > 5 else "minishlab/potion-base-8M"
    os.makedirs(outdir, exist_ok=True)

    alldocs = load(corpus, max(sizes) + 2000)
    queries = [text[:80] for _, text in alldocs[-1000:-800]]
    extra = alldocs[-800:]
    results = {}
    prof = open(os.path.join(outdir, f"profile-{label}.txt"), "w")

    for n in sizes:
        docs = alldocs[:n]
        row = {}
        for name, config in (
            ("hybrid", {"path": model, "content": True, "hybrid": True}),
            ("dense", {"path": model, "content": True}),
        ):
            emb = Embeddings(config)
            _, row[f"{name}_index_s"] = profile(lambda: emb.index(docs), prof, f"{label} n={n} {name} index")

            row[f"{name}_search_ms"] = timed(lambda i: emb.search(queries[i % len(queries)], 10), 200)
            row[f"{name}_sql_ms"] = timed(
                lambda i: emb.search(f"select id, text, score from txtai where similar('{queries[i % len(queries)].replace(chr(39), '')}') limit 10"), 100
            )
            row[f"{name}_batchsearch100_ms"] = timed(lambda i: emb.batchsearch(queries[:100], 10), 5)

            # Single document upserts of new ids, then updates of existing ids, then deletes
            row[f"{name}_upsert_new_ms"] = timed(lambda i: emb.upsert([(f"new-{i}", extra[i][1])]), 40)
            row[f"{name}_upsert_existing_ms"] = timed(lambda i: emb.upsert([(docs[i * 7][0], extra[100 + i][1])]), 40)
            row[f"{name}_delete_ms"] = timed(lambda i: emb.delete([docs[1000 + i * 3][0]]), 40)
            profile(lambda: [emb.upsert([(f"prof-{i}", extra[300 + i][1])]) for i in range(20)], prof, f"{label} n={n} {name} 20 single upserts")
            profile(lambda: [emb.search(q, 10) for q in queries[:100]], prof, f"{label} n={n} {name} 100 searches")

            with tempfile.TemporaryDirectory() as d:
                start = time.perf_counter()
                emb.save(d)
                row[f"{name}_save_s"] = time.perf_counter() - start
                emb.close()
                start = time.perf_counter()
                emb = Embeddings()
                emb.load(d)
                row[f"{name}_load_s"] = time.perf_counter() - start
                row[f"{name}_count"] = emb.count()
                emb.close()

        results[n] = row
        print(json.dumps({n: row}, indent=1), flush=True)

    with open(os.path.join(outdir, f"result-{label}.json"), "w") as f:
        json.dump(results, f, indent=1)
    prof.close()


if __name__ == "__main__":
    main()
