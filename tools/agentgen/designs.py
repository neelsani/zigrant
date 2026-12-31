"""The agents: garments, hair and paint, built over the shared anatomy.

Each design is original. Colours are given as hex sRGB-ish values, the
way the game's own palettes are written.
"""
import numpy as np
from anatomy import joints, Body, Head
from build import Agent, Layer, smoothstep
from sdf import (Node, F, v, Sphere, Ellipsoid, Capsule, Cone, Box, Torus, Union, Sub, Inter, Plane,
                 Offset, Displace, Fn, fbm, vnoise, rot_xyz, bezier_tube)


def hx(c):
    return np.array([(c >> 16) & 255, (c >> 8) & 255, c & 255], F) / 255


# ---------------------------------------------------------------------------
# paint

def painter(base, rough=0.8, var=0.08, scale=30.0, grad=0.1, dirt=0.25, wear=0.0, wear_col=None,
            seams=(), seam_dark=0.45, stitch=False, extra=None):
    """A layer's paint: base colour with soft variation, a light-from-above
    gradient, darkened creases, lightened worn edges and seam lines.
    `seams` are planes (n, o): a thin dark line where the surface crosses."""
    base = hx(base) if isinstance(base, int) else np.asarray(base, F)
    wear_col = base * 1.5 + 0.08 if wear_col is None else hx(wear_col)

    def paint(P, N, AO, CAV):
        c = np.tile(base, (len(P), 1))
        c *= (1 - var + 2 * var * fbm(P * scale))[:, None]
        c *= (1 - grad + grad * 2 * smoothstep(-0.6, 0.8, N[:, 1]))[:, None]
        c *= (1 - 0.5 * dirt * smoothstep(0.05, 0.6, CAV))[:, None]
        if wear:
            w = smoothstep(0.08, 0.5, -CAV) * wear * (0.6 + 0.8 * vnoise(P * 30))
            c = c * (1 - w[:, None]) + wear_col * w[:, None]
        for n, o in seams:
            n = np.asarray(n, F) / np.linalg.norm(n)
            dd = np.abs(P @ n - o)
            # a soft seam shadow (fine stitching would alias on this mesh)
            line = 1 - smoothstep(0.0, 0.0055, dd)
            c *= (1 - line * seam_dark * 0.55)[:, None]
            if stitch:
                st = (1 - smoothstep(0.0, 0.003, np.abs(dd - 0.009)))
                c = c * (1 - st[:, None] * 0.25) + st[:, None] * base * 1.35 * 0.25
        if extra is not None:
            c = extra(P, N, c)
        c *= (0.55 + 0.45 * AO)[:, None]
        r = np.full(len(P), rough, F) + (fbm(P * 50) - 0.5) * 0.1
        return np.clip(c, 0, 1), np.clip(r, 0.05, 1)
    return paint


def blocking(col, side=True, band=True, yoke=None, side_top=1.37):
    """An `extra` for painter: bold colour panels, which read at play
    distance where seams and stitching don't (bind pose: arms out along x).
    side: panels down the flanks under the arms; band: a forearm band;
    yoke: a height above which the shoulders take the panel colour."""
    pc = hx(col)

    def extra(P, N, c):
        ax = np.abs(P[:, 0])
        m = np.zeros(len(P), F)
        if side:
            m = np.maximum(m, smoothstep(0.102, 0.118, ax) * (1 - smoothstep(0.197, 0.213, ax)) * (1 - smoothstep(side_top - 0.012, side_top + 0.012, P[:, 1])))
        if band:
            m = np.maximum(m, smoothstep(0.387, 0.403, ax) * (1 - smoothstep(0.442, 0.458, ax)))
        if yoke is not None:
            m = np.maximum(m, smoothstep(yoke - 0.008, yoke + 0.008, P[:, 1]) * (1 - smoothstep(0.27, 0.31, ax)))
        # edges span ~3 vertex spacings on the 4.5 mm body mesh, else they stair-step
        return c * (1 - m[:, None]) + pc * (0.92 + 0.16 * fbm(P * 12))[:, None] * m[:, None]
    return extra


def glow_paint(col):
    col = hx(col) if isinstance(col, int) else np.asarray(col, F)
    def paint(P, N, AO, CAV):
        return np.tile(col, (len(P), 1)), np.full(len(P), 0.3, F)
    return paint


def skin_paint(tone, head, brow_col, lip_col=None, blush=0.12, stubble=0.0, freckles=0.0, liner=0.0):
    tone = hx(tone)
    brow_col = hx(brow_col)
    lip = hx(lip_col) if lip_col else tone * np.array([1.0, 0.72, 0.72], F)
    ec = head.eye_c

    def brow_dist(P):
        d = np.full(len(P), 1.0, F)
        for s in (-1, 1):
            a = np.array([s * 0.017, 1.735, 0.1], F)
            b = np.array([s * 0.05, 1.738, 0.092], F)
            c = np.array([s * 0.061, 1.733, 0.082], F)
            for p0, p1, r0, r1 in ((a, b, 0.0068, 0.0058), (b, c, 0.0058, 0.003)):
                pa = P - p0
                ba = p1 - p0
                h = np.clip(pa @ ba / (ba @ ba), 0, 1)
                d = np.minimum(d, np.linalg.norm(pa - h[:, None] * ba, axis=1) - (r0 + (r1 - r0) * h))
        return d

    def paint(P, N, AO, CAV):
        c = np.tile(tone, (len(P), 1))
        c *= (0.97 + 0.06 * fbm(P * 40))[:, None]
        # warmth: cheeks, nose, ears, knuckles redder
        red = np.zeros(len(P), F)
        for cc, rr in (((0.045, 1.675, 0.075), 0.028), ((-0.045, 1.675, 0.075), 0.028), ((0, 1.68, 0.11), 0.018),
                       ((0.082, 1.705, -0.006), 0.03), ((-0.082, 1.705, -0.006), 0.03)):
            red = np.maximum(red, 1 - smoothstep(0, rr, np.linalg.norm(P - np.array(cc, F), axis=1)))
        c = c * (1 - red[:, None] * blush) + c * np.array([1.08, 0.78, 0.74], F) * red[:, None] * blush
        # creases: warm subsurface-ish darkening
        cr = smoothstep(0.05, 0.7, CAV)
        c = c * (1 - 0.3 * cr[:, None]) + c * np.array([0.9, 0.55, 0.5], F) * 0.3 * cr[:, None]
        # lips
        dl = np.minimum(np.linalg.norm((P - np.array([0, 1.6495, 0.091], F)) / np.array([0.0265, 0.0087, 0.013], F), axis=1),
                        np.linalg.norm((P - np.array([0, 1.639, 0.0895], F)) / np.array([0.0205, 0.0098, 0.012], F), axis=1))
        lw = 1 - smoothstep(0.85, 1.15, dl)
        c = c * (1 - lw[:, None]) + lip * (0.9 + 0.1 * AO)[:, None] * lw[:, None]
        # where the lips meet: a soft dark line that defines the mouth on
        # every skin tone
        # (wide and soft: anything under ~3 vertex spacings turns to dots)
        ml = (1 - smoothstep(0.0015, 0.0055, np.abs(P[:, 1] - 1.6452))) * (1 - smoothstep(0.012, 0.022, np.abs(P[:, 0]))) * smoothstep(0.084, 0.09, P[:, 2])
        c *= (1 - 0.32 * ml)[:, None]
        # brows
        bd = brow_dist(P)
        bw = (1 - smoothstep(-0.001, 0.0012, bd)) * (0.75 + 0.25 * (np.sin(P[:, 0] * 2600 + P[:, 1] * 900) > -0.3))
        c = c * (1 - bw[:, None] * 0.9) + brow_col * bw[:, None] * 0.9
        # lash line along the upper lids
        for s in (-1, 1):
            q = P - ec[s]
            r = np.linalg.norm(q, axis=1)
            band = (1 - smoothstep(0.0012, 0.0028, np.abs(r - head.eye_r - 0.0016))) * smoothstep(0.002, 0.005, q[:, 1]) * (q[:, 2] > 0)
            c *= (1 - band * (0.75 + liner * 0.2))[:, None]
        if stubble:
            jaw = smoothstep(1.67, 1.645, P[:, 1]) * smoothstep(0.0, 0.04, P[:, 2]) * (P[:, 1] > 1.585)
            mus = (1 - smoothstep(0.0, 0.012, np.abs(P[:, 1] - 1.655))) * (np.abs(P[:, 0]) < 0.028) * (P[:, 2] > 0.085)
            sw = np.clip(jaw + mus, 0, 1) * stubble * (0.7 + 0.3 * vnoise(P * 900))
            c = c * (1 - sw[:, None] * 0.55) + brow_col * sw[:, None] * 0.55
        if freckles:
            # sparse, warm and soft: finer noise than ~3 vertex spacings
            # turns into blotches
            fz = (1 - smoothstep(0.0, 0.03, np.linalg.norm(P - np.array([0, 1.69, 0.095], F), axis=1) - 0.012)) * smoothstep(0.68, 0.85, vnoise(P * 150))
            c = c * (1 - fz * freckles * 0.6)[:, None] + np.array([0.55, 0.28, 0.16], F) * (fz * freckles * 0.35)[:, None]
        c *= (0.6 + 0.4 * AO)[:, None]
        return np.clip(c, 0, 1), np.full(len(P), 0.55, F) - 0.15 * lw

    return paint


