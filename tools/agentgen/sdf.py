"""Signed distance fields for sculpting the agents.

Points are (N, 3) float32 arrays in the mannequin's bind space: metres,
Y up, the body faces +Z, its left is +X, T-pose.

Every node is a callable p -> d. Leaves carry a bounding sphere: far from
it they return the sphere's distance (a lower bound, exact enough away from
the surface), so big scenes stay cheap.
"""
import numpy as np

F = np.float32


def v(*a):
    return np.array(a, F)


BAND = 0.1


def _enclose(bs):
    """Sphere enclosing spheres (c, R) (not minimal, cheap)."""
    if any(b is None for b in bs):
        return None
    cs = np.array([b[0] for b in bs], F)
    lo = np.min(cs - np.array([[b[1]] for b in bs], F), axis=0)
    hi = np.max(cs + np.array([[b[1]] for b in bs], F), axis=0)
    c = (lo + hi) / 2
    R = max(np.linalg.norm(b[0] - c) + b[1] for b in bs)
    return (c.astype(F), F(R))


class Node:
    bnd = None  # (centre, radius) enclosing the shape, or None

    def __call__(self, p):
        if self.bnd is None or len(p) < 64:
            return self.eval(p)
        c, R = self.bnd
        dc = np.linalg.norm(p - c, axis=1) - R
        near = dc < BAND
        if near.all():
            return self.eval(p)
        out = dc.astype(F)
        if near.any():
            out[near] = self.eval(p[near])
        return out

    def eval(self, p):
        raise NotImplementedError

    # composition sugar
    def __or__(self, o):
        return Union([self, o], 0)

    def __sub__(self, o):
        return Sub(self, o, 0)


class Leaf(Node):
    """A primitive with a bounding sphere (centre c, radius R)."""

    def __init__(self, c, R):
        self.c = np.asarray(c, F)
        self.R = F(R)

    def exact(self, p):
        raise NotImplementedError

    @property
    def bnd(self):
        return (self.c, self.R)

    def eval(self, p):
        return self.exact(p)


class Sphere(Leaf):
    def __init__(self, c, r):
        super().__init__(c, r)
        self.r = F(r)

    def exact(self, p):
        return np.linalg.norm(p - self.c, axis=1) - self.r


class Ellipsoid(Leaf):
    def __init__(self, c, radii, rot=None):
        radii = np.asarray(radii, F)
        super().__init__(c, radii.max())
        self.r = radii
        self.rot = None if rot is None else np.asarray(rot, F)

    def exact(self, p):
        q = p - self.c
        if self.rot is not None:
            q = q @ self.rot
        k0 = np.linalg.norm(q / self.r, axis=1)
        k1 = np.linalg.norm(q / (self.r * self.r), axis=1)
        return (k0 * (k0 - 1) / np.maximum(k1, 1e-9)).astype(F)


class Capsule(Leaf):
    def __init__(self, a, b, r):
        a = np.asarray(a, F)
        b = np.asarray(b, F)
        super().__init__((a + b) / 2, np.linalg.norm(b - a) / 2 + r)
        self.a, self.b, self.r = a, b, F(r)

    def exact(self, p):
        pa = p - self.a
        ba = self.b - self.a
        h = np.clip(pa @ ba / max(ba @ ba, 1e-12), 0, 1)
        return np.linalg.norm(pa - h[:, None] * ba, axis=1) - self.r


class Cone(Leaf):
    """Round cone: spheres of radius ra at a and rb at b, hulled."""

    def __init__(self, a, b, ra, rb):
        a = np.asarray(a, F)
        b = np.asarray(b, F)
        super().__init__((a + b) / 2, np.linalg.norm(b - a) / 2 + max(ra, rb))
        self.a, self.b, self.ra, self.rb = a, b, F(ra), F(rb)

    def exact(self, p):
        # iq's round cone, arbitrary endpoints
        ba = self.b - self.a
        l2 = ba @ ba
        rr = self.ra - self.rb
        a2 = l2 - rr * rr
        il2 = 1.0 / l2
        pa = p - self.a
        y = pa @ ba
        z = y - l2
        xv = pa * l2 - y[:, None] * ba
        x2 = np.sum(xv * xv, axis=1)
        y2 = y * y * l2
        z2 = z * z * l2
        k = np.sign(rr) * rr * rr * x2
        d = np.where(
            np.sign(z) * a2 * z2 > k,
            np.sqrt(x2 + z2) * il2 - self.rb,
            np.where(
                np.sign(y) * a2 * y2 < k,
                np.sqrt(x2 + y2) * il2 - self.ra,
                (np.sqrt(x2 * a2 * il2) + y * rr) * il2 - self.ra,
            ),
        )
        return d.astype(F)


