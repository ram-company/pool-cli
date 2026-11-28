# /// script
# requires-python = ">=3.12"
# dependencies = ["duckdb==2.0.0"]
# ///
"""Step 4: give every cities500 place the outline it is drawn with in OpenStreetMap.

Cities sit at different levels (Tbilisi, Istanbul and Bangkok are regions, Batumi and Lisbon counties,
Moscow and Sighnaghi localities), so a place gets the area that contains its point and either carries
the Wikidata id GeoNames links to the place or shares one of its names. Among those: the Wikidata link
first (otherwise Bangkok gets its old-town district "Phra Nakhon"), then locality > localadmin > county
> region, then the smallest.

Tables: c500x (places with folded names and a point), area_keys, cand (containing areas), match.
Measured on 2026-10-21.0: 138,653 of 237,176 places matched (58.5%, 76.7% of their population).
Usage: uv run ov_match.py WORK
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import FOLD_MACRO, connect  # noqa: E402

con = connect()
con.sql(FOLD_MACRO)
con.sql("""create or replace table c500x as
  select column00::bigint geonameid, column01 name, column08 cc, column14::bigint population,
         st_point(column05::double, column04::double) pt,
         list_distinct(list_transform(list_concat([column01, column02], string_split(column03, ',')), lambda x: k(x))) keys
  from read_csv('geonames/cities500.txt', delim='\t', header=false, quote='', all_varchar=true)""")
con.sql("""create or replace table area_keys as
  select id, list_distinct(list_transform(list_concat([names.primary], map_values(names.common)), lambda x: k(x))) keys
  from area""")
con.sql("""create or replace table cand as
  select p.geonameid, a.id area_id, a.subtype, a.wikidata, st_area_spheroid(a.geometry) m2
  from c500x p join area a on st_contains(a.geometry, p.pt)
  where a.subtype in ('locality', 'localadmin', 'county', 'region', 'macrohood', 'neighborhood')""")
con.sql("""create or replace table match as
  select geonameid, arg_min(area_id, pref) area_id, arg_min(subtype, pref) subtype from (
    select c.*,
      (case when exists (select 1 from wkdt x where x.geonameid = c.geonameid and x.wikidata = c.wikidata) then 0 else 1 end) * 1e16
      + (case subtype when 'locality' then 1 when 'localadmin' then 2 when 'county' then 3 when 'region' then 4 else 5 end) * 1e15
      + m2 pref
    from cand c join area_keys ak on ak.id = c.area_id join c500x p using (geonameid)
    where len(list_intersect(ak.keys, p.keys)) > 0
       or exists (select 1 from wkdt x where x.geonameid = c.geonameid and x.wikidata = c.wikidata))
  group by 1""")
print(con.sql("""select count(*) places, count(m.area_id) matched, round(100.0 * count(m.area_id) / count(*), 1) pct,
                        round(100.0 * sum(population) filter (where m.area_id is not null) / sum(population), 1) population_pct,
                        count(*) filter (where population >= 15000) big, count(m.area_id) filter (where population >= 15000) big_matched
                 from c500x left join match m using (geonameid)"""))
print(con.sql("select subtype, count(*) from match group by 1 order by 2 desc"))
