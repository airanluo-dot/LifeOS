#!/usr/bin/env python3
"""SQLite projection benchmark. No application store is opened. Uses disposable synthetic data."""
import argparse
import json
import math
import os
import platform
import resource
import sqlite3
import sys
import tempfile
import time
from pathlib import Path


def uid(i):
    return "00000000-0000-4000-8000-%012X" % i


def build(db, n):
    # Match the key width and the B-tree/query shape in LifeCore. These are projections
    # with synthetic revision pointers. Snapshot blobs, receipts and writes through Swift are excluded.
    db.executescript("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        PRAGMA cache_size=-131072;
        CREATE TABLE heads(object TEXT PRIMARY KEY, rev TEXT, kind TEXT, space TEXT,
            seq INTEGER, occurred INTEGER, hidden INTEGER) WITHOUT ROWID;
        CREATE TABLE edges(object TEXT PRIMARY KEY, src TEXT, dst TEXT, kind TEXT) WITHOUT ROWID;
        CREATE TABLE history(object TEXT, seq INTEGER, stamp INTEGER);
        CREATE VIRTUAL TABLE terms USING fts5(body, tokenize='trigram');
        CREATE TEMP TABLE ids(i INTEGER PRIMARY KEY);
        WITH RECURSIVE gen(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM gen WHERE i<49999)
            INSERT INTO ids SELECT i FROM gen;
    """)
    start = time.monotonic()
    for base in range(0, n, 50000):
        with db:
            db.execute("""
                INSERT INTO heads SELECT printf('00000000-0000-4000-8000-%012X',i+?1),
                printf('10000000-0000-4000-8000-%012X',i+?1),
                CASE i%11 WHEN 0 THEN 'person' WHEN 1 THEN 'claim' ELSE 'note' END,
                CASE i%19 WHEN 0 THEN 'restricted' ELSE 'study' END,
                i+?1, 1200000000000+((i+?1)*7919%6500)*86400000,0
                FROM ids WHERE i+?1<?2
            """, (base, n))
            db.execute("""
                INSERT INTO terms(rowid,body) SELECT i+?1+1,
                CASE i%11 WHEN 0 THEN '林同学' WHEN 1 THEN '先试两周 先试两周' ELSE 'study journal' END
                ||' '||printf('item-%08d',i+?1) FROM ids WHERE i+?1<?2
            """, (base, n))
    db.executescript("""
        INSERT INTO history SELECT object,seq,occurred FROM heads;
        INSERT INTO history SELECT object,seq+1,occurred+1 FROM heads WHERE seq%10=0;
        CREATE INDEX timeline ON heads(occurred,object);
        CREATE INDEX history_idx ON history(object,seq DESC);
    """)
    # One long cycle, one dense hub, eight cross-links per source. Final 1% isolated.
    active = n * 99 // 100
    for base in range(0, n * 10, 50000):
        with db:
            db.execute("""
                INSERT INTO edges SELECT printf('20000000-0000-4000-8000-%012X',e),
                printf('00000000-0000-4000-8000-%012X',(e/10)%?3),
                printf('00000000-0000-4000-8000-%012X',
                    CASE e%10 WHEN 0 THEN (e/10+1)%?3 WHEN 1 THEN 0 ELSE (e*7919+17)%?3 END),
                CASE e%3 WHEN 0 THEN 'topic' ELSE 'cites' END
                FROM (SELECT i+?1 e FROM ids WHERE i+?1<?2)
            """, (base, n*10, active))
    generated = time.monotonic()
    db.executescript("""
        CREATE INDEX outgoing ON edges(src,kind,object);
        CREATE INDEX incoming ON edges(dst,kind,object);
        ANALYZE;
        PRAGMA wal_checkpoint(TRUNCATE);
    """)
    return {"generate_seconds": round(generated-start, 3),
            "edge_index_seconds": round(time.monotonic()-generated, 3)}


def run(n, samples):
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "projections.db"
        db = sqlite3.connect(path)
        data = build(db, n)
        assert db.execute("SELECT count(*) FROM edges").fetchone()[0] == 10*n
        assert db.execute("SELECT count(*) FROM heads").fetchone()[0] == n
        data["file_bytes"] = path.stat().st_size
        db.close()
        queries = {
            "lookup": ("SELECT * FROM heads WHERE object=?", lambda i: (uid(i),)),
            "outgoing50": ("SELECT * FROM edges WHERE src=? ORDER BY kind,object LIMIT 50", lambda i: (uid(i),)),
            "incoming50": ("SELECT * FROM edges WHERE dst=? ORDER BY kind,object LIMIT 50", lambda i: (uid(i),)),
            "hub50": ("SELECT * FROM edges WHERE dst=? ORDER BY kind,object LIMIT 50", lambda i: (uid(0),)),
            "visible50": ("SELECT e.object,h.rev FROM edges e JOIN heads h ON h.object=e.src WHERE e.dst=? AND h.space='study' ORDER BY e.kind,e.object LIMIT 50", lambda i: (uid(0),)),
            "time50": ("SELECT * FROM heads WHERE occurred BETWEEN ? AND ? ORDER BY occurred,object LIMIT 50",
                       lambda i: (1200000000000+i%6000*86400000, 1200000000000+(i%6000+365)*86400000)),
            "fts50": ("SELECT rowid FROM terms WHERE terms MATCH ? LIMIT 50", lambda i: ('"先试两周"',)),
            "twoHop50": ("SELECT b.dst FROM edges a JOIN edges b ON a.dst=b.src WHERE a.src=? LIMIT 50",lambda i: (uid(i),)),
            "history": ("SELECT * FROM history WHERE object=? ORDER BY seq DESC",lambda i:(uid(i-i%10),)),
        }
        data["ms"] = {}
        for key, (sql, args) in queries.items():
            with sqlite3.connect("file:" + str(path) + "?mode=ro",uri=True) as conn:
                times = []
                hits = 0
                for j in range(samples + 1):
                    i = (j*7817+73) % (n*99//100)
                    start = time.perf_counter_ns()
                    rows = conn.execute(sql,args(i)).fetchall()
                    times.append((time.perf_counter_ns()-start)/1e6)
                    hits += len(rows)
                cold = times.pop(0)
                times.sort()
                data["ms"][key] = {"firstConnection":round(cold,4),"p50":round(times[math.ceil(samples*.5)-1],4),
                                   "p95":round(times[math.ceil(samples*.95)-1],4),"rows":hits}
            conn.close()
        rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        data.update({"objects":n,"relations":n*10,"samples":samples,"peak_rss_bytes":rss if sys.platform=="darwin" else rss*1024,
                     "os":platform.platform(),"sqlite":sqlite3.sqlite_version,"python":platform.python_version(),
                     "scope":"SQLite synthetic projections only, first connection with OS cache retained"})
        return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("size", choices=(1000,100000,1000000), type=int)
    parser.add_argument("--samples",type=int,default=100)
    options = parser.parse_args()
    if options.samples <= 0:
        parser.error("samples must be positive")
    print(json.dumps(run(options.size, options.samples), indent=2))
