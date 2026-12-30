"""Painted raymarched views of an agent (fast look-dev, no meshing).
    look.py <mannequin.glb> <out_dir> <Agent> [views]"""
import sys, time
import numpy as np
import designs
from build import gradient, ambient, cavity
from preview import png
from sdf import F, v


def shade(agent, P, N, fwd):
    idx = agent.classify(P)
    AO = ambient(agent.field, P, N)
    CAV = cavity(agent.field, P, N)
    col = np.zeros((len(P), 3), F)
    rough = np.zeros(len(P), F)
    glow = np.zeros(len(P), bool)
    for i, L in enumerate(agent.layers):
        s = idx == i
        if s.any():
            c, r = L.paint(P[s], N[s], AO[s], CAV[s])
            col[s] = c
            rough[s] = r
            glow[s] = L.material in ("emissive", "team")
    Ld = np.array([-0.45, 0.65, 0.62], F); Ld /= np.linalg.norm(Ld)
    diff = np.clip(N @ Ld, 0, 1)
    hvec = Ld - fwd; hvec /= np.linalg.norm(hvec)
    spec = np.clip(N @ hvec, 0, 1) ** (2 + (1 - rough) * 60) * (1 - rough) * 0.6
    sky = 0.35 + 0.2 * N[:, 1]
    out = col * (sky + 0.9 * diff)[:, None] + spec[:, None]
    rim = np.clip(1 - np.abs(N @ fwd), 0, 1) ** 4 * 0.15
    out += rim[:, None]
    out[glow] = col[glow] * 1.2
    return out


def view(agent, path, center, half_h, yaw, w, h):
    cy, sy = np.cos(yaw), np.sin(yaw)
    fwd = np.array([-sy, 0, -cy], F)
    right = np.array([cy, 0, -sy], F)
    up = np.array([0, 1, 0], F)
    half_w = half_h * w / h
    X, Y = np.meshgrid((np.arange(w) + 0.5) / w * 2 - 1, 1 - (np.arange(h) + 0.5) / h * 2)
    o = center[None] + (X.reshape(-1, 1) * half_w) * right + (Y.reshape(-1, 1) * half_h) * up - fwd * 1.5
    t = np.zeros(len(o), F); alive = np.ones(len(o), bool); hit = np.zeros(len(o), bool)
    for _ in range(200):
        ids = np.nonzero(alive)[0]
        if not len(ids): break
        d = agent.field(o[ids] + t[ids, None] * fwd)
        t[ids] += d * 0.85
        hh = d < 1.5e-4
        hit[ids[hh]] = True
        alive[ids[hh | (t[ids] > 3)]] = False
    img = np.tile(np.array([0.13, 0.14, 0.16], F), (len(o), 1))
    ids = np.nonzero(hit)[0]
    P = o[ids] + t[ids, None] * fwd
    N = gradient(agent.field, P)
    img[ids] = shade(agent, P, N, fwd)
    png(path, img.reshape(h, w, 3) ** (1 / 2.2))


if __name__ == "__main__":
    mann, out, name = sys.argv[1:4]
    which = sys.argv[4] if len(sys.argv) > 4 else "all"
    t0 = time.time()
    ag = designs.make(name, mann)
    n = name.lower()
    if which in ("all", "face"):
        view(ag, f"{out}/{n}_face.png", v(0, 1.71, 0), 0.15, 0.45, 420, 440)
    if which in ("all", "body"):
        view(ag, f"{out}/{n}_front.png", v(0, 0.93, 0), 0.97, 0.0, 380, 380)
        view(ag, f"{out}/{n}_34.png", v(0.15, 0.93, 0), 0.97, 0.75, 380, 380)
        view(ag, f"{out}/{n}_back.png", v(0, 0.93, 0), 0.97, 3.14159, 380, 380)
    if which in ("all", "torso"):
        view(ag, f"{out}/{n}_torso.png", v(0, 1.35, 0), 0.4, 0.5, 440, 440)
    print("took", round(time.time() - t0), "s")
