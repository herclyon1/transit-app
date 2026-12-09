#!/opt/homebrew/bin/python3
"""Export the computed maps as Chizu map layers.

    Scripts/export-layers.py [--out DIR]     # default: Layers/ next to Scripts/ (gitignored)
    Scripts/export-layers.py --only cn-tw    # rebuild these; keep the other layers in DIR as they are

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
  ~/Claude/transit/tiles/ea_units.pmtiles  the transit East-Asia map's first-level divisions
                                         (Taiwan and the mainland; see cn_tw)

The reach shapes are copied point for point. The zone grids (100 m cells) are traced
with marching squares at 0.5 on the 0/1 grid, which is the same boundary
render2.py paints (bilinear upsampling, >= 0.5), with no smoothing; only points
that lie exactly on a straight run are dropped.
"""
from __future__ import annotations

import argparse
import ast
import hashlib
import json
import math
import os
import re
import sys
from datetime import datetime, timezone

TT = os.path.expanduser("~/Money/styl-work/remote-ref/tools/travel-time")
ZONES = os.path.join(TT, "zones", "improved")
REACH_OSAKA = os.path.join(TT, "reach-v2", "full", "formal", "map", "shapes.json")
REACH_URUMQI = os.path.join(TT, "urumqi", "fullday", "g25", "shapes.json")
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EA_UNITS = os.path.expanduser("~/Claude/transit/tiles/ea_units.pmtiles")
PALETTE = os.path.join(REPO, "Data", "palette", "east-asia-colors.json")
TW_SEATS = os.path.join(REPO, "Data", "cn-tw", "tw-seats.json")

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import vectortiles  # noqa: E402  (reads the transit East-Asia map's tiles)

_CITY_CACHE: dict | None = None


def _load_city() -> dict:
    """Read CITY constants from zones/improved/lulc.py without requiring numpy/PIL."""
    global _CITY_CACHE
    if _CITY_CACHE is not None:
        return _CITY_CACHE
    lulc_path = os.path.join(ZONES, "lulc.py")
    with open(lulc_path, encoding="utf-8") as f:
        tree = ast.parse(f.read(), filename=lulc_path)
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for tgt in node.targets:
                if isinstance(tgt, ast.Name) and tgt.id == "CITY":
                    env: dict = {}
                    exec(compile(ast.Module(body=[node], type_ignores=[]), lulc_path, "exec"), {"__builtins__": {"dict": dict}}, env)
                    _CITY_CACHE = env["CITY"]
                    return _CITY_CACHE
    raise RuntimeError(f"CITY dict not found in {lulc_path}")


def _load_zones_deps():
    try:
        import numpy as np
    except ModuleNotFoundError as exc:
        raise SystemExit(f"zones layer requires numpy ({exc}); use --only for reach layers") from exc
    if ZONES not in sys.path:
        sys.path.insert(0, ZONES)
    try:
        from render2 import RED, ORANGE, UNK, TEXT
    except ModuleNotFoundError as exc:
        raise SystemExit(f"zones layer requires render2 dependencies ({exc}); use --only for reach layers") from exc
    return np, RED, ORANGE, UNK, TEXT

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
    c = _load_city()[city]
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
    with open(os.path.join(os.path.dirname(shapes_path), "preview.html"), encoding="utf-8") as f:
        html = f.read()
    m = re.search(r"<b>(.*?)</b>", html)
    if not m:
        raise SystemExit(f"no <b> title in {os.path.dirname(shapes_path)}/preview.html")
    return m.group(1)


def place(name: str, latlon) -> dict:
    """A home or start marker at (lat, lon)."""
    return {"name": name, "lat": latlon[0], "lon": latlon[1], "color": HOME}


def osaka_legend(transit: str) -> list:
    """Legend of an Osaka reach layer; `transit` says which transit time it is."""
    return [{"color": WALK, "text": "步行 15 分"},
            {"color": CYCLE, "text": "骑车 20 分（另需取车停车约 5 分）"},
            {"color": TRANSIT, "text": f"坐车 40 分（{transit}）"}]


def reach(lid: str, group: str, title: str, datum: str, path: str, source: str, legend: list, notes: list,
          point: dict, kinds=(("坐车≤40分", TRANSIT), ("骑车路上≤20分", CYCLE), ("步行≤15分", WALK)),
          opacity: float = 0.18) -> dict:
    """A reach layer from a shapes.json: each kind of shape (drawn in this order) copied point for point.
    `source` is the source line up to its " · 算于 <mtime>" ending."""
    with open(path, encoding="utf-8") as f:
        s = json.load(f)
    parts = [part(k, s[k], colour, opacity, colour, 2) for k, colour in kinds]
    return {
        "id": lid, "group": group, "title": title, "datum": datum,
        "updated": mtime(path),
        "source": f"{source}· 算于 {mtime(path)}",
        "legend": legend,
        "notes": notes,
        "parts": parts,
        "points": [point],
        "region": region(parts),
    }


def reach_osaka() -> dict:
    return reach("osaka-reach", "大阪", "从家出发（正式版）", "wgs84", REACH_OSAKA,
                 "苹果地图用时（步行、骑车、坐车全天一般用时取中位）", osaka_legend("全天一般用时"), [],
                 place("家", _load_city()["osaka"]["centre"]))


REACH_OUE = os.path.join(TT, "reach-oue", "shapes.json")   # 11-06: every place -> 大経大 main gate (reach-oue/NOTES.txt)
OUE_GATE = (34.7498, 135.5441)                               # 大経大正门 (DECISIONS D178補)


def reach_oue() -> dict:
    """大経大 reach map, single time: walk 15 / cycle 20 / transit 40 from each place TO the school's main gate, transit
    arriving by 08:45 on Wed 2026-11-11 (Apple's recommended route, time = 08:45 - leave). Shapes copied point for point."""
    return reach("oue-reach-0845", "大阪", "到大経大（工作日 8:45 前到校）", "wgs84", REACH_OUE,
                 "苹果地图用时（从各处到大経大正门；坐车按周三 8:45 前到校、苹果推荐路线的出门时刻）",
                 osaka_legend("工作日 8:45 前到校"),
                 ["只算早上 8:45 前到校这一个时刻；全天一般用时版在做", "河面、海面不涂（按卫星土地分类图扣掉）"],
                 place("大経大正门", OUE_GATE))


