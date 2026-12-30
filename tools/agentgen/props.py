"""Sculpted static props for the first-person view: each of Zigrant's own
weapon models with the gloved hands that hold it, in gun space (faces -Z,
y up, the grip at the origin; see models.zig gunInfo).

    props.py <out_dir> [names]
"""
import sys, time
import numpy as np
import glb
from build import Layer, extract, decimate, cut_layers, gradient, ambient, cavity, MATERIALS, POS_C, smoothstep
from sdf import F, v, Sphere, Ellipsoid, Capsule, Cone, Box, Union, Sub, Inter, Plane, Offset, Displace, fbm, vnoise, rot_xyz
from designs import painter, glow_paint, hs, hx

PROP_C = np.array([0.0, 0.0, -0.1], F)
PROP_S = 0.5


class Prop:
    def __init__(self, name, layers, lo, hi, h=0.0007, faces=60000):
        self.name, self.layers, self.lo, self.hi, self.h, self.faces = name, layers, np.asarray(lo, F), np.asarray(hi, F), h, faces

    def field(self, p):
        d = np.full(len(p), 1e9, F)
        for L in self.layers:
            d = np.minimum(d, L.node(p))
        return d


# ---------------------------------------------------------------------------
# hands

def finger(a, b, c, r0, r1):
    """Three phalanges through knuckles a -> b -> c -> tip (c is the tip)."""
    m = (a + b) * 0.5
    return Union([Cone(a, m, r0, r0 * 0.92), Cone(m, b, r0 * 0.92, r1 * 1.05), Cone(b, c, r1 * 1.05, r1)], 0.003)


def pistol_hands():
    """Right hand round the grip (index finger along the frame), left hand
    cupping it from below with the thumb forward along the frame."""
    # right: the grip runs from (0, 0.01, 0.02) down and back
    palm_r = Ellipsoid(v(0.024, -0.03, 0.045), (0.022, 0.05, 0.032), rot_xyz(0.25, 0, -0.1))
    back_r = Ellipsoid(v(0.02, -0.025, 0.07), (0.028, 0.052, 0.022), rot_xyz(0.25, 0, 0))
    fingers_r = []
    for i, y in enumerate((-0.012, -0.036, -0.058)):
        a = v(0.028, y, 0.03)
        b = v(0.02, y - 0.004, -0.012)
        c = v(-0.012, y - 0.006, -0.018)
        fingers_r.append(finger(a, b, c, 0.0105 - i * 0.0006, 0.0085 - i * 0.0006))
    index_r = finger(v(0.027, 0.012, 0.03), v(0.02, 0.018, -0.01), v(0.017, 0.02, -0.045), 0.0098, 0.0082)
    thumb_r = finger(v(-0.004, 0.0, 0.06), v(-0.018, 0.01, 0.03), v(-0.02, 0.018, 0.0), 0.012, 0.0095)
    # the web of the hand wraps over the grip's back strap
    web_r = Ellipsoid(v(0.004, 0.002, 0.058), (0.02, 0.014, 0.018), rot_xyz(0.3, 0, 0))
    right = Union([palm_r, back_r, web_r, *fingers_r, index_r, thumb_r], 0.008)
    # left: under and around the right hand's fingers
    palm_l = Ellipsoid(v(-0.032, -0.05, 0.03), (0.022, 0.048, 0.034), rot_xyz(0.2, 0, 0.25))
    fingers_l = []
    for i, y in enumerate((-0.02, -0.042, -0.064)):
        a = v(-0.034, y, 0.0)
        b = v(-0.02, y - 0.002, -0.032)
        c = v(0.018, y - 0.002, -0.034)
        fingers_l.append(finger(a, b, c, 0.0102, 0.0084))
    thumb_l = finger(v(-0.028, -0.002, 0.03), v(-0.024, 0.01, 0.0), v(-0.02, 0.016, -0.04), 0.0115, 0.009)
    left = Union([palm_l, *fingers_l, thumb_l], 0.008)
    cuffs = Union([Capsule(v(0.022, -0.05, 0.1), v(0.024, -0.06, 0.16), 0.034), Capsule(v(-0.04, -0.08, 0.075), v(-0.05, -0.1, 0.13), 0.034)], 0.004)
    return right, left, cuffs


