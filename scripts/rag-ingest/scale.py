"""Time document conversion vs. document size, to spot super-linear behaviour.

Usage: python scale.py LIB CORPUSDIR OUTDIR [formats] [repeats]
  LIB      docling | unstructured
  formats  comma list of extensions (default html,md,docx,pptx,xlsx)

For every docN.<ext> in CORPUSDIR it runs the conversion `repeats` times
(after one warm-up on the smallest file) and records the median wall time.
It also writes a cProfile of the largest file per format.
"""
import cProfile
import io
import json
import pstats
import statistics
import sys
import time
from pathlib import Path


def make_docling():
    from docling.document_converter import DocumentConverter
    conv = DocumentConverter()

    def run(path):
        res = conv.convert(path)
        t1 = time.perf_counter()
        md = res.document.export_to_markdown()
        return {"chars": len(md), "export_s": time.perf_counter() - t1, "items": len(list(res.document.iterate_items()))}
    return run


def make_unstructured():
    from unstructured.partition.auto import partition
    from unstructured.chunking.title import chunk_by_title

    def run(path):
        els = partition(filename=str(path))
        t1 = time.perf_counter()
        chunks = chunk_by_title(els)
        return {"elements": len(els), "chunks": len(chunks), "chunk_s": time.perf_counter() - t1}
    return run


def main():
    lib, corpus, out = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
    fmts = (sys.argv[4] if len(sys.argv) > 4 else "html,md,docx,pptx,xlsx").split(",")
    reps = int(sys.argv[5]) if len(sys.argv) > 5 else 3
    out.mkdir(parents=True, exist_ok=True)
    t0 = time.perf_counter()
    run = {"docling": make_docling, "unstructured": make_unstructured}[lib]()
    setup_s = time.perf_counter() - t0
    rows = []
    for fmt in fmts:
        files = sorted(corpus.glob(f"doc*.{fmt}"), key=lambda p: int(p.stem[3:]))
        if not files:
            continue
        try:
            run(files[0])  # warm-up (lazy imports, model/plugin init)
        except Exception as e:  # noqa: BLE001
            print(f"{fmt}: warm-up failed: {e!r}")
            continue
        for f in files:
            n = int(f.stem[3:])
            ts, info = [], {}
            for _ in range(reps):
                t = time.perf_counter()
                info = run(f)
                ts.append(time.perf_counter() - t)
            rows.append({"fmt": fmt, "n": n, "bytes": f.stat().st_size, "median_s": statistics.median(ts),
                         "min_s": min(ts), "max_s": max(ts), **info})
            print(json.dumps(rows[-1]), flush=True)
        big = files[-1]
        pr = cProfile.Profile()
        pr.enable()
        run(big)
        pr.disable()
        pr.dump_stats(out / f"{lib}-{fmt}.prof")
        s = io.StringIO()
        st = pstats.Stats(pr, stream=s)
        st.sort_stats("cumulative").print_stats(40)
        st.sort_stats("tottime").print_stats(25)
        (out / f"{lib}-{fmt}-profile.txt").write_text(s.getvalue())
    json.dump({"setup_s": setup_s, "rows": rows}, open(out / f"{lib}-scale.json", "w"), indent=1)
    # summary table: time per 1000 blocks at each size, and growth factor
    print(f"\nsetup (import + converter init): {setup_s:.2f} s\n")
    print("| format | blocks | bytes | median s | min–max s | s per 1k blocks | extra |")
    print("|---|---|---|---|---|---|---|")
    for r in rows:
        extra = {k: (round(v, 3) if isinstance(v, float) else v) for k, v in r.items() if k not in ("fmt", "n", "bytes", "median_s", "min_s", "max_s")}
        print(f"| {r['fmt']} | {r['n']} | {r['bytes']} | {r['median_s']:.3f} | {r['min_s']:.3f}–{r['max_s']:.3f} | {r['median_s'] / r['n'] * 1000:.3f} | {extra} |")


if __name__ == "__main__":
    main()
