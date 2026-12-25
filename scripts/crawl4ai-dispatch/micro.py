"""Time one MemoryAdaptiveDispatcher._update_queue_priorities pass against the queue length.

Usage: python micro.py "1000 4000 16000 64000"
The queue holds what run_urls puts there: (0, (url, uuid4 task id, 0, enqueue time)).
Prints one RESULT json line per size: median / min / max milliseconds per pass.
Then a fixed-seed check with a frozen clock: mixed retry counts, waits on both sides of
fairness_timeout and promoted priorities; prints the sha256 of the order in which the queue
hands the items out after one pass (must be the same for every version).
"""
import asyncio
import hashlib
import json
import random
import statistics
import sys
import time
import uuid

import crawl4ai.async_dispatcher as m
from crawl4ai.async_dispatcher import MemoryAdaptiveDispatcher

SIZES = [int(x) for x in sys.argv[1].split()]


async def timing():
    for n in SIZES:
        d = MemoryAdaptiveDispatcher()
        now = time.time()
        for i in range(n):
            d.task_queue.put_nowait((0, (f"http://127.0.0.1:8080/p/{i}.html", str(uuid.uuid4()), 0, now + i * 1e-6)))
        reps = 5 if n >= 50000 else 15
        ts = []
        for _ in range(reps):
            t = time.perf_counter()
            await d._update_queue_priorities()
            ts.append((time.perf_counter() - t) * 1000)
        assert d.task_queue.qsize() == n
        print("RESULT " + json.dumps({"kind": "pass", "n": n, "median_ms": round(statistics.median(ts), 3),
                                      "min_ms": round(min(ts), 3), "max_ms": round(max(ts), 3)}), flush=True)


async def order_check():
    now = 1_000_000.0

    class Frozen:
        @staticmethod
        def time():
            return now

    real = m.time
    m.time = Frozen
    try:
        rng = random.Random(7)
        d = MemoryAdaptiveDispatcher(fairness_timeout=600.0)
        for i in range(5000):
            retry = rng.choice([0, 0, 0, 1, 2, 3])
            wait = rng.uniform(0, 1200)
            prio = rng.choice([0, retry, -rng.uniform(0, 1800)])
            d.task_queue.put_nowait((prio, (f"https://e.example/{rng.randrange(1500)}", f"t{i:05d}", retry, now - wait)))
        await d._update_queue_priorities()
        out = []
        while not d.task_queue.empty():
            out.append(repr(d.task_queue.get_nowait()))
    finally:
        m.time = real
    print("RESULT " + json.dumps({"kind": "order", "n": len(out),
                                  "order_sha": hashlib.sha256("\n".join(out).encode()).hexdigest()[:16]}), flush=True)


asyncio.run(timing())
asyncio.run(order_check())