REACH_OUE_ALLDAY = os.path.join(TT, "reach-oue", "shapes_allday.json")   # 11-06: reach-oue/allday.py + contour_allday.py


def reach_oue_allday() -> dict:
    """大経大 reach map, the formal kind: walk 15 / cycle 20 / transit 40 from each place TO the main gate; transit = D208
    all-day typical time (weighted median over every ready minute, weekday 2026-11-11 + Sunday 2026-11-08), 50 m cells,
    sequential sampling with each cell's own Apple answers (reach-oue/NOTES.txt). Shapes copied point for point."""
    return reach("oue-reach", "大阪", "到大経大（正式版·全天一般用时）", "wgs84", REACH_OUE_ALLDAY,
                 "苹果地图用时（从各处到大経大正门；坐车按工作日 11-11 和周日 11-08 全天一般用时取中位，50 米格）",
                 osaka_legend("全天一般用时"), ["河面、海面不涂（按卫星土地分类图扣掉）"],
                 place("大経大正门", OUE_GATE))


REACH_OUE_CLASSES = os.path.join(TT, "reach-oue", "shapes_classes.json")   # 11-06: make_classes.sh + combine_classes.py


def reach_oue_classes() -> dict:
    """大経大 reach map, class-time version (what 双子星 chose for him, 11-06): transit = weekday, arrive at the main gate
    15 min before each of 1-5限 (8:45 / 10:30 / 12:45 / 14:30 / 16:15), inside when the 4th smallest of the five times <= 40
    and the slowest <= 45. Walking / cycling as the other 大経大 layers. Shapes copied point for point."""
    return reach("oue-reach-classes", "大阪", "到大経大（上课时间版·选房用）", "wgs84", REACH_OUE_CLASSES,
                 "苹果地图用时（从各处到大経大正门；坐车按工作日 1–5 限各提前 15 分到校，五次里第 4 快的 ≤40 分且最慢的 ≤45 分）",
                 osaka_legend("工作日上课时间"),
                 ["河面、海面不涂（按卫星土地分类图扣掉）", "选房按这一张：周日和傍晚下班高峰跟上学无关，只算上课时间"],
                 place("大経大正门", OUE_GATE))


def reach_urumqi() -> dict:
    return reach("urumqi-reach", "乌鲁木齐", preview_title(REACH_URUMQI), "gcj02", REACH_URUMQI,
                 "苹果地图（中国）推荐路线，10-21 周三全天 ",
                 [{"color": WALK, "text": "走路 15 分钟"}, {"color": TRANSIT, "text": "坐车 40 分钟"}],
                 ["苹果推荐路线；工作日首班到末班每 30 分钟问一次，按出门人数加权取中位"],
                 place("起点", _load_city()["urumqi"]["centre"]),
                 kinds=(("坐车≤40分", TRANSIT), ("步行≤15分", WALK)), opacity=0.2)


def zones(city: str, kind: str) -> dict:
    np, _red, _orange, _unk, TEXT = _load_zones_deps()
    c = _load_city()[city]
    path = os.path.join(ZONES, "data", f"cls_{city}.npz")
    with open(os.path.join(ZONES, "data", f"zones2_{city}.json"), encoding="utf-8") as f:
        Z = json.load(f)
    with open(os.path.join(os.path.dirname(ZONES), "place", city, "zones.json"), encoding="utf-8") as f:
        P = json.load(f)
    study = np.array(P["cls"]) != -1
    T = TEXT[(city, kind)]
    with np.load(path) as C:
        base = C["base_place"] if kind == "place" else C["base_home"]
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
        "points": [place("家" if city == "osaka" else "起点", home)],
        "region": region(parts[2:] or parts),
    }


# ---------------------------------------------------------------- Taiwan and the mainland

