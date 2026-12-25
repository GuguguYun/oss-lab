"""Batch throughput: convert K copies of a small document, serially (the library's own
batch API) and with a process pool of os.cpu_count() workers, and report docs/s and
CPU utilisation (process CPU time / wall time).

Usage: python batch.py LIB CORPUSDIR FMT N_BLOCKS K
"""
import os
import shutil
import sys
import tempfile
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

_CONV = None


def _docling_conv():
    global _CONV
    if _CONV is None:
        from docling.document_converter import DocumentConverter
        _CONV = DocumentConverter()
    return _CONV


def one(lib, path):
    if lib == "docling":
        r = _docling_conv().convert(path)
        return len(r.document.export_to_markdown())
    from unstructured.partition.auto import partition
    return len(partition(filename=str(path)))


def serial(lib, files):
    if lib == "docling":
        conv = _docling_conv()
        return sum(len(r.document.export_to_markdown()) for r in conv.convert_all(files))
    return sum(one(lib, f) for f in files)


def chunk(lib, files):
    return sum(one(lib, f) for f in files)


def cpu():
    t = os.times()
    return t.user + t.system + t.children_user + t.children_system


def main():
    lib, corpus, fmt, n, k = sys.argv[1], Path(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
    src = corpus / f"doc{n}.{fmt}"
    tmp = Path(tempfile.mkdtemp())
    files = []
    for i in range(k):
        p = tmp / f"f{i:05d}.{fmt}"
        shutil.copy(src, p)
        files.append(p)
    one(lib, src)  # warm-up / init in the parent
    c0, t0 = cpu(), time.perf_counter()
    serial(lib, files)
    ts = time.perf_counter() - t0
    cs = cpu() - c0
    w = os.cpu_count()
    parts = [files[i::w] for i in range(w)]
    with ProcessPoolExecutor(max_workers=w) as ex:
        list(ex.map(one, [lib] * w, [src] * w))  # warm-up every worker
        c0, t0 = cpu(), time.perf_counter()
        list(ex.map(chunk, [lib] * w, parts))
        tp = time.perf_counter() - t0
    print(f"| {lib} | {fmt} | {n} blocks x {k} | serial {ts:.2f} s ({k / ts:.1f} docs/s, cpu {cs / ts:.2f} cores) | "
          f"process pool x{w} {tp:.2f} s ({k / tp:.1f} docs/s) | x{ts / tp:.2f} |")
    shutil.rmtree(tmp)


if __name__ == "__main__":
    main()