class Box(Leaf):
    """Rounded box: centre c, half extents h, corner radius r, optional
    rotation (columns are the box's axes in world space)."""

    def __init__(self, c, h, r=0.0, rot=None):
        h = np.asarray(h, F)
        super().__init__(c, np.linalg.norm(h))
        self.h, self.r = h, F(r)
        self.rot = None if rot is None else np.asarray(rot, F)

    def exact(self, p):
        q = p - self.c
        if self.rot is not None:
            q = q @ self.rot
        q = np.abs(q) - (self.h - self.r)
        return (np.linalg.norm(np.maximum(q, 0), axis=1) + np.minimum(q.max(axis=1), 0) - self.r).astype(F)


class Torus(Leaf):
    """Ring of major radius R around axis `n` through c, tube radius r;
    the ring can be squashed into an ellipse by `scale` (in the plane)."""

    def __init__(self, c, n, R, r, scale=(1, 1)):
        super().__init__(c, R * max(scale) + r)
        n = np.asarray(n, F)
        n = n / np.linalg.norm(n)
        t = np.cross(n, [0, 0, 1] if abs(n[2]) < 0.9 else [1, 0, 0]).astype(F)
        t /= np.linalg.norm(t)
        self.basis = np.stack([t, np.cross(n, t), n], axis=1).astype(F)
        self.Rr, self.r, self.sc = F(R), F(r), np.asarray(scale, F)

    def exact(self, p):
        q = (p - self.c) @ self.basis
        xy = q[:, :2] / self.sc
        ring = np.linalg.norm(xy, axis=1) - self.Rr
        return np.sqrt(ring * ring + q[:, 2] ** 2) - self.r


class Plane(Node):
    """Half-space: negative on the side opposite the normal (n·p < o)."""

    def __init__(self, n, o):
        n = np.asarray(n, F)
        self.n = n / np.linalg.norm(n)
        self.o = F(o)

    def eval(self, p):
        return p @ self.n - self.o


class Fn(Node):
    def __init__(self, f):
        self.f = f

    def eval(self, p):
        return self.f(p).astype(F)


def smin(a, b, k):
    if k <= 0:
        return np.minimum(a, b)
    h = np.clip(0.5 + 0.5 * (b - a) / k, 0, 1)
    return (b * (1 - h) + a * h - k * h * (1 - h)).astype(F)


def smax(a, b, k):
    return -smin(-a, -b, k)


class Union(Node):
    def __init__(self, parts, k=0.0):
        self.parts, self.k = list(parts), F(k)
        self.bnd = _enclose([q.bnd for q in self.parts])

    def eval(self, p):
        d = self.parts[0](p)
        for q in self.parts[1:]:
            d = smin(d, q(p), self.k)
        return d


class Sub(Node):
    def __init__(self, a, b, k=0.0):
        self.a, self.b, self.k = a, b, F(k)
        self.bnd = a.bnd

    def eval(self, p):
        return smax(self.a(p), -self.b(p), self.k)


class Inter(Node):
    def __init__(self, parts, k=0.0):
        self.parts, self.k = list(parts), F(k)
        bs = [q.bnd for q in self.parts if q.bnd is not None]
        self.bnd = min(bs, key=lambda b: b[1]) if bs else None

    def eval(self, p):
        d = self.parts[0](p)
        for q in self.parts[1:]:
            d = smax(d, q(p), self.k)
        return d


class Translate(Node):
    """A shape moved by t."""

    def __init__(self, a, t):
        self.a, self.t = a, np.asarray(t, F)
        self.bnd = None if a.bnd is None else (a.bnd[0] + self.t, a.bnd[1])

    def eval(self, p):
        return self.a(p - self.t)