def mercator(lon: float, lat: float) -> tuple[float, float]:
    """Web Mercator position as a fraction of the world's width (x east, y down from the north edge)."""
    return (lon + 180) / 360, (1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2


def ea_units(z: int, groups: set[str], bbox: tuple[float, float, float, float]):
    """The transit East-Asia map's first-level divisions of these countries, read back from its
    tiles at zoom z (vectortiles.py). Shapes are rebuilt per division from the tile pieces, each
    piece cut to its own tile first (tile buffers overlap), in whole-world tile units
    (x * extent + px) so pieces from neighbouring tiles meet exactly.

    Returns {name: (group, geometry)}, {name: label point} and {dispute name: (properties, geometry)},
    all in world tile units; the label points are the capitals build_caps.py placed."""
    from shapely import make_valid
    from shapely.geometry import MultiPolygon, Polygon, box
    from shapely.ops import unary_union

    w, s, e, n = bbox
    (x0, y0), (x1, y1) = mercator(w, n), mercator(e, s)
    pieces: dict = {}
    disputes: dict = {}
    group: dict = {}
    labels: dict = {}
    ext = 4096
    with vectortiles.PMTiles(EA_UNITS) as tiles:
        for x in range(int(x0 * 2 ** z), int(x1 * 2 ** z) + 1):
            for y in range(int(y0 * 2 ** z), int(y1 * 2 ** z) + 1):
                t = tiles.tile(z, x, y)
                if t is None:
                    continue
                for layer, ext, p, typ, rings in vectortiles.features(t, {"units", "unitlab", "disp"}):
                    world = lambda q: (x * ext + q[0], y * ext + q[1])
                    if layer == "unitlab":
                        if p.get("grp") in groups:
                            labels[p["n"]] = world(rings[0][0])
                        continue
                    if layer == "units" and p.get("grp") not in groups:
                        continue
                    polys = []
                    for r in rings:
                        if len(r) < 3:
                            continue
                        a = sum(r[i - 1][0] * r[i][1] - r[i][0] * r[i - 1][1] for i in range(len(r)))
                        if a > 0:  # MVT: positive shoelace area in y-down tile units is an outline, negative a hole
                            polys.append([[world(q) for q in r]])
                        elif polys:
                            polys[-1].append([world(q) for q in r])
                    if not polys:
                        continue
                    geom = make_valid(MultiPolygon([Polygon(pp[0], pp[1:]) for pp in polys]))
                    geom = geom.intersection(box(x * ext, y * ext, (x + 1) * ext, (y + 1) * ext))
                    if geom.is_empty:
                        continue
                    if layer == "units":
                        pieces.setdefault(p["n"], []).append(geom)
                        group[p["n"]] = p["grp"]
                    else:
                        disputes.setdefault(p["dn"], (p, []))[1].append(geom)
    units = {k: (group[k], unary_union(v)) for k, v in pieces.items()}
    return units, labels, {k: (p, unary_union(v)) for k, (p, v) in disputes.items()}, ext * 2 ** z


def polygons_of(geom) -> list:
    """Shapely geometry -> its polygons (drops lines and points left over from cutting)."""
    if geom.geom_type == "Polygon":
        return [geom]
    return [g for g in getattr(geom, "geoms", []) for g in polygons_of(g)]


def rings_of(poly, f=tuple) -> list:
    """A shapely polygon's outline then its holes, each without the closing point, every point mapped by f."""
    return [[f(p) for p in list(r.coords)[:-1]] for r in [poly.exterior, *poly.interiors]]


def douglas_peucker(pts: list, tol: float) -> list:
    """Keeps both ends; drops points closer than tol to the chord of what is kept."""
    if len(pts) < 3:
        return pts
    keep = [False] * len(pts)
    keep[0] = keep[-1] = True
    stack = [(0, len(pts) - 1)]
    while stack:
        i, j = stack.pop()
        (x1, y1), (x2, y2) = pts[i], pts[j]
        dx, dy = x2 - x1, y2 - y1
        L = math.hypot(dx, dy)
        far, at = -1.0, -1
        for k in range(i + 1, j):
            x, y = pts[k]
            d = abs(dy * (x - x1) - dx * (y - y1)) / L if L else math.hypot(x - x1, y - y1)
            if d > far:
                far, at = d, k
        if far > tol:
            keep[at] = True
            stack += [(i, at), (at, j)]
    return [p for p, k in zip(pts, keep) if k]


def simplify_shared(shapes: dict, tolerance) -> dict:
    """Simplifies a set of polygons that share borders without opening gaps or overlaps between them.

    Every ring is cut into arcs at the points where borders meet (a vertex with other than two
    distinct neighbours over all rings); each arc is simplified once (Douglas-Peucker, ends kept)
    and the same result is used by every ring that runs along it, as mapshaper does. A ring with
    no such point is simplified whole from a fixed start. tolerance(arc, users) -> tolerance for one
    arc, given the names of the shapes that use it.

    shapes: {name: [[ring, ring, ...] per polygon]}, rings as lists of (x, y) without the closing point.
    Returns the same structure, and every simplified arc with the names of the shapes along it
    (an arc with two names is a border between them) and whether it is part of an outline (not
    only of holes)."""
    key = lambda p: (round(p[0], 3), round(p[1], 3))
    neighbours: dict = {}
    users: dict = {}
    for name, polys in shapes.items():
        for poly in polys:
            for r in poly:
                n = len(r)
                for i in range(n):
                    neighbours.setdefault(key(r[i]), set()).update((key(r[i - 1]), key(r[(i + 1) % n])))
    node = {k for k, v in neighbours.items() if len(v) != 2}

    def arcs_of(r):
        idx = [i for i, p in enumerate(r) if key(p) in node]
        if not idx:
            # Canonical start (smallest point) and direction, so two shapes sharing a whole ring agree.
            start = min(range(len(r)), key=lambda i: key(r[i]))
            ring = r[start:] + r[:start]
            if key(ring[-1]) < key(ring[1]):
                ring = [ring[0]] + ring[1:][::-1]
            return [ring + [ring[0]]], True
        rot = r[idx[0]:] + r[:idx[0]] + [r[idx[0]]]
        cuts = [i for i, p in enumerate(rot) if key(p) in node]
        return [rot[a:b + 1] for a, b in zip(cuts, cuts[1:])], False

    outline: set = set()
    for name, polys in shapes.items():
        for poly in polys:
            for ri, r in enumerate(poly):
                for arc in arcs_of(r)[0]:
                    k = min(tuple(map(key, arc)), tuple(map(key, arc[::-1])))
                    users.setdefault(k, set()).add(name)
                    if ri == 0:
                        outline.add(k)
    done: dict = {}
    out: dict = {}
    for name, polys in shapes.items():
        new_polys = []
        for poly in polys:
            new_rings = []
            for r in poly:
                arcs, whole = arcs_of(r)
                ring = []
                for arc in arcs:
                    fwd = tuple(map(key, arc))
                    k = min(fwd, fwd[::-1])
                    if k not in done:
                        canon = arc if fwd == k else arc[::-1]
                        done[k] = douglas_peucker(canon, tolerance(canon, users[k]))
                    s = done[k] if fwd == k else done[k][::-1]
                    ring += s[:-1]
                if len(ring) >= 3:
                    new_rings.append(ring)
            if new_rings and len(new_rings[0]) >= 3:
                new_polys.append(new_rings)
        out[name] = new_polys
    return out, [(arc, users[k], k in outline) for k, arc in done.items()]


def chain(arcs: list) -> list:
    """Joins arcs that meet end to end into longer lines (fewer map overlays, same points)."""
    key = lambda p: (round(p[0], 3), round(p[1], 3))
    ends: dict = {}
    for i, a in enumerate(arcs):
        ends.setdefault(key(a[0]), []).append(i)
        ends.setdefault(key(a[-1]), []).append(i)
    used = [False] * len(arcs)
    lines = []
    for i in range(len(arcs)):
        if used[i]:
            continue
        used[i] = True
        line = list(arcs[i])
        for _ in range(2):
            while True:
                nxt = [j for j in ends[key(line[-1])] if not used[j]]
                if not nxt:
                    break
                j = nxt[0]
                used[j] = True
                a = arcs[j] if key(arcs[j][0]) == key(line[-1]) else arcs[j][::-1]
                line += a[1:]
            line.reverse()
        lines.append(line)
    return lines


def darker(hex_colour: str, f: float) -> str:
    v = int(hex_colour.lstrip("#"), 16)
    return hexrgb(tuple(round(((v >> s) & 0xFF) * f) for s in (16, 8, 0)))


def cn_tw() -> dict:
    """Taiwan and the mainland, each in its national colour, by actual administration.

    Shapes: the transit East-Asia map's first-level divisions (OSM boundaries cut to the coast,
    WGS-84; ~/Claude/transit/pipeline/japan/README.md), read back from tiles/ea_units.pmtiles at
    zoom 8, where one tile unit is about 35 m at Taiwan's latitude. There 香港 and 澳門 are
    divisions of the CHN group, so they are filled as mainland and outlined as divisions of their
    own. The mainland is PRC-administered land only: 藏南 (claimed, Indian-administered) is outside
    the 西藏 shape, 阿克赛钦 inside 新疆 / 西藏. Taiwan's divisions include 澎湖, 金門, 馬祖 (連江縣),
    綠島, 蘭嶼, 小琉球, 龜山島, and 東沙 and 太平島 (高雄市).

    Disputed areas where China is a party (the transit map's disp layer) are drawn as dashed
    outlines with who claims and who administers, as the owner's rule wants (IDEAS.md 0.4)."""
    from shapely import make_valid
    from shapely.geometry import Polygon
    from shapely.ops import unary_union

    with open(PALETTE, encoding="utf-8") as f:
        pal = json.load(f)["colors"]
    CHN, TWN = pal["CHN"]["hex"], pal["TWN"]["hex"]
    z = 8
    units, labels, disputes, world = ea_units(z, {"CHN", "TWN"}, (73, 3, 136, 54))
    px = 360 / world  # degrees of longitude per world tile unit

    def lonlat(p):
        lon = p[0] / world * 360 - 180
        lat = math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * p[1] / world))))
        return [round(lon, 5), round(lat, 5)]

    def world_xy(lon, lat):
        x, y = mercator(lon, lat)
        return x * world, y * world

    # Fine where both coasts of the strait are seen up close (Fujian, eastern Guangdong, southern
    # Zhejiang, Taiwan and its islands), medium for the rest of the south-east coast that shares
    # the screen with Taiwan, coarse inland, where whole provinces are only seen zoomed out.
    def inside(w, s, e, n):
        x0, y0 = world_xy(w, n)
        x1, y1 = world_xy(e, s)
        return lambda p: x0 <= p[0] <= x1 and y0 <= p[1] <= y1
    near = inside(116.5, 21.5, 122.5, 27.2)
    coast = inside(108.0, 17.0, 126.0, 33.0)
    FINE, MEDIUM, COARSE = 2.0, 6.0, 30.0  # world tile units: about 70 m, 200 m, 1 km

    def tolerance(arc, who):
        if any(units[n][0] == "TWN" for n in who) or any(near(p) for p in arc):
            return FINE
        if len(who) == 1 and any(coast(p) for p in arc):  # a shore, compared against Apple's
            return MEDIUM
        return COARSE

    shapes = {name: [rings_of(poly) for poly in polygons_of(geom)] for name, (grp, geom) in units.items()}
    simple, arcs = simplify_shared(shapes, tolerance)

    # Drop specks: mainland islets under 2 km2 away from the strait (0.1 km2 near it); keep
    # every island of Taiwan.
    km2 = (px * 111.32 * math.cos(math.radians(25))) ** 2  # km2 per square world unit near 25 N
    kept: dict = {}
    for name, polys in simple.items():
        grp = units[name][0]
        keep = []
        for rings in polys:
            a = Polygon(rings[0]).area * km2
            if grp == "TWN" or a >= (0.1 if near(rings[0][0]) else 2.0):
                keep.append(rings)
        kept[name] = keep

    def solid(geom):
        """The union's holes are lakes the transit pipeline cut out (cut_water_admin.py) and specks
        where two divisions' borders do not quite meet; keeps the lakes (1 km2 or more)."""
        return unary_union([Polygon(p.exterior, [i for i in p.interiors if Polygon(i).area * km2 >= 1.0])
                            for p in polygons_of(geom)])

    union = {grp: solid(unary_union([make_valid(Polygon(r[0], r[1:])) for n, polys in kept.items()
                                     if units[n][0] == grp for r in polys])) for grp in ("CHN", "TWN")}

    def country(grp):
        return [rings_of(poly, lonlat) for poly in polygons_of(union[grp])]

    def divisions(grp):
        """Borders between divisions of the country; shores belong to the country outline. Where two
        neighbours' borders do not share points (about 700 km of China's, e.g. 内蒙古 / 甘肃), each
        side's own stretch inside the country is drawn, so the line has no gaps."""
        from shapely.geometry import LineString
        edge = union[grp].boundary
        def inside(a):
            mid = LineString(a).interpolate(0.5, normalized=True)
            return mid.within(union[grp]) and mid.distance(edge) > 3

        inner = [a for a, who, out in arcs if {units[n][0] for n in who} == {grp} and len(a) >= 2 and
                 (len(who) >= 2 or (out and inside(a)))]
        return [[lonlat(p) for p in line] for line in chain(inner)]

    disputed = []
    claim_points = []
    for dn, (p, geom) in sorted(disputes.items()):
        if "CHN" not in p.get("de_facto", "") and "中国" not in p.get("note", ""):
            continue
        for poly in polygons_of(geom.simplify(COARSE)):
            disputed.append(rings_of(poly, lonlat)[:1])
        c = geom.representative_point()
        claim_points.append({"name": f"{dn}（{p['note']}）", "lat": lonlat((c.x, c.y))[1],
                             "lon": lonlat((c.x, c.y))[0], "color": "#5A5A5A", "kind": "area"})

    # Over the muted base map (see "base"): 0.6 reads as red and blue at once; at 0.75 Apple's own
    # place names on the mainland (Fuqing) fade into the red, at 0.55 Taiwan turns grey (app
    # screenshots, 10-18). Outlines 1 pt: thicker ones merge the islets off Fujian into one dark band.
    fill = 0.6
    parts = [
        part("大陆", country("CHN"), CHN, fill, darker(CHN, 0.62), 1.0),
        part("台湾", country("TWN"), TWN, fill, darker(TWN, 0.62), 1.0),
        dict(part("大陆一级行政区界", [], CHN, 0, darker(CHN, 0.72), 0.8, 0.9), lines=divisions("CHN")),
        dict(part("台湾县市界", [], TWN, 0, darker(TWN, 0.72), 0.8, 0.9), lines=divisions("TWN")),
        dict(part("争议区（官方主张）", disputed, "#5A5A5A", 0, "#5A5A5A", 1.2), dash=[5, 4]),
    ]

    with open(TW_SEATS, encoding="utf-8") as f:
        seats = json.load(f)
    points = [{"name": s["unit"], "lat": s["lat"], "lon": s["lon"], "color": darker(TWN, 0.62), "kind": "seat"}
              for s in seats["seats"]]
    missing = {n for n, (g, _) in units.items() if g == "TWN"} - {s["unit"] for s in seats["seats"]}
    if missing:
        raise SystemExit(f"Data/cn-tw/tw-seats.json has no seat for {sorted(missing)}")
    for n in sorted(n for n, (g, _) in units.items() if g == "CHN"):
        if n in labels:
            lon, lat = lonlat(labels[n])
            points.append({"name": n, "lat": lat, "lon": lon, "color": darker(CHN, 0.62), "kind": "seat"})
    points += claim_points

    # Frame Taiwan's main island and the strait, not 東沙 / 太平島 far to the south-west.
    tw = [q for poly in parts[1]["polygons"] for q in poly[0] if q[0] > 118 and q[1] > 21]
    xs, ys = [q[0] for q in tw], [q[1] for q in tw]
    src = f"{EA_UNITS.replace(os.path.expanduser('~'), '~')}（transit 东亚地图）"
    return {
        "id": "cn-tw", "group": "台湾", "title": "台湾与大陆", "datum": "wgs84",
        "updated": mtime(EA_UNITS),
        "source": f"边界：OpenStreetMap 一级行政区（ODbL），取自 {src}；县治：OSM admin_centre（{seats['osm_base'][:10]}）"
                  f"；颜色：Data/palette/east-asia-colors.json（= ~/Claude/transit/japan/index.html const EAC）· 导出于 {datetime.now().strftime('%Y-%m-%d')}",
        "legend": [{"color": TWN, "text": "台湾（按实际管理，含澎湖、金门、马祖）"},
                   {"color": CHN, "text": "大陆"},
                   {"color": darker(CHN, 0.72), "text": "一级行政区界"},
                   {"color": "#5A5A5A", "text": "争议区（虚线，标注谁主张、谁管理）"}],
        "notes": ["颜色 = 国家代表色（维基 National colours），取值同 transit 东亚地图",
                  "按实际管理填色：香港、澳门同 transit 东亚地图，算大陆一侧、单独画界；藏南不在大陆填色内",
                  "名字标在省会、县治（县市政府所在地）上"],
        "parts": parts,
        "points": points,
        "region": {"lat": round((min(ys) + max(ys)) / 2, 6), "lon": round((min(xs) + max(xs)) / 2, 6),
                   "latDelta": round((max(ys) - min(ys)) * 1.15, 6), "lonDelta": round((max(xs) - min(xs)) * 1.15, 6)},
        # Apple's standard map tints land green and shades the relief; over that Taiwan's blue
        # turns grey-green (tried 0.30-0.75 in the app, 10-18). Muted emphasis lets both read.
        "base": "muted",
    }


