"""Turn an agent sculpt (layers of SDFs) into a skinned, painted .glb that
shares the mannequin's skeleton, so the game's animations drive it.

    build.py <mannequin.glb> <out_dir> [agent ...]

Pipeline: narrow-band sampling -> marching cubes (fine grids on the head
and hands, coarser on the body) -> quadric decimation -> per-triangle
material -> normals from the field -> bone weights from the mannequin ->
painted vertex colours -> compact glTF.
"""
import json, struct, sys, time
import numpy as np
from scipy.ndimage import map_coordinates
from scipy.spatial import cKDTree
from skimage.measure import marching_cubes
import pymeshlab

import glb
from sdf import F

# material ids the game understands (gltf material names)
MATERIALS = ["skin", "eye", "hair", "cloth", "leather", "metal", "rubber", "emissive", "team"]


class Layer:
    def __init__(self, name, node, material, paint, weights=None):
        self.name, self.node, self.material, self.paint = name, node, material, paint
        # optional: fn(P, auto_w) -> weights (N, J) to override the transfer
        self.weights = weights


class Agent:
    def __init__(self, name, layers, regions):
        """regions: list of (lo, hi, voxel, target_faces) fine boxes; the
        first entry with lo=None is the whole body."""
        self.name, self.layers, self.regions = name, layers, regions

    def field(self, p):
        d = np.full(len(p), 1e9, F)
        for L in self.layers:
            d = np.minimum(d, L.node(p))
        return d

    def classify(self, p):
        d = np.full(len(p), 1e9, F)
        idx = np.zeros(len(p), np.int32)
        for i, L in enumerate(self.layers):
            di = L.node(p)
            b = di < d
            d = np.where(b, di, d)
            idx[b] = i
        return idx


def smoothstep(a, b, x):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


def box_weight(p, lo, hi, margin):
    """1 well inside the box, 0 at and beyond its faces."""
    w = np.ones(len(p), F)
    for k in range(3):
        w *= smoothstep(lo[k], lo[k] + margin, p[:, k]) * smoothstep(hi[k], hi[k] - margin, p[:, k])
    return w


def sample(fn, lo, hi, h):
    """Field on a grid with spacing h: exact near the surface, coarse
    (trilinear from a 4h grid) elsewhere."""
    lo = np.asarray(lo, F)
    hi = np.asarray(hi, F)
    n = np.ceil((hi - lo) / h).astype(int) + 1
    H = h * 4
    nc = np.ceil((hi - lo) / H).astype(int) + 2
    gc = np.stack(np.meshgrid(*[lo[k] + np.arange(nc[k]) * H for k in range(3)], indexing="ij"), -1).reshape(-1, 3).astype(F)
    coarse = fn(gc).reshape(nc)
    axes = [lo[k] + np.arange(n[k]) * h for k in range(3)]
    gi = np.stack(np.meshgrid(*[np.arange(n[k]) * (h / H) for k in range(3)], indexing="ij"), 0).reshape(3, -1)
    approx = map_coordinates(coarse, gi, order=1, mode="nearest").astype(F)
    band = np.abs(approx) < H * 1.8
    out = approx.copy()
    pts = np.stack(np.meshgrid(*axes, indexing="ij"), -1).reshape(-1, 3).astype(F)
    ids = np.nonzero(band)[0]
    for s in range(0, len(ids), 2_000_000):
        sl = ids[s:s + 2_000_000]
        out[sl] = fn(pts[sl])
    return out.reshape(n), lo


def extract(fn, lo, hi, h):
    vol, origin = sample(fn, lo, hi, h)
    if vol.min() > 0 or vol.max() < 0:
        return np.zeros((0, 3), F), np.zeros((0, 3), np.int64)
    verts, faces, _, _ = marching_cubes(vol, 0.0, spacing=(h, h, h), allow_degenerate=False)
    return (verts + origin).astype(F), faces.astype(np.int64)


