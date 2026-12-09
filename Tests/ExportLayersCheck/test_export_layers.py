#!/opt/homebrew/bin/python3
"""Offline verification for Scripts/export-layers.py (reach_oue* / reach_* + index integrity + Swift LayersCheck).

Never invokes publish-layers.py or touches remote COS. Exports into an isolated temporary directory
and verifies:
  1. Shebang uses /opt/homebrew/bin/python3 (no stale python3.14) and syntax compiles cleanly.
  2. --only refuses missing index.json (c5003b0 regression) and refuses unknown layer IDs.
  3. Exporting all 5 reach layers (osaka-reach, oue-reach-classes, oue-reach, oue-reach-0845,
     urumqi-reach) succeeds on stdlib Python 3.15, preserves all untouched layers byte-for-byte,
     produces valid index.json SHA-256 checksums, and matches source shapes*.json point-for-point
     plus existing Layers/*.json SHA-256 parity.
  4. OUE layers (oue-reach-0845, oue-reach, oue-reach-classes) satisfy coordinate/datum/region/
     OUE_GATE (34.7498, 135.5441) invariants.
  5. Swift Tests/LayersCheck/run.sh decodes every polygon, hole, point, and line of the freshly
     exported directory with RC=0.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import pathlib
import py_compile
import shutil
import subprocess
import sys
import tempfile

PY = "/opt/homebrew/bin/python3"
REPO = pathlib.Path(__file__).resolve().parents[2]
EXPORT_SCRIPT = REPO / "Scripts" / "export-layers.py"
PUBLISH_SCRIPT = REPO / "Scripts" / "publish-layers.py"
LAYERS_DIR = REPO / "Layers"
LAYERS_CHECK = REPO / "Tests" / "LayersCheck" / "run.sh"
REACH_OUE_DIR = pathlib.Path.home() / "Money/styl-work/remote-ref/tools/travel-time/reach-oue"

REACH_IDS = [
    "osaka-reach",
    "oue-reach-classes",
    "oue-reach",
    "oue-reach-0845",
    "urumqi-reach",
]
OUE_SPECS = {
    "oue-reach-0845": ("shapes.json", "到大経大（工作日 8:45 前到校）"),
    "oue-reach": ("shapes_allday.json", "到大経大（正式版·全天一般用时）"),
    "oue-reach-classes": ("shapes_classes.json", "到大経大（上课时间版·选房用）"),
}
OUE_GATE = (34.7498, 135.5441)
REQUIRED_PARTS = ("坐车≤40分", "骑车路上≤20分", "步行≤15分")


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def run(cmd: list[str], expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if expect_ok and proc.returncode != 0:
        raise AssertionError(
            f"command failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def main() -> int:
    # 1. Shebang & syntax check
    first_line = EXPORT_SCRIPT.read_text(encoding="utf-8").splitlines()[0]
    check(first_line == f"#!{PY}", f"unexpected shebang: {first_line!r}")
    py_compile.compile(str(EXPORT_SCRIPT), doraise=True)
    # 11-26 硬锁（HARDLOCK-1126）是中继那次全停的标记，scripts/mac 已撤掉，publish-layers.py 从没挂过；改核它的 shebang 与语法
    pub_first = PUBLISH_SCRIPT.read_text(encoding="utf-8").splitlines()[0]
    check(pub_first == f"#!{PY}", f"unexpected publish-layers.py shebang: {pub_first!r}")
    py_compile.compile(str(PUBLISH_SCRIPT), doraise=True)
    print("[1/6] shebang and syntax OK (export-layers.py, publish-layers.py)")

    with tempfile.TemporaryDirectory(prefix="chizu-export-verify-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        empty_dir = tmp / "empty"
        empty_dir.mkdir()

        # 2. --only error guards (missing index.json & unknown layer id)
        r_missing = run([PY, str(EXPORT_SCRIPT), "--out", str(empty_dir), "--only", "oue-reach"], expect_ok=False)
        check(r_missing.returncode != 0, "--only without index.json must fail")
        r_unknown = run([PY, str(EXPORT_SCRIPT), "--out", str(empty_dir), "--only", "no-such-layer"], expect_ok=False)
        check(r_unknown.returncode != 0, "unknown layer id must fail")
        print("[2/6] --only missing-index and unknown-id guards OK")

        # 3. Export all 5 reach layers against a copy of Layers/
        out_dir = tmp / "Layers"
        shutil.copytree(LAYERS_DIR, out_dir)
        old_index = json.loads((LAYERS_DIR / "index.json").read_text(encoding="utf-8"))
        old_by_id = {e["id"]: e for e in old_index["layers"]}

        run([PY, str(EXPORT_SCRIPT), "--out", str(out_dir), "--only", ",".join(REACH_IDS)])
        new_index = json.loads((out_dir / "index.json").read_text(encoding="utf-8"))
        check(new_index.get("format") == 1, "index format must be 1")
        new_by_id = {e["id"]: e for e in new_index["layers"]}
        check(list(new_by_id.keys()) == list(old_by_id.keys()), "layer list / order drifted")

        for lid, entry in new_by_id.items():
            fpath = out_dir / entry["file"]
            raw = fpath.read_bytes()
            sha = hashlib.sha256(raw).hexdigest()
            check(sha == entry["sha256"], f"{lid}: sha256 mismatch vs index.json")
            check(len(raw) == entry["bytes"], f"{lid}: byte count mismatch vs index.json")
            check(sha == old_by_id[lid]["sha256"], f"{lid}: exported bytes differ from baseline Layers/{entry['file']}")
        print(f"[3/6] exported {len(REACH_IDS)} reach layers + preserved {len(new_by_id) - len(REACH_IDS)} others; {len(new_by_id)}/{len(new_by_id)} SHA-256 verified")

        # 4. Deep geometry & metadata verification for all 3 OUE layers
        for lid, (src_name, expected_title) in OUE_SPECS.items():
            layer = json.loads((out_dir / f"{lid}.json").read_text(encoding="utf-8"))
            src = json.loads((REACH_OUE_DIR / src_name).read_text(encoding="utf-8"))
            check(layer["id"] == lid, f"{lid}: id mismatch")
            check(layer["group"] == "大阪", f"{lid}: group mismatch")
            check(layer["title"] == expected_title, f"{lid}: title mismatch")
            check(layer["datum"] == "wgs84", f"{lid}: datum must be wgs84")
            check(len(layer["legend"]) == 3, f"{lid}: legend count != 3")
            check(len(layer["points"]) == 1, f"{lid}: expected 1 gate point")
            pt = layer["points"][0]
            check(pt["name"] == "大経大正门", f"{lid}: gate name mismatch")
            check((pt["lat"], pt["lon"]) == OUE_GATE, f"{lid}: gate coords mismatch")
            reg = layer["region"]
            check(abs(pt["lat"] - reg["lat"]) <= reg["latDelta"] / 2, f"{lid}: gate lat outside region")
            check(abs(pt["lon"] - reg["lon"]) <= reg["lonDelta"] / 2, f"{lid}: gate lon outside region")

            parts_by_name = {p["name"]: p for p in layer["parts"]}
            check(tuple(parts_by_name.keys()) == REQUIRED_PARTS, f"{lid}: parts order/names mismatch")
            for pname in REQUIRED_PARTS:
                polys = parts_by_name[pname]["polygons"]
                src_polys = src[pname]
                check(polys == src_polys, f"{lid}/{pname}: polygons differ from source {src_name}")
                check(len(polys) > 0, f"{lid}/{pname}: empty polygons")
                for poly in polys:
                    check(len(poly) >= 1, f"{lid}/{pname}: polygon missing outer ring")
                    for ring in poly:
                        check(len(ring) >= 3, f"{lid}/{pname}: degenerate ring (<3 pts)")
                        for lon, lat in ring:
                            check(134.5 <= lon <= 136.5 and 34.0 <= lat <= 35.5,
                                  f"{lid}/{pname}: coord out of Osaka bounds ({lon}, {lat})")
        print("[4/6] OUE layers (oue-reach-0845, oue-reach, oue-reach-classes) geometry & metadata verified")

        # 5. Swift LayersCheck against freshly exported directory
        lc = run([str(LAYERS_CHECK), str(out_dir)])
        check("all layer checks passed" in lc.stdout, "LayersCheck did not report pass")
        print("[5/6] Swift LayersCheck passed on freshly exported Layers dir")

    # 6. Rail around 大経大 (oue_rail): the line cutting and the GSI-minus-N02 split, offline; then the exported
    #    layer keeps lines that have no station nearby (the owner, 12-07: 「只要是那个线路都标出来，不管有没有车站」).
    spec = importlib.util.spec_from_file_location("export_layers", EXPORT_SCRIPT)
    el = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(el)
    check(el.clip([(-5, 5), (5, 5), (15, 5)], 0, 0, 10, 10) == [[(0.0, 5.0), (5.0, 5.0), (10.0, 5.0)]], "clip keeps the inside run")
    check(el.clip([(-5, 5), (15, 5), (15, -5), (-5, -5), (-5, 8), (15, 8)], 0, 0, 10, 10) == [[(0.0, 5.0), (10.0, 5.0)], [(0.0, 8.0), (10.0, 8.0)]],
          "clip splits a line that leaves and comes back")
    passenger = [[(0, 0), (1000, 0)]]
    spur = el.away_from([[(0, 5), (500, 5), (500, 400)]], passenger, 30, 100)
    check(len(spur) == 1 and spur[0][0][1] > 30 and spur[0][-1] == (500, 400), "away_from keeps only the track off the passenger line")
    rail = LAYERS_DIR / "oue-rail.json"
    if rail.exists():
        layer = json.loads(rail.read_text(encoding="utf-8"))
        parts = {p["name"]: p for p in layer["parts"]}
        names = {p["name"] for p in layer["points"] if p.get("kind") == "seat"}
        check(len(parts["東海道新幹線"]["lines"]) > 0, "oue-rail lacks the Tokaido Shinkansen (no station near 大経大)")
        check({"瑞光四丁目", "上新庄", "井高野", "だいどう豊里", "相川", "淡路", "JR淡路", "崇禅寺", "南方", "西中島南方", "新大阪"} <= names,
              f"oue-rail lacks stations: {sorted({'瑞光四丁目', '上新庄', '井高野'} - names)}")
        check(any(p.get("dash") for p in layer["parts"]), "oue-rail lacks the freight / depot tracks")
    print("[6/6] oue_rail cutting checked" + (f"; {rail.name}: no-station lines, stations and freight tracks present" if rail.exists() else ""))

    # 7. Incremental publish-layers diff_plan (only changed layers + index.json; 0 PUTs when identical)
    pub_spec = importlib.util.spec_from_file_location("publish_layers", PUBLISH_SCRIPT)
    pub = importlib.util.module_from_spec(pub_spec)
    pub_spec.loader.exec_module(pub)
    local_idx = {
        "format": 1,
        "generated": "2026-12-09T00:00:00Z",
        "layers": [
            {"id": "a", "file": "a.json", "sha256": "111"},
            {"id": "b", "file": "b.json", "sha256": "222"},
        ],
    }
    p_same, s_same = pub.diff_plan("relay/chizu-layers/tok", LAYERS_DIR, local_idx, local_idx, force=False)
    check(p_same == [] and s_same == ["a.json", "b.json"], f"identical remote must skip all uploads: {p_same}, {s_same}")
    remote_old = {
        "format": 1,
        "generated": "2026-12-08T00:00:00Z",
        "layers": [
            {"id": "a", "file": "a.json", "sha256": "111"},
            {"id": "b", "file": "b.json", "sha256": "old"},
        ],
    }
    p_inc, s_inc = pub.diff_plan("relay/chizu-layers/tok", LAYERS_DIR, local_idx, remote_old, force=False)
    check([k.rsplit("/", 1)[-1] for k, _ in p_inc] == ["b.json", "index.json"] and s_inc == ["a.json"],
          f"incremental diff must upload only changed layer + index: {p_inc}, {s_inc}")
    p_force, s_force = pub.diff_plan("relay/chizu-layers/tok", LAYERS_DIR, local_idx, local_idx, force=True)
    check([k.rsplit("/", 1)[-1] for k, _ in p_force] == ["a.json", "b.json", "index.json"] and s_force == [],
          f"--force must upload every file: {p_force}, {s_force}")
    print("[7/7] publish-layers incremental SHA-256 diff_plan checked")

    # 8. 5-02 geometry quality gate: every real exported layer passes, and bad geometry is rejected
    real_idx = json.loads((LAYERS_DIR / "index.json").read_text(encoding="utf-8"))
    for entry in real_idx["layers"]:
        layer_obj = json.loads((LAYERS_DIR / entry["file"]).read_text(encoding="utf-8"))
        errs = el.validate_layer_geometry(layer_obj)
        check(not errs, f"real layer {entry['id']} failed geometry gate: {errs[:5]}")
    base_good = {
        "id": "osaka-test",
        "region": {"lat": 34.7, "lon": 135.5, "latDelta": 0.2, "lonDelta": 0.2},
        "points": [{"name": "家", "lat": 34.7, "lon": 135.5, "color": "#FFD60A"}],
        "parts": [{
            "name": "a", "fill": "#1E9E4A", "fillOpacity": 0.2, "stroke": "#1E9E4A", "strokeOpacity": 1.0, "lineWidth": 2,
            "polygons": [[[[135.4, 34.6], [135.6, 34.6], [135.6, 34.8], [135.4, 34.8]],
                          [[135.45, 34.65], [135.55, 34.65], [135.55, 34.75], [135.45, 34.75]]]],
        }],
    }
    check(not el.validate_layer_geometry(base_good), f"valid synthetic layer failed gate: {el.validate_layer_geometry(base_good)}")
    bad_degen = json.loads(json.dumps(base_good))
    bad_degen["parts"][0]["polygons"] = [[[[135.5, 34.7], [135.5, 34.7], [135.5, 34.7]]]]
    check(el.validate_layer_geometry(bad_degen), "zero-area degenerate polygon must fail gate")
    bad_hole = json.loads(json.dumps(base_good))
    bad_hole["parts"][0]["polygons"][0][1] = [[135.7, 34.9], [135.8, 34.9], [135.8, 35.0], [135.7, 35.0]]
    check(el.validate_layer_geometry(bad_hole), "detached hole outside exterior must fail gate")
    bad_island = json.loads(json.dumps(base_good))
    bad_island["parts"][0]["polygons"].append([[[120.0, 20.0], [120.1, 20.0], [120.1, 20.1]]])
    check(el.validate_layer_geometry(bad_island), "rogue outlier island far from city must fail gate")
    print(f"[8/8] 5-02 geometry quality gate passed ({len(real_idx['layers'])} real layers + 3 negative traps)")

    print("ALL EXPORT-LAYERS CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
