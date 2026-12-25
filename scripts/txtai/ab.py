"""
A/B timing of txtai keyword and hybrid indexes for single-document workloads (agent memory / RAG).

usage: python ab.py <corpus.jsonl> <side> <round> <outdir> <sizes> <model>

The txtai source under test comes from PYTHONPATH. For each corpus size and each config (keyword: BM25 terms index
with content, hybrid: BM25 + dense with content) it times: index build, single searches, a 100 query batchsearch,
single-document upserts of new ids, upserts of existing ids and deletes. It also records every search result
(ids and scores) and the final index state so sides can be compared for identical output.
"""

import hashlib
import json
import os
import statistics
import sys
import time

import txtai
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


def timed(fn, runs):
    times = []
    for i in range(runs):
        start = time.perf_counter()
        fn(i)
        times.append((time.perf_counter() - start) * 1000)
    s = sorted(times)
    return {"p50": statistics.median(s), "p95": s[int(0.95 * (len(s) - 1))], "mean": statistics.fmean(s), "n": len(s)}


def digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True, default=str).encode()).hexdigest()[:16]


def main():
    corpus, side, rnd, outdir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
    sizes = [int(x) for x in sys.argv[5].split(",")]
    model = sys.argv[6]
    os.makedirs(outdir, exist_ok=True)

    alldocs = load(corpus, max(sizes) + 2000)
    queries = [text[:80] for _, text in alldocs[-1000:-800]]
    extra = alldocs[-800:]

    out = {"side": side, "round": rnd, "txtai": txtai.__file__, "results": {}, "outputs": {}}
    for n in sizes:
        docs = alldocs[:n]
        for name, config in (
            ("keyword", {"keyword": True, "content": True}),
            ("hybrid", {"path": model, "content": True, "hybrid": True}),
        ):
            key = f"{name}-{n}"
            row, outputs = {}, {}
            emb = Embeddings(config)

            start = time.perf_counter()
            emb.index(docs)
            row["index_s"] = time.perf_counter() - start

            # Warm up caches the same way on every side
            for q in queries[:20]:
                emb.search(q, 10)

            row["search_ms"] = timed(lambda i: emb.search(queries[i % len(queries)], 10), 400)
            row["batchsearch100_ms"] = timed(lambda i: emb.batchsearch(queries[:100], 10), 5)
            outputs["search"] = [emb.search(q, 10) for q in queries[:100]]

            row["upsert_new_ms"] = timed(lambda i: emb.upsert([(f"new-{i}", extra[i][1])]), 60)
            row["upsert_existing_ms"] = timed(lambda i: emb.upsert([(docs[i * 7][0], extra[100 + i][1])]), 30)
            row["delete_ms"] = timed(lambda i: emb.delete([docs[1000 + i * 3][0]]), 30)

            # Interleaved write then read, like an agent storing a memory and recalling one
            row["upsert_then_search_ms"] = timed(
                lambda i: (emb.upsert([(f"mem-{i}", extra[200 + i][1])]), emb.search(queries[(i * 3) % len(queries)], 10)), 60
            )

            outputs["after"] = [emb.search(q, 10) for q in queries[100:150]]
            outputs["count"] = emb.count()
            emb.close()

            out["results"][key] = row
            out["outputs"][key] = {"digest": digest(outputs), "count": outputs["count"]}
            print(side, rnd, key, json.dumps(row), flush=True)

    with open(os.path.join(outdir, f"{side}-r{rnd}.json"), "w") as f:
        json.dump(out, f, indent=1)


if __name__ == "__main__":
    main()