# ---------------------------------------------------------------- rail around 大経大

TRANSIT_TILES = os.path.expanduser("~/Claude/transit/tiles/transit.pmtiles")  # MLIT N02-24 lines / stations, S12 pax
GSI_RAIL = "https://cyberjapandata.gsi.go.jp/xyz/optimal_bvmap-v1/{z}/{x}/{y}.pbf"  # 国土地理院 電子国土基本図 RailCL
RAIL_LINES = os.path.join(REPO, "Data", "rail-lines.json")
RAIL_Z = 14             # both archives' deepest zoom; one world unit is ~0.5 m here
OUE_RAIL_KM = 6.0       # half the side of the square drawn around the gate
OTHER_TRACK_M = 30      # GSI track farther than this from every N02 line is not a passenger line
STATION = "#1B2433"     # the transit web map's station colour (tr-stationseg)
OTHER_TRACK = "#6B6B6B"


def clip(line: list, x0: float, y0: float, x1: float, y1: float) -> list:
    """The pieces of a polyline inside a rectangle (Liang-Barsky, segment by segment)."""
    out, cur = [], []
    for (ax, ay), (bx, by) in zip(line, line[1:]):
        t0, t1, dx, dy = 0.0, 1.0, bx - ax, by - ay
        for p, q in ((-dx, ax - x0), (dx, x1 - ax), (-dy, ay - y0), (dy, y1 - ay)):
            if p == 0:
                t0, t1 = (t0, t1) if q >= 0 else (1.0, 0.0)
            elif p < 0:
                t0 = max(t0, q / p)
            else:
                t1 = min(t1, q / p)
        if t0 > t1:
            continue
        if cur and t0 > 0:
            out.append(cur)
            cur = []
        cur = cur or [(ax + t0 * dx, ay + t0 * dy)]
        cur.append((ax + t1 * dx, ay + t1 * dy))
        if t1 < 1:
            out.append(cur)
            cur = []
    return [c for c in out + [cur] if len(c) >= 2]


