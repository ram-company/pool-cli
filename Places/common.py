import os
import sys
from pathlib import Path

import duckdb


def connect(database: str | None = "work.duckdb", read_only: bool = False) -> duckdb.DuckDBPyConnection:
    """Moves into the work folder given as the first argument and opens the working database there."""
    work = Path(sys.argv[1]).resolve()
    work.mkdir(parents=True, exist_ok=True)
    os.chdir(work)
    con = duckdb.connect(database or ":memory:", read_only=read_only)
    threads = int(os.environ.get("THREADS", "8"))
    con.sql(f"install spatial; load spatial; set threads={threads}; set geometry_always_xy=true")
    return con


# How names compare at build time. It must agree with `Places.key` in PoolCLICore (case, accents and
# dotless i ignored, whitespace collapsed), because `names.tsv` is binary-searched with that key.
FOLD_MACRO = r"""create or replace macro k(s) as
  trim(regexp_replace(lower(strip_accents(replace(replace(s, 'ı', 'i'), 'İ', 'i'))), '\s+', ' ', 'g'))"""