def eye_paint(head, iris, glow=False):
    iris = hx(iris)
    ec = head.eye_c

    def paint(P, N, AO, CAV):
        c = np.tile(np.array([0.78, 0.76, 0.74], F), (len(P), 1))
        for s in (-1, 1):
            q = P - ec[s]
            sel = (q[:, 0] * s > -0.02) & (np.linalg.norm(q, axis=1) < head.eye_r * 1.3)
            fwd = np.array([s * 0.12, -0.02, 1.0], F)
            fwd /= np.linalg.norm(fwd)
            qn = q / (np.linalg.norm(q, axis=1, keepdims=True) + 1e-9)
            ang = np.arccos(np.clip(qn @ fwd, -1, 1))
            ir = 0.62
            iris_w = 1 - smoothstep(ir - 0.05, ir, ang)
            ring = (1 - smoothstep(0.0, 0.08, np.abs(ang - ir + 0.04)))
            pupil = 1 - smoothstep(0.2, 0.25, ang)
            col = iris * (0.75 + 0.5 * (ang / ir)) [:, None] * (0.85 + 0.3 * vnoise(qn * 60))[:, None]
            cc = c * (1 - iris_w[:, None]) + col * iris_w[:, None]
            cc *= (1 - ring * 0.6)[:, None]
            cc = cc * (1 - pupil[:, None]) + np.array([0.02, 0.02, 0.025], F) * pupil[:, None]
            c = np.where(sel[:, None], cc, c)
        # the upper lid shades the top of the eyeball: sets the eye into
        # the face instead of floating on it
        for s in (-1, 1):
            q = P - ec[s]
            lid = smoothstep(0.1, 0.65, q[:, 1] / head.eye_r) * (np.linalg.norm(q, axis=1) < head.eye_r * 1.3)
            c *= (1 - 0.45 * lid)[:, None]
        c *= (0.7 + 0.3 * AO)[:, None]
        return np.clip(c, 0, 1), np.full(len(P), 0.08, F)
    return paint


def hair_paint(col, tip=None, streak=0.25):
    col = hx(col)
    tip = col * 1.35 + 0.05 if tip is None else hx(tip)

    def paint(P, N, AO, CAV):
        s = fbm(P * np.array([260, 40, 260], F))  # strands run mostly vertical
        c = np.tile(col, (len(P), 1)) * (1 - streak + 2 * streak * s)[:, None]
        hl = smoothstep(0.3, 0.9, N[:, 1]) * 0.25
        c = c * (1 - hl[:, None]) + tip * hl[:, None]
        c *= (0.35 + 0.65 * AO)[:, None]
        return np.clip(c, 0, 1), np.full(len(P), 0.45, F)
    return paint


# ---------------------------------------------------------------------------
# garments over the body

def folds(amp, freq=60.0, warp=8.0):
    """Soft cloth folds: a warped ripple plus noise."""
    def f(p):
        w = fbm(p * warp)
        return amp * (np.sin(p[:, 0] * freq * 0.7 + p[:, 1] * freq + w * 6) * 0.6 + (fbm(p * freq * 0.25) - 0.5) * 0.5)
    return f


def wrinkle_at(c, axis, r, amp, freq):
    """Rings of folds around a joint (elbows, knees, waist)."""
    c = np.asarray(c, F)
    axis = np.asarray(axis, F) / np.linalg.norm(axis)

    def f(p):
        q = p - c
        t = q @ axis
        w = 1 - smoothstep(0, r, np.abs(t))
        return amp * w * np.sin(t * freq + fbm(p * 30) * 4)
    return f


def jacket(body, t=0.012, hem=0.98, cuff_x=0.69, loose=0.0, fold=0.0016):
    parts = Union([Inter([body.torso, Plane(v(0, -1, 0), -hem + 0.03)], 0),
                   *body.upper_arm.values(), *(Inter([body.forearm[s], Plane(v(s, 0, 0), cuff_x)], 0) for s in (-1, 1)),
                   body.neck if False else Sphere(v(0, 3, 0), 0.01)], 0.03)
    shell = Offset(parts, t + loose)
    shell = Inter([shell, Plane(v(0, -1, 0), -hem)], 0.004)
    for s in (-1, 1):
        shell = Inter([shell, Plane(v(s, 0, 0), cuff_x)], 0.003)
    J = body.J
    disp = [folds(fold)]
    for s, L in ((1, "L"), (-1, "R")):
        disp.append(wrinkle_at(J["forearm." + L], (1, 0, 0), 0.06, 0.0022, 260))
    disp.append(wrinkle_at(v(0, 1.05, 0), (0, 1, 0), 0.06, 0.0008, 160))
    return Displace(shell, lambda p: sum(f(p) for f in disp))


def cuffs(body, x, t=0.016, w=0.03):
    out = []
    for s in (-1, 1):
        out.append(Inter([Offset(body.forearm[s], t), Plane(v(s, 0, 0), x), Plane(v(-s, 0, 0), -(x - w))], 0.003))
    return Union(out, 0)


def collar(height=0.06, r=0.074, t=0.012, open_front=0.0):
    ring = Inter([Torus(v(0, 1.47 + height / 2, -0.012), (0, 1, 0), r, t, (1.0, 0.95)),
                  Plane(v(0, 1, 0), 1.47 + height), Plane(v(0, -1, 0), -1.44)], 0.004)
    tube = Inter([Sub(Ellipsoid(v(0, 1.47 + height / 2, -0.012), (r + t, height, r + t)),
                      Ellipsoid(v(0, 1.47 + height / 2, -0.012), (r - 0.002, height * 2, r - 0.002)), 0.004),
                  Plane(v(0, 1, 0.15), 1.47 + height), Plane(v(0, -1, 0), -1.44)], 0.006)
    if open_front:
        tube = Sub(tube, Box(v(0, 1.52, 0.09), (open_front, 0.08, 0.05), 0.01), 0.006)
    return tube


def pants(body, t=0.008, top=1.02, bottom=0.2, fold=0.0012):
    parts = Union([Inter([body.torso, Plane(v(0, 1, 0), top + 0.02)], 0),
                   *body.thigh.values(), *(Inter([body.shin[s], Plane(v(0, -1, 0), -bottom)], 0) for s in (-1, 1))], 0.03)
    shell = Inter([Offset(parts, t), Plane(v(0, 1, 0), top), Plane(v(0, -1, 0), -bottom)], 0.004)
    J = body.J
    disp = [folds(fold, 45)]
    for L in ("L", "R"):
        disp.append(wrinkle_at(J["shin." + L], (0, 1, 0), 0.07, 0.002, 200))
        disp.append(wrinkle_at(J["foot." + L] + v(0, 0.16, 0), (0, 1, 0), 0.05, 0.002, 240))
    return Displace(shell, lambda p: sum(f(p) for f in disp))


def boots(body, top=0.26, t=0.014):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        an = body.J["foot." + L]
        toe = body.J["toe." + L]
        shaft = Inter([Offset(body.shin[s], t), Plane(v(0, 1, 0), top)], 0.004)
        foot = Offset(body.foot[s], t * 0.8)
        sole = Box(an * 0.35 + toe * 0.65 + v(0, -0.088, 0.0), (0.05, 0.016, 0.135), 0.012)
        out.append(Union([shaft, foot, sole], 0.012))
    return Union(out, 0)


def soles(body):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        an = body.J["foot." + L]
        toe = body.J["toe." + L]
        out.append(Box(an * 0.35 + toe * 0.65 + v(0, -0.098, 0.0), (0.054, 0.011, 0.14), 0.008))
    return Union(out, 0)


def gloves(body, t=0.0022, cuff=0.02):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        wr = body.J["hand." + L]
        out.append(Offset(body.hand[s], t))
        out.append(Inter([Offset(body.forearm[s], 0.006), Plane(v(-s, 0, 0), -(wr[0] * s - cuff))], 0.003))
    return Union(out, 0.003)


def knuckles(body, col_t=0.004):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        k = [body.J[f"f_{n}.01.{L}"] for n in ("index", "middle", "ring", "pinky")]
        out.append(Box((k[0] + k[3]) / 2 + v(0, 0.014, 0), (0.012, 0.004, 0.04), 0.004))
    return Union(out, 0)


def pad(c, h, r=0.012, rot=None):
    return Box(c, h, r, rot)


def hair_cap(head, front=1.77, back=1.62, t=0.005, side=1.69):
    """Hair close to the scalp, bounded by a hairline."""
    # the scalp includes the brow of the forehead, which stands proud of
    # the skull ellipsoid
    skull = Union([Ellipsoid(v(0, 1.735, -0.01), (0.084 + t, 0.092 + t, 0.1 + t)),
                   Ellipsoid(v(0, 1.75, 0.07), (0.07 + t, 0.035 + t, 0.035 + t))], 0.02)

    def line(p):
        # hairline height as a function of the angle around the head
        z = p[:, 2]
        x = np.abs(p[:, 0])
        y_line = np.where(z > 0.03, front - (z - 0.03) * 0.2, np.where(z > -0.04, side + (z + 0.04) / 0.07 * (front - side), back))
        y_line = np.where((z > -0.04) & (x > 0.06) & (z < 0.03), side, y_line)
        return (y_line - p[:, 1]).astype(F)
    return Inter([skull, Fn(line)], 0.006)


def clumps(roots, dirs, length, r0=0.011, r1=0.0025, bend=(0, -0.03, 0), k=0.005, seed=0):
    """Hair clumps from root points along directions (tapered tubes)."""
    rng = np.random.default_rng(seed)
    out = []
    for p0, d, L in zip(roots, dirs, length):
        d = np.asarray(d, F) / np.linalg.norm(d)
        p2 = p0 + d * L + np.asarray(bend, F) * L / 0.08 + rng.normal(0, 0.003, 3).astype(F)
        p1 = p0 + d * L * 0.55 + rng.normal(0, 0.002, 3).astype(F)
        out.append(bezier_tube(p0, p1, p2, r0 * rng.uniform(0.85, 1.15), r1, 5))
    return Union(out, k)


SKULL_C = np.array([0, 1.735, -0.01], F)
SKULL_R = np.array([0.084, 0.092, 0.1], F)


def scalp_normal(p):
    g = (p - SKULL_C) / (SKULL_R * SKULL_R)
    return g / np.linalg.norm(g)


def swept(roots, flow, length, r0=0.016, r1=0.004, lift=0.35, sink=0.006, jitter=0.25, seed=0, k=0.006):
    """Sculpted hair clumps that leave the scalp along `flow(p)` (projected
    onto the scalp), lifted by `lift` off it, tapering to a point."""
    rng = np.random.default_rng(seed)
    out = []
    for i, p0 in enumerate(roots):
        n = scalp_normal(p0)
        f = np.asarray(flow(p0), F)
        f = f - n * (f @ n)
        f /= np.linalg.norm(f) + 1e-9
        f = f + rng.normal(0, jitter, 3).astype(F) * 0.5
        f /= np.linalg.norm(f)
        L = length[i] if hasattr(length, "__len__") else length
        L *= rng.uniform(0.85, 1.15)
        a = p0 - n * sink
        m = p0 + f * L * 0.5 + n * (L * lift * 0.6 + 0.004)
        e = p0 + f * L + n * (L * lift - 0.004)
        out.append(bezier_tube(a, m, e, r0 * rng.uniform(0.85, 1.2), r1, 5))
    return Union(out, k)


