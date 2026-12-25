"""Deterministic run of MemoryAdaptiveDispatcher with a fake crawler and a fake clock.

Usage: python sim.py N OUTFILE [stream]
- the dispatcher module's clock only moves when a fake crawl finishes (+0.05 s each), so the
  run does not depend on how fast the machine is;
- fairness_timeout is 30 s, so after a while the waiting URLs are promoted by the
  longest-waiting-first rule and every re-scoring pass changes priorities;
- every 7th crawl_url call sees "critical" memory and requeues its URL with retry_count + 1;
- the background memory monitor is stubbed out (it sleeps in real time).
In stream mode the run may end before every URL ran (see the comment in main()).
Writes every crawl_url call (url, retry count) in order to OUTFILE and prints a RESULT json
line with the sha256 of that sequence and the wall time of the run (dispatcher work only).
"""
import asyncio
import hashlib
import json
import sys
import time as real_time

import crawl4ai.async_dispatcher as m
from crawl4ai.async_configs import CrawlerRunConfig
from crawl4ai.models import CrawlResult

N, OUTFILE = int(sys.argv[1]), sys.argv[2]
STREAM = len(sys.argv) > 3 and sys.argv[3] == "stream"


class Clock:
    t = 1_000_000.0

    def time(self):
        return self.t


clock = Clock()
m.time = clock  # the module only calls time.time()


async def _no_memory_monitor(self):
    await asyncio.Event().wait()


m.MemoryAdaptiveDispatcher._memory_monitor_task = _no_memory_monitor

calls = []
_crawl_url = m.MemoryAdaptiveDispatcher.crawl_url


def _recording_crawl_url(self, url, config, task_id, retry_count=0):
    calls.append(f"{url}\t{retry_count}")
    return _crawl_url(self, url, config, task_id, retry_count)


m.MemoryAdaptiveDispatcher.crawl_url = _recording_crawl_url


class SimDispatcher(m.MemoryAdaptiveDispatcher):
    reads = 0

    @property
    def current_memory_percent(self):
        SimDispatcher.reads += 1
        return 96.0 if SimDispatcher.reads % 7 == 0 else 10.0

    @current_memory_percent.setter
    def current_memory_percent(self, value):
        pass


class FakeCrawler:
    async def arun(self, url, config=None, session_id=None):
        await asyncio.sleep(0)
        clock.t += 0.05
        return CrawlResult(url=url, html="", success=True)


async def main():
    urls = [f"https://site{i % 7}.example/page/{i:06d}" for i in range(N)]
    d = SimDispatcher(max_session_permit=20, fairness_timeout=30.0, check_interval=0.01,
                      memory_threshold_percent=99.0, critical_threshold_percent=95.0)
    t0 = real_time.perf_counter()
    if STREAM:
        results = [r async for r in d.run_urls_stream(urls, FakeCrawler(), CrawlerRunConfig())]
    else:
        results = await d.run_urls(urls, FakeCrawler(), CrawlerRunConfig())
    wall = real_time.perf_counter() - t0
    done = sorted(r.url for r in results if r.result.success)
    if not STREAM:
        assert done == sorted(urls), "every URL must finish exactly once"
    # run_urls_stream counts a requeued placeholder as finished ("requeued" vs "Requeued ..."),
    # so it can stop before requeued URLs ran: report it, compare the sequences anyway.
    txt = "\n".join(calls) + "\n"
    open(OUTFILE, "w").write(txt)
    requeues = sum(1 for c in calls if not c.endswith("\t0"))
    print("RESULT " + json.dumps({"n": N, "stream": STREAM, "crawl_url_calls": len(calls), "requeued": requeues,
                                  "results": len(results), "succeeded": len(done), "distinct_succeeded": len(set(done)),
                                  "sim_clock_s": round(clock.t - 1_000_000.0, 2), "wall_s": round(wall, 3),
                                  "seq_sha": hashlib.sha256(txt.encode()).hexdigest()[:16]}), flush=True)


asyncio.run(main())
