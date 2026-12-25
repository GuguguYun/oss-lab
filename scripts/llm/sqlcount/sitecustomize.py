# Counts SQLite statements run by this Python process (all connections).
# Enabled by putting this directory on PYTHONPATH; the total is appended to
# $SQLCOUNT_OUT at exit. Nothing happens when SQLCOUNT_OUT is unset.
import atexit
import os
import sqlite3

_out = os.environ.get("SQLCOUNT_OUT")
if _out:
    _orig = sqlite3.connect
    _n = [0]

    def _cb(_stmt):
        _n[0] += 1

    def _connect(*a, **k):
        c = _orig(*a, **k)
        c.set_trace_callback(_cb)
        return c

    sqlite3.connect = _connect

    @atexit.register
    def _dump():
        with open(_out, "a") as f:
            f.write(f"{_n[0]}\n")