def lock(a, m, e, n, w0, w1=0.0012, thick=0.45, segs=6):
    """One sculpted lock of hair: a flattened ribbon along a quadratic
    Bezier (a -> m -> e), wide across the scalp, thin along its normal `n`,
    tapering to a sharp tip."""
    pts = [(1 - t) ** 2 * a + 2 * (1 - t) * t * m + t * t * e for t in np.linspace(0, 1, segs + 1)]
    parts = []
    for i in range(segs):
        p0, p1 = pts[i], pts[i + 1]
        d = p1 - p0
        ln = np.linalg.norm(d)
        d = d / (ln + 1e-9)
        sd = np.cross(n, d)
        sd /= np.linalg.norm(sd) + 1e-9
        td = np.cross(d, sd)
        t = (i + 0.5) / segs
        w = w0 + (w1 - w0) * t ** 1.4
        rot = np.stack([sd, td, d], 1).astype(F)
        parts.append(Ellipsoid((p0 + p1) / 2, (w, max(w * thick, 0.0009), ln * 0.75 + w * 0.3), rot))
    return Union(parts, 0.002)


def locks(roots, flow, length, w0=0.017, lift=0.2, sink=0.006, jitter=0.2, seed=0, k=0.008, thick=0.45, curl=0.0):
    """Stylised hair: flattened locks that leave the scalp along `flow(p)`,
    lifted by `lift`, ending in sharp tips (`curl` bends the tip back
    towards the scalp)."""
    rng = np.random.default_rng(seed)
    out = []
    for i, p0 in enumerate(roots):
        n = scalp_normal(p0)
        f = np.asarray(flow(p0), F)
        f = f - n * (f @ n)
        f /= np.linalg.norm(f) + 1e-9
        f = f + rng.normal(0, jitter, 3).astype(F) * 0.5
        f = f - n * (f @ n)
        f /= np.linalg.norm(f)
        L = (length[i] if hasattr(length, "__len__") else length) * rng.uniform(0.85, 1.15)
        a = p0 - n * sink
        m = p0 + f * L * 0.5 + n * (L * lift * 0.7 + 0.005)
        e = p0 + f * L + n * (L * lift * (1 - curl) - 0.006 - curl * 0.01)
        out.append(lock(a, m, e, n, w0 * rng.uniform(0.8, 1.25), thick=thick))
    return Union(out, k)


def hair_mass(front=1.775, back=1.63, t=0.012, side=1.69, top=0.0):
    """The solid volume of a haircut (locks are sculpted into its surface)."""
    skull = Union([Ellipsoid(SKULL_C + v(0, top * 0.5, 0), SKULL_R + np.array([t, t + top, t], F)),
                   Ellipsoid(v(0, 1.75, 0.07), (0.07 + t, 0.035 + t + top * 0.5, 0.035 + t))], 0.02)

    def line(p):
        z = p[:, 2]
        x = np.abs(p[:, 0])
        y_line = np.where(z > 0.03, front - (z - 0.03) * 0.2, np.where(z > -0.04, side + (z + 0.04) / 0.07 * (front - side), back))
        y_line = np.where((z > -0.04) & (x > 0.06) & (z < 0.03), side, y_line)
        return (y_line - p[:, 1]).astype(F)
    return Inter([skull, Fn(line)], 0.01)


def scalp_points(n, y_min, z_min=-1.0, z_max=1.0, seed=0, y_top=1.83):
    """Points on the scalp ellipsoid (for hair roots)."""
    rng = np.random.default_rng(seed)
    c = np.array([0, 1.735, -0.01], F)
    rad = np.array([0.088, 0.096, 0.104], F)
    pts = []
    while len(pts) < n:
        d = rng.normal(size=3)
        d /= np.linalg.norm(d)
        p = c + d * rad
        if p[1] >= y_min and z_min <= p[2] <= z_max:
            pts.append(p.astype(F))
    return np.array(pts)


def rigid(bones, w=None):
    """Weight override: all weight to these bones (blend by `w`)."""
    def f(P, auto, names):
        out = np.zeros_like(auto)
        for bn, ww in zip(bones, w or [1.0 / len(bones)] * len(bones)):
            out[:, names.index(bn)] = ww
        return out
    return f


def blend_auto(bones, amount):
    """Mix the transferred weights with a rigid set (cloth that should not
    stretch with every limb, e.g. coat tails)."""
    def f(P, auto, names):
        r = np.zeros_like(auto)
        for bn in bones:
            r[:, names.index(bn)] = 1.0 / len(bones)
        out = auto * (1 - amount) + r * amount
        return out / out.sum(axis=1, keepdims=True)
    return f


# ---------------------------------------------------------------------------
# regions: fine grids for head and hands

def regions(J, head_lo=-0.13, head_y=1.555, hands=True, base_h=0.0045):
    r = [(np.array([-0.13, head_y, -0.15], F), np.array([0.13, 1.88, 0.15], F), 0.0014, 34000)]
    if hands:
        for s, L in ((1, "L"), (-1, "R")):
            wr = J["hand." + L]
            lo = np.array([min(wr[0] - s * 0.04, wr[0] + s * 0.24), wr[1] - 0.06, wr[2] - 0.075], F)
            hi = np.array([max(wr[0] - s * 0.04, wr[0] + s * 0.24), wr[1] + 0.05, wr[2] + 0.09], F)
            r.append((lo, hi, 0.0022, 3500))
    # the body is seen at distance: fewer triangles here buy the head's
    r.append((None, None, base_h, 28000))
    return r


# ---------------------------------------------------------------------------
# the roster

def kestrel(J):
    body = Body(J, 1.0)
    head = Head(dict(jaw=1.02, chin=1.05, nose=1.05, brow=1.1, eye=0.98))
    orange, dark, cream = 0xD9662A, 0x24262C, 0xB3A994
    L = []
    L.append(Layer("skin", Union([head.skin, Union([body.base], 0)], 0.02), "skin",
                   skin_paint(0xC68E6A, head, 0x2A1B14, stubble=0.35)))
    L.append(Layer("eyes", head.eyes, "eye", eye_paint(head, 0x5A3A22)))
    # textured quiff swept up and back over faded sides
    roots = scalp_points(46, 1.775, -0.08, 0.095, seed=3)
    hair = Union([hair_cap(head, 1.775, 1.63, 0.0025),
                  hair_mass(1.79, 1.7, 0.008, 1.74, 0.012),
                  locks(roots, lambda p: (p[0] * 0.6, 0.35, -1.0), 0.085, 0.02, 0.28, seed=3, k=0.007),
                  locks(scalp_points(14, 1.8, 0.03, 0.1, seed=9), lambda p: (p[0] * 0.5, 0.9, -0.5), 0.065, 0.019, 0.45, seed=9, k=0.007),
                  edge_wisps(1.72, 1.755, seed=3)], 0.008)
    L.append(Layer("hair", hair, "hair", hair_paint(0x2A1B14, 0x6A4A30)))
    # shell jacket: orange, panelled, high collar, cream piping
    jk = jacket(body, 0.013, 0.965, 0.69, 0.004, 0.0018)
    jk = Union([jk, collar(0.065, 0.075, 0.012, 0.012)], 0.008)
    L.append(Layer("jacket", jk, "cloth", painter(orange, 0.75, 0.03, 10, 0.12, 0.35,
                                                  seams=[((0, 1, 0), 1.25), ((1, 0, 0), 0.24), ((-1, 0, 0), 0.24), ((1, 0, 0), 0.46), ((-1, 0, 0), 0.46)],
                                                  stitch=True, extra=blocking(dark))))
    L.append(Layer("yoke", yoke_panel(jk, 0.0006), "cloth", painter(cream, 0.8, 0.02, 10, 0.12, 0.3)))
    L.append(Layer("placket", placket(jk, 0.965, 1.49), "rubber", painter(0x1E1F23, 0.5, 0.02, 20, 0.1, 0.3)))
    L.append(Layer("zip pull", Box(v(0, 1.47, 0.142), (0.004, 0.011, 0.0025), 0.0015, rot_xyz(-0.2, 0, 0)), "metal", painter(0xB8BCC2, 0.25, 0.02, 30, 0.1, 0.1)))
    L.append(Layer("waistband", waistband(body, 0.94, 0.03, 0.019), "cloth", painter(dark, 0.85, 0.02, 20, 0.1, 0.4)))
    L.append(Layer("cuffs", cuffs(body, 0.69, 0.017, 0.026), "rubber", painter(dark, 0.6, 0.04, 40, 0.1, 0.2)))
    L.append(Layer("pants", pants(body, 0.009, 1.0, 0.2), "cloth", painter(0x2F3340, 0.85, 0.06, 40, 0.1, 0.4,
                                                                        seams=[((1, 0, 0), 0.0), ((1, 0, 0), 0.135), ((-1, 0, 0), 0.135)], stitch=True)))
    # thigh pocket and holster strap
    L.append(Layer("pockets", Union([Box(v(s * 0.15, 0.78, 0.01), (0.022, 0.06, 0.05), 0.008) for s in (-1, 1)], 0), "cloth",
                   painter(0x262A35, 0.85, 0.06, 40, 0.1, 0.5, seams=[((0, 1, 0), 0.815)])))
    L.append(Layer("boots", boots(body, 0.25, 0.015), "leather", painter(0x1E1F22, 0.55, 0.06, 50, 0.15, 0.3, wear=0.35, wear_col=0x55575C)))
    L.append(Layer("soles", soles(body), "rubber", painter(0x101012, 0.9, 0.03, 60, 0.0, 0.2)))
    L.append(Layer("gloves", gloves(body, 0.0025, 0.03), "leather", painter(dark, 0.5, 0.05, 80, 0.1, 0.3, wear=0.3)))
    L.append(Layer("belt", Inter([Offset(body.pelvis, 0.018), Plane(v(0, 1, 0), 0.99), Plane(v(0, -1, 0), -0.955)], 0.003), "leather",
                   painter(0x1A1B1E, 0.5, 0.05, 50, 0.1, 0.3, wear=0.3)))
    L.append(Layer("buckle", Box(v(0, 0.972, 0.118), (0.022, 0.016, 0.006), 0.003), "metal", painter(0xB8BCC2, 0.25, 0.04, 60, 0.1, 0.1, wear=0.6)))
    # left shoulder guard (cream, plated)
    sh = J["upper_arm.L"]
    guard = Sub(Ellipsoid(sh + v(0.03, 0.022, 0.0), (0.085, 0.072, 0.08)), Ellipsoid(sh + v(0.02, -0.002, 0.0), (0.075, 0.064, 0.072)), 0.004)
    guard = Inter([guard, Plane(v(0, -1, 0), -(sh[1] - 0.02))], 0.004)
    L.append(Layer("guard", guard, "metal", painter(cream, 0.45, 0.04, 40, 0.15, 0.3, wear=0.5, wear_col=0xFFFFFF,
                                                    seams=[((1, 0, 0), sh[0] + 0.06)])))
    # goggles pushed up on the forehead: a strap hugging the head
    tilt = np.array([0, 1, -0.32], F)
    tilt /= np.linalg.norm(tilt)
    c0 = 1.776
    strap = Inter([Ellipsoid(SKULL_C, SKULL_R + 0.0105), Plane(tilt, c0 * tilt[1] + 0.009), Plane(-tilt, -(c0 * tilt[1] - 0.009))], 0.002)
    frames = Union([Ellipsoid(v(s * 0.034, 1.792, 0.088), (0.026, 0.019, 0.014), rot_xyz(-0.55, 0, s * 0.12)) for s in (-1, 1)]
                   + [Capsule(v(-0.01, 1.795, 0.098), v(0.01, 1.795, 0.098), 0.005)], 0.004)
    L.append(Layer("goggles", Union([strap, frames], 0.004), "rubber", painter(0x1C1D20, 0.5, 0.04, 60, 0.1, 0.2, wear=0.3)))
    L.append(Layer("lenses", Union([Ellipsoid(v(s * 0.034, 1.795, 0.1), (0.02, 0.0145, 0.005), rot_xyz(-0.55, 0, s * 0.12)) for s in (-1, 1)], 0),
                   "metal", painter(0x7A3A10, 0.08, 0.02, 30, 0.3, 0.0, extra=lens_sheen(0xFFB066))))
    # team light: a strip on the back of the collar and the left sleeve
    L.append(Layer("team", Union([Box(v(0, 1.36, -0.125), (0.05, 0.004, 0.006), 0.002),
                                  Box(J["upper_arm.R"] + v(-0.1, 0.045, 0.0), (0.03, 0.004, 0.02), 0.002)], 0), "team", glow_paint((1, 1, 1))))
    return Agent("Kestrel", L, regions(J))