def decimate(V, Fc, target):
    ms = pymeshlab.MeshSet()
    ms.add_mesh(pymeshlab.Mesh(vertex_matrix=V.astype(np.float64), face_matrix=Fc.astype(np.int32)))
    ms.meshing_merge_close_vertices()
    ms.meshing_remove_duplicate_faces()
    ms.meshing_remove_connected_component_by_face_number(mincomponentsize=40)
    if target and ms.current_mesh().face_number() > target:
        ms.meshing_decimation_quadric_edge_collapse(targetfacenum=int(target), preserveboundary=True, boundaryweight=3.0,
                                                    preservenormal=True, optimalplacement=True, planarquadric=True, qualitythr=0.4)
    m = ms.current_mesh()
    return m.vertex_matrix().astype(F), m.face_matrix().astype(np.int64)


def gradient(fn, p, e=4e-4):
    n = np.stack([fn(p + np.array(d, F)) - fn(p - np.array(d, F)) for d in ((e, 0, 0), (0, e, 0), (0, 0, e))], 1)
    return (n / (np.linalg.norm(n, axis=1, keepdims=True) + 1e-12)).astype(F)


def ambient(fn, p, n):
    """Occlusion from the field (a few steps out along the normal)."""
    ao = np.ones(len(p), F)
    for k, hh in enumerate((0.003, 0.009, 0.022, 0.05)):
        d = fn(p + n * hh)
        ao -= (hh - np.clip(d, 0, hh)) / hh * (0.55 ** k) * 0.42
    return np.clip(ao, 0, 1)


def cavity(fn, p, n, hh=0.004):
    """>0 in creases, <0 on ridges (for painted dirt and edge wear)."""
    return ((fn(p - n * hh) + hh) + (hh - fn(p + n * hh))).astype(F) / hh * 0.5


def cut_layers(agent, V, Fc):
    """Split the mesh along layer boundaries. Returns positions, the layer
    of each vertex and faces (vertices are duplicated along the cuts, one
    per layer)."""
    D = np.stack([L.node(V) for L in agent.layers], 1)
    lab = np.argmin(D, axis=1)
    out_pos, out_lab, faces = [], [], []
    index = {}

    def vert(key, pos, layer):
        kk = (key, layer)
        i = index.get(kk)
        if i is None:
            i = len(out_pos)
            index[kk] = i
            out_pos.append(pos)
            out_lab.append(layer)
        return i

    tl = lab[Fc]
    mixed = ~((tl[:, 0] == tl[:, 1]) & (tl[:, 1] == tl[:, 2]))
    # uniform triangles: keep
    for t in np.nonzero(~mixed)[0]:
        f = Fc[t]
        L = int(tl[t, 0])
        faces.append([vert(("v", int(f[0])), V[f[0]], L), vert(("v", int(f[1])), V[f[1]], L), vert(("v", int(f[2])), V[f[2]], L)])
    n_tc = 0
    for t in np.nonzero(mixed)[0]:
        f = [int(x) for x in Fc[t]]
        present = sorted(set(int(x) for x in tl[t]))
        for X in present:
            # polygon: (key, pos, d-row restricted to the present layers)
            poly = [(("v", i), V[i], D[i, present]) for i in f]
            xi = present.index(X)
            for Y in present:
                if Y == X:
                    continue
                yi = present.index(Y)
                pair = (min(X, Y), max(X, Y))
                new = []
                for k in range(len(poly)):
                    ka, pa, da = poly[k]
                    kb, pb, db = poly[(k + 1) % len(poly)]
                    ga = da[xi] - da[yi]
                    gb = db[xi] - db[yi]
                    if ga <= 0:
                        new.append(poly[k])
                    if (ga <= 0) != (gb <= 0):
                        u = ga / (ga - gb)
                        if ka[0] == "v" and kb[0] == "v":
                            key = ("e", min(ka[1], kb[1]), max(ka[1], kb[1]), pair)
                            # interpolate from the lower index so both sides agree
                            if ka[1] > kb[1]:
                                pa2, pb2, da2, db2, u2 = pb, pa, db, da, 1 - u
                            else:
                                pa2, pb2, da2, db2, u2 = pa, pb, da, db, u
                            pos = pa2 + (pb2 - pa2) * u2
                            dd = da2 + (db2 - da2) * u2
                        else:
                            n_tc += 1
                            key = ("t", int(t), n_tc)
                            pos = pa + (pb - pa) * u
                            dd = da + (db - da) * u
                        new.append((key, pos, dd))
                poly = new
                if len(poly) < 3:
                    break
            if len(poly) < 3:
                continue
            ids = [vert(k, pos, X) for k, pos, _ in poly]
            for k in range(1, len(ids) - 1):
                if ids[0] != ids[k] and ids[k] != ids[k + 1] and ids[0] != ids[k + 1]:
                    faces.append([ids[0], ids[k], ids[k + 1]])
    return np.array(out_pos, F), np.array(out_lab), np.array(faces, np.int64)


