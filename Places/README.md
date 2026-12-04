# Place outlines

`pool --place Tbilisi` filters by the city's real outline, read offline from three files that `PlaceOutlines` (PoolKit's `PoolPlacesGeoNames` module) loads from `~/Library/Application Support/Pool/Places/outlines/` or `POOL_PLACE_OUTLINES`. `pool places install` puts them there from the place archive on a release of `ram-company/pool-kit`; this folder rebuilds them from Overture Maps divisions, which are OpenStreetMap's administrative and place boundaries with Wikidata links, and GeoNames.

A release is one archive, `pool-places-<version>.tar.xz`: `NOTICE.txt`, GeoNames' `cities500.txt`, `admin1CodesASCII.txt` and `countryInfo.txt`, and `outlines/`. After a rebuild, pack it with `tar -cJf` (folders and regular files only: `PlaceArchive` refuses links and other entries), publish it as release `places-<version>` on `ram-company/pool-kit`, and set `Places.version`, `Places.megabytes` and `Places.archiveSHA256` in PoolKit's `PoolPlacesGeoNames` module.

`sh build.sh [WORK]` runs every step. It needs uv, about 12 GB free and about 20 minutes on an M4 Pro. `THREADS` caps DuckDB (default 8) and `OVERTURE_RELEASE` picks the release. Each step is a uv script with its dependencies inline and the work folder as its first argument.

| Step | Script | What it does |
|---|---|---|
| 1 | `ov_extract.py` | Copies Overture divisions release **2026-10-21.0** from `s3://overturemaps-us-west-2`: `division` (names, Wikidata, population) and `division_area` (1.08M land polygons, 377M points) |
| 2 | `build.sh` | Downloads GeoNames `cities500` and `alternateNamesV2` (every name, and the `wkdt` Wikidata links) |
| 3 | `ov_join_stats.py` | Builds the working tables in `work.duckdb`: land areas with their division's names, Wikidata id and population |
| 4 | `ov_match.py` | Gives each cities500 place the area that contains its point and has its Wikidata id or one of its names. The Wikidata link wins first, then locality > localadmin > county > region, then the smallest area. Cities sit at different levels: Tbilisi, Istanbul and Bangkok are regions, Batumi and Lisbon counties, Moscow and Sighnaghi localities |
| 5 | `ov_bundle.py` | Selects cities, districts (named macrohoods and neighbourhoods with a Wikidata id, plus the county-level districts of city-regions such as Kadıköy) and regions. It simplifies them and attaches the folded names: Overture's names and every GeoNames alternate name of the linked id |
| 6 | `flat.py` | Packs `areas.bin`, `geometry.bin` and `names.tsv` |

## Tolerances

- Douglas–Peucker, applied after scaling longitude by cos(latitude) so the tolerance holds in every direction: 0.000899° is 100 m.
- Cities and districts use 100 m, places where every matched place has under 1,000 people use 200 m, and regions use 1 km.
- There are no country polygons: a city or region carries its country code, and `--place Georgia` still matches by country name.
- Coordinates are stored on a 1e-4° grid (about 11 m).

## Output format

- **`areas.bin`** holds one 35-byte little-endian record per area, numbered from 0. Each record is:
  - `uint32` geometry offset and `uint32` length;
  - `float32` minx, miny, maxx, maxy;
  - `uint32` GeoNames id and `uint32` Wikidata number (0 means none);
  - `uint8` kind (0 city, 1 district, 2 region, 3 country);
  - 2 bytes of ISO country code.
- **`geometry.bin`** stores, per area: the polygon count, then for each polygon a ring count, then for each ring a point count and its x/y deltas on the grid. Every number is a zigzag LEB128 varint, and each ring's closing point is implied.
- **`names.tsv`** has one line per folded name: the name, a tab, then comma-separated area numbers. Lines are sorted by UTF-8 bytes for binary search. The build folds names with the DuckDB macro in `common.py` (lowercase, accents stripped, ı and İ become i, whitespace collapsed). It has to agree with `Places.key`.

## Measured (release 2026-10-21.0)

There are 236,048 areas: 138,185 cities, 94,833 districts and 3,030 regions, with 11.55M points in total.

| File | Raw | lzfse | LZMA |
|---|---|---|---|
| geometry.bin | 30.8 MB | 27.7 MB | 24.9 MB |
| areas.bin | 7.9 MB | 5.7 MB | 4.5 MB |
| names.tsv (936k names) | 20.9 MB | 7.4 MB | 5.5 MB |
| All three | 59.6 MB | 40.8 MB | 35.0 MB |

- 138,653 of 237,176 cities500 places have an outline: 58.5% of places, 76.7% of their population, and 22.5k of the 34.2k places with 15,000 people or more. The rest keep the reach circle.
- With 200 m for everything, the three files are 34.4 MB lzfse and 28.8 MB LZMA.
- Storing edges shared between neighbouring polygons only once measured −9% compressed on cities and districts (22.2 MB instead of about 24.5 MB lzfse). It is not part of this pipeline.

## Licence

The outlines come from OpenStreetMap through Overture, under the [ODbL](https://opendatacommons.org/licenses/odbl/1-0/). The names come from GeoNames under CC BY 4.0. Show this line wherever pool credits its data:

> Place outlines © OpenStreetMap contributors (ODbL), via Overture Maps Foundation; includes geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0). Place names © GeoNames (CC BY 4.0).

The three files are a derivative database. Distributing them means:

- licensing them under the ODbL;
- keeping the notice above;
- offering the files, or this pipeline and its sources, in machine-readable form;
- not shipping them only in a locked form.

None of this applies to pool's code or to a user's private photo index.

## Known gaps

- "Vake" alone does not match. Tbilisi's district is named "Vake District", "район Ваке" and "ვაკის რაიონი". The microhood "Vake" has no Wikidata id, so it is left out.
- Where the build-time folding and `Places.key` differ (Foundation's width folding, for example), a name can miss.