def tile_lines(fetch, layer: str, z: int, box: tuple) -> list:
    """(properties, line) for every line of `layer` in the tiles over `box` (world units x0, y0, x1, y1 at
    zoom z, y down), each tile's piece cut to that tile first (tile buffers overlap) and then to the box.
    `fetch(z, x, y)` returns the tile's bytes or None."""
    out = []
    for x in range(int(box[0] / 4096), int(box[2] / 4096) + 1):
        for y in range(int(box[1] / 4096), int(box[3] / 4096) + 1):
            raw = fetch(z, x, y)
            for _, ext, p, typ, rings in vectortiles.features(raw, {layer}) if raw else []:
                if typ != 2:
                    continue
                k = 4096 / ext
                cut = (max(box[0], x * 4096), max(box[1], y * 4096), min(box[2], (x + 1) * 4096), min(box[3], (y + 1) * 4096))
                for r in rings:
                    out += [(p, piece) for piece in clip([(x * 4096 + q[0] * k, y * 4096 + q[1] * k) for q in r], *cut)]
    return out


def gsi_tile(z: int, x: int, y: int) -> bytes | None:
    import gzip
    import time
    import urllib.error
    import urllib.request
    url = GSI_RAIL.format(z=z, x=x, y=y)
    last_err: Exception | None = None
    for attempt in range(3):
        req = urllib.request.Request(url, headers={"User-Agent": "chizu-export-layers"})
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read()
            return gzip.decompress(raw) if raw[:2] == b"\x1f\x8b" else raw
        except urllib.error.HTTPError as e:
            if e.code == 404:  # no map data there (sea)
                return None
            last_err = e
            if e.code < 500 or attempt == 2:
                raise
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            last_err = e
            if attempt == 2:
                raise
        time.sleep(0.5 * (2 ** attempt))
    raise last_err  # unreachable


