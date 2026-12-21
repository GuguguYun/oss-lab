"""Check mpstat -o JSON output: parse it and count the interrupts listed
for the first CPU of the last sample. mpstat-irq-json.py <file>"""
import json
import sys

try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    stats = data["sysstat"]["hosts"][0]["statistics"]
    last = stats[-1]
    counts = []
    for key in ("individual-interrupts", "soft-interrupts"):
        if key in last:
            counts.append("%s %d" % (key.split("-")[0], len(last[key][0]["intr"])))
    print("valid, %d samples, %s" % (len(stats), ", ".join(counts)))
except Exception as e:
    print("invalid: %s" % str(e).splitlines()[0][:80])
