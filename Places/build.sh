#!/bin/sh
# Builds pool's offline place outlines from Overture divisions (ODbL) and GeoNames (CC BY 4.0).
# Usage: sh build.sh [WORK]   (default ./work; needs uv, ~12 GB free, about 20 minutes on an M4 Pro)
# THREADS caps DuckDB (default 8); OVERTURE_RELEASE changes the release (default 2026-10-21.0).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mkdir -p "${1:-work}" && cd "${1:-work}" && pwd)
RUN="uv run --script"

# 1. Overture divisions: places and their polygons (about 3.9 GB)
$RUN "$HERE/ov_extract.py" "$WORK"

# 2. GeoNames: cities500 (the places pool already uses) and alternate names (every name, and Wikidata links)
mkdir -p "$WORK/geonames"
( cd "$WORK/geonames" \
  && curl -fsSO https://download.geonames.org/export/dump/cities500.zip \
  && curl -fsSO https://download.geonames.org/export/dump/alternateNamesV2.zip \
  && ditto -x -k cities500.zip . && ditto -x -k alternateNamesV2.zip . )

# 3. Working tables: land areas with names, Wikidata ids and population; GeoNames-Wikidata links
$RUN "$HERE/ov_join_stats.py" "$WORK"

# 4. Each cities500 place -> the area it is drawn with (Wikidata link first, then a shared name)
$RUN "$HERE/ov_match.py" "$WORK"

# 5. Select and simplify: cities 100 m (200 m under 1,000 people), districts 100 m, regions 1 km, no countries
mkdir -p "$WORK/out"
$RUN "$HERE/ov_bundle.py" "$WORK" "$WORK/out/places.parquet" 0.000899 0.00899 0.000899 0.001798 nocountries

# 6. Pack areas.bin, geometry.bin and names.tsv; an LZMA archive for distribution
$RUN "$HERE/flat.py" "$WORK/out/places.parquet" "$WORK/out/outlines"
( cd "$WORK/out/outlines" && tar cf ../outlines.tar areas.bin geometry.bin names.tsv )
compression_tool -encode -a lzma -i "$WORK/out/outlines.tar" -o "$WORK/out/outlines.tar.lzma"
sh "$HERE/sizes.sh" "$WORK"/out/outlines/* "$WORK/out/outlines.tar"
echo "Try them: POOL_PLACE_OUTLINES=$WORK/out/outlines pool search --place Tbilisi --limit 5"
