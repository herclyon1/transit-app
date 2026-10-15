#!/usr/bin/env python3.14
"""Export the computed maps as Chizu map layers.

    Scripts/export-layers.py [--out DIR]     # default: Layers/ next to Scripts/ (gitignored)

Writes DIR/index.json plus one DIR/<id>.json per layer. The app draws each layer's
polygons as MapKit polygons (ring 0 = outline, the rest = holes) over the Apple
base map; see Sources/Data/Layers.swift for the reader and README.md for hosting.

The files show where the owner lives: keep them out of git and out of any public
page. Nothing is recomputed here - every shape comes from files the travel-time
tools already wrote:

  reach-v2/full/formal/map/shapes.json   Osaka from home (walk 15 / cycle 20 / transit 40)
  urumqi/fullday/g25/shapes.json         Urumqi full-day transit 40 + walk 15 (GCJ-02)
  zones/improved/data/cls_<city>.npz     red / orange zone grids (the 10-15 19:53 version,
                                         after the land-cover north-south fix; not bak-*)

The reach shapes are copied point for point. The zone grids (100 m cells) are traced
with marching squares at 0.5 on the 0/1 grid, which is the same boundary
render2.py paints (bilinear upsampling, >= 0.5), with no smoothing; only points
that lie exactly on a straight run are dropped.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from datetime import datetime, timezone

import numpy as np

TT = os.path.expanduser("~/Money/styl-work/remote-ref/tools/travel-time")
ZONES = os.path.join(TT, "zones", "improved")
REACH_OSAKA = os.path.join(TT, "reach-v2", "full", "formal", "map", "shapes.json")
REACH_URUMQI = os.path.join(TT, "urumqi", "fullday", "g25", "shapes.json")

sys.path.insert(0, ZONES)
from lulc import CITY  # noqa: E402  (grid centre, cell size, datum of each zone grid)
from render2 import RED, ORANGE, UNK, TEXT  # noqa: E402  (zone colours and legend wording)

# Reach map colours and legend wording, as on preview-formal.html / g25/preview.html.
WALK, CYCLE, TRANSIT, HOME = "#1E9E4A", "#3F7FE0", "#F09300", "#FFD60A"


def hexrgb(c: tuple[int, int, int]) -> str:
    return "#%02X%02X%02X" % c


def mtime(path: str) -> str:
    """Local (Tokyo) modification time of a source file, to the minute."""
    return datetime.fromtimestamp(os.path.getmtime(path)).strftime("%Y-%m-%d %H:%M")


# ---------------------------------------------------------------- zone grids -> polygons

def trace(mask: np.ndarray) -> list[list[tuple[float, float]]]:
    """Closed boundaries of a boolean grid (row 0 = south), in grid units (row, col).

    Marching squares at 0.5 on the 0/1 values: every crossing sits at an edge
    midpoint. A saddle cell (two diagonal cells set) is joined through the centre,
    as bilinear upsampling at >= 0.5 paints it (the centre value is exactly 0.5).
    Outside the grid counts as not set, so every boundary closes."""
    n_r, n_c = mask.shape

    def v(r: int, c: int) -> bool:
        return 0 <= r < n_r and 0 <= c < n_c and bool(mask[r, c])

    nxt: dict = {}
    for r in range(-1, n_r):
        for c in range(-1, n_c):
            a, b, cc, d = (r, c), (r, c + 1), (r + 1, c + 1), (r + 1, c)
            ins = [v(*p) for p in (a, b, cc, d)]
            if all(ins) or not any(ins):
                continue
            edges = {0: (a, b), 1: (b, cc), 2: (d, cc), 3: (a, d)}
            corner = {a: 0, b: 1, cc: 2, d: 3}
            cross = [e for e, (p, q) in edges.items() if ins[corner[p]] != ins[corner[q]]]
            if len(cross) == 2:
                pairs = [tuple(cross)]
            else:  # saddle: centre is set, so the two set corners are joined
                pairs = [(0, 1), (2, 3)] if ins[0] else [(0, 3), (1, 2)]
            for e1, e2 in pairs:
                k1, k2 = edges[e1], edges[e2]
                nxt.setdefault(k1, []).append(k2)
                nxt.setdefault(k2, []).append(k1)
    seen: set = set()
    out = []
    for s in list(nxt):
        if s in seen:
            continue
        ring, prev, cur = [s], None, s
        seen.add(s)
        while True:
            cand = [k for k in nxt[cur] if k != prev and k not in seen]
            if not cand:
                break
            prev, cur = cur, cand[0]
            seen.add(cur)
            ring.append(cur)
        pts = [((p[0] + q[0]) / 2, (p[1] + q[1]) / 2) for p, q in ring]
        out.append(drop_collinear(pts))
    return out


def drop_collinear(r: list[tuple[float, float]]) -> list[tuple[float, float]]:
    """Removes points that lie exactly on the straight line between their neighbours."""
    changed = True
    while changed and len(r) > 3:
        changed = False
        keep = []
        n = len(r)
        for i in range(n):
            (y0, x0), (y1, x1), (y2, x2) = r[i - 1], r[i], r[(i + 1) % n]
            if abs((x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)) < 1e-12:
                changed = True
                continue
            keep.append(r[i])
        r = keep
    return r


def inside(p, ring) -> bool:
    y, x = p
    c = False
    for i in range(len(ring)):
        (y1, x1), (y2, x2) = ring[i], ring[i - 1]
        if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
            c = not c
    return c


def area(r) -> float:
    return abs(sum(r[i][1] * r[(i + 1) % len(r)][0] - r[(i + 1) % len(r)][1] * r[i][0] for i in range(len(r)))) / 2


def bbox(r):
    ys = [p[0] for p in r]
    xs = [p[1] for p in r]
    return min(ys), min(xs), max(ys), max(xs)


def polygons(mask: np.ndarray, city: str) -> list:
    """Mask -> [[outline, hole, ...], ...] as [lon, lat] lists in the grid's own datum."""
    rs = [r for r in trace(mask) if len(r) >= 3]
    boxes = [bbox(r) for r in rs]
    areas = [area(r) for r in rs]

    def contains(i, j):  # ring j inside ring i
        bi, bj = boxes[i], boxes[j]
        if areas[j] >= areas[i] or not (bi[0] <= bj[0] and bi[1] <= bj[1] and bi[2] >= bj[2] and bi[3] >= bj[3]):
            return False
        return inside(rs[j][0], rs[i])

    parents = [[i for i in range(len(rs)) if i != j and contains(i, j)] for j in range(len(rs))]
    depth = [len(p) for p in parents]
    c = CITY[city]
    lat0 = c["centre"][0] - c["half"] * c["dlat"]
    lon0 = c["centre"][1] - c["half"] * c["dlon"]

    def ll(p):
        return [round(lon0 + p[1] * c["dlon"], 6), round(lat0 + p[0] * c["dlat"], 6)]

    out = []
    for i, r in enumerate(rs):
        if depth[i] % 2:
            continue
        holes = [j for j in range(len(rs)) if depth[j] == depth[i] + 1 and i in parents[j]]
        out.append([[ll(p) for p in rs[k]] for k in [i] + holes])
    return out


