#!/usr/bin/env python3
"""sqlite_wl.py <db> <wal|delete>: deterministic SQLite workload (inserts in
transactions, updates, deletes, blobs across page boundaries, vacuum), then
integrity_check and a digest of the content. Same digest expected on any fs."""
import hashlib
import os
import sqlite3
import sys

db, jm = sys.argv[1], sys.argv[2]
for suf in ("", "-wal", "-shm", "-journal"):
    try:
        os.unlink(db + suf)
    except FileNotFoundError:
        pass
c = sqlite3.connect(db)
c.execute("PRAGMA journal_mode=%s" % jm)
c.execute("PRAGMA synchronous=FULL")
c.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, k TEXT, v BLOB)")
c.execute("CREATE INDEX tk ON t(k)")
for batch in range(40):
    with c:
        for i in range(500):
            n = batch * 500 + i
            c.execute("INSERT INTO t(k, v) VALUES(?, ?)",
                      (hashlib.md5(b"%d" % n).hexdigest(), hashlib.sha256(b"%d" % n).digest() * (1 + n % 300)))
    with c:
        c.execute("UPDATE t SET v = substr(v, 1, 1000) WHERE id % 7 = ?", (batch % 7,))
        c.execute("DELETE FROM t WHERE id % 13 = ? AND id < ?", (batch % 13, batch * 400))
c.execute("VACUUM")
c.close()
c = sqlite3.connect(db)
ic = c.execute("PRAGMA integrity_check").fetchone()[0]
h = hashlib.sha256()
rows = 0
for r in c.execute("SELECT id, k, v FROM t ORDER BY id"):
    h.update(repr(r).encode())
    rows += 1
c.close()
print("integrity=%s rows=%d digest=%s" % (ic, rows, h.hexdigest()[:16]))
