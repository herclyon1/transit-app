#!/opt/homebrew/bin/python3
"""Upload the exported map layers to the relay's COS bucket, where Chizu reads them.

    Scripts/export-layers.py                 # writes Layers/
    Scripts/publish-layers.py --dry-run      # says what it would upload where; no network, no keys
    Scripts/publish-layers.py                # uploads, then reads index.json back through the public URL

Where: the same bucket and the same way the phone app's private data already
travels (maa-automation relay/ark_relay/features/phone/cos_store.py): one
public-read object per file at a name nobody can guess, no keys in the app.
Here that is relay/chizu-layers/<32 random hex>/{index.json,<layer>.json}.
Under relay/ because the bucket's lifecycle rule (expire-30d-not-relay,
maa-automation scripts/mac/cos-setup.py) deletes everything else after 30
days; layers change rarely, so they would vanish.

The random part is made once and kept in Config/Local.xcconfig as
CHIZU_LAYER_INDEX_URL (git ignores that file: the layers show where the owner
lives). The build bakes it into Info.plist (ChizuLayerIndexURL), so after the
first run the app needs one rebuild; every later upload reaches installed
apps without one. Layer files go up first and index.json last, so an app that
reads the index mid-upload never sees a file missing (it also checks every
file's SHA-256 against the index and keeps its old copy on a mismatch).

Keys: COS_SECRET_ID / COS_SECRET_KEY / COS_BUCKET / COS_REGION from
~/.config/ark/push.env, read at run time, never printed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import secrets
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOCAL = ROOT / "Config" / "Local.xcconfig"
RELAY = Path.home() / "Claude" / "maa-automation" / "relay"
PREFIX = "relay/chizu-layers"


def env() -> dict:
    out = {}
    for line in (Path.home() / ".config" / "ark" / "push.env").read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip().strip('"')
    return out


def index_url_from_local() -> str | None:
    if not LOCAL.exists():
        return None
    m = re.search(r"^\s*CHIZU_LAYER_INDEX_URL\s*=\s*(\S+)", LOCAL.read_text(encoding="utf-8"), re.M)
    return m.group(1).replace("/$()/", "//") if m else None


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=str(ROOT / "Layers"))
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    src = Path(a.dir)
    index = json.loads((src / "index.json").read_text(encoding="utf-8"))
    files = [e["file"] for e in index["layers"]]
    for e in index["layers"]:
        data = (src / e["file"]).read_bytes()
        if hashlib.sha256(data).hexdigest() != e["sha256"]:
            raise SystemExit(f"{e['file']} does not match index.json - run Scripts/export-layers.py again")

    e = env()
    host = f"{e['COS_BUCKET']}.cos.{e['COS_REGION']}.myqcloud.com"
    url = index_url_from_local()
    new = url is None
    if new:
        url = f"https://{host}/{PREFIX}/{secrets.token_hex(16)}/index.json"
    m = re.fullmatch(rf"https://{re.escape(host)}/({re.escape(PREFIX)}/[0-9a-f]{{32}})/index\.json", url)
    if not m:
        raise SystemExit(f"Config/Local.xcconfig CHIZU_LAYER_INDEX_URL is not a {PREFIX}/<32 hex>/index.json URL on {host}")
    base = m.group(1)
    plan = [(f"{base}/{f}", src / f) for f in files] + [(f"{base}/index.json", src / "index.json")]
    if a.dry_run:
        print("index URL:", "(new, would be written to Config/Local.xcconfig)" if new else "(from Config/Local.xcconfig)")
        for key, path in plan:
            print(f"  PUT public-read {key.replace(base, base.rsplit('/', 1)[0] + '/<token>')}  {path.stat().st_size / 1e3:.1f} kB")
        return

    sys.path.insert(0, str(RELAY))
    from ark_relay.features.evidence.evidence import Cos  # noqa: E402
    from ark_relay.features.phone.cos_store import cos_put  # noqa: E402
    cos = Cos(e["COS_SECRET_ID"], e["COS_SECRET_KEY"], e["COS_BUCKET"], e["COS_REGION"], prefix=PREFIX)
    if new:
        LOCAL.write_text(f"// Written by Scripts/publish-layers.py; git ignores this file.\n"
                         f"CHIZU_LAYER_INDEX_URL = {url.replace('//', '/$()/', 1)}\n", encoding="utf-8")
        print("wrote Config/Local.xcconfig - rebuild Chizu once so the app knows where to look")
    for key, path in plan:
        why = cos_put(cos, key, path.read_bytes(), 120)
        if why:
            raise SystemExit(f"PUT {path.name} failed: {why}")
        print(f"  {path.name} uploaded")
    with urllib.request.urlopen(urllib.request.Request(url, headers={"Cache-Control": "no-cache"}), timeout=30) as r:
        back = json.loads(r.read())
    if back != index:
        raise SystemExit("index.json read back through the public URL differs from what was uploaded")
    print(f"done: {len(files)} layers; the app picks them up on its next launch or 「检查更新」")


if __name__ == "__main__":
    main()
