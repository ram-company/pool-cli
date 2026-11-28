#!/usr/bin/env bash
set -euo pipefail

# Every file checksum in the public model manifest pool installs from (Models.swift), so a new model gets a new key.
curl -fsS --retry 3 --retry-all-errors --max-time 30 -X POST https://convex.pool.day/api/query \
    -H 'Content-Type: application/json' \
    -d '{"path":"modelAssets:getActiveManifest","args":{},"format":"json"}' \
  | python3 -c '
import hashlib, json, sys
d = json.load(sys.stdin)
assert d["status"] == "success", d
rows = sorted(" ".join((a["assetId"], f["relativePath"], f["sha256"])) for a in d["value"]["assets"] for f in a["files"])
print(hashlib.sha256("\n".join(rows).encode()).hexdigest())
'