class Offset(Node):
    """Grow (r > 0) or shrink a shape; r may be a function of p."""

    def __init__(self, a, r):
        self.a, self.r = a, r
        rr = 0.02 if callable(r) else float(r)
        self.bnd = None if a.bnd is None else (a.bnd[0], F(a.bnd[1] + max(rr, 0)))

    def eval(self, p):
        r = self.r(p) if callable(self.r) else self.r
        return (self.a(p) - r).astype(F)


class Shell(Node):
    """A layer of thickness t over the outside of `a` (clothing)."""

    def __init__(self, a, t, inset=0.0):
        self.a, self.t, self.inset = a, t, inset
        self.bnd = None if a.bnd is None else (a.bnd[0], F(a.bnd[1] + t))

    def eval(self, p):
        d = self.a(p) + self.inset
        return (np.abs(d - self.t / 2) - self.t / 2).astype(F)


class Displace(Node):
    def __init__(self, a, f):
        self.a, self.f = a, f
        self.bnd = None if a.bnd is None else (a.bnd[0], F(a.bnd[1] + 0.01))

    def eval(self, p):
        return (self.a(p) + self.f(p)).astype(F)


# ---------------------------------------------------------------------------
# noise (value noise, deterministic) for folds and paint

def _hash(i):
    i = (i.astype(np.int64) * 0x9E3779B1) & 0xFFFFFFFF
    i ^= i >> 15
    i = (i * 0x85EBCA77) & 0xFFFFFFFF
    i ^= i >> 13
    return (i & 0xFFFF).astype(F) / F(65535)


def vnoise(p):
    """3D value noise in [0, 1]."""
    i = np.floor(p).astype(np.int64)
    f = (p - i).astype(F)
    u = f * f * (3 - 2 * f)
    out = np.zeros(len(p), F)
    for dx in (0, 1):
        for dy in (0, 1):
            for dz in (0, 1):
                h = _hash(i[:, 0] + dx + 57 * (i[:, 1] + dy) + 113 * (i[:, 2] + dz))
                w = (u[:, 0] if dx else 1 - u[:, 0]) * (u[:, 1] if dy else 1 - u[:, 1]) * (u[:, 2] if dz else 1 - u[:, 2])
                out += h * w
    return out


def fbm(p, octaves=4):
    s, a, tot = 0.0, 0.5, 0.0
    q = p.copy()
    for _ in range(octaves):
        s = s + a * vnoise(q)
        tot += a
        q = q * 2.03 + 17.1
        a *= 0.5
    return (s / tot).astype(F)


def rot_to(axis_from, axis_to):
    """Rotation matrix taking unit vector a to b (columns in world space
    when used as `q = (p - c) @ R`)."""
    a = np.asarray(axis_from, F) / np.linalg.norm(axis_from)
    b = np.asarray(axis_to, F) / np.linalg.norm(axis_to)
    vv = np.cross(a, b)
    c = a @ b
    if np.linalg.norm(vv) < 1e-6:
        return np.eye(3, dtype=F) if c > 0 else -np.eye(3, dtype=F)
    vx = np.array([[0, -vv[2], vv[1]], [vv[2], 0, -vv[0]], [-vv[1], vv[0], 0]], F)
    return (np.eye(3) + vx + vx @ vx / (1 + c)).astype(F)


def rot_xyz(rx=0.0, ry=0.0, rz=0.0):
    cx, sx = np.cos(rx), np.sin(rx)
    cy, sy = np.cos(ry), np.sin(ry)
    cz, sz = np.cos(rz), np.sin(rz)
    X = np.array([[1, 0, 0], [0, cx, -sx], [0, sx, cx]])
    Y = np.array([[cy, 0, sy], [0, 1, 0], [-sy, 0, cy]])
    Z = np.array([[cz, -sz, 0], [sz, cz, 0], [0, 0, 1]])
    return (Z @ Y @ X).astype(F)


def bezier_tube(p0, p1, p2, r0, r1, segs=6):
    """A tapered tube along a quadratic Bezier (hair clumps, straps)."""
    p0, p1, p2 = (np.asarray(x, F) for x in (p0, p1, p2))
    pts = [(1 - t) ** 2 * p0 + 2 * (1 - t) * t * p1 + t * t * p2 for t in np.linspace(0, 1, segs + 1)]
    rs = np.linspace(r0, r1, segs + 1)
    return Union([Cone(pts[i], pts[i + 1], rs[i], rs[i + 1]) for i in range(segs)], 0)
