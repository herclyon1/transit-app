#!/opt/homebrew/bin/python3
"""Export offline Japan railway stations from ~/Claude/transit/tiles/transit.pmtiles (MLIT N02-24 + S12-23).

Outputs Data/jp-stations.json sorted by passenger volume descending so major
express stops (Kyoto, Sannomiya, Takatsuki, etc.) are always prioritized first.
"""
from __future__ import annotations

import json
import math
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import vectortiles  # noqa: E402

TRANSIT_TILES = Path(os.path.expanduser("~/Claude/transit/tiles/transit.pmtiles"))
OUT_PATH = HERE.parent / "Data" / "jp-stations.json"
ZOOM = 10


def _tile_range(z: int, lon_min: float, lat_min: float, lon_max: float, lat_max: float):
    n = 1 << z
    x0 = int((lon_min + 180.0) / 360.0 * n)
    x1 = int((lon_max + 180.0) / 360.0 * n)
    y0 = int((1.0 - math.asinh(math.tan(math.radians(lat_max))) / math.pi) / 2.0 * n)
    y1 = int((1.0 - math.asinh(math.tan(math.radians(lat_min))) / math.pi) / 2.0 * n)
    return range(x0, x1 + 1), range(y0, y1 + 1)


def _tile_to_lonlat(z: int, x: int, y: int, px: float, py: float, extent: int) -> tuple[float, float]:
    n = 1 << z
    lon = (x + px / extent) / n * 360.0 - 180.0
    lat = math.degrees(math.atan(math.sinh(math.pi * (1.0 - 2.0 * (y + py / extent) / n))))
    return lon, lat


def main() -> int:
    xs, ys = _tile_range(ZOOM, 122.0, 24.0, 146.0, 46.0)
    seen: list[dict] = []
    with vectortiles.PMTiles(str(TRANSIT_TILES)) as pm:
        for x in xs:
            for y in ys:
                raw = pm.tile(ZOOM, x, y)
                if not raw:
                    continue
                for _layer, extent, props, gtype, rings in vectortiles.features(raw, {"station"}):
                    # N02 has one point per station per line (難波 four times). The web map's tiles mark one
                    # point per official 駅グループ (lab 1) and the platforms it labels apart (lab 2, e.g.
                    # 阪神 大阪梅田 450 m from 阪急's); lab 0 are the rest, the same stations again.
                    if gtype != 1 or not rings or not rings[0] or int(props.get("lab") or 0) < 1:
                        continue
                    px, py = rings[0][0]
                    if px < 0 or py < 0 or px >= extent or py >= extent:  # a neighbour tile's buffer
                        continue
                    lon, lat = _tile_to_lonlat(ZOOM, x, y, px, py, extent)
                    name = (props.get("n") or "").strip()
                    if name:
                        seen.append({"name": name, "lat": round(lat, 5), "lon": round(lon, 5), "pax": int(props.get("pax") or 0)})

    ordered = sorted(seen, key=lambda s: (-s["pax"], s["name"]))
    rows = [[s["name"], s["lat"], s["lon"]] for s in ordered]
    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = OUT_PATH.with_name(f".{OUT_PATH.name}.tmp.{os.getpid()}")
    try:
        tmp.write_text(json.dumps(rows, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8")
        os.replace(tmp, OUT_PATH)
    except Exception:
        if tmp.exists():
            tmp.unlink()
        raise
    print(f"Exported {len(rows)} stations to {OUT_PATH} ({OUT_PATH.stat().st_size / 1024:.1f} KB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
