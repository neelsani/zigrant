"""Raymarched previews of a sculpt (no game needed): PNG out."""
import struct, zlib
import numpy as np
from sdf import F


def png(path, img):
    img = (np.clip(img, 0, 1) * 255).astype(np.uint8)
    h, w, _ = img.shape
    raw = b"".join(b"\0" + img[y].tobytes() for y in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))


def scene_eval(layers, p):
    d = np.full(len(p), 1e9, F)
    idx = np.zeros(len(p), np.int32)
    for i, (_, node, _) in enumerate(layers):
        di = node(p)
        better = di < d
        d = np.where(better, di, d)
        idx[better] = i
    return d, idx


def render(layers, path, center, half_h, yaw=0.0, w=360, h=480, pitch=0.0):
    """Orthographic view of a box of half height `half_h` around `center`,
    turned by `yaw` (0 = from the front)."""
    cy, sy = np.cos(yaw), np.sin(yaw)
    cp, sp = np.cos(pitch), np.sin(pitch)
    fwd = np.array([-sy * cp, -sp, -cy * cp], F)  # camera looks along fwd
    right = np.array([cy, 0, -sy], F)
    up = np.cross(right, fwd)
    half_w = half_h * w / h
    xs = (np.arange(w) + 0.5) / w * 2 - 1
    ys = 1 - (np.arange(h) + 0.5) / h * 2
    X, Y = np.meshgrid(xs * half_w, ys * half_h)
    o = center[None, :] + X.reshape(-1, 1) * right + Y.reshape(-1, 1) * up - fwd * 1.5
    t = np.zeros(len(o), F)
    alive = np.ones(len(o), bool)
    hit = np.zeros(len(o), bool)
    for _ in range(160):
        ids = np.nonzero(alive)[0]
        if len(ids) == 0:
            break
        d, _ = scene_eval(layers, o[ids] + t[ids, None] * fwd)
        t[ids] += d * 0.9
        h_ = d < 2e-4
        hit[ids[h_]] = True
        alive[ids[h_ | (t[ids] > 3.0)]] = False
    img = np.zeros((len(o), 3), F) + np.array([0.16, 0.17, 0.19], F)
    ids = np.nonzero(hit)[0]
    if len(ids):
        p = o[ids] + t[ids, None] * fwd
        e = 4e-4
        n = np.stack([scene_eval(layers, p + np.array(dv, F))[0] - scene_eval(layers, p - np.array(dv, F))[0] for dv in ((e, 0, 0), (0, e, 0), (0, 0, e))], 1)
        n /= np.linalg.norm(n, axis=1, keepdims=True) + 1e-9
        _, li = scene_eval(layers, p)
        col = np.array([layers[i][2] for i in range(len(layers))], F)[li]
        L = np.array([-0.5, 0.7, 0.6], F)
        L /= np.linalg.norm(L)
        diff = np.clip(n @ L, 0, 1)
        # cheap AO from the field
        ao = np.ones(len(p), F)
        for k, hh in enumerate((0.004, 0.012, 0.03)):
            dd, _ = scene_eval(layers, p + n * hh)
            ao -= (hh - np.clip(dd, 0, hh)) / hh * (0.5 ** k) * 0.45
        rim = np.clip(1 - np.abs(n @ fwd), 0, 1) ** 3
        sh = col * (0.25 + 0.85 * diff[:, None]) * np.clip(ao, 0.2, 1)[:, None] + rim[:, None] * 0.12
        img[ids] = sh
    png(path, img.reshape(h, w, 3) ** (1 / 2.2))