def chain(*fs):
    def f(P, N, c):
        for g in fs:
            c = g(P, N, c)
        return c
    return f


def yoke(col):
    """A V-shaped contrasting panel across the shoulders, continuing as a
    stripe along the top of each sleeve."""
    col = hx(col)

    def f(P, N, c):
        x = np.abs(P[:, 0])
        yb = np.where(x < 0.21, 1.31 + 0.5 * x, 1.443 + 0.004)
        w = smoothstep(yb - 0.0015, yb + 0.0015, P[:, 1])
        # on the sleeves: only a stripe along the top
        w = np.where(x < 0.21, w, w * (1 - smoothstep(0.012, 0.015, P[:, 1] - yb)) * (P[:, 1] - yb > -0.002))
        return c * (1 - w[:, None] * 0.9) + col * (c.mean(1, keepdims=True) / 0.5).clip(0.75, 1.1) * w[:, None] * 0.9
    return f


def zipper(hem):
    def f(P, N, c):
        z = (np.abs(P[:, 0]) < 0.0035) & (P[:, 2] > 0.05) & (P[:, 1] > hem) & (P[:, 1] < 1.5)
        teeth = (np.sin(P[:, 1] * 1800) > 0) & (np.abs(P[:, 0]) < 0.0025)
        cc = np.where(teeth[:, None], np.array([0.62, 0.64, 0.68], F), np.array([0.08, 0.08, 0.09], F))
        return np.where(z[:, None], cc, c)
    return f


def hs(n, o):
    """The half-space n.p >= o (an SDF, negative inside)."""
    n = np.asarray(n, F)
    ln = np.linalg.norm(n)
    return Plane(-n / ln, -o / ln)


def panel(surface, t, regions, k=0.002):
    """A raised panel on `surface` (a garment SDF): the surface offset by
    `t`, clipped to the given half-spaces. Built as its own layer so the
    colour edge is a real edge in the mesh."""
    return Inter([Offset(surface, t), *regions], k)


def recolor(surface, regions, lift=0.0006):
    """The part of a garment inside `regions`, as its own layer (a hair
    proud of it), for a crisp colour change with no geometry step."""
    return Inter([Offset(surface, lift), *regions], 0)


def sleeves_of(surface, x0, lift=0.0006):
    return Union([recolor(surface, [hs((s, 0, 0), x0)], lift) for s in (-1, 1)], 0)


def band_of(surface, y, w, lift=0.0006):
    return recolor(surface, [hs((0, 1, 0), y - w / 2), hs((0, -1, 0), -(y + w / 2))], lift)


def piping(surface, w=0.0018, lift=0.0009, y0=1.0, y1=1.45):
    """Two diagonal accent lines down the front (from the shoulders in
    towards the waist)."""
    out = []
    for sg in (-1, 1):
        n = np.array([sg * 1.0, 0.25, 0], F)
        o = 0.06 + 0.25 * 1.3
        ln = np.linalg.norm(n)
        out.append(recolor(surface, [hs(n, o - w * ln), hs(-n, -(o + w * ln)), hs((0, 0, 1), 0.0),
                                     hs((0, 1, 0), y0), hs((0, -1, 0), -y1)], lift))
    return Union(out, 0)


def yoke_panel(jk, t=0.0025, cuff_x=0.69, sleeve_w=0.014):
    """Shoulder yoke (a V across chest and back) and a stripe along the top
    of each sleeve."""
    v_part = Inter([Offset(jk, t), hs((-0.5, 1, 0), 1.31), hs((0.5, 1, 0), 1.31), hs((-1, 0, 0), -0.21), hs((1, 0, 0), -0.21)], 0.002)
    out = [v_part]
    for sgn in (-1, 1):
        out.append(Inter([Offset(jk, t), hs((0, 1, 0), 1.447), hs((0, -1, 0), -(1.447 + sleeve_w)),
                          hs((sgn, 0, 0), 0.205), hs((-sgn, 0, 0), -cuff_x + 0.01)], 0.002))
    return Union(out, 0.002)


def placket(jk, hem, top=1.5, w=0.007, t=0.0035):
    """The zip placket down the front of a jacket."""
    return Inter([Offset(jk, t), hs((1, 0, 0), -w), hs((-1, 0, 0), -w), hs((0, 0, 1), 0.05), hs((0, 1, 0), hem + 0.004), hs((0, -1, 0), -top)], 0.0015)


def waistband(body, hem, h=0.035, t=0.019):
    return Inter([Offset(body.torso, t), hs((0, 1, 0), hem - 0.004), hs((0, -1, 0), -(hem + h))], 0.003)


def lens_sheen(col):
    col = hx(col)

    def f(P, N, c):
        g = smoothstep(0.2, 0.9, N[:, 1] * 0.7 + 0.3)
        return c * (1 - g[:, None] * 0.6) + col * g[:, None] * 0.6
    return f


def panel_tint(col, ys=(1.25, 1.42)):
    """Contrasting yoke across the shoulders (above y) on the jacket."""
    col = hx(col)

    def f(P, N, c):
        w = smoothstep(ys[1] - 0.002, ys[1] + 0.002, P[:, 1]) * (np.abs(P[:, 0]) < 0.32)
        return c * (1 - w[:, None] * 0.85) + col * w[:, None] * 0.85
    return f



# ---------------------------------------------------------------------------
# more garments

def coat_tails(body, hem=0.98, bottom=0.5, flare=0.05, t=0.012, open_w=0.035):
    """Skirt of a long coat: hangs from the waist, flares out, open at the
    front."""
    J = body.J

    def f(p):
        y = p[:, 1]
        k = np.clip((hem - y) / (hem - bottom), 0, 1)
        # an elliptical tube around the hips that widens downwards
        rx = 0.16 + flare * k + 0.035 * k
        rz = 0.12 + flare * 0.7 * k
        q = np.stack([p[:, 0] / rx, (p[:, 2] + 0.01) / rz], 1)
        r = np.linalg.norm(q, axis=1)
        d = (r - 1) * np.minimum(rx, rz)
        shell = np.abs(d) - t / 2
        shell += 0.0025 * np.sin(np.arctan2(q[:, 1], q[:, 0]) * 9 + fbm(p * 6) * 3) * k
        return shell
    tails = Inter([Fn(f), Plane(v(0, 1, 0), hem + 0.01), Plane(v(0, -1, 0), -bottom)], 0.004)
    tails = Sub(tails, Box(v(0, (hem + bottom) / 2, 0.2), (open_w + 0.02, (hem - bottom) / 2 + 0.05, 0.1), 0.01), 0.006)
    tails.bnd = (v(0, (hem + bottom) / 2, 0), F((hem - bottom) / 2 + 0.3))
    return tails


def hood_up(head, t=0.014):
    # a three-panel hood: the crown peaks a little at the back, where the
    # two side panels meet the centre strip
    outer = Union([Ellipsoid(v(0, 1.735, -0.022), (0.122, 0.135, 0.135)),
                   Ellipsoid(v(0, 1.79, -0.1), (0.07, 0.07, 0.075))], 0.04)
    inner = Ellipsoid(v(0, 1.735, -0.012), (0.106, 0.118, 0.12))
    face = Ellipsoid(v(0, 1.69, 0.12), (0.075, 0.105, 0.09))
    shell = Sub(Sub(outer, inner, 0.004), face, 0.012)
    # a rolled edge round the face opening
    rim = Inter([Sub(Ellipsoid(v(0, 1.69, 0.12), (0.092, 0.122, 0.107)), face, 0.004), Offset(outer, 0.005), Plane(v(0, -1, 0), -1.6)], 0.004)
    shell = Union([shell, rim], 0.006)
    drape = Inter([Cone(v(0, 1.62, -0.03), v(0, 1.47, -0.04), 0.1, 0.15), Plane(v(0, 0, 1), 0.05)], 0.02)
    return Union([Inter([shell, Plane(v(0, -1, 0), -1.6)], 0.01), drape], 0.02)


