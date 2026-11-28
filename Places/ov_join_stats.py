# /// script
# requires-python = ">=3.12"
# dependencies = ["duckdb==2.0.0"]
# ///
"""Step 3: working tables in work.duckdb.

  wkdt  GeoNames id -> Wikidata id, from the `wkdt` rows of alternateNamesV2
  c500  cities500: id, name, feature code, population
  area  every land polygon joined to its division (class, Wikidata id, population, names)

Prints, per subtype, how many areas have a Wikidata id and how many of those GeoNames links.
Usage: uv run ov_join_stats.py WORK
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import connect  # noqa: E402

con = connect()
con.sql("""create or replace table wkdt as
  select column1::bigint geonameid, column3 wikidata
  from read_csv('geonames/alternateNamesV2.txt', delim='\t', header=false, quote='', all_varchar=true)
  where column2 = 'wkdt'""")
con.sql("""create or replace table c500 as
  select column00::bigint geonameid, column01 name, column07 fcode, column14::bigint population
  from read_csv('geonames/cities500.txt', delim='\t', header=false, quote='', all_varchar=true)""")
con.sql("""create or replace table area as
  select a.id, a.division_id, a.subtype, a.admin_level, a.country, d.class, d.wikidata, d.population, d.names, a.geometry
  from 'overture/division_area.parquet' a
  left join (select id, class, wikidata, population, names from 'overture/division.parquet') d on d.id = a.division_id
  where a.is_land""")
print(con.sql("""select subtype, coalesce(class, '') class, count(*) areas, count(a.wikidata) with_wikidata,
                        count(w.geonameid) linked_to_geonames, round(sum(st_npoints(geometry)) / 1e6, 2) raw_mpoints
                 from area a left join (select wikidata, min(geonameid) geonameid from wkdt group by 1) w using (wikidata)
                 group by all order by subtype, areas desc"""))
