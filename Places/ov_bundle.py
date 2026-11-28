# /// script
# requires-python = ">=3.12"
# dependencies = ["duckdb==2.0.0"]
# ///
"""Step 5: select the bundled areas, simplify them and attach their names.

  city      the area each matched cities500 place got (step 4)
  district  named macrohoods and neighbourhoods with a Wikidata id, and the county-level districts of
            cities mapped as regions (Kadikoy and Beyoglu in Istanbul, Bangkok's khet, Moscow's okrugs)
  region    first-level regions
  country   countries and dependencies, unless `nocountries` (a city or region carries its country code)

Tolerances are Douglas-Peucker in degrees of latitude, applied after scaling longitude by cos(latitude)
so they hold in every direction: 0.000899 is 100 m. Names are every folded Overture name of the area
plus every GeoNames alternate name of its linked GeoNames id (links, codes and abbreviations dropped).

Usage: uv run ov_bundle.py WORK OUT.parquet CITY_TOL REGION_TOL DISTRICT_TOL [SMALL_TOWN_TOL [nocountries]]
  build.sh: out/places.parquet 0.000899 0.00899 0.000899 0.001798 nocountries
  SMALL_TOWN_TOL applies to cities whose places all have under 1,000 people.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import FOLD_MACRO, connect  # noqa: E402

out = sys.argv[2]
city_tol, region_tol, district_tol = float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
small_tol = float(sys.argv[6]) if len(sys.argv) > 6 else city_tol
with_countries = "nocountries" not in sys.argv[7:]

con = connect()
con.sql(FOLD_MACRO)
con.sql("""create table if not exists altnames as
  select column1::bigint geonameid, k(column3) key
  from read_csv('geonames/alternateNamesV2.txt', delim='\t', header=false, quote='', all_varchar=true)
  where coalesce(column2, '') not in ('link', 'post', 'iata', 'icao', 'faac', 'abbr', 'wkdt', 'unlc', 'tcid', 'fr_1793')""")
con.sql("""create or replace table area_gn_all as
  select a.id, min(w.geonameid) geonameid from area a join wkdt w on w.wikidata = a.wikidata group by 1""")
con.sql(f"""create or replace temp table sel as
  select a.id, 'city' kind, min(m.geonameid) geonameid,
         case when max(p.population) >= 1000 then {city_tol} else {small_tol} end tol
    from area a join match m on m.area_id = a.id join c500x p on p.geonameid = m.geonameid group by a.id
  union all
  select a.id, 'district', g.geonameid, {district_tol} from area a left join area_gn_all g using (id)
    where a.subtype in ('macrohood', 'neighborhood') and a.wikidata is not null
      and a.id not in (select area_id from match)
  union all
  select a.id, 'district', g.geonameid, {district_tol} from area a left join area_gn_all g using (id)
    where a.subtype = 'county' and a.id not in (select area_id from match)
      and a.id in (select x.id from 'overture/division_area.parquet' x
                   where x.region in (select r.region from match m join 'overture/division_area.parquet' r on r.id = m.area_id
                                      where m.subtype = 'region'))
  union all
  select a.id, case when a.subtype = 'region' then 'region' else 'country' end, g.geonameid, {region_tol}
    from area a left join area_gn_all g using (id)
    where a.subtype in ('region', 'country', 'dependency') and a.id not in (select area_id from match)""")
if not with_countries:
    con.sql("delete from sel where kind = 'country'")
con.sql(f"""copy (
  select s.id, s.kind, a.subtype, s.geonameid, a.wikidata, a.country, a.population, a.names.primary as name,
         list_distinct(list_concat(ak.keys, coalesce((select list(key) from altnames n where n.geonameid = s.geonameid), []))) names,
         st_aswkb(st_scale(
           st_simplifypreservetopology(st_scale(a.geometry, cos(radians((st_ymin(a.geometry) + st_ymax(a.geometry)) / 2)), 1), s.tol),
           1 / cos(radians((st_ymin(a.geometry) + st_ymax(a.geometry)) / 2)), 1)) wkb
  from sel s join area a using (id) join area_keys ak using (id)) to '{out}'""")
print(con.sql("select kind, count(*) from sel group by 1 order by 1"))
