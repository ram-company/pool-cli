# /// script
# requires-python = ">=3.12"
# dependencies = ["duckdb==2.0.0"]
# ///
"""Step 1: copy Overture's divisions theme from its public S3 bucket into the work folder.

  overture/division.parquet       one row per place: names, Wikidata id, population (about 470 MB)
  overture/division_area.parquet  the polygons, without bbox, theme and type (about 3.4 GB)

Usage: uv run ov_extract.py WORK
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import connect  # noqa: E402

RELEASE = os.environ.get("OVERTURE_RELEASE", "2026-10-21.0")
ROOT = f"s3://overturemaps-us-west-2/release/{RELEASE}/theme=divisions"

con = connect(database=None)
con.sql("install httpfs; load httpfs; set s3_region='us-west-2'")
os.makedirs("overture", exist_ok=True)
con.sql(f"""copy (select * exclude (geometry, bbox, theme, type), geometry
                  from read_parquet('{ROOT}/type=division/*.parquet'))
            to 'overture/division.parquet' (compression zstd)""")
con.sql(f"""copy (select id, division_id, subtype, class, admin_level, country, region, names, sources,
                         is_land, is_territorial, geometry
                  from read_parquet('{ROOT}/type=division_area/*.parquet'))
            to 'overture/division_area.parquet' (compression zstd, row_group_size 20000)""")
print(f"Overture divisions {RELEASE} copied")
