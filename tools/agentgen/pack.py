"""Rewrite agent glbs with 16-bit positions (as build.write now does).

    pack.py <file.glb>...
"""
import sys
import numpy as np
import glb
from build import POS_C, POS_S

for path in sys.argv[1:]:
    j, b = glb.read(path)
    m = j["meshes"][0]
    if "pos_scale" in m.get("extras", {}):
        continue
    # rebuild the buffer: every accessor's data, positions quantised
    chunks, views, accs, off = [], [], [], 0
    pos_ids = {p["attributes"]["POSITION"] for p in m["primitives"]}
    for i, a in enumerate(j["accessors"]):
        arr = glb.accessor(j, b, i)
        if i in pos_ids:
            data = np.round((arr - POS_C) / POS_S * 32767).clip(-32767, 32767).astype(np.int16)
            a = {"componentType": 5122, "count": a["count"], "type": "VEC3", "normalized": True}
        else:
            bv = j["bufferViews"][a["bufferView"]]
            start = bv.get("byteOffset", 0) + a.get("byteOffset", 0)
            data = np.frombuffer(b[start:start + bv["byteLength"]], np.uint8)
            a = {k: v for k, v in a.items() if k not in ("bufferView", "byteOffset", "min", "max")}
        raw = np.ascontiguousarray(data).tobytes()
        pad = (-len(raw)) % 4
        target = 34963 if any(p["indices"] == i for p in m["primitives"]) else 34962
        views.append({"buffer": 0, "byteOffset": off, "byteLength": len(raw), "target": target})
        chunks.append(raw + b"\0" * pad)
        off += len(raw) + pad
        a["bufferView"] = len(views) - 1
        accs.append(a)
    j["accessors"] = accs
    j["bufferViews"] = views
    m["extras"] = {"pos_center": POS_C.tolist(), "pos_scale": POS_S}
    glb.write(path, j, chunks)
    print(path)