def build_agent(agent, mann_path, out_path):
    t0 = time.time()
    j, b = glb.read(mann_path)
    prims = j["meshes"][0]["primitives"]
    mp = np.concatenate([glb.accessor(j, b, p["attributes"]["POSITION"]) for p in prims]).astype(F)
    mj = np.concatenate([glb.accessor(j, b, p["attributes"]["JOINTS_0"]) for p in prims]).astype(np.int64)
    mw = np.concatenate([glb.accessor(j, b, p["attributes"]["WEIGHTS_0"]) for p in prims]).astype(F)
    njoints = len(j["skins"][0]["joints"])
    jnames = [j["nodes"][n]["name"].replace("DEF-", "") for n in j["skins"][0]["joints"]]

    # ---- meshes: fine regions, then the body with the regions shrunk
    pieces = []
    fine = [r for r in agent.regions if r[0] is not None]
    for lo, hi, h, target in fine:
        V, Fc = extract(agent.field, lo, hi, h)
        V, Fc = decimate(V, Fc, target)
        pieces.append((V, Fc))
        print(f"  region {np.round(lo, 2)}..{np.round(hi, 2)} @ {h * 1000:.1f} mm: {len(V)} verts", flush=True)
    base = [r for r in agent.regions if r[0] is None][0]

    def shrunk(p):
        d = agent.field(p)
        s = np.zeros(len(p), F)
        for lo, hi, _, _ in fine:
            s = np.maximum(s, box_weight(p, np.asarray(lo, F), np.asarray(hi, F), 0.012))
        return d + s * 0.0025

    lo = np.array([-1.0, -0.02, -0.32], F)
    hi = np.array([1.0, 1.95, 0.34], F)
    V, Fc = extract(shrunk, lo, hi, base[2])
    V, Fc = decimate(V, Fc, base[3])
    pieces.append((V, Fc))
    print(f"  body @ {base[2] * 1000:.1f} mm: {len(V)} verts ({time.time() - t0:.0f} s)", flush=True)

    allV, allF, off = [], [], 0
    for V, Fc in pieces:
        allV.append(V)
        allF.append(Fc + off)
        off += len(V)
    V = np.concatenate(allV)
    Fc = np.concatenate(allF)

    # ---- layers: cut triangles exactly where one layer takes over from the
    # next (the zero set of d_A - d_B), so colour edges are clean lines
    # instead of a staircase of triangles
    P, VL, Fc = cut_layers(agent, V, Fc)

    # ---- normals, occlusion
    N = gradient(agent.field, P)
    AO = ambient(agent.field, P, N)
    CAV = cavity(agent.field, P, N)

    # ---- bone weights: inverse-distance blend of the nearest mannequin verts
    tree = cKDTree(mp)
    dist, nn = tree.query(P, k=8)
    wi = 1.0 / np.maximum(dist, 1e-4) ** 2
    W = np.zeros((len(P), njoints), F)
    for k in range(8):
        for c in range(4):
            np.add.at(W, (np.arange(len(P)), mj[nn[:, k], c]), wi[:, k] * mw[nn[:, k], c])
    W /= W.sum(axis=1, keepdims=True)
    for li, L in enumerate(agent.layers):
        if L.weights is None:
            continue
        sel = VL == li
        if sel.any():
            W[sel] = L.weights(P[sel], W[sel], jnames)
    top = np.argsort(-W, axis=1)[:, :4]
    tw = np.take_along_axis(W, top, axis=1)
    tw /= tw.sum(axis=1, keepdims=True)

    # ---- paint
    COL = np.zeros((len(P), 3), F)
    ROUGH = np.zeros(len(P), F)
    for li, L in enumerate(agent.layers):
        sel = VL == li
        if not sel.any():
            continue
        c, r = L.paint(P[sel], N[sel], AO[sel], CAV[sel])
        COL[sel] = c
        ROUGH[sel] = r

    # ---- export: one primitive per material
    write(j, out_path, P, N, COL, ROUGH, top, tw, Fc, VL, agent.layers, AO)
    print(f"  {agent.name}: {len(P)} verts, {len(Fc)} tris, {time.time() - t0:.0f} s -> {out_path}", flush=True)