# ---------------------------------------------------------------- layers

def region(parts: list, pad: float = 0.08) -> dict:
    xs = [p[0] for part in parts for poly in part["polygons"] for p in poly[0]]
    ys = [p[1] for part in parts for poly in part["polygons"] for p in poly[0]]
    w, s, e, n = min(xs), min(ys), max(xs), max(ys)
    return {"lat": round((s + n) / 2, 6), "lon": round((w + e) / 2, 6),
            "latDelta": round((n - s) * (1 + pad), 6), "lonDelta": round((e - w) * (1 + pad), 6)}


def part(name, polys, fill, fill_opacity, stroke, line_width, stroke_opacity=1.0):
    return {"name": name, "fill": fill, "fillOpacity": fill_opacity, "stroke": stroke,
            "strokeOpacity": stroke_opacity, "lineWidth": line_width, "polygons": polys}


def preview_title(shapes_path: str) -> str:
    """The bold title of the legend card on the preview.html next to a shapes.json."""
    html = open(os.path.join(os.path.dirname(shapes_path), "preview.html"), encoding="utf-8").read()
    m = re.search(r"<b>(.*?)</b>", html)
    if not m:
        raise SystemExit(f"no <b> title in {os.path.dirname(shapes_path)}/preview.html")
    return m.group(1)


def reach_osaka() -> dict:
    s = json.load(open(REACH_OSAKA, encoding="utf-8"))
    home = CITY["osaka"]["centre"]
    parts = [part("坐车≤40分", s["坐车≤40分"], TRANSIT, 0.18, TRANSIT, 2),
             part("骑车路上≤20分", s["骑车路上≤20分"], CYCLE, 0.18, CYCLE, 2),
             part("步行≤15分", s["步行≤15分"], WALK, 0.18, WALK, 2)]
    return {
        "id": "osaka-reach", "group": "大阪", "title": "从家出发（正式版）", "datum": "wgs84",
        "updated": mtime(REACH_OSAKA),
        "source": f"苹果地图用时（步行、骑车、坐车全天一般用时取中位）· 算于 {mtime(REACH_OSAKA)}",
        "legend": [{"color": WALK, "text": "步行 15 分"},
                   {"color": CYCLE, "text": "骑车 20 分（另需取车停车约 5 分）"},
                   {"color": TRANSIT, "text": "坐车 40 分（全天一般用时）"}],
        "notes": [],
        "parts": parts,
        "points": [{"name": "家", "lat": home[0], "lon": home[1], "color": HOME}],
        "region": region(parts),
    }


