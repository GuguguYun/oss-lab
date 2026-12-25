"""crawl4ai arun_many over N local pages with the HTTP (no browser) strategy.

Usage: python c4a_bench.py VARIANT BASEURL N [permits]
  VARIANT  mad          MemoryAdaptiveDispatcher (the default kind), no rate limiter
           mad-stream   same, stream=True
           sem          SemaphoreDispatcher, same permits
           default      dispatcher=None (library default incl. per-domain rate limiter)
Prints one RESULT json line: wall s, CPU s, pages ok, markdown chars.
"""
import asyncio
import json
import resource
import sys
import time

from crawl4ai import AsyncWebCrawler, CacheMode, CrawlerRunConfig, HTTPCrawlerConfig
from crawl4ai.async_crawler_strategy import AsyncHTTPCrawlerStrategy
from crawl4ai.async_dispatcher import MemoryAdaptiveDispatcher, SemaphoreDispatcher

V, BASE, N = sys.argv[1], sys.argv[2].rstrip("/"), int(sys.argv[3])
P = int(sys.argv[4]) if len(sys.argv) > 4 else 20


def cpu():
    r = resource.getrusage(resource.RUSAGE_SELF)
    return r.ru_utime + r.ru_stime


async def main():
    urls = [f"{BASE}/p/{i}.html" for i in range(N)]
    cfg = CrawlerRunConfig(cache_mode=CacheMode.BYPASS, verbose=False, stream=V.endswith("stream"))
    if V.startswith("mad"):
        disp = MemoryAdaptiveDispatcher(max_session_permit=P)
    elif V == "sem":
        disp = SemaphoreDispatcher(semaphore_count=P, max_session_permit=P)
    else:
        disp = None
    strat = AsyncHTTPCrawlerStrategy(browser_config=HTTPCrawlerConfig())
    async with AsyncWebCrawler(crawler_strategy=strat, verbose=False) as crawler:
        await crawler.arun(urls[0], config=CrawlerRunConfig(cache_mode=CacheMode.BYPASS, verbose=False))  # warm-up
        c0, t0 = cpu(), time.perf_counter()
        ok = chars = 0
        if cfg.stream:
            async for r in await crawler.arun_many(urls, config=cfg, dispatcher=disp):
                ok += bool(r.success)
                chars += len(r.markdown or "")
        else:
            for r in await crawler.arun_many(urls, config=cfg, dispatcher=disp):
                ok += bool(r.success)
                chars += len(r.markdown or "")
        wall, cp = time.perf_counter() - t0, cpu() - c0
    print("RESULT " + json.dumps({"variant": V, "n": N, "ok": ok, "md_chars": chars, "wall_s": round(wall, 3),
                                  "cpu_s": round(cp, 3), "ms_cpu_per_page": round(cp / N * 1000, 3),
                                  "maxrss_mb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024}), flush=True)


asyncio.run(main())