def hood_down():
    return Union([Torus(v(0, 1.47, -0.07), (0, 1, 0.5), 0.085, 0.03, (1.15, 0.8)),
                  Ellipsoid(v(0, 1.43, -0.13), (0.1, 0.07, 0.04))], 0.02)


def face_mask(head, t=0.006, top=1.69, back=0.0):
    """Covers the lower face, following it."""
    return Inter([Offset(head.skin, t), Plane(v(0, 1, 0), top), Plane(v(0, 0, -1), -back), Plane(v(0, -1, 0), -1.56)], 0.004)


def beard(head, t=0.007, top=1.646):
    """Jaw and chin beard below the cheeks, the mouth left clear."""
    b = Inter([Offset(head.skin, t), Plane(v(0, 1, 0), top), Plane(v(0, 0, -1), -0.01), Plane(v(0, -1, 0), -1.585)], 0.006)
    return Sub(b, Ellipsoid(v(0, 1.632, 0.09), (0.026, 0.011, 0.03)), 0.004)


def visor(head):
    band = Inter([Ellipsoid(v(0, 1.72, 0.0), (0.098, 0.1, 0.112)), Plane(v(0, 1, 0), 1.735), Plane(v(0, -1, 0), -1.698),
                  Plane(v(0, 0, -1), 0.03)], 0.003)
    return band


def beanie():
    cap = Inter([Ellipsoid(SKULL_C + v(0, 0.012, 0), SKULL_R + 0.013), Plane(v(0, -1, -0.25), -(1.75 + 0.25 * -0.0))], 0.006)
    fold = Inter([Ellipsoid(SKULL_C, SKULL_R + 0.018), Plane(v(0, -1, -0.25), -1.75), Plane(v(0, 1, 0.25), 1.78)], 0.004)
    return Union([cap, fold], 0.004)


def scarf(body):
    ring = Torus(v(0, 1.49, -0.005), (0, 1, 0.12), 0.075, 0.028, (1.08, 1.0))
    tail = bezier_tube(v(0.04, 1.47, 0.08), v(0.06, 1.38, 0.13), v(0.05, 1.26, 0.125), 0.025, 0.02, 5)
    return Union([ring, tail], 0.012)


def straps(body, t=0.02, w=0.011, cross=True):
    """Straps that lie on the torso (a slab clipped to just above the
    jacket surface)."""
    out = []
    for s in (-1, 1):
        n = np.array([1, 0, 0.0], F) * s + np.array([0, 0.45, 0], F)
        n /= np.linalg.norm(n)
        o = v(s * 0.07, 1.25, 0) @ n
        slab = Inter([Plane(n, o + w), Plane(-n, -(o - w))], 0)
        out.append(Inter([Offset(body.torso, t), slab, Plane(v(0, -1, 0), -1.02), Plane(v(0, 1, 0), 1.5)], 0.003))
    return Union(out, 0.002)


def pauldron(J, side, scale=1.0):
    L = "L" if side > 0 else "R"
    sh = J["upper_arm." + L]
    g = Sub(Ellipsoid(sh + v(side * 0.03, 0.025, 0.0), np.array([0.088, 0.075, 0.085]) * scale),
            Ellipsoid(sh + v(side * 0.02, 0.0, 0.0), np.array([0.077, 0.066, 0.075]) * scale), 0.004)
    g = Inter([g, Plane(v(0, -1, 0), -(sh[1] - 0.025))], 0.004)
    rim = Inter([Sub(Ellipsoid(sh + v(side * 0.03, 0.02, 0.0), np.array([0.092, 0.06, 0.089]) * scale),
                     Ellipsoid(sh + v(side * 0.03, 0.02, 0.0), np.array([0.084, 0.08, 0.081]) * scale), 0.002),
                 Plane(v(0, -1, 0), -(sh[1] - 0.025)), Plane(v(0, 1, 0), sh[1] - 0.012)], 0.002)
    return Union([g, rim], 0.003)


def gauntlets(body, t=0.013):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        el = body.J["forearm." + L]
        wr = body.J["hand." + L]
        out.append(Inter([Offset(body.forearm[s], t), Plane(v(-s, 0, 0), -(el[0] * s + 0.06)), Plane(v(s, 0, 0), wr[0] * s - 0.005)], 0.004))
    return Union(out, 0)


def gauntlet_lines(body, t=0.0145):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        el = body.J["forearm." + L]
        wr = body.J["hand." + L]
        for z in (0.0,):
            out.append(Inter([Offset(body.forearm[s], t), Plane(v(-s, 0, 0), -(el[0] * s + 0.09)), Plane(v(s, 0, 0), wr[0] * s - 0.03),
                              Plane(v(0, 0, 1), el[2] + 0.004), Plane(v(0, 0, -1), -(el[2] - 0.004)), Plane(v(0, -1, 0), -el[1])], 0.001))
    return Union(out, 0)


def kneepads(body):
    out = []
    for s, L in ((1, "L"), (-1, "R")):
        kn = body.J["shin." + L]
        out.append(Inter([Ellipsoid(kn + v(0, 0.0, 0.035), (0.058, 0.07, 0.05)), Plane(v(0, 0, -1), -(kn[2] + 0.01))], 0.006))
    return Union(out, 0)


def belt(body, y0=0.955, y1=0.99, t=0.018):
    return Inter([Offset(body.torso, t), Plane(v(0, 1, 0), y1), Plane(v(0, -1, 0), -y0)], 0.003)


def edge_wisps(y_lo, y_hi, n=28, seed=0, length=0.032):
    """Small, narrow locks rooted along a haircut's hairline, falling down
    and slightly out: they break up the clean edge of the clump masses."""
    roots = [r for r in scalp_points(n * 6, y_lo, -0.12, 0.1, seed=seed + 7) if r[1] < y_hi][:n]
    if not roots:
        return None
    return locks(roots, lambda p: (p[0] * 2.0, -1.0, p[2] * 1.5), length, w0=0.009, lift=0.12,
                 sink=0.004, jitter=0.35, seed=seed + 7, k=0.004, thick=0.4, curl=0.1)


def hair_style(head, style, seed=0):
    """Common hairstyles: a cap, then sculpted locks (flattened, tapered
    ribbons) along each style's flow, then fine wisps along the hairline."""
    shape = _hair_style(head, style, seed)
    edge = {"crop": (1.74, 1.77), "slick": (1.73, 1.76), "ponytail": (1.71, 1.745),
            "bun": (1.71, 1.745), "long": (1.70, 1.74), "spikes": (1.74, 1.77)}.get(style)
    if shape is None or edge is None:
        return shape
    w = edge_wisps(edge[0], edge[1], seed=seed)
    return shape if w is None else Union([shape, w], 0.004)


def _hair_style(head, style, seed=0):
    def swept(roots, flow, length, r0, r1, lift, seed=0, k=0.01):
        return locks(roots, flow, length, w0=r0 + 0.003, lift=lift + 0.15, seed=seed, k=0.007, thick=0.42, curl=0.15)
    if style == "none":
        return None
    if style == "buzz":
        return hair_cap(head, 1.785, 1.63, 0.0018)
    if style == "crop":
        roots = scalp_points(60, 1.76, -0.09, 0.1, seed=seed)
        return Union([hair_cap(head, 1.78, 1.63, 0.003),
                      swept(roots, lambda p: (p[0] * 0.3, 0.1, 1.0 if p[2] > 0 else -1.0), 0.04, 0.016, 0.006, 0.12, seed=seed, k=0.01)], 0.01)
    if style == "slick":
        roots = scalp_points(64, 1.75, -0.1, 0.1, seed=seed)
        return Union([hair_cap(head, 1.78, 1.64, 0.004),
                      swept(roots, lambda p: (p[0] * 0.25, -0.15, -1.0), 0.075, 0.018, 0.007, 0.08, seed=seed, k=0.012)], 0.012)
    if style == "undercut":
        # shaved sides and back (thick enough to cover the scalp mesh), a
        # solid top mass, and long locks swept over to one side
        shaved = hair_cap(head, 1.742, 1.6, 0.0035, side=1.68)
        top = Inter([hair_mass(1.76, 1.72, 0.009, 1.76, top=0.006), Plane(v(0, 1, 0), 1.765)], 0.01)
        roots = scalp_points(44, 1.77, -0.06, 0.1, seed=seed)
        sweep = locks(roots, lambda p: (1.0, 0.45, -0.25), 0.095, 0.021, 0.32, seed=seed, k=0.007, curl=0.2)
        fringe = locks(scalp_points(10, 1.8, 0.04, 0.1, seed=seed + 1), lambda p: (0.9, 0.2, 0.5), 0.07, 0.019, 0.25, seed=seed + 1, k=0.007, curl=0.3)
        return Union([shaved, top, sweep, fringe], 0.008)
    if style == "mohawk":
        roots = [r for r in scalp_points(200, 1.74, -0.12, 0.1, seed=seed) if abs(r[0]) < 0.022][:36]
        return Union([hair_cap(head, 1.785, 1.64, 0.0012),
                      swept(roots, lambda p: (0.0, 0.9, -0.5), 0.075, 0.018, 0.004, 0.9, seed=seed, k=0.012)], 0.008)
    if style == "ponytail":
        roots = scalp_points(64, 1.73, -0.11, 0.1, seed=seed)
        tie = v(0, 1.765, -0.105)
        tail = Union([bezier_tube(tie, tie + v(0, -0.02, -0.06), tie + v(0, -0.17, -0.07), 0.026, 0.01, 6),
                      bezier_tube(tie + v(0.008, 0, 0), tie + v(0.02, -0.04, -0.05), tie + v(0.015, -0.2, -0.05), 0.016, 0.004, 6),
                      bezier_tube(tie + v(-0.008, 0, 0), tie + v(-0.02, -0.04, -0.05), tie + v(-0.012, -0.19, -0.06), 0.016, 0.004, 6)], 0.01)
        return Union([hair_cap(head, 1.775, 1.66, 0.004),
                      swept(roots, lambda p: tie - p, 0.08, 0.016, 0.008, 0.05, seed=seed, k=0.012), tail], 0.01)
    if style == "bun":
        roots = scalp_points(60, 1.73, -0.11, 0.1, seed=seed)
        top = v(0, 1.84, -0.04)
        bun = Union([Sphere(top, 0.036), Torus(top, (0, 1, 0.3), 0.024, 0.014)], 0.01)
        return Union([hair_cap(head, 1.775, 1.64, 0.004),
                      swept(roots, lambda p: top - p, 0.09, 0.016, 0.008, 0.04, seed=seed, k=0.012), bun], 0.01)
    if style == "long":
        # parted at the middle and swept to the sides and back, clear of the face
        roots = scalp_points(80, 1.72, -0.12, 0.07, seed=seed)
        back = [p for p in scalp_points(40, 1.64, -0.12, -0.03, seed=seed + 1)]
        return Union([hair_cap(head, 1.775, 1.6, 0.005),
                      swept(roots, lambda p: (np.sign(p[0] + 1e-6) * max(abs(p[0]) * 6, 0.6), -0.5, -0.9), 0.11, 0.018, 0.009, 0.08, seed=seed, k=0.014),
                      Union([bezier_tube(p, p + v(p[0] * 0.3, -0.06, -0.03), p + v(p[0] * 0.5, -0.2, -0.04), 0.017, 0.006, 5) for p in back], 0.014)], 0.012)
    if style == "spikes":
        roots = scalp_points(70, 1.775, -0.07, 0.095, seed=seed)
        return Union([hair_cap(head, 1.775, 1.63, 0.0025),
                      swept(roots, lambda p: (p[0] * 0.8, 0.45, -1.0), 0.075, 0.02, 0.007, 0.22, seed=seed, k=0.01)], 0.01)
    raise ValueError(style)


