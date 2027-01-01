#!/usr/bin/env python3
"""Rename an `xcresulttool export attachments` folder by attachment name and (with sips/Pillow) build a contact sheet.
  name-shots.py <folder> [sheet.png]"""
import json, re, sys
from pathlib import Path
d = Path(sys.argv[1]); m = d / "manifest.json"
if m.exists():
    for t in json.loads(m.read_text()):
        for a in t["attachments"]:
            n = re.sub(r"_\d+_[0-9A-F-]{36}", "", a["suggestedHumanReadableName"])
            f = d / a["exportedFileName"]
            if f.exists(): f.rename(d / n)
    m.unlink()
if len(sys.argv) > 2:
    from PIL import Image, ImageDraw
    fs = sorted(p for p in d.glob("*.png"))
    h = 1000; ims = []
    for f in fs:
        i = Image.open(f).convert("RGB"); ims.append((f.stem, i.resize((int(i.width * h / i.height), h))))
    cols = 5; rows = [ims[i:i+cols] for i in range(0, len(ims), cols)]
    W = max(sum(i.width + 12 for _, i in r) for r in rows); S = Image.new("RGB", (W, len(rows) * (h + 34)), "white"); dr = ImageDraw.Draw(S)
    for y, r in enumerate(rows):
        x = 0
        for n, i in r:
            dr.text((x + 4, y * (h + 34) + 8), n, fill="black"); S.paste(i, (x, y * (h + 34) + 30)); x += i.width + 12
    S.save(sys.argv[2])