# positions are stored as normalized int16: p = POS_C + q * POS_S
POS_C = np.array([0.0, 0.95, 0.0], F)
POS_S = 1.0


def write(j0, path, P, N, COL, ROUGH, J4, W4, Fc, VL, layers, AO=None):
    # mesh only: joint indices refer to the mannequin's skin, whose
    # skeleton and animations the game already has
    j = {"asset": {"version": "2.0", "generator": "zigrant agentgen"}}
    chunks, views, accs = [], [], []
    off = [0]

    def add(arr, comp, typ, normalized=False, target=None, minmax=False):
        data = np.ascontiguousarray(arr).tobytes()
        pad = (-len(data)) % 4
        views.append({"buffer": 0, "byteOffset": off[0], "byteLength": len(data), **({"target": target} if target else {})})
        chunks.append(data + b"\0" * pad)
        off[0] += len(data) + pad
        a = {"bufferView": len(views) - 1, "componentType": comp, "count": len(arr), "type": typ}
        if normalized:
            a["normalized"] = True
        if minmax:
            a["min"] = arr.min(0).tolist()
            a["max"] = arr.max(0).tolist()
        accs.append(a)
        return len(accs) - 1

    mats = sorted(set(layers[l].material for l in np.unique(VL)), key=MATERIALS.index)
    prims = []
    for mname in mats:
        lids = [i for i, L in enumerate(layers) if L.material == mname]
        vsel = np.isin(VL, lids)
        remap = -np.ones(len(P), np.int64)
        remap[vsel] = np.arange(vsel.sum())
        tsel = vsel[Fc[:, 0]]
        idx = remap[Fc[tsel]].astype(np.uint16 if vsel.sum() < 65536 else np.uint32)
        col = np.concatenate([np.clip(COL[vsel], 0, 1), np.clip(ROUGH[vsel], 0, 1)[:, None]], 1)
        attrs = {
            # 16-bit positions over a fixed box (0.03 mm steps): see POS_BOX
            "POSITION": add(np.round((P[vsel] - POS_C) / POS_S * 32767).clip(-32767, 32767).astype(np.int16), 5122, "VEC3", True, 34962),
            "NORMAL": add(np.round(N[vsel] * 127).astype(np.int8).repeat(1, 0).reshape(-1, 3), 5120, "VEC3", True, 34962),
            "COLOR_0": add(np.round(col * 255).astype(np.uint8), 5121, "VEC4", True, 34962),
            "JOINTS_0": add(J4[vsel].astype(np.uint8), 5121, "VEC4", target=34962),
            "WEIGHTS_0": add(np.round(W4[vsel] * 255).astype(np.uint8), 5121, "VEC4", True, 34962),
            # baked ambient occlusion (the game dims ambient and rim light by it)
            **({"_AO": add(np.round(np.clip(AO[vsel], 0, 1) * 255).astype(np.uint8), 5121, "SCALAR", True, 34962)} if AO is not None else {}),
        }
        ia = add(idx.reshape(-1), 5123 if idx.dtype == np.uint16 else 5125, "SCALAR", target=34963)
        prims.append({"attributes": attrs, "indices": ia, "material": len(prims)})
    j["materials"] = [{"name": mname} for mname in mats]
    j["meshes"] = [{"name": "Agent", "primitives": prims, "extras": {"pos_center": POS_C.tolist(), "pos_scale": POS_S}}]
    j["accessors"] = accs
    j["bufferViews"] = views
    glb.write(path, j, chunks)


if __name__ == "__main__":
    import designs
    mann, out = sys.argv[1], sys.argv[2]
    names = sys.argv[3:] or [d for d in designs.ROSTER]
    for n in names:
        print(n, flush=True)
        build_agent(designs.make(n, mann), mann, f"{out}/{n.lower()}.glb")