def team_light(J, y=1.36):
    return Union([Box(v(0, y, -0.125), (0.05, 0.004, 0.006), 0.002),
                  Box(J["upper_arm.R"] + v(-0.1, 0.045, 0.0), (0.03, 0.004, 0.02), 0.002)], 0)


def standard(J, female, feat, skin, brow, eyes, hair, hair_c, hair_tip=None, build=1.0, stubble=0.0, freckles=0.0, lip=None, seed=0):
    """Body, head, eyes, hair layers shared by every agent."""
    body = Body(J, build, female)
    head = Head(feat, female)
    L = [Layer("skin", Union([head.skin, body.base], 0.02), "skin", skin_paint(skin, head, brow, lip, stubble=stubble, freckles=freckles, liner=0.6 if female else 0.0)),
         Layer("eyes", head.eyes, "eye", eye_paint(head, eyes))]
    h = hair_style(head, hair, seed)
    if h is not None:
        L.append(Layer("hair", h, "hair", hair_paint(hair_c, hair_tip)))
    return body, head, L


def lower(body, L, pants_c, boot_c, sole_c=0x101012, top=1.0, boot_top=0.25, pads=False, pad_c=0x1C1D20):
    L.append(Layer("pants", pants(body, 0.009, top, boot_top - 0.05), "cloth",
                   painter(pants_c, 0.85, 0.04, 30, 0.1, 0.4, seams=[((1, 0, 0), 0.0), ((1, 0, 0), 0.135), ((-1, 0, 0), 0.135)], stitch=True)))
    L.append(Layer("boots", boots(body, boot_top, 0.015), "leather", painter(boot_c, 0.55, 0.05, 50, 0.15, 0.3, wear=0.35)))
    L.append(Layer("soles", soles(body), "rubber", painter(sole_c, 0.9, 0.03, 60, 0.0, 0.2)))
    if pads:
        L.append(Layer("kneepads", kneepads(body), "rubber", painter(pad_c, 0.5, 0.04, 40, 0.15, 0.3, wear=0.4)))


def moth(J):
    body, head, L = standard(J, True, dict(jaw=0.95, nose=0.9, eye=1.05, cheek=1.1), 0xE8C9B5, 0x9C98A6, 0x7A5CC0, "long", 0xCFCBD6, 0xF4F2F8, lip=0xB98088, seed=11)
    lav, bone = 0x6E6280, 0xD9C9A3
    L.append(Layer("coat", Union([jacket(body, 0.014, 0.96, 0.7, 0.006), coat_tails(body, 0.98, 0.42, 0.07)], 0.01), "cloth",
                   painter(lav, 0.85, 0.035, 14, 0.12, 0.4, seams=[((0, 1, 0), 1.22), ((1, 0, 0), 0.25), ((-1, 0, 0), 0.25)], stitch=True, extra=blocking(0xCDBE9A, side=False, yoke=1.42)),
                   weights=None))
    # hood: panel seams either side of a centre strip, stitched
    L.append(Layer("hood", hood_up(head), "cloth", painter(0x5E5370, 0.9, 0.04, 14, 0.15, 0.5,
                                                          seams=[((1, 0, 0), 0.03), ((-1, 0, 0), 0.03)], stitch=True)))
    # the hair stays inside the hood (strands may frame the face opening)
    for Lr in L:
        if Lr.name == "hair":
            Lr.node = Inter([Lr.node, Union([Ellipsoid(v(0, 1.735, -0.012), (0.104, 0.116, 0.118)), Ellipsoid(v(0, 1.69, 0.12), (0.07, 0.1, 0.085))], 0.01)], 0.004)
    L.append(Layer("mask", face_mask(head, 0.006, 1.685), "leather", painter(bone, 0.45, 0.04, 40, 0.15, 0.3, wear=0.3,
                                                                          seams=[((1, 0, 0), 0.0)])))
    L.append(Layer("maskglow", Inter([Offset(head.skin, 0.0075), Plane(v(0, 1, 0), 1.662), Plane(v(0, -1, 0), -1.656), Plane(v(0, 0, -1), -0.05)], 0.001), "emissive", glow_paint(0xC6A8FF)))
    L.append(Layer("cuffs", cuffs(body, 0.7, 0.018, 0.03), "cloth", painter(bone, 0.8, 0.03, 40, 0.1, 0.3)))
    L.append(Layer("gloves", gloves(body), "leather", painter(0x3A3442, 0.5, 0.05, 80, 0.1, 0.3, wear=0.3)))
    L.append(Layer("belt", belt(body, 0.95, 0.985, 0.022), "leather", painter(bone, 0.5, 0.04, 50, 0.1, 0.3, wear=0.3)))
    lower(body, L, 0x3D3846, 0x2A262E)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Moth", L, regions(J))


def basalt(J):
    body, head, L = standard(J, False, dict(jaw=1.15, chin=1.1, nose=1.1, brow=1.25, eye=0.92, cheek=1.1), 0x5E4636, 0x1A1210, 0x3A2416, "buzz", 0x1A1210, build=1.12, stubble=0.0, seed=21)
    L.append(Layer("beard", beard(head), "hair", hair_paint(0x1A1210, 0x3A2A20, 0.3)))
    char, gun = 0x34363A, 0x5C6068
    # sleeveless armoured vest
    vest = Inter([Offset(Union([body.chest, body.abdomen], 0.05), 0.02), Plane(v(0, -1, 0), -0.98), Plane(v(0, 1, 0), 1.47)], 0.006)
    for sx in (-1, 1):
        vest = Sub(vest, Ellipsoid(v(sx * 0.2, 1.4, -0.03), (0.07, 0.12, 0.12)), 0.012)
    L.append(Layer("vest", vest, "cloth", painter(char, 0.7, 0.04, 20, 0.12, 0.45, seams=[((0, 1, 0), 1.2), ((0, 1, 0), 1.08), ((1, 0, 0), 0.0)], stitch=True, extra=blocking(0x8A3E1C, band=False))))
    plates = Union([Box(v(0, 1.3, 0.13), (0.1, 0.1, 0.02), 0.012, rot_xyz(-0.12, 0, 0)), Box(v(0, 1.3, -0.14), (0.11, 0.11, 0.02), 0.012)], 0)
    L.append(Layer("plates", plates, "metal", painter(gun, 0.4, 0.04, 30, 0.15, 0.3, wear=0.55, wear_col=0xB8BCC2, seams=[((0, 1, 0), 1.3)])))
    L.append(Layer("lava", Union([Box(v(0, 1.3, 0.152), (0.06, 0.004, 0.003), 0.002), Box(v(0, 1.25, 0.15), (0.04, 0.003, 0.003), 0.002)], 0), "emissive", glow_paint(0xFF7A1A)))
    L.append(Layer("pauldrons", Union([pauldron(J, 1, 1.15), pauldron(J, -1, 1.15)], 0), "metal", painter(gun, 0.4, 0.04, 30, 0.15, 0.3, wear=0.55, wear_col=0xB8BCC2)))
    L.append(Layer("gauntlets", gauntlets(body, 0.014), "metal", painter(0x2A2C30, 0.45, 0.04, 30, 0.15, 0.3, wear=0.5, wear_col=0x9AA0A8)))
    L.append(Layer("gauntglow", gauntlet_lines(body), "emissive", glow_paint(0xFF7A1A)))
    L.append(Layer("gloves", gloves(body, 0.003), "leather", painter(0x222326, 0.5, 0.05, 80, 0.1, 0.3, wear=0.3)))
    L.append(Layer("belt", belt(body, 0.95, 0.995, 0.026), "leather", painter(0x2A2622, 0.5, 0.05, 50, 0.1, 0.3, wear=0.35)))
    lower(body, L, 0x45403A, 0x1C1C1E, pads=True)
    L.append(Layer("team", team_light(J, 1.38), "team", glow_paint((1, 1, 1))))
    return Agent("Basalt", L, regions(J))