def reach_urumqi() -> dict:
    s = json.load(open(REACH_URUMQI, encoding="utf-8"))
    home = CITY["urumqi"]["centre"]
    parts = [part("坐车≤40分", s["坐车≤40分"], TRANSIT, 0.2, TRANSIT, 2),
             part("步行≤15分", s["步行≤15分"], WALK, 0.2, WALK, 2)]
    return {
        "id": "urumqi-reach", "group": "乌鲁木齐", "title": preview_title(REACH_URUMQI), "datum": "gcj02",
        "updated": mtime(REACH_URUMQI),
        "source": f"苹果地图（中国）推荐路线，10-21 周三全天 · 算于 {mtime(REACH_URUMQI)}",
        "legend": [{"color": WALK, "text": "走路 15 分钟"}, {"color": TRANSIT, "text": "坐车 40 分钟"}],
        "notes": ["苹果推荐路线；工作日首班到末班每 30 分钟问一次，按出门人数加权取中位"],
        "parts": parts,
        "points": [{"name": "起点", "lat": home[0], "lon": home[1], "color": HOME}],
        "region": region(parts),
    }


def zones(city: str, kind: str) -> dict:
    c = CITY[city]
    path = os.path.join(ZONES, "data", f"cls_{city}.npz")
    C = np.load(path)
    Z = json.load(open(os.path.join(ZONES, "data", f"zones2_{city}.json"), encoding="utf-8"))
    P = json.load(open(os.path.join(os.path.dirname(ZONES), "place", city, "zones.json"), encoding="utf-8"))
    study = np.array(P["cls"]) != -1
    base = C["base_place"] if kind == "place" else C["base_home"]
    T = TEXT[(city, kind)]
    if kind == "place":
        masks = [C["p_red"] & base, C["p_orange"] & base] + ([C["p_unknown"] & base] if city == "urumqi" else [])
        nums = [Z["place"]["red"], Z["place"]["orange"]] + ([Z["place"]["unknown"]] if city == "urumqi" else [])
    else:
        masks = [C["r_red"] & base, C["r_orange"] & base]
        nums = [Z["home"]["red"], Z["home"]["orange"]]
    # render2.py: outside the study area a darker grey veil, inside it a light grey veil where nobody lives
    # ("不判"), then the zones (fill at 0.42 over the base map, darker edge).
    parts = [part("不算（研究范围外）", polygons(~study, city), "#969696", 0.28, "#969696", 0, 0),
             part("不判（没人住）", polygons(~base & study, city), "#AFAFAF", 0.2, "#AFAFAF", 0, 0)]
    legend = []
    for m, (fill, edge), (_, text), v in zip(masks, [it[0] for it in T["items"]], T["items"], nums):
        name = text.split(" ")[0]
        parts.append(part(name, polygons(m, city), hexrgb(fill), 0.42, hexrgb(edge), 1.5))
        legend.append({"color": hexrgb(fill), "text": f"{text}  {v} 平方公里"})
    home = c["centre"]
    title = T["title"]
    return {
        "id": f"{city}-zones-{kind}", "group": "大阪" if city == "osaka" else "乌鲁木齐",
        "title": title, "datum": "gcj02" if c["gcj"] else "wgs84",
        "updated": mtime(path),
        "source": f"红橙区改进版（zones/improved，土地分类错位已修）· 算于 {mtime(path)}",
        "legend": legend,
        "notes": [n.strip() for n in T["notes"]],
        "parts": parts,
        "points": [{"name": "家" if city == "osaka" else "起点", "lat": home[0], "lon": home[1], "color": HOME}],
        "region": region(parts[2:] or parts),
    }


def main() -> None:
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(here, "Layers"))
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    layers = [reach_osaka(), zones("osaka", "place"), zones("osaka", "home"),
              reach_urumqi(), zones("urumqi", "place"), zones("urumqi", "home")]
    index = {"format": 1, "generated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "layers": []}
    for L in layers:
        data = json.dumps(L, ensure_ascii=False, separators=(",", ":")).encode()
        name = f"{L['id']}.json"
        with open(os.path.join(a.out, name), "wb") as f:
            f.write(data)
        index["layers"].append({"id": L["id"], "group": L["group"], "title": L["title"], "file": name,
                                "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data),
                                "updated": L["updated"]})
        pts = sum(len(r) for p in L["parts"] for poly in p["polygons"] for r in poly)
        print(f"{L['id']:22s} {len(data) / 1e3:8.1f} kB  " +
              ", ".join(f"{p['name']} {len(p['polygons'])} 块 {sum(len(x) - 1 for x in p['polygons'])} 洞" for p in L["parts"]) +
              f"  points {pts}")
    with open(os.path.join(a.out, "index.json"), "w", encoding="utf-8") as f:
        json.dump(index, f, ensure_ascii=False, indent=1)
    print("wrote", a.out)


if __name__ == "__main__":
    main()
