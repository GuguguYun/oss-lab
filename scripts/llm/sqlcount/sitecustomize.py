# Counts SQLite statements run by this Python process (all connections).
# Enabled by putting this directory on PYTHONPATH; the total is appended to
# $SQLCOUNT_OUT at exit. With $SQLCOUNT_DETAIL set, a histogram of statements
# (numbers and quoted strings replaced by ?) is written there as JSON.
import atexit
import os
import re
import sqlite3

_out = os.environ.get("SQLCOUNT_OUT")
_detail = os.environ.get("SQLCOUNT_DETAIL")
if _out:
    _orig = sqlite3.connect
    _n = [0]
    _hist = {}

    def _cb(stmt):
        _n[0] += 1
        if _detail:
            k = re.sub(r"'(?:[^']|'')*'", "?", stmt)
            k = re.sub(r"\b\d+\b", "?", k)
            k = re.sub(r"\s+", " ", k).strip()[:300]
            _hist[k] = _hist.get(k, 0) + 1

    def _connect(*a, **k):
        c = _orig(*a, **k)
        c.set_trace_callback(_cb)
        return c

    sqlite3.connect = _connect

    @atexit.register
    def _dump():
        with open(_out, "a") as f:
            f.write(f"{_n[0]}\n")
        if _detail:
            import json
            with open(_detail, "w") as f:
                json.dump(sorted(_hist.items(), key=lambda kv: -kv[1]), f, indent=1)