def juniper(J):
    body, head, L = standard(J, True, dict(jaw=0.92, chin=0.95, nose=0.92, eye=1.06, lips=1.05), 0xF0C8A8, 0x7A3418, 0x3E7A4A, "ponytail", 0x8A3A1E, 0xC0602E, freckles=0.25, lip=0xC07870, seed=31)
    green = 0x2F5A44
    L.append(Layer("jacket", Union([jacket(body, 0.013, 0.95, 0.69, 0.004), coat_tails(body, 0.97, 0.7, 0.03)], 0.01), "cloth",
                   painter(green, 0.8, 0.035, 14, 0.12, 0.4, seams=[((0, 1, 0), 1.25), ((1, 0, 0), 0.24), ((-1, 0, 0), 0.24), ((1, 0, 0), 0.04)], stitch=True,
                           extra=blocking(0x1F3A2C, side=False, yoke=1.42))))
    L.append(Layer("scarf", scarf(body), "cloth", painter(0xE5DCC8, 0.9, 0.05, 30, 0.12, 0.45, extra=knit())))
    L.append(Layer("cuffs", cuffs(body, 0.69, 0.017, 0.026), "leather", painter(0x6A4A2E, 0.6, 0.04, 40, 0.1, 0.3, wear=0.3)))
    L.append(Layer("gloves", gloves(body, 0.0022, 0.02), "leather", painter(0xB8936A, 0.6, 0.05, 80, 0.1, 0.3, wear=0.3)))
    L.append(Layer("belt", belt(body, 0.95, 0.985, 0.02), "leather", painter(0x5A3E2A, 0.5, 0.05, 50, 0.1, 0.3, wear=0.35)))
    L.append(Layer("buckle", Box(v(0, 0.967, 0.114), (0.018, 0.014, 0.006), 0.003), "metal", painter(0xC9A45A, 0.3, 0.04, 60, 0.1, 0.1, wear=0.5)))
    lower(body, L, 0x3B3A35, 0x5A3E2A, boot_top=0.32)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Juniper", L, regions(J))


def wren(J):
    body, head, L = standard(J, True, dict(jaw=0.9, chin=0.92, nose=0.88, eye=1.1, cheek=1.12), 0xA9714E, 0x141012, 0x3A2418, "bun", 0x141012, 0x3A2A24, build=0.94, lip=0x7E3C3A, seed=41)
    yel, navy = 0xF2C230, 0x22304A
    hoodie = jacket(body, 0.016, 0.94, 0.66, 0.01, 0.0024)
    L.append(Layer("hoodie", hoodie, "cloth", painter(yel, 0.9, 0.03, 12, 0.14, 0.45, seams=[((1, 0, 0), 0.24), ((-1, 0, 0), 0.24)], stitch=True,
                                                   extra=blocking(0x22304A, band=False))))
    L.append(Layer("sleeves", sleeves_of(hoodie, 0.3), "cloth", painter(navy, 0.9, 0.03, 12, 0.14, 0.45)))
    L.append(Layer("hood", hood_down(), "cloth", painter(yel, 0.9, 0.03, 12, 0.14, 0.5)))
    L.append(Layer("pocket", Inter([Offset(body.abdomen, 0.026), Plane(v(0, 1, 0), 1.08), Plane(v(0, -1, 0), -0.96), Plane(v(0, 0, -1), -0.05)], 0.004), "cloth",
                   painter(0xE0B02A, 0.9, 0.03, 12, 0.14, 0.5)))
    L.append(Layer("cuffs", cuffs(body, 0.66, 0.02, 0.03), "cloth", painter(navy, 0.9, 0.03, 30, 0.1, 0.3)))
    L.append(Layer("gloves", gloves(body, 0.002, 0.015), "rubber", painter(navy, 0.6, 0.04, 80, 0.1, 0.3)))
    lower(body, L, navy, 0xE6E6E6, 0xD8D8D8, boot_top=0.2, pads=True, pad_c=0x2A2A30)
    L.append(Layer("stripes", Union([Inter([Offset(body.thigh[s], 0.0115), Plane(v(s, 0, 0), s * body.J["thigh." + ("L" if s > 0 else "R")][0] + 0.065),
                                           Plane(v(-s, 0, 0), -(s * body.J["thigh." + ("L" if s > 0 else "R")][0] + 0.05))], 0.002) for s in (-1, 1)], 0), "cloth",
                   painter(0xF2C230, 0.8, 0.02, 30, 0.1, 0.2)))
    L.append(Layer("team", team_light(J, 1.37), "team", glow_paint((1, 1, 1))))
    return Agent("Wren", L, regions(J))


def vex(J):
    body, head, L = standard(J, False, dict(jaw=0.98, chin=1.0, nose=0.95, eye=1.0, cheek=1.05), 0xEBC2A6, 0x2A1838, 0x6A3AA0, "undercut", 0x8E3BD6, 0xD08AFF, seed=51)
    black, mag = 0x1C1B22, 0xE0328A
    jk = jacket(body, 0.012, 0.97, 0.69, 0.002)
    L.append(Layer("jacket", jk, "cloth",
                   painter(black, 0.6, 0.03, 18, 0.12, 0.4, seams=[((0, 1, 0), 1.25), ((1, 0, 0), 0.04), ((-1, 0, 0), 0.04), ((1, 0, 0), 0.3), ((-1, 0, 0), 0.3)], stitch=False, extra=blocking(0xC02A78, side=False))))
    L.append(Layer("piping", piping(jk), "emissive", glow_paint(0xFF3DA8)))
    L.append(Layer("placket", placket(jk, 0.97, 1.49), "rubber", painter(0x2A2733, 0.5, 0.02, 20, 0.1, 0.3)))
    L.append(Layer("collar", collar(0.07, 0.074, 0.011), "cloth", painter(black, 0.6, 0.03, 18, 0.12, 0.4)))
    L.append(Layer("straps", straps(body, 0.02), "leather", painter(0x2A2733, 0.45, 0.04, 40, 0.1, 0.3, wear=0.3)))
    L.append(Layer("core", Sphere(v(0, 1.25, 0.132), 0.014), "emissive", glow_paint(0xFF3DA8)))
    L.append(Layer("visor", visor(head), "emissive", glow_paint(0xFF3DA8)))
    L.append(Layer("visorframe", Inter([Ellipsoid(v(0, 1.72, 0.0), (0.096, 0.098, 0.11)), Plane(v(0, 1, 0), 1.742), Plane(v(0, -1, 0), -1.692)], 0.003), "metal",
                   painter(0x2A2733, 0.3, 0.03, 40, 0.1, 0.2, wear=0.3)))
    L.append(Layer("cuffs", cuffs(body, 0.69, 0.016, 0.024), "rubber", painter(mag, 0.5, 0.03, 40, 0.1, 0.2)))
    L.append(Layer("gloves", gloves(body), "leather", painter(0x111114, 0.4, 0.05, 80, 0.1, 0.3, wear=0.25)))
    lower(body, L, 0x2A2733, 0x18171C)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Vex", L, regions(J))


def cinder(J):
    body, head, L = standard(J, False, dict(jaw=1.08, chin=1.05, nose=1.05, brow=1.15, eye=0.96), 0x8C5A3C, 0x2A1810, 0x8A3A16, "mohawk", 0xD8431E, 0xFFB040, seed=61)
    red = 0x7A1F1A
    jk = jacket(body, 0.014, 0.96, 0.66, 0.004)
    L.append(Layer("jacket", jk, "leather",
                   painter(red, 0.55, 0.04, 20, 0.15, 0.4, wear=0.35, wear_col=0xB84A30, seams=[((0, 1, 0), 1.24), ((1, 0, 0), 0.05), ((-1, 0, 0), 0.05)], stitch=True, extra=blocking(0x2A2222, band=False, yoke=1.41))))
    L.append(Layer("sleeves", sleeves_of(jk, 0.24), "leather", painter(0x2A2222, 0.55, 0.04, 20, 0.15, 0.4, wear=0.3, wear_col=0x5A4A44)))
    L.append(Layer("collar", collar(0.05, 0.078, 0.012, 0.02), "leather", painter(0x2A2222, 0.6, 0.04, 30, 0.1, 0.3)))
    L.append(Layer("mask", face_mask(head, 0.007, 1.675), "cloth", painter(0x2C2626, 0.9, 0.05, 30, 0.12, 0.4, extra=knit())))
    L.append(Layer("pauldron", pauldron(J, -1, 1.05), "metal", painter(0x3A3434, 0.4, 0.04, 30, 0.15, 0.3, wear=0.6, wear_col=0xA08070)))
    L.append(Layer("gauntlets", gauntlets(body, 0.013), "metal", painter(0x2A2424, 0.45, 0.04, 30, 0.15, 0.3, wear=0.5, wear_col=0x8A7060)))
    L.append(Layer("gauntglow", gauntlet_lines(body), "emissive", glow_paint(0xFF5A1F)))
    L.append(Layer("gloves", gloves(body), "leather", painter(0x2A2222, 0.5, 0.05, 80, 0.1, 0.3, wear=0.3)))
    L.append(Layer("belt", belt(body, 0.95, 0.985, 0.02), "leather", painter(0x1E1A1A, 0.5, 0.05, 50, 0.1, 0.3, wear=0.35)))
    lower(body, L, 0x262222, 0x1A1717)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Cinder", L, regions(J))


def halcyon(J):
    body, head, L = standard(J, True, dict(jaw=0.95, chin=1.0, nose=0.95, eye=1.02, cheek=1.15, lips=1.08), 0x6E5444, 0xD0D4DA, 0x3AA0A8, "long", 0xE6E8EC, 0xFFFFFF, lip=0x6A3A34, seed=71)
    white, teal = 0xE8EAEC, 0x2E7F86
    coat = Union([jacket(body, 0.014, 0.97, 0.69, 0.006), coat_tails(body, 0.99, 0.38, 0.08)], 0.01)
    col = collar(0.085, 0.078, 0.012, 0.016)
    L.append(Layer("coat", coat, "cloth",
                   painter(white, 0.75, 0.025, 14, 0.1, 0.35, seams=[((0, 1, 0), 1.24), ((1, 0, 0), 0.03), ((-1, 0, 0), 0.03)], stitch=True, extra=blocking(0x2E7F86, band=False))))
    L.append(Layer("sleeves", sleeves_of(coat, 0.25), "cloth", painter(teal, 0.75, 0.025, 14, 0.1, 0.35)))
    L.append(Layer("hem band", band_of(coat, 0.6, 0.014), "cloth", painter(teal, 0.75, 0.025, 14, 0.1, 0.35)))
    L.append(Layer("collar", col, "cloth", painter(white, 0.75, 0.025, 14, 0.1, 0.35)))
    L.append(Layer("collar band", band_of(col, 1.53, 0.01), "cloth", painter(teal, 0.75, 0.025, 14, 0.1, 0.35)))
    L.append(Layer("cuffs", cuffs(body, 0.69, 0.018, 0.028), "metal", painter(0x2E9AA3, 0.35, 0.03, 40, 0.1, 0.2, wear=0.4)))
    L.append(Layer("gloves", gloves(body), "leather", painter(0x2E3438, 0.5, 0.05, 80, 0.1, 0.3, wear=0.25)))
    L.append(Layer("sash", belt(body, 0.95, 0.99, 0.024), "cloth", painter(teal, 0.8, 0.04, 30, 0.1, 0.35)))
    L.append(Layer("pendant", Union([Torus(v(0, 1.38, 0.135), (0, 0, 1), 0.012, 0.003), Sphere(v(0, 1.38, 0.135), 0.007)], 0.002), "emissive", glow_paint(0x6FF0FF)))
    lower(body, L, 0x30383D, 0x23282B, boot_top=0.3)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Halcyon", L, regions(J))


