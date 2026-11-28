# Places

Searching by place name is optional and installs only when asked, so a plain install stays small:

```bash
pool places install
```

It downloads place names and outlines once (about 47 MB), and gives every indexed photo its place in seconds. After that `--place Tbilisi`, `--place Тбилиси` and `--place Kadıköy` filter by the place's real outline, offline. Without it those commands fail with `places.not_installed` and say to install first; `--near`, `--bbox` and `--areas` work regardless.

## How a name is matched

- **Any language or script.** `--place Tbilisi`, `--place Тбилиси` and `--place თბილისი` are the same place.
- **Countries** match by code or name: `--place GE`, `--place Georgia`, `--place Грузия`.
- **A real outline when it fits.** A city or district name means its real boundary when that boundary holds most of the photos listed under the name. Otherwise it means the place as `pool places` lists it, so the counts agree.
- **Names that collide.** When two places share a name, pass the whole line `pool places` prints: `--place "Springfield, Illinois, United States"`.
- **Unknown names are errors.** A name the index does not know fails with `query.unknown_place` and suggests close ones. It never returns an empty result.

```bash
pool places
```

lists where your photos were taken, most photos first, 50 at a time.

## Without the place data

`--near lat,lon --radius 2km`, `--bbox south,west,north,east` and `--areas file.geojson` filter by coordinates and need no download. `pool areas` takes a GeoJSON file and returns the best photos inside each area.

## Credits

Place outlines © OpenStreetMap contributors, via Overture Maps Foundation, under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/), including geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0); place names © GeoNames (CC BY 4.0). [Places/](../Places/README.md) holds the pipeline that builds the outlines.