def away_from(lines: list, others: list, dist: float, min_len: float) -> list:
    """The parts of `lines` (densified to dist / 3) farther than `dist` from every segment of `others`,
    kept when at least `min_len` long. All in the same planar units."""
    cell, grid = dist, {}
    for o in others:
        for a, b in zip(o, o[1:]):
            for gx in range(int(min(a[0], b[0]) // cell) - 1, int(max(a[0], b[0]) // cell) + 2):
                for gy in range(int(min(a[1], b[1]) // cell) - 1, int(max(a[1], b[1]) // cell) + 2):
                    grid.setdefault((gx, gy), []).append((a, b))

    def near(p):
        for (ax, ay), (bx, by) in grid.get((int(p[0] // cell), int(p[1] // cell)), ()):
            dx, dy = bx - ax, by - ay
            t = max(0.0, min(1.0, ((p[0] - ax) * dx + (p[1] - ay) * dy) / (dx * dx + dy * dy or 1)))
            if math.hypot(p[0] - ax - t * dx, p[1] - ay - t * dy) <= dist:
                return True
        return False

    out = []
    for line in lines:
        pts = [line[0]]
        for a, b in zip(line, line[1:]):
            n = max(1, math.ceil(math.dist(a, b) / (dist / 3)))
            pts += [(a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(1, n + 1)]
        run = []
        for p in pts + [None]:
            if p is not None and not near(p):
                run.append(p)
                continue
            if len(run) >= 2 and sum(math.dist(a, b) for a, b in zip(run, run[1:])) >= min_len:
                out.append(run)
            run = []
    return out


def oue_rail() -> dict:
    """Every railway around 大経大, stations or not (the owner, 12-07: 「只要是那个线路都标出来，不管有没有车站」).

    Passenger lines and stations: MLIT 国土数値情報 N02-24 as the transit web map tiled it (transit.pmtiles,
    zoom 14), every line inside the square whether or not a station is near, e.g. the Tokaido Shinkansen
    passing between 上新庄 and 瑞光四丁目. Stations: one point per station group (lab >= 1, the N02 駅グループ
    representative plus platforms the web map labels apart). Freight lines, depots and sidings, which N02
    does not have: 国土地理院 電子国土基本図 RailCL track farther than OTHER_TRACK_M from every N02 line.
    Colours: Data/rail-lines.json (each line's official colour, else its class colour)."""
    with open(RAIL_LINES, encoding="utf-8") as f:
        meta = json.load(f)
    dlat, dlon = OUE_RAIL_KM / 111.32, OUE_RAIL_KM / (111.32 * math.cos(math.radians(OUE_GATE[0])))
    w, s, e, n = OUE_GATE[1] - dlon, OUE_GATE[0] - dlat, OUE_GATE[1] + dlon, OUE_GATE[0] + dlat
    world = 4096 * 2 ** RAIL_Z
    (x0, y0), (x1, y1) = mercator(w, n), mercator(e, s)
    box = (x0 * world, y0 * world, x1 * world, y1 * world)
    unit_m = 40075016.7 * math.cos(math.radians(OUE_GATE[0])) / world
    gate = tuple(v * world for v in mercator(OUE_GATE[1], OUE_GATE[0]))

    def lonlat(p):
        return [round(p[0] / world * 360 - 180, 6),
                round(math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * p[1] / world)))), 6)]

    by_line: dict = {}
    parts, legend, points = [], [], []
    stations = 0
    with vectortiles.PMTiles(TRANSIT_TILES) as tiles:
        for p, piece in tile_lines(tiles.tile, "rail", RAIL_Z, box):
            by_line.setdefault((p.get("op", ""), p.get("n", ""), p.get("cls", "other")), []).append(piece)
        passenger = [piece for pieces in by_line.values() for piece in pieces]
        other = away_from([piece for _, piece in tile_lines(gsi_tile, "RailCL", RAIL_Z, box)],
                          passenger, OTHER_TRACK_M / unit_m, 100 / unit_m)

        for (op, name, cls), pieces in sorted(by_line.items(), key=lambda kv: (kv[0][2] != "shinkansen", kv[0][2], kv[0][0], kv[0][1])):
            info = meta["lines"].get(f"{op}/{name}", {})
            colour, label = info.get("color", meta["class"].get(cls, meta["class"]["other"])), info.get("label", f"{op} {name}")
            lines = [[lonlat(q) for q in douglas_peucker(piece, 2 / unit_m)] for piece in pieces]
            parts.append(dict(part(label, [], colour, 0, colour, 4.5 if cls == "shinkansen" else 3.5), lines=lines))
            legend.append({"color": colour, "text": f"{label}：{info['note']}" if "note" in info else label})
            # The line's name once, about 800 m from the gate: near where the map is looked at, off the gate marker.
            mid = min((q[len(q) // 2] for q in pieces), key=lambda m: abs(math.dist(m, gate) * unit_m - 800))
            points.append({"name": label, **dict(zip(("lon", "lat"), lonlat(mid))), "color": colour, "kind": "area"})
        if other:
            lines = [[lonlat(q) for q in douglas_peucker(piece, 2 / unit_m)] for piece in other]
            parts.insert(0, dict(part("其他轨道（货运线、车库、车站股道，不载客）", [], OTHER_TRACK, 0, OTHER_TRACK, 1.5), lines=lines, dash=[4, 3]))
            legend.append({"color": OTHER_TRACK, "text": "虚线：货运线、车库、车站里的股道（不载客，国土地理院地图有、国土数値情報没有）"})
        for x in range(int(box[0] / 4096), int(box[2] / 4096) + 1):
            for y in range(int(box[1] / 4096), int(box[3] / 4096) + 1):
                for _, ext, p, typ, rings in vectortiles.features(tiles.tile(RAIL_Z, x, y) or b"", {"station"}):
                    q = (x * 4096 + rings[0][0][0] * 4096 / ext, y * 4096 + rings[0][0][1] * 4096 / ext)
                    inside_tile = x * 4096 <= q[0] < (x + 1) * 4096 and y * 4096 <= q[1] < (y + 1) * 4096
                    if int(p.get("lab", 0)) >= 1 and inside_tile and box[0] <= q[0] <= box[2] and box[1] <= q[1] <= box[3]:
                        lon, lat = lonlat(q)
                        points.append({"name": p["n"], "lat": lat, "lon": lon, "color": STATION, "kind": "seat"})
                        stations += 1
    legend.append({"color": STATION, "text": f"车站（{stations} 个，点开地图放大看站名）"})
    points.append(place("大経大正门", OUE_GATE))
    return {
        "id": "oue-rail", "group": "大阪", "title": "大経大周边：所有铁路线和车站", "datum": "wgs84",
        "updated": mtime(TRANSIT_TILES),
        "source": "载客线、车站：国土数値情報 鉄道（N02-24），取自 ~/Claude/transit/tiles/transit.pmtiles；"
                  "货运线、车库：国土地理院 電子国土基本図；线路色：各线官方线路色（Data/rail-lines.json）"
                  f" · 导出于 {datetime.now().strftime('%Y-%m-%d')}",
        "legend": legend,
        "notes": [f"大経大正门四周 {OUE_RAIL_KM:g} 公里见方内的铁路全画，不管附近有没有车站（新干线就是附近没站的）",
                  "新干线、单轨、京阪、阪神没有官方线路色，按类别色画"],
        "parts": parts,
        "points": points,
        "region": {"lat": OUE_GATE[0], "lon": OUE_GATE[1], "latDelta": round(2 * dlat, 6), "lonDelta": round(2 * dlon, 6)},
    }


BUILDERS = {
    "osaka-reach": reach_osaka,
    "oue-reach-classes": reach_oue_classes,
    "oue-reach": reach_oue_allday,
    "oue-reach-0845": reach_oue,
    "oue-rail": oue_rail,
    "osaka-zones-place": lambda: zones("osaka", "place"),
    "osaka-zones-home": lambda: zones("osaka", "home"),
    "urumqi-reach": reach_urumqi,
    "urumqi-zones-place": lambda: zones("urumqi", "place"),
    "urumqi-zones-home": lambda: zones("urumqi", "home"),
    "cn-tw": cn_tw,
}


_HEX_COLOR_RE = re.compile(r"^#[0-9A-Fa-f]{6}$")


def _ring_area(ring: list) -> float:
    n = len(ring)
    if n < 3:
        return 0.0
    s = 0.0
    for i in range(n):
        x1, y1 = ring[i]
        x2, y2 = ring[(i + 1) % n]
        s += x1 * y2 - x2 * y1
    return abs(s) / 2.0


def _ring_bbox(ring: list) -> tuple[float, float, float, float]:
    xs = [p[0] for p in ring]
    ys = [p[1] for p in ring]
    return min(xs), min(ys), max(xs), max(ys)


def _point_in_ring(lon: float, lat: float, ring: list) -> bool:
    inside_flag = False
    n = len(ring)
    j = n - 1
    for i in range(n):
        xi, yi = ring[i]
        xj, yj = ring[j]
        if (yi > lat) != (yj > lat) and lon < (xj - xi) * (lat - yi) / (yj - yi) + xi:
            inside_flag = not inside_flag
        j = i
    return inside_flag


def validate_layer_geometry(layer: dict) -> list[str]:
    """5-02 geometry quality gate: catches degenerate polygons/rings, detached/invalid holes,
    non-finite or out-of-range coordinates, invalid style colors, and rogue outlier islands."""
    errors: list[str] = []
    lid = str(layer.get("id") or "<missing-id>")
    parts = layer.get("parts")
    if not isinstance(parts, list) or not parts:
        return [f"{lid}: parts is empty"]

    reg = layer.get("region") or {}
    rlat, rlon = reg.get("lat"), reg.get("lon")
    rld, rlod = reg.get("latDelta"), reg.get("lonDelta")
    if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in (rlat, rlon, rld, rlod)):
        errors.append(f"{lid}: invalid non-finite region {reg!r}")
        rlat = rlon = None
    elif not (-90 <= rlat <= 90 and -180 <= rlon <= 180 and rld > 0 and rlod > 0):
        errors.append(f"{lid}: out-of-range region {reg!r}")

    # Single-city reach/zone/rail layers must stay within sane bounds around their city center (catches teleported islands).
    city_layer = any(lid.startswith(p) for p in ("osaka-", "oue-", "urumqi-"))
    max_lat_span = max(2.5, (rld or 0) * 3.0) if city_layer else 90.0
    max_lon_span = max(2.5, (rlod or 0) * 3.0) if city_layer else 180.0

    def check_coord(lon, lat, ctx: str) -> bool:
        if not (isinstance(lon, (int, float)) and isinstance(lat, (int, float))
                and math.isfinite(lon) and math.isfinite(lat)):
            errors.append(f"{ctx}: non-finite coord ({lon!r}, {lat!r})")
            return False
        if not (-180.0 <= lon <= 180.0 and -90.0 <= lat <= 90.0):
            errors.append(f"{ctx}: out-of-range coord ({lon}, {lat})")
            return False
        if city_layer and rlat is not None and (abs(lat - rlat) > max_lat_span or abs(lon - rlon) > max_lon_span):
            errors.append(f"{ctx}: outlier island/coord ({lon:.4f}, {lat:.4f}) too far from region center ({rlon:.4f}, {rlat:.4f})")
            return False
        return True

    total_geom = 0
    for pi, p in enumerate(parts):
        pname = p.get("name", f"part#{pi}")
        for ck in ("fill", "stroke"):
            if not _HEX_COLOR_RE.fullmatch(str(p.get(ck) or "")):
                errors.append(f"{lid}/{pname}: bad {ck} color {p.get(ck)!r}")
        for ok in ("fillOpacity", "strokeOpacity"):
            v = p.get(ok)
            if not isinstance(v, (int, float)) or not math.isfinite(v) or not (0.0 <= v <= 1.0):
                errors.append(f"{lid}/{pname}: invalid {ok}={v!r}")
        lw = p.get("lineWidth")
        if not isinstance(lw, (int, float)) or not math.isfinite(lw) or lw < 0:
            errors.append(f"{lid}/{pname}: invalid lineWidth={lw!r}")

        for poly_i, poly in enumerate(p.get("polygons") or []):
            total_geom += 1
            if not isinstance(poly, list) or not poly:
                errors.append(f"{lid}/{pname}[{poly_i}]: empty polygon")
                continue
            ext = poly[0]
            if not isinstance(ext, list) or len(ext) < 3:
                errors.append(f"{lid}/{pname}[{poly_i}]: exterior ring has <3 points")
                continue
            coords_ok = True
            for pt in ext:
                if not isinstance(pt, (list, tuple)) or len(pt) != 2 or not check_coord(pt[0], pt[1], f"{lid}/{pname}[{poly_i}]"):
                    coords_ok = False
                    break
            if not coords_ok:
                continue
            ext_area = _ring_area(ext)
            if ext_area <= 1e-12:
                errors.append(f"{lid}/{pname}[{poly_i}]: degenerate zero-area exterior")
                continue
            ew, es, ee, en = _ring_bbox(ext)
            for hi, hole in enumerate(poly[1:], 1):
                if not isinstance(hole, list) or len(hole) < 3:
                    errors.append(f"{lid}/{pname}[{poly_i}] hole#{hi}: <3 points")
                    continue
                h_ok = True
                for pt in hole:
                    if not isinstance(pt, (list, tuple)) or len(pt) != 2 or not check_coord(pt[0], pt[1], f"{lid}/{pname}[{poly_i}] hole#{hi}"):
                        h_ok = False
                        break
                if not h_ok:
                    continue
                h_area = _ring_area(hole)
                if h_area <= 1e-12:
                    errors.append(f"{lid}/{pname}[{poly_i}] hole#{hi}: degenerate zero-area hole")
                    continue
                if h_area >= ext_area * 1.0001:
                    errors.append(f"{lid}/{pname}[{poly_i}] hole#{hi}: hole area ({h_area:.3g}) >= exterior ({ext_area:.3g})")
                    continue
                hw, hs, he, hn = _ring_bbox(hole)
                eps = 1e-5
                if hw < ew - eps or hs < es - eps or he > ee + eps or hn > en + eps:
                    errors.append(f"{lid}/{pname}[{poly_i}] hole#{hi}: hole bbox outside exterior (detached hole)")
                    continue
                # Sample centroid/vertex inside exterior (tolerate boundary-touching vertex by testing centroid too)
                cx = sum(pt[0] for pt in hole) / len(hole)
                cy = sum(pt[1] for pt in hole) / len(hole)
                if not (_point_in_ring(cx, cy, ext) or any(_point_in_ring(pt[0], pt[1], ext) for pt in hole[:4])):
                    errors.append(f"{lid}/{pname}[{poly_i}] hole#{hi}: hole detached outside exterior ring")

        for li, line in enumerate(p.get("lines") or []):
            total_geom += 1
            if not isinstance(line, list) or len(line) < 2:
                errors.append(f"{lid}/{pname} line#{li}: <2 points")
                continue
            for pt in line:
                if not isinstance(pt, (list, tuple)) or len(pt) != 2 or not check_coord(pt[0], pt[1], f"{lid}/{pname} line#{li}"):
                    break

    if total_geom == 0:
        errors.append(f"{lid}: layer has 0 polygons and 0 lines")

    for pi, pt in enumerate(layer.get("points") or []):
        if not str(pt.get("name") or "").strip():
            errors.append(f"{lid}: point#{pi} has empty name")
        check_coord(pt.get("lon"), pt.get("lat"), f"{lid} point#{pi}")

    return errors


def _atomic_write(path: str, data: bytes) -> None:
    tmp = os.path.join(os.path.dirname(path), f".{os.path.basename(path)}.tmp.{os.getpid()}")
    try:
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    except Exception:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(REPO, "Layers"))
    ap.add_argument("--only", help="comma-separated layer ids to rebuild; every other layer already in "
                                   "OUT/index.json is kept byte for byte (its file must match its SHA-256)")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    if a.only is not None:
        only = {s.strip() for s in a.only.split(",") if s.strip()}
        if not only:
            raise SystemExit("--only requires at least one layer id")
    else:
        only = set(BUILDERS)
    if only - set(BUILDERS):
        raise SystemExit(f"unknown layer ids: {sorted(only - set(BUILDERS))}")
    kept = {}
    if a.only:
        old = os.path.join(a.out, "index.json")
        if not os.path.exists(old):
            # Without it the index would list only these layers, and publishing it would make every
            # app drop the others from its cache.
            raise SystemExit(f"--only keeps the other layers of {old}, which does not exist")
        with open(old, encoding="utf-8") as f:
            old_index = json.load(f)
        for e in old_index["layers"]:
            with open(os.path.join(a.out, e["file"]), "rb") as f:
                data = f.read()
            if hashlib.sha256(data).hexdigest() != e["sha256"]:
                raise SystemExit(f"{e['file']} does not match {old}")
            kept[e["id"]] = e
    index = {"format": 1, "generated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "layers": []}
    staged: list[tuple[str, bytes]] = []
    for lid, build in BUILDERS.items():
        if lid not in only:
            if lid in kept:
                index["layers"].append(kept[lid])
                print(f"{lid:22s} kept as it was ({kept[lid]['bytes'] / 1e3:.1f} kB)")
            continue
        L = build()
        geom_errors = validate_layer_geometry(L)
        if geom_errors:
            raise SystemExit("geometry gate failed:\n  " + "\n  ".join(geom_errors[:20]))
        data = json.dumps(L, ensure_ascii=False, separators=(",", ":")).encode()
        name = f"{L['id']}.json"
        staged.append((os.path.join(a.out, name), data))
        index["layers"].append({"id": L["id"], "group": L["group"], "title": L["title"], "file": name,
                                "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data),
                                "updated": L["updated"]})
        pts = sum(len(r) for p in L["parts"] for poly in p["polygons"] for r in poly) + \
            sum(len(x) for p in L["parts"] for x in p.get("lines", []))
        print(f"{L['id']:22s} {len(data) / 1e3:8.1f} kB  " +
              ", ".join(f"{p['name']} {len(p['polygons'])} 块 {sum(len(x) - 1 for x in p['polygons'])} 洞" +
                        (f" {len(p['lines'])} 条线" if "lines" in p else "") for p in L["parts"]) +
              f"  points {pts}")
    # Commit layer files first, then index.json atomically — only after every requested builder succeeded.
    for path, data in staged:
        _atomic_write(path, data)
    index_bytes = json.dumps(index, ensure_ascii=False, indent=1).encode("utf-8")
    _atomic_write(os.path.join(a.out, "index.json"), index_bytes)
    print("wrote", a.out)


if __name__ == "__main__":
    main()