def glove_layers(right, left, cuffs, glove=0x4A4E56, pad=0x24262A, cuff_c=0x5A6170):
    hands = Union([right, left], 0.003)
    # knuckle pads: raised pads over the backs of the fingers
    pads = Inter([Offset(hands, 0.0016), hs((1, 0, 0), 0.026), hs((0, 0, 1), -0.02), hs((0, 0, -1), -0.045)], 0.002)
    return [
        Layer("gloves", hands, "leather", painter(glove, 0.55, 0.03, 30, 0.12, 0.35, wear=0.3, wear_col=0x55585E)),
        Layer("pads", pads, "rubber", painter(pad, 0.7, 0.02, 30, 0.1, 0.3)),
        Layer("cuffs", Sub(cuffs, hands, 0.004), "cloth", painter(cuff_c, 0.85, 0.03, 20, 0.1, 0.35)),
    ]


# ---------------------------------------------------------------------------
# guns

def sting():
    """Compact sidearm: a faceted graphite slide over a cream polymer frame,
    an accent light-line inset along the slide, stippled grip panels."""
    slide = Box(v(0, 0.039, -0.067), (0.0125, 0.0155, 0.103), 0.003)
    # facets: the top edges cut at 45 degrees
    for sx in (-1, 1):
        slide = Sub(slide, Box(v(sx * 0.0145, 0.056, -0.067), (0.006, 0.006, 0.11), 0.0, rot_xyz(0, 0, sx * 0.785)), 0.0015)
    # front nose taper and rear serrations
    slide = Sub(slide, Box(v(0, 0.06, -0.185), (0.02, 0.015, 0.03), 0.0, rot_xyz(-0.5, 0, 0)), 0.002)
    for i in range(4):
        z = 0.008 + i * 0.0068
        for sx in (-1, 1):
            slide = Sub(slide, Box(v(sx * 0.0135, 0.04, z), (0.0022, 0.0105, 0.0019), 0.0006), 0.0006)
    # ejection port
    slide = Sub(slide, Box(v(0.012, 0.047, -0.05), (0.004, 0.006, 0.016), 0.001), 0.001)
    barrel = Cone(v(0, 0.038, -0.166), v(0, 0.038, -0.172), 0.0058, 0.0058)
    bore = Capsule(v(0, 0.038, -0.18), v(0, 0.038, -0.15), 0.0035)
    frame = Union([
        Box(v(0, 0.016, -0.06), (0.0115, 0.009, 0.088), 0.003),  # dust cover
        Box(v(0, 0.019, -0.135), (0.0108, 0.004, 0.03), 0.0015, rot_xyz(0.0, 0, 0)),  # rail
    ], 0.003)
    guard = Sub(Box(v(0, -0.002, -0.028), (0.0075, 0.016, 0.028), 0.008), Box(v(0, -0.0, -0.025), (0.009, 0.011, 0.021), 0.006), 0.002)
    guard = Inter([guard, hs((0, -1, 0), -0.012)], 0.001)
    grip = Box(v(0, -0.04, 0.032), (0.0135, 0.05, 0.022), 0.008, rot_xyz(-0.3, 0, 0))
    beaver = Ellipsoid(v(0, 0.016, 0.05), (0.012, 0.007, 0.014))
    frame = Union([frame, guard, grip], 0.004)
    frame = Sub(frame, Box(v(0, -0.034, 0.02), (0.02, 0.03, 0.002), 0, rot_xyz(-0.3, 0, 0)), 0.0) if False else frame
    trigger = Capsule(v(0, 0.008, -0.022), v(0, -0.008, -0.026), 0.0028)
    # stippled grip panels: a field displaced by noise, inset in the grip sides
    # stipple on the two grip sides only
    panel = Union([Inter([Offset(grip, 0.0007), hs((sx, 0, 0), 0.009), hs((0, 1, 0.3), -0.075), hs((0, -1, -0.3), -0.0)], 0.001) for sx in (-1, 1)], 0)
    panel = Displace(panel, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    sights = Union([Box(v(0, 0.0565, -0.165), (0.0022, 0.0028, 0.003), 0.001), Box(v(0, 0.057, 0.03), (0.008, 0.003, 0.004), 0.001)], 0)
    sights = Sub(sights, Box(v(0, 0.06, 0.03), (0.0022, 0.003, 0.006)), 0.0005)
    light = Inter([Offset(slide, 0.0004), hs((0, 1, 0), 0.0275), hs((0, -1, 0), -0.0305), hs((0, 0, 1), -0.155), hs((0, 0, -1), 0.005)], 0)
    graphite, cream = 0x4A4F57, 0xCFC6B2
    return [
        Layer("slide", Union([slide, barrel], 0.002), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("bore", Sub(Sphere(v(0, 0.038, -0.172), 0.0001), bore), "rubber", painter(0x050505, 0.9, 0, 1, 0, 0)),
        Layer("frame", frame, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("grip panels", panel, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("sights", sights, "metal", painter(0x111214, 0.5, 0.02, 30, 0.1, 0.2)),
        Layer("sight dots", Union([Sphere(v(0, 0.0592, -0.1625), 0.0012)], 0), "emissive", glow_paint(0x9CFF6A)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_sting():
    right, left, cuffs = pistol_hands()
    L = sting() + glove_layers(right, left, cuffs)
    return Prop("sting", L, (-0.08, -0.14, -0.2), (0.08, 0.08, 0.18), 0.0007, 70000)


PROPS = {"sting": make_sting}


def build_prop(prop, out_path):
    t0 = time.time()
    V, Fc = extract(prop.field, prop.lo, prop.hi, prop.h)
    V, Fc = decimate(V, Fc, prop.faces)
    print(f"  {prop.name}: mesh {len(V)} verts ({time.time() - t0:.0f} s)", flush=True)
    P, VL, Fc = cut_layers(prop, V, Fc)
    N = gradient(prop.field, P, 2e-4)
    AO = ambient(prop.field, P, N)
    CAV = cavity(prop.field, P, N, 0.0015)
    COL = np.zeros((len(P), 3), F)
    ROUGH = np.zeros(len(P), F)
    for li, L in enumerate(prop.layers):
        sel = VL == li
        if sel.any():
            c, r = L.paint(P[sel], N[sel], AO[sel], CAV[sel])
            COL[sel] = c
            ROUGH[sel] = r
    write_prop(out_path, P, N, COL, ROUGH, AO, Fc, VL, prop.layers)
    print(f"  {prop.name}: {len(P)} verts, {len(Fc)} tris, {time.time() - t0:.0f} s -> {out_path}", flush=True)


def write_prop(path, P, N, COL, ROUGH, AO, Fc, VL, layers):
    j = {"asset": {"version": "2.0", "generator": "zigrant agentgen props"}}
    chunks, views, accs = [], [], []
    off = [0]

    def add(arr, comp, typ, normalized=False, target=None):
        data = np.ascontiguousarray(arr).tobytes()
        pad = (-len(data)) % 4
        views.append({"buffer": 0, "byteOffset": off[0], "byteLength": len(data), **({"target": target} if target else {})})
        chunks.append(data + b"\0" * pad)
        off[0] += len(data) + pad
        a = {"bufferView": len(views) - 1, "componentType": comp, "count": len(arr), "type": typ}
        if normalized:
            a["normalized"] = True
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
            "POSITION": add(np.round((P[vsel] - PROP_C) / PROP_S * 32767).clip(-32767, 32767).astype(np.int16), 5122, "VEC3", True, 34962),
            "NORMAL": add(np.round(N[vsel] * 127).astype(np.int8), 5120, "VEC3", True, 34962),
            "COLOR_0": add(np.round(col * 255).astype(np.uint8), 5121, "VEC4", True, 34962),
            "_AO": add(np.round(np.clip(AO[vsel], 0, 1) * 255).astype(np.uint8), 5121, "SCALAR", True, 34962),
        }
        ia = add(idx.reshape(-1), 5123 if idx.dtype == np.uint16 else 5125, "SCALAR", target=34963)
        prims.append({"attributes": attrs, "indices": ia, "material": len(prims)})
    j["materials"] = [{"name": m} for m in mats]
    j["meshes"] = [{"name": "Prop", "primitives": prims, "extras": {"pos_center": PROP_C.tolist(), "pos_scale": PROP_S}}]
    j["accessors"] = accs
    j["bufferViews"] = views
    glb.write(path, j, chunks)


if __name__ == "__main__":
    out = sys.argv[1]
    names = sys.argv[2:] or list(PROPS)
    for n in names:
        print(n, flush=True)
        build_prop(PROPS[n](), f"{out}/{n}.glb")
