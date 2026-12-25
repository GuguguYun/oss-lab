"""Crawl the local static site with crawlee-python and with a plain httpx baseline.

Usage: python crawlee_bench.py VARIANT BASEURL N [concurrency]
  VARIANT  bs-fs | bs-mem | parsel-fs | parsel-mem | http-mem | baseline
Every variant does the same per page: read the title, store {url, title} as a
dataset item, and enqueue the page's same-host links.
Prints one RESULT json line (wall s, cpu s, pages, peak RSS, storage bytes).
"""
import asyncio
import json
import os
import re
import resource
import sys
import time

V, BASE, N = sys.argv[1], sys.argv[2].rstrip("/"), int(sys.argv[3])
CONC = int(sys.argv[4]) if len(sys.argv) > 4 else 0
START = f"{BASE}/p/0.html"
HREF = re.compile(r"href='(/p/\d+\.html)'")


def cpu():
    r = resource.getrusage(resource.RUSAGE_SELF)
    return r.ru_utime + r.ru_stime


def dir_stats(d):
    files = size = 0
    for r, _, fs in os.walk(d):
        for f in fs:
            files += 1
            size += os.path.getsize(os.path.join(r, f))
    return files, size


async def run_crawlee():
    from crawlee import ConcurrencySettings
    from crawlee.storage_clients import FileSystemStorageClient, MemoryStorageClient
    kind, store = V.split("-")
    sc = FileSystemStorageClient() if store == "fs" else MemoryStorageClient()
    kw = dict(storage_client=sc, max_requests_per_crawl=N + 100)
    if CONC:
        kw["concurrency_settings"] = ConcurrencySettings(max_concurrency=CONC, desired_concurrency=CONC, min_concurrency=CONC)
    items = []
    if kind == "bs":
        from crawlee.crawlers import BeautifulSoupCrawler
        c = BeautifulSoupCrawler(**kw)

        @c.router.default_handler
        async def h(ctx):
            await ctx.push_data({"url": ctx.request.url, "title": ctx.soup.title.string if ctx.soup.title else None})
            await ctx.enqueue_links()
    elif kind == "parsel":
        from crawlee.crawlers import ParselCrawler
        c = ParselCrawler(**kw)

        @c.router.default_handler
        async def h(ctx):
            await ctx.push_data({"url": ctx.request.url, "title": ctx.selector.css("title::text").get()})
            await ctx.enqueue_links()
    else:
        from crawlee.crawlers import HttpCrawler
        c = HttpCrawler(**kw)

        @c.router.default_handler
        async def h(ctx):
            body = (await ctx.http_response.read()).decode()
            m = re.search(r"<title>(.*?)</title>", body)
            await ctx.push_data({"url": ctx.request.url, "title": m.group(1) if m else None})
            await ctx.add_requests([BASE + p for p in set(HREF.findall(body))])
    stats = await c.run([START])
    data = await c.get_data()
    return len(data.items), getattr(stats, "requests_finished", None)


async def run_baseline():
    import httpx
    from bs4 import BeautifulSoup
    conc = CONC or 50
    seen, items = {START}, []
    q = asyncio.Queue()
    q.put_nowait(START)
    async with httpx.AsyncClient(limits=httpx.Limits(max_connections=conc)) as cl:
        async def worker():
            while True:
                url = await q.get()
                try:
                    r = await cl.get(url)
                    soup = BeautifulSoup(r.text, "html.parser")
                    items.append({"url": url, "title": soup.title.string if soup.title else None})
                    for a in soup.find_all("a", href=True):
                        u = str(httpx.URL(url).join(a["href"]))
                        if u.startswith(BASE) and u not in seen:
                            seen.add(u)
                            q.put_nowait(u)
                finally:
                    q.task_done()
        ws = [asyncio.create_task(worker()) for _ in range(conc)]
        await q.join()
        for w in ws:
            w.cancel()
    return len(items), len(items)


def main():
    os.environ.setdefault("CRAWLEE_PURGE_ON_START", "true")
    c0, t0 = cpu(), time.perf_counter()
    pages, fin = asyncio.run(run_baseline() if V == "baseline" else run_crawlee())
    wall, cp = time.perf_counter() - t0, cpu() - c0
    files, size = dir_stats("storage") if os.path.isdir("storage") else (0, 0)
    print("RESULT " + json.dumps({"variant": V, "pages": pages, "finished": fin, "wall_s": round(wall, 3), "cpu_s": round(cp, 3),
                                  "ms_cpu_per_page": round(cp / max(pages, 1) * 1000, 3),
                                  "maxrss_mb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024,
                                  "storage_files": files, "storage_bytes": size}), flush=True)


if __name__ == "__main__":
    main()
