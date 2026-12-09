"""Reads features back out of a PMTiles v3 archive of Mapbox Vector Tiles, no dependencies.

Used by export-layers.py to reuse the East-Asia first-level divisions the transit web map
already built (~/Claude/transit/tiles/ea_units.pmtiles; its GeoJSON sources lived on another
machine and are not on disk). Only reads.

PMTiles v3: github.com/protomaps/PMTiles/blob/main/spec/v3/spec.md
MVT 2.1:    github.com/mapbox/vector-tile-spec/tree/master/2.1
  Tile{ repeated Layer layers = 3 }, Layer{ name = 1, repeated Feature features = 2,
  repeated string keys = 3, repeated Value values = 4, extent = 5 },
  Feature{ id = 1, packed uint32 tags = 2, type = 3, packed uint32 geometry = 4 }.
"""
from __future__ import annotations

import gzip
import struct


def _varint(b: bytes, i: int) -> tuple[int, int]:
    r = s = 0
    while True:
        c = b[i]
        i += 1
        r |= (c & 0x7F) << s
        if c < 0x80:
            return r, i
        s += 7


def _fields(b: bytes):
    """(field number, value) over a protobuf message; length-delimited values as bytes."""
    i, n = 0, len(b)
    while i < n:
        tag, i = _varint(b, i)
        f, wt = tag >> 3, tag & 7
        if wt == 0:
            v, i = _varint(b, i)
        elif wt == 2:
            ln, i = _varint(b, i)
            v, i = b[i:i + ln], i + ln
        elif wt == 1:
            v, i = b[i:i + 8], i + 8
        elif wt == 5:
            v, i = b[i:i + 4], i + 4
        else:
            raise ValueError(f"wire type {wt}")
        yield f, v


def _packed(b: bytes) -> list[int]:
    out, i = [], 0
    while i < len(b):
        v, i = _varint(b, i)
        out.append(v)
    return out


def _value(b: bytes):
    for f, v in _fields(b):
        if f == 1:
            return v.decode("utf-8")
        if f == 2:
            return struct.unpack("<f", v)[0]
        if f == 3:
            return struct.unpack("<d", v)[0]
        if f in (4, 5):
            return v
        if f == 6:
            return _zigzag(v)
        if f == 7:
            return bool(v)
    return None


def _zigzag(n: int) -> int:
    return (n >> 1) ^ -(n & 1)


def tile_id(z: int, x: int, y: int) -> int:
    """PMTiles tile id: tiles of all lower zooms first, then the Hilbert index at z."""
    acc = sum(4 ** t for t in range(z))
    d, s = 0, 2 ** z // 2
    while s > 0:
        rx = 1 if x & s else 0
        ry = 1 if y & s else 0
        d += s * s * ((3 * rx) ^ ry)
        if ry == 0:
            if rx == 1:
                x, y = s - 1 - x, s - 1 - y
            x, y = y, x
        s //= 2
    return acc + d


class PMTiles:
    def __init__(self, path: str):
        self.f = open(path, "rb")
        try:
            h = self.f.read(127)
            if h[:7] != b"PMTiles" or h[7] != 3:
                raise ValueError(f"{path}: not a PMTiles v3 archive")
            (self.root_off, self.root_len, _, _, self.leaf_off, _, self.data_off, _) = struct.unpack("<8Q", h[8:72])
            self.internal_gzip, self.tile_gzip = h[97] == 2, h[98] == 2
        except Exception:
            self.f.close()
            raise

    def close(self) -> None:
        if self.f and not self.f.closed:
            self.f.close()

    def __enter__(self) -> "PMTiles":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def _read(self, off: int, ln: int, gz: bool) -> bytes:
        self.f.seek(off)
        b = self.f.read(ln)
        return gzip.decompress(b) if gz else b

    def _directory(self, off: int, ln: int) -> list[tuple[int, int, int, int]]:
        b = self._read(off, ln, self.internal_gzip)
        n, i = _varint(b, 0)
        cols = [[], [], [], []]
        for c in range(4):
            for k in range(n):
                v, i = _varint(b, i)
                cols[c].append(v)
        ids, run, lens, offs = [], cols[1], cols[2], []
        last = 0
        for k in range(n):
            last += cols[0][k]
            ids.append(last)
            offs.append(offs[k - 1] + lens[k - 1] if cols[3][k] == 0 and k > 0 else cols[3][k] - 1)
        return list(zip(ids, run, lens, offs))

    def tile(self, z: int, x: int, y: int) -> bytes | None:
        """The decompressed tile, or None when the archive has none there."""
        tid = tile_id(z, x, y)
        off, ln = self.root_off, self.root_len
        for _ in range(4):
            ents = self._directory(off, ln)
            lo, hi, best = 0, len(ents) - 1, None
            while lo <= hi:
                m = (lo + hi) // 2
                if ents[m][0] <= tid:
                    best, lo = m, m + 1
                else:
                    hi = m - 1
            if best is None:
                return None
            eid, run, l, o = ents[best]
            if run == 0:  # leaf directory
                off, ln = self.leaf_off + o, l
                continue
            return self._read(self.data_off + o, l, self.tile_gzip) if tid < eid + run else None
        return None


def features(tile: bytes, layers: set[str]):
    """(layer name, extent, properties, geometry type, rings) for each feature of the named layers.

    Rings are lists of (x, y) in tile units (y down); for polygons the caller groups them
    by winding (positive shoelace area in y-down = outline, negative = hole of the last
    outline). Points come back as one ring of points."""
    for f, raw in _fields(tile):
        if f != 3:
            continue
        name, extent, keys, values, feats = None, 4096, [], [], []
        for lf, v in _fields(raw):
            if lf == 1:
                name = v.decode("utf-8")
            elif lf == 2:
                feats.append(v)
            elif lf == 3:
                keys.append(v.decode("utf-8"))
            elif lf == 4:
                values.append(_value(v))
            elif lf == 5:
                extent = v
        if name not in layers:
            continue
        for ft in feats:
            props, typ, geom = {}, 0, []
            for ff, v in _fields(ft):
                if ff == 2:
                    t = _packed(v)
                    props = {keys[t[i]]: values[t[i + 1]] for i in range(0, len(t), 2)}
                elif ff == 3:
                    typ = v
                elif ff == 4:
                    geom = _packed(v)
            rings, cur, i, cx, cy = [], [], 0, 0, 0
            while i < len(geom):
                cmd, cnt = geom[i] & 7, geom[i] >> 3
                i += 1
                if cmd == 7:  # ClosePath
                    if cur:
                        rings.append(cur)
                        cur = []
                    continue
                for _ in range(cnt):
                    cx += _zigzag(geom[i])
                    cy += _zigzag(geom[i + 1])
                    i += 2
                    if cmd == 1 and cur and typ != 1:
                        rings.append(cur)
                        cur = []
                    cur.append((cx, cy))
            if cur:
                rings.append(cur)
            yield name, extent, props, typ, rings
