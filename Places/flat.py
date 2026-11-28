# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pyarrow", "shapely>=2"]
# ///
"""Step 6: pack the selected areas into the three files `PlaceOutlines` (PoolKit's PoolPlacesGeoNames module) reads.

  areas.bin     one 35-byte little-endian record per area, numbered from 0 in file order:
                uint32 geometry offset, uint32 geometry length, float32 minx miny maxx maxy,
                uint32 GeoNames id (0 = none), uint32 Wikidata number (0 = none),
                uint8 kind (0 city, 1 district, 2 region, 3 country), 2 bytes ISO country code ("--" = none)
  geometry.bin  per area: polygon count, then per polygon a ring count, then per ring a point count and the
                points as x/y deltas on a 1e-4 degree grid; every number is a zigzag LEB128 varint and the
                closing point of a ring is implied
  names.tsv     folded name, tab, comma-separated area numbers; lines sorted by UTF-8 bytes

Usage: uv run flat.py IN.parquet OUTDIR
"""
import os
import struct
import sys

import numpy as np
import pyarrow.parquet as pq
import shapely

GRID = 1e-4
KINDS = {"city": 0, "district": 1, "region": 2, "country": 3}
RECORD = struct.Struct("<IIffffIIB2s")
assert RECORD.size == 35


def varints(values, out: bytearray) -> None:
    for n in values:
        n = int(n)
        n = (n << 1) ^ (n >> 63)
        while n >= 0x80:
            out.append((n & 0x7F) | 0x80)
            n >>= 7
        out.append(n)


def encode(geometry) -> tuple[bytes, int]:
    """Polygons of rings as zigzag varint deltas on the grid; returns the bytes and the point count."""
    out = bytearray()
    polygons = [] if geometry is None or geometry.is_empty else [p for p in shapely.get_parts(geometry) if p.geom_type == "Polygon"]
    varints([len(polygons)], out)
    points = 0
    for polygon in polygons:
        rings = [polygon.exterior, *polygon.interiors]
        varints([len(rings)], out)
        for ring in rings:
            grid = np.round(np.asarray(ring.coords)[:-1, :2] / GRID).astype(np.int64)
            varints([len(grid)], out)
            if len(grid):
                deltas = np.diff(grid, axis=0, prepend=np.zeros((1, 2), np.int64)).ravel()
                varints(deltas, out)
                points += len(grid)
    return bytes(out), points


def main() -> None:
    source, folder = sys.argv[1], sys.argv[2]
    os.makedirs(folder, exist_ok=True)
    names: dict[str, list[int]] = {}
    points = 0
    rows = pq.read_table(source).to_pylist()
    with open(f"{folder}/geometry.bin", "wb") as geometry, open(f"{folder}/areas.bin", "wb") as areas:
        for index, row in enumerate(rows):
            shape = shapely.from_wkb(row["wkb"]) if row["wkb"] else None
            blob, count = encode(shape)
            points += count
            offset = geometry.tell()
            geometry.write(blob)
            bounds = shape.bounds if shape is not None and not shape.is_empty else (0.0, 0.0, 0.0, 0.0)
            wikidata = int(row["wikidata"][1:]) if row.get("wikidata") else 0
            country = (row.get("country") or "--").encode()[:2].ljust(2, b"-")
            areas.write(RECORD.pack(offset, len(blob), *bounds, row.get("geonameid") or 0, wikidata, KINDS[row["kind"]], country))
            for key in set(row["names"] or []):
                if key and "\t" not in key and "\n" not in key:
                    names.setdefault(key, []).append(index)
    with open(f"{folder}/names.tsv", "w", encoding="utf-8") as file:
        for key in sorted(names, key=lambda k: k.encode()):
            file.write(f"{key}\t{','.join(map(str, names[key]))}\n")
    print(f"{len(rows)} areas, {points / 1e6:.2f}M points, {len(names)} names")


if __name__ == "__main__":
    main()
