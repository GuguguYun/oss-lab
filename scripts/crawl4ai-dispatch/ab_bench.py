"""crawl4ai arun_many over N local pages, HTTP strategy (no browser), MemoryAdaptiveDispatcher.

Usage: python ab_bench.py BASEURL N OUTDIR TAG [permits]
Times arun_many, then writes
  OUTDIR/TAG-order.txt   every URL in the order the dispatcher took it off its queue
                         (one line per crawl_url call: url, retry count)
  OUTDIR/TAG-out.txt     per URL, sorted: success, status, sha256 of markdown / cleaned html,
                         number of internal / external links
and prints one RESULT json line (wall s, CPU s, ok, chars, sha256 of both files).
"""
import asyncio
import hashlib
import json
import resource
import sys
import time

from crawl4ai import AsyncWebCrawler, CacheMode, CrawlerRunConfig, HTTPCrawlerConfig
from crawl4ai.async_crawler_strategy import AsyncHTTPCrawlerStrategy
from crawl4ai.async_dispatcher import MemoryAdaptiveDispatcher

BASE, N, OUT, TAG = sys.argv[1].rstrip("/"), int(sys.argv[2]), sys.argv[3], sys.argv[4]
P = int(sys.argv[5]) if len(sys.argv) > 5 else 20

order = []
_crawl_url = MemoryAdaptiveDispatcher.crawl_url


def _recording_crawl_url(self, url, config, task_id, retry_count=0):
    # called synchronously right after the item leaves the queue
    order.append(f"{url}\t{retry_count}")
    return _crawl_url(self, url, config, task_id, retry_count)


MemoryAdaptiveDispatcher.crawl_url = _recording_crawl_url


def cpu():
    r = resource.getrusage(resource.RUSAGE_SELF)
    return r.ru_utime + r.ru_stime


def sha(s):
    return hashlib.sha256((s or "").encode()).hexdigest()


async def main():
    urls = [f"{BASE}/p/{i}.html" for i in range(N)]
    cfg = CrawlerRunConfig(cache_mode=CacheMode.BYPASS, verbose=False)
    strat = AsyncHTTPCrawlerStrategy(browser_config=HTTPCrawlerConfig())
    async with AsyncWebCrawler(crawler_strategy=strat, verbose=False) as crawler:
        await crawler.arun(urls[0], config=cfg)  # warm-up
        disp = MemoryAdaptiveDispatcher(max_session_permit=P)
        c0, t0 = cpu(), time.perf_counter()
        results = await crawler.arun_many(urls, config=cfg, dispatcher=disp)
        wall, cp = time.perf_counter() - t0, cpu() - c0
    rows = []
    ok = chars = 0
    for r in results:
        ok += bool(r.success)
        md = str(r.markdown or "")
        chars += len(md)
        links = r.links or {}
        rows.append("\t".join(map(str, [r.url, r.success, r.status_code, sha(md), sha(r.cleaned_html),
                                        len(links.get("internal", [])), len(links.get("external", []))])))
    rows.sort()
    out_txt = "\n".join(rows) + "\n"
    order_txt = "\n".join(order) + "\n"
    open(f"{OUT}/{TAG}-out.txt", "w").write(out_txt)
    open(f"{OUT}/{TAG}-order.txt", "w").write(order_txt)
    print("RESULT " + json.dumps({"n": N, "ok": ok, "results": len(results), "md_chars": chars,
                                  "wall_s": round(wall, 3), "cpu_s": round(cp, 3),
                                  "dequeued": len(order), "order_sha": sha(order_txt)[:16],
                                  "out_sha": sha(out_txt)[:16],
                                  "maxrss_mb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024}),
          flush=True)


asyncio.run(main())
