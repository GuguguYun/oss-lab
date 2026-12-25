"""tests/async/test_dispatchers.py::test_rate_limit_backoff without the assert, printing the duration.

Usage: python ratelimit_repeat.py SEED
Same setup as the test (5 x http://example.com, browser, max_session_permit=2,
RateLimiter(base_delay=(0.1, 0.2), max_delay=1.0, max_retries=2, rate_limit_codes=[200])),
with random seeded so develop and the branch draw the same delays.
"""
import asyncio
import json
import random
import sys
import time

from crawl4ai import AsyncWebCrawler, BrowserConfig, CacheMode, CrawlerRunConfig, MemoryAdaptiveDispatcher, RateLimiter


async def main():
    random.seed(int(sys.argv[1]))
    async with AsyncWebCrawler(config=BrowserConfig(headless=True, verbose=False)) as crawler:
        dispatcher = MemoryAdaptiveDispatcher(
            max_session_permit=2,
            rate_limiter=RateLimiter(base_delay=(0.1, 0.2), max_delay=1.0, max_retries=2, rate_limit_codes=[200]),
        )
        t0 = time.time()
        results = await crawler.arun_many(["http://example.com"] * 5,
                                          config=CrawlerRunConfig(cache_mode=CacheMode.BYPASS, verbose=False),
                                          dispatcher=dispatcher)
        d = time.time() - t0
    print("RESULT " + json.dumps({"seed": int(sys.argv[1]), "results": len(results), "duration_s": round(d, 3)}), flush=True)


asyncio.run(main())