def rook(J):
    body, head, L = standard(J, False, dict(jaw=1.12, chin=1.08, nose=1.12, brow=1.2, eye=0.9), 0xD9AE90, 0x4A3526, 0x506A80, "crop", 0x4A3526, build=1.05, stubble=0.0, seed=81)
    L.append(Layer("beard", beard(head, 0.009), "hair", hair_paint(0x4A3526, 0x7A5A44, 0.3)))
    L.append(Layer("beanie", beanie(), "cloth", painter(0x2B2E30, 0.95, 0.05, 30, 0.12, 0.4, extra=knit())))
    olive = 0x4F5A3A
    L.append(Layer("jacket", jacket(body, 0.015, 0.94, 0.68, 0.008), "cloth",
                   painter(olive, 0.85, 0.035, 16, 0.12, 0.45, seams=[((0, 1, 0), 1.25), ((1, 0, 0), 0.0), ((1, 0, 0), 0.24), ((-1, 0, 0), 0.24)], stitch=True,
                           extra=blocking(0x363D28, band=False, yoke=1.4))))
    L.append(Layer("pockets", Union([Box(v(s * 0.075, 1.31, 0.125), (0.045, 0.05, 0.016), 0.008, rot_xyz(-0.15, 0, 0)) for s in (-1, 1)], 0), "cloth",
                   painter(0x46512F, 0.85, 0.04, 16, 0.12, 0.5, seams=[((0, 1, 0), 1.335)], stitch=True)))
    L.append(Layer("collar", collar(0.045, 0.08, 0.013, 0.03), "cloth", painter(0x3C4630, 0.85, 0.04, 16, 0.12, 0.4)))
    L.append(Layer("pauldron", pauldron(J, 1, 1.0), "metal", painter(0x2B2E30, 0.5, 0.04, 30, 0.15, 0.3, wear=0.5, wear_col=0x8A8E90)))
    L.append(Layer("gloves", gloves(body, 0.003, 0.03), "leather", painter(0x3C3328, 0.6, 0.05, 80, 0.1, 0.3, wear=0.35)))
    L.append(Layer("belt", belt(body, 0.94, 0.98, 0.026), "leather", painter(0x3A2E22, 0.6, 0.05, 50, 0.1, 0.3, wear=0.4)))
    L.append(Layer("pouches", Union([Box(v(s * 0.1, 0.955, 0.1), (0.022, 0.028, 0.02), 0.006) for s in (-1, 1)] + [Box(v(0.15, 0.95, 0.0), (0.02, 0.03, 0.03), 0.006)], 0), "cloth",
                   painter(0x46512F, 0.85, 0.04, 16, 0.12, 0.5, seams=[((0, 1, 0), 0.97)])))
    lower(body, L, 0x5C5446, 0x3A2E22, boot_top=0.3, pads=True, pad_c=0x2B2E30)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Rook", L, regions(J))


def sable(J):
    body, head, L = standard(J, True, dict(jaw=0.92, chin=0.98, nose=0.92, eye=1.04, cheek=1.12), 0xF2D3C2, 0x0E0E10, 0x7A4A2A, "slick", 0x0E0E10, 0x3A3A44, lip=0x7A2A30, seed=91)
    black, gold = 0x141416, 0xC9A34A
    coat = Union([jacket(body, 0.013, 0.97, 0.69, 0.003), coat_tails(body, 0.985, 0.4, 0.05, open_w=0.05)], 0.01)
    col = collar(0.09, 0.08, 0.012, 0.024)
    L.append(Layer("coat", coat, "cloth",
                   painter(black, 0.55, 0.03, 18, 0.12, 0.4, seams=[((0, 1, 0), 1.24), ((1, 0, 0), 0.05), ((-1, 0, 0), 0.05)], stitch=False, extra=blocking(0xC9A34A, side=False))))
    L.append(Layer("hem trim", band_of(coat, 0.425, 0.012), "metal", painter(gold, 0.3, 0.03, 40, 0.1, 0.2, wear=0.4)))
    L.append(Layer("piping", piping(coat, 0.0016), "metal", painter(gold, 0.3, 0.03, 40, 0.1, 0.2, wear=0.4)))
    L.append(Layer("collar", col, "cloth", painter(black, 0.55, 0.03, 18, 0.12, 0.4)))
    L.append(Layer("collar trim", band_of(col, 1.555, 0.008), "metal", painter(gold, 0.3, 0.03, 40, 0.1, 0.2, wear=0.4)))
    mask = face_mask(head, 0.0055, 1.672)
    L.append(Layer("mask", mask, "metal", painter(0x1C1C20, 0.3, 0.03, 40, 0.15, 0.3, wear=0.3)))
    L.append(Layer("mask line", recolor(mask, [hs((0, 1, 0), 1.6435), hs((0, -1, 0), -1.6465)], 0.0008), "metal", painter(gold, 0.3, 0.03, 40, 0.1, 0.2)))
    L.append(Layer("cuffs", cuffs(body, 0.69, 0.016, 0.026), "metal", painter(gold, 0.3, 0.03, 40, 0.1, 0.2, wear=0.5)))
    L.append(Layer("gloves", gloves(body), "leather", painter(black, 0.35, 0.05, 80, 0.1, 0.3, wear=0.2)))
    L.append(Layer("belt", belt(body, 0.95, 0.985, 0.022), "leather", painter(0x1E1E22, 0.4, 0.05, 50, 0.1, 0.3, wear=0.3)))
    lower(body, L, 0x1C1C20, 0x0E0E10, boot_top=0.36)
    L.append(Layer("team", team_light(J), "team", glow_paint((1, 1, 1))))
    return Agent("Sable", L, regions(J))


def knit():
    """Soft ribbing (1 cm period: the mesh can carry it)."""
    def f(P, N, c):
        k = 0.93 + 0.07 * np.sin(P[:, 0] * 620 + np.sin(P[:, 1] * 80) * 2)
        return c * k[:, None]
    return f


def sleeve_color(col, x0):
    col = hx(col)

    def f(P, N, c):
        w = smoothstep(x0 - 0.002, x0 + 0.002, np.abs(P[:, 0]))
        return c * (1 - w[:, None]) + col * w[:, None] * (c.mean(1, keepdims=True) / (np.mean(c, 1, keepdims=True) + 1e-6))
    return f


def trim_band(col, y, w):
    col = hx(col)

    def f(P, N, c):
        b = 1 - smoothstep(w * 0.5, w * 0.5 + 0.001, np.abs(P[:, 1] - y))
        return c * (1 - b[:, None]) + col * b[:, None]
    return f


def panel_lines(col):
    """Thin accent lines (piping) along a few seams."""
    col = hx(col)

    def f(P, N, c):
        x = np.abs(P[:, 0])
        line = (1 - smoothstep(0.001, 0.0022, np.abs(x - 0.06 - (1.3 - P[:, 1]) * 0.25))) * (P[:, 1] > 1.0) * (P[:, 1] < 1.45) * (P[:, 2] > 0)
        return c * (1 - line[:, None]) + col * line[:, None]
    return f


ROSTER = {"Kestrel": kestrel, "Moth": moth, "Basalt": basalt, "Juniper": juniper, "Wren": wren,
          "Vex": vex, "Cinder": cinder, "Halcyon": halcyon, "Rook": rook, "Sable": sable}


# heroic proportions: the head (and all it wears) a little larger than the
# mannequin's, blending in over the neck
HEAD_K = 1.075
HEAD_C = np.array([0.0, 1.53, 0.0], F)


def head_warp(P):
    """Output-space points -> design-space points, and the local scale."""
    w = smoothstep(1.47, 1.56, P[:, 1])[:, None]
    k = 1 + (HEAD_K - 1) * w
    return HEAD_C + (P - HEAD_C) / k, k[:, 0]


class Warped(Node):
    def __init__(self, inner):
        self.inner = inner
        self.bnd = None
        if inner.bnd is not None:
            c, R = inner.bnd
            w = smoothstep(1.47, 1.56, np.array([c[1]], F))[0]
            k = 1 + (HEAD_K - 1) * w
            self.bnd = ((HEAD_C + (np.asarray(c, F) - HEAD_C) * k).astype(F), F(R * HEAD_K + 0.03))

    def eval(self, p):
        q, k = head_warp(p)
        return (self.inner(q) * k).astype(F)


def warp_paint(paint):
    def f(P, N, AO, CAV):
        q, _ = head_warp(P)
        return paint(q, N, AO, CAV)
    return f


def make(name, mann_path):
    J = joints(mann_path)
    a = ROSTER[name](J)
    for L in a.layers:
        L.node = Warped(L.node)
        L.paint = warp_paint(L.paint)
    # the fine head region grows with the head
    lo, hi, h, n = a.regions[0]
    a.regions[0] = (np.array([lo[0] * HEAD_K, lo[1], lo[2] * HEAD_K], F), np.array([hi[0] * HEAD_K, HEAD_C[1] + (hi[1] - HEAD_C[1]) * HEAD_K, hi[2] * HEAD_K], F), h, n)
    return a
