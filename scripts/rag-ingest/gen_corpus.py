"""Generate a synthetic document corpus for ingestion throughput / scaling tests.

Usage: python gen_corpus.py OUTDIR [sizes, e.g. 250,500,1000,2000,4000]

For every size N (number of "blocks": a block is a heading or a paragraph, every
10th block is a list, every 25th a small table) it writes the same content as
HTML, Markdown, DOCX, PPTX (N/10 slides) and XLSX (N rows x 8 cols).
Everything is deterministic (seeded), so two runs produce identical files.
"""
import random
import sys
from pathlib import Path

WORDS = (
    "agent retrieval document chunk index memory vector pipeline parser token "
    "context window graph entity relation summary query answer source page table "
    "figure section paragraph heading list item model latency throughput cache "
    "batch stream request response server client storage write read file"
).split()


def sentence(rng, n=None):
    n = n or rng.randint(8, 20)
    s = " ".join(rng.choice(WORDS) for _ in range(n))
    return s[0].upper() + s[1:] + "."


def paragraph(rng):
    return " ".join(sentence(rng) for _ in range(rng.randint(3, 6)))


def blocks(n, seed=1):
    rng = random.Random(seed)
    out = []
    for i in range(n):
        if i % 20 == 0:
            out.append(("h1" if i % 100 == 0 else "h2", sentence(rng, 5)[:-1]))
        elif i % 25 == 7:
            rows = [[sentence(rng, 2)[:-1] for _ in range(4)] for _ in range(5)]
            out.append(("table", rows))
        elif i % 10 == 3:
            out.append(("list", [sentence(rng, 6) for _ in range(5)]))
        else:
            out.append(("p", paragraph(rng)))
    return out


def to_html(bl):
    parts = ["<!DOCTYPE html><html><head><meta charset='utf-8'><title>Doc</title></head><body>",
             "<nav><a href='/'>Home</a> | <a href='/about'>About</a></nav><main><article>"]
    for kind, v in bl:
        if kind in ("h1", "h2"):
            parts.append(f"<{kind}>{v}</{kind}>")
        elif kind == "p":
            parts.append(f"<p>{v} <a href='/x'>link</a> <b>bold</b></p>")
        elif kind == "list":
            parts.append("<ul>" + "".join(f"<li>{x}</li>" for x in v) + "</ul>")
        else:
            parts.append("<table>" + "".join("<tr>" + "".join(f"<td>{c}</td>" for c in r) + "</tr>" for r in v) + "</table>")
    parts.append("</article></main><footer>footer text</footer></body></html>")
    return "\n".join(parts)


def to_md(bl):
    parts = []
    for kind, v in bl:
        if kind == "h1":
            parts.append(f"# {v}")
        elif kind == "h2":
            parts.append(f"## {v}")
        elif kind == "p":
            parts.append(v)
        elif kind == "list":
            parts.append("\n".join(f"- {x}" for x in v))
        else:
            parts.append("| " + " | ".join(v[0]) + " |\n|" + "---|" * len(v[0]) + "\n" + "\n".join("| " + " | ".join(r) + " |" for r in v[1:]))
    return "\n\n".join(parts) + "\n"


def to_docx(bl, path):
    import docx
    d = docx.Document()
    for kind, v in bl:
        if kind == "h1":
            d.add_heading(v, level=1)
        elif kind == "h2":
            d.add_heading(v, level=2)
        elif kind == "p":
            d.add_paragraph(v)
        elif kind == "list":
            for x in v:
                d.add_paragraph(x, style="List Bullet")
        else:
            t = d.add_table(rows=len(v), cols=len(v[0]))
            for i, r in enumerate(v):
                for j, c in enumerate(r):
                    t.cell(i, j).text = c
    d.save(path)


def to_pptx(bl, path):
    from pptx import Presentation
    from pptx.util import Inches
    prs = Presentation()
    layout = prs.slide_layouts[1]
    for i in range(0, len(bl), 10):
        s = prs.slides.add_slide(layout)
        s.shapes.title.text = f"Slide {i // 10}"
        tf = s.placeholders[1].text_frame
        first = True
        for kind, v in bl[i:i + 10]:
            if kind == "table":
                continue
            text = v if isinstance(v, str) else "; ".join(v)
            if first:
                tf.text = text[:300]
                first = False
            else:
                tf.add_paragraph().text = text[:300]
    prs.save(path)


def to_xlsx(n, path, seed=1):
    import openpyxl
    rng = random.Random(seed)
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.append([f"col{j}" for j in range(8)])
    for i in range(n):
        ws.append([i] + [rng.choice(WORDS) for _ in range(4)] + [rng.random() for _ in range(3)])
    wb.save(path)


def main():
    out = Path(sys.argv[1])
    sizes = [int(x) for x in (sys.argv[2] if len(sys.argv) > 2 else "250,500,1000,2000,4000").split(",")]
    out.mkdir(parents=True, exist_ok=True)
    for n in sizes:
        bl = blocks(n)
        (out / f"doc{n}.html").write_text(to_html(bl), encoding="utf-8")
        (out / f"doc{n}.md").write_text(to_md(bl), encoding="utf-8")
        to_docx(bl, out / f"doc{n}.docx")
        to_pptx(bl, out / f"doc{n}.pptx")
        to_xlsx(n, out / f"doc{n}.xlsx")
    for p in sorted(out.iterdir()):
        print(f"{p.name}\t{p.stat().st_size}")


if __name__ == "__main__":
    main()
