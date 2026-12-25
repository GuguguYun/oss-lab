"""Static test site: N pages, each ~30 KB, page i links to pages 10i+1..10i+10 plus a
30-link navigation bar shared by all pages. Usage: python gen_site.py OUTDIR N"""
import random
import sys
from pathlib import Path

W = ("agent retrieval document chunk index memory vector pipeline parser token context window graph "
     "entity relation summary query answer source page table figure section paragraph").split()


def main():
    out, n = Path(sys.argv[1]), int(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    rng = random.Random(3)
    nav = "".join(f"<li><a href='/p/{j}.html'>Nav {j}</a></li>" for j in range(30))
    for i in range(n):
        kids = [k for k in range(10 * i + 1, 10 * i + 11) if k < n]
        paras = "".join("<p>" + " ".join(rng.choice(W) for _ in range(80)) + "</p>" for _ in range(40))
        links = "".join(f"<li><a href='/p/{k}.html'>Child {k}</a></li>" for k in kids)
        html = (f"<!DOCTYPE html><html><head><meta charset='utf-8'><title>Page {i}</title>"
                f"<link rel='stylesheet' href='/s.css'></head><body><header><ul class='nav'>{nav}</ul></header>"
                f"<main><h1>Page {i}</h1>{paras}<ul class='kids'>{links}</ul></main>"
                f"<footer><a href='https://example.com/out'>external</a></footer></body></html>")
        (out / "p").mkdir(exist_ok=True)
        (out / "p" / f"{i}.html").write_text(html)
    print(f"{n} pages, page 0 is {len((out / 'p' / '0.html').read_bytes())} bytes")


if __name__ == "__main__":
    main()
