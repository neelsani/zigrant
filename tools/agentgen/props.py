"""Sculpted static props for the first-person view: each of Zigrant's own
weapon models with the gloved hands that hold it, in gun space (faces -Z,
y up, the grip at the origin; see models.zig gunInfo).

    props.py <out_dir> [names]
"""
import sys, time
import numpy as np
import glb
from build import Layer, extract, decimate, cut_layers, gradient, ambient, cavity, MATERIALS, POS_C, smoothstep
from sdf import F, v, Sphere, Ellipsoid, Capsule, Cone, Box, Torus, Union, Sub, Inter, Plane, Offset, Displace, fbm, vnoise, rot_xyz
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


def rifle_hands():
    """Right hand on the pistol grip (index along the receiver), left hand
    under the handguard at z -0.33, thumb over the left side."""
    g = rot_xyz(0.28, 0, 0)
    palm_r = Ellipsoid(v(0.026, -0.045, 0.03), (0.022, 0.05, 0.032), g)
    back_r = Ellipsoid(v(0.022, -0.04, 0.055), (0.028, 0.052, 0.022), g)
    fingers_r = []
    for i, y in enumerate((-0.03, -0.054, -0.076)):
        z = 0.012 + (y + 0.03) * -0.28
        fingers_r.append(finger(v(0.03, y, z + 0.012), v(0.022, y - 0.004, z - 0.026), v(-0.014, y - 0.006, z - 0.03), 0.0105 - i * 0.0006, 0.0085 - i * 0.0006))
    index_r = finger(v(0.03, 0.0, 0.03), v(0.026, 0.01, -0.01), v(0.026, 0.016, -0.05), 0.0098, 0.0082)
    thumb_r = finger(v(-0.006, -0.012, 0.05), v(-0.022, 0.0, 0.03), v(-0.026, 0.012, 0.0), 0.012, 0.0095)
    web_r = Ellipsoid(v(0.004, -0.008, 0.045), (0.02, 0.014, 0.018), g)
    right = Union([palm_r, back_r, web_r, *fingers_r, index_r, thumb_r], 0.008)
    # left: palm under the guard, fingers wrapping up its right side
    zc = -0.33
    palm_l = Ellipsoid(v(-0.012, -0.012, zc + 0.01), (0.03, 0.016, 0.045), rot_xyz(0, 0.25, 0.35))
    fingers_l = []
    for i, dz in enumerate((-0.03, -0.008, 0.014, 0.034)):
        r0 = 0.0102 - 0.0009 * abs(i - 1.2)
        fingers_l.append(finger(v(0.012, -0.028, zc + dz), v(0.034, -0.002, zc + dz - 0.004), v(0.032, 0.024, zc + dz - 0.006), r0, r0 * 0.82))
    thumb_l = finger(v(-0.03, -0.012, zc + 0.03), v(-0.034, 0.02, zc + 0.0), v(-0.03, 0.04, zc - 0.03), 0.0115, 0.009)
    left = Union([palm_l, *fingers_l, thumb_l], 0.008)
    cuffs = Union([Capsule(v(0.03, -0.075, 0.09), v(0.035, -0.09, 0.15), 0.034), Capsule(v(-0.045, -0.035, zc + 0.05), v(-0.07, -0.06, zc + 0.11), 0.034)], 0.004)
    return right, left, cuffs


def halberd():
    """Zigrant's rifle: a slab receiver with a chamfered spine, a cream
    polymer handguard with angled vent slots, a skeleton stock, a long
    accent light-line, and a squared muzzle shroud."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    recv = Box(v(0, 0.05, -0.07), (0.0225, 0.042, 0.17), 0.005)
    for sx in (-1, 1):  # chamfered spine
        recv = Sub(recv, Box(v(sx * 0.026, 0.094, -0.07), (0.012, 0.012, 0.2), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
    recv = Sub(recv, Box(v(0.023, 0.055, -0.04), (0.004, 0.009, 0.032), 0.002), 0.0015)  # ejection port
    recv = Sub(recv, Box(v(0, 0.012, -0.13), (0.017, 0.012, 0.03), 0.003), 0.002)  # magwell mouth
    mag = Union([Box(v(0, -0.04, -0.135), (0.013, 0.05, 0.026), 0.005, rot_xyz(-0.18, 0, 0)),
                 Box(v(0, -0.098, -0.123), (0.0145, 0.012, 0.03), 0.005, rot_xyz(-0.18, 0, 0))], 0.004)
    for i in range(3):  # ribs on the mag
        mag = Sub(mag, Box(v(0, -0.02 - i * 0.022, -0.137 + i * 0.004), (0.016, 0.0018, 0.022), 0.001, rot_xyz(-0.18, 0, 0)), 0.001)
    guard = Box(v(0, 0.056, -0.36), (0.026, 0.034, 0.125), 0.009)
    for sx in (-1, 1):
        guard = Sub(guard, Box(v(sx * 0.03, 0.09, -0.36), (0.014, 0.014, 0.14), 0, rot_xyz(0, 0, sx * 0.785)), 0.003)
        for i in range(5):  # angled vent slots
            guard = Sub(guard, Box(v(sx * 0.026, 0.06, -0.29 - i * 0.034), (0.006, 0.014, 0.0045), 0.002, rot_xyz(0.5, 0, 0)), 0.0015)
    rail = Box(v(0, 0.097, -0.19), (0.011, 0.005, 0.26), 0.0015)
    for i in range(13):
        rail = Sub(rail, Box(v(0, 0.1035, -0.42 + i * 0.04), (0.013, 0.003, 0.0085), 0.0012), 0.001)
    barrel = Cone(v(0, 0.054, -0.48), v(0, 0.054, -0.6), 0.0105, 0.0095)
    shroud = Sub(Box(v(0, 0.054, -0.625), (0.017, 0.017, 0.035), 0.004), Capsule(v(0, 0.054, -0.7), v(0, 0.054, -0.6), 0.0065), 0.001)
    for sx in (-1, 1):
        shroud = Sub(shroud, Box(v(sx * 0.018, 0.054, -0.63), (0.004, 0.008, 0.02), 0.002), 0.001)
    grip = Box(v(0, -0.05, 0.012), (0.0155, 0.052, 0.022), 0.008, rot_xyz(0.28, 0, 0))
    gripsides = Union([Inter([Offset(grip, 0.0008), hs((sx, 0, 0), 0.01), hs((0, 1, 0), -0.09), hs((0, -1, 0), 0.0)], 0.001) for sx in (-1, 1)], 0)
    gripsides = Displace(gripsides, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    guardt = Sub(Box(v(0, 0.0, -0.03), (0.008, 0.017, 0.032), 0.008), Box(v(0, 0.002, -0.028), (0.01, 0.012, 0.025), 0.006), 0.002)
    guardt = Inter([guardt, hs((0, -1, 0), -0.014)], 0.001)
    trigger = Capsule(v(0, 0.01, -0.024), v(0, -0.006, -0.028), 0.0028)
    # skeleton stock: a frame with a cut-out and a rubber butt pad
    stock = Union([Box(v(0, 0.05, 0.13), (0.018, 0.022, 0.04), 0.006),
                   Box(v(0, 0.04, 0.215), (0.017, 0.05, 0.06), 0.01, rot_xyz(0.1, 0, 0))], 0.008)
    stock = Sub(stock, Box(v(0, 0.035, 0.215), (0.03, 0.028, 0.034), 0.012, rot_xyz(0.1, 0, 0)), 0.003)
    butt = Box(v(0, 0.035, 0.281), (0.019, 0.054, 0.008), 0.005, rot_xyz(0.1, 0, 0))
    sights = Union([Box(v(0, 0.113, -0.02), (0.012, 0.012, 0.016), 0.003),
                    Box(v(0, 0.113, -0.4), (0.008, 0.014, 0.006), 0.002)], 0)
    sights = Sub(sights, Union([Capsule(v(0, 0.12, -0.05), v(0, 0.12, 0.01), 0.006), Box(v(0, 0.126, -0.4), (0.003, 0.012, 0.01))], 0), 0.001)
    light = Union([Inter([Offset(recv, 0.0004), hs((0, 1, 0), 0.03), hs((0, -1, 0), -0.034), hs((0, 0, 1), -0.2), hs((0, 0, -1), 0.03)], 0),
                   Inter([Offset(guard, 0.0004), hs((0, 1, 0), 0.038), hs((0, -1, 0), -0.042), hs((0, 0, 1), -0.47), hs((0, 0, -1), 0.25)], 0)], 0)
    return [
        Layer("receiver", Union([recv, stock], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("guard", guard, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("steel", Union([barrel, shroud, rail, sights], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([mag, grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_halberd():
    right, left, cuffs = rifle_hands()
    L = halberd() + glove_layers(right, left, cuffs)
    return Prop("halberd", L, (-0.1, -0.16, -0.67), (0.1, 0.16, 0.3), 0.0007, 130000)


def smg_hands(zc):
    """Right hand on the grip; left hand round a vertical foregrip at z zc."""
    right, _, _ = rifle_hands()
    # left: fist round a vertical post (post axis y, at x 0, z zc)
    fingers = []
    for i, y in enumerate((-0.03, -0.052, -0.074, -0.094)):
        r0 = 0.0102 - 0.0008 * abs(i - 1.2)
        fingers.append(finger(v(-0.026, y, zc + 0.012), v(-0.006, y - 0.002, zc - 0.026), v(0.02, y - 0.003, zc - 0.012), r0, r0 * 0.82))
    palm = Ellipsoid(v(-0.026, -0.06, zc + 0.008), (0.02, 0.05, 0.028), rot_xyz(0, 0.2, 0))
    thumb = finger(v(-0.022, -0.02, zc + 0.03), v(-0.004, -0.012, zc + 0.026), v(0.016, -0.014, zc + 0.012), 0.0115, 0.009)
    left = Union([palm, *fingers, thumb], 0.008)
    cuffs = Union([Capsule(v(0.03, -0.075, 0.09), v(0.035, -0.09, 0.15), 0.034), Capsule(v(-0.05, -0.08, zc + 0.05), v(-0.075, -0.1, zc + 0.11), 0.034)], 0.004)
    return right, left, cuffs


def vesper():
    """Zigrant's SMG: a short slab body with a raked front, a ribbed top
    shroud over the barrel, a vertical foregrip, a folding wire stock and a
    light-line down the shroud."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    body = Box(v(0, 0.04, -0.1), (0.022, 0.04, 0.15), 0.006)
    body = Sub(body, Box(v(0, 0.03, -0.27), (0.03, 0.06, 0.05), 0, rot_xyz(0.55, 0, 0)), 0.003)  # raked front
    for sx in (-1, 1):
        body = Sub(body, Box(v(sx * 0.025, 0.08, -0.1), (0.01, 0.01, 0.17), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
    body = Sub(body, Box(v(0.022, 0.048, -0.07), (0.004, 0.008, 0.026), 0.002), 0.0015)  # port
    shroud = Box(v(0, 0.084, -0.2), (0.016, 0.012, 0.2), 0.006)
    for i in range(9):
        shroud = Sub(shroud, Box(v(0, 0.097, -0.36 + i * 0.03), (0.02, 0.003, 0.007), 0.0015), 0.001)
    barrel = Cone(v(0, 0.052, -0.26), v(0, 0.052, -0.5), 0.0105, 0.0105)
    muzzle = Sub(Box(v(0, 0.052, -0.48), (0.014, 0.014, 0.025), 0.004), Capsule(v(0, 0.052, -0.55), v(0, 0.052, -0.46), 0.006), 0.001)
    mag = Union([Box(v(0, -0.06, -0.11), (0.012, 0.075, 0.018), 0.005, rot_xyz(-0.08, 0, 0)),
                 Box(v(0, -0.135, -0.104), (0.0135, 0.01, 0.021), 0.004, rot_xyz(-0.08, 0, 0))], 0.004)
    fgrip = Union([Capsule(v(0, 0.0, -0.22), v(0, -0.1, -0.215), 0.0135), Box(v(0, -0.108, -0.215), (0.016, 0.006, 0.018), 0.004)], 0.004)
    for i in range(4):
        fgrip = Sub(fgrip, Box(v(0, -0.028 - i * 0.02, -0.233), (0.02, 0.0028, 0.004), 0.001), 0.0008)
    grip = Box(v(0, -0.05, 0.012), (0.0155, 0.052, 0.022), 0.008, rot_xyz(0.28, 0, 0))
    gripsides = Union([Inter([Offset(grip, 0.0008), hs((sx, 0, 0), 0.01), hs((0, 1, 0), -0.09), hs((0, -1, 0), 0.0)], 0.001) for sx in (-1, 1)], 0)
    gripsides = Displace(gripsides, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    guardt = Sub(Box(v(0, 0.0, -0.03), (0.008, 0.017, 0.032), 0.008), Box(v(0, 0.002, -0.028), (0.01, 0.012, 0.025), 0.006), 0.002)
    guardt = Inter([guardt, hs((0, -1, 0), -0.014)], 0.001)
    trigger = Capsule(v(0, 0.01, -0.024), v(0, -0.006, -0.028), 0.0028)
    # wire stock: two struts and a pad
    stock = Union([Capsule(v(sx * 0.014, 0.06, 0.05), v(sx * 0.014, 0.05, 0.22), 0.0045) for sx in (-1, 1)] +
                  [Capsule(v(sx * 0.014, 0.02, 0.05), v(sx * 0.014, 0.0, 0.22), 0.004) for sx in (-1, 1)], 0.002)
    pad = Box(v(0, 0.03, 0.228), (0.019, 0.045, 0.008), 0.005)
    sights = Union([Box(v(0, 0.098, -0.03), (0.011, 0.009, 0.014), 0.003), Box(v(0, 0.1, -0.38), (0.007, 0.012, 0.005), 0.002)], 0)
    sights = Sub(sights, Union([Capsule(v(0, 0.104, -0.06), v(0, 0.104, 0.0), 0.0055), Box(v(0, 0.11, -0.38), (0.0028, 0.01, 0.01))], 0), 0.001)
    light = Inter([Offset(shroud, 0.0004), hs((0, 1, 0), 0.08), hs((0, -1, 0), -0.084), hs((0, 0, 1), -0.38), hs((0, 0, -1), 0.06)], 0)
    return [
        Layer("body", body, "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("shroud", shroud, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("steel", Union([barrel, muzzle, stock, sights], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([mag, grip, guardt, fgrip, pad], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_vesper():
    right, left, cuffs = smg_hands(-0.215)
    L = vesper() + glove_layers(right, left, cuffs)
    return Prop("vesper", L, (-0.1, -0.2, -0.53), (0.1, 0.14, 0.25), 0.0007, 110000)


def barrel_hands(zc, y, r):
    """Right hand on the grip; left hand wrapped round a barrel (axis z) of
    radius r at height y: palm under it, fingers curling up the right side,
    the thumb along the left."""
    right, _, _ = rifle_hands()
    R = r + 0.0095  # finger centreline radius
    palm = Ellipsoid(v(-0.006, y - r - 0.014, zc + 0.01), (0.028, 0.014, 0.042), rot_xyz(0, 0.2, 0.25))
    fingers = []
    for i, dz in enumerate((-0.03, -0.008, 0.014, 0.034)):
        r0 = 0.0102 - 0.0009 * abs(i - 1.2)
        a0, a1, a2 = -1.9, -0.9, 0.1  # angles round the barrel (0 = right side, +up)
        pts = [v(np.cos(a) * R, y + np.sin(a) * R, zc + dz - k * 0.003) for k, a in enumerate((a0, a1, a2))]
        fingers.append(finger(pts[0], pts[1], pts[2], r0, r0 * 0.82))
    ta = [np.pi + 0.9, np.pi + 0.25]
    thumb = finger(v(np.cos(ta[0]) * R, y + np.sin(ta[0]) * R, zc + 0.03), v(np.cos(ta[1]) * R, y + np.sin(ta[1]) * R, zc + 0.0),
                   v(np.cos(ta[1]) * R, y + np.sin(ta[1]) * R + 0.004, zc - 0.03), 0.0115, 0.009)
    left = Union([palm, *fingers, thumb], 0.008)
    cuffs = Union([Capsule(v(0.03, -0.075, 0.09), v(0.035, -0.09, 0.15), 0.034),
                   Capsule(v(-0.03, y - r - 0.04, zc + 0.05), v(-0.055, y - r - 0.065, zc + 0.11), 0.034)], 0.004)
    return right, left, cuffs


def pump_hands(zc, dy=0.0):
    """Right hand on the grip; left hand cupping the pump from below
    (`dy` raises it for a higher fore-end)."""
    right, _, _ = rifle_hands()
    zc0 = zc
    palm = Ellipsoid(v(-0.01, -0.02, zc + 0.01), (0.03, 0.017, 0.045), rot_xyz(0, 0.25, 0.35))
    fingers = []
    for i, dz in enumerate((-0.03, -0.008, 0.014, 0.034)):
        r0 = 0.0102 - 0.0009 * abs(i - 1.2)
        fingers.append(finger(v(0.014, -0.034, zc + dz), v(0.032, -0.01, zc + dz - 0.004), v(0.03, 0.014, zc + dz - 0.006), r0, r0 * 0.82))
    thumb = finger(v(-0.03, -0.02, zc + 0.03), v(-0.033, 0.006, zc), v(-0.028, 0.024, zc - 0.03), 0.0115, 0.009)
    left = Union([palm, *fingers, thumb], 0.008)
    cuffs_l = Capsule(v(-0.045, -0.045, zc + 0.05), v(-0.07, -0.07, zc + 0.11), 0.034)
    if dy:
        from sdf import Translate
        left, cuffs_l = Translate(left, v(0, dy, 0)), Translate(cuffs_l, v(0, dy, 0))
    cuffs = Union([Capsule(v(0.03, -0.075, 0.09), v(0.035, -0.09, 0.15), 0.034), cuffs_l], 0.004)
    return right, left, cuffs


def breaker():
    """Zigrant's pump shotgun: a squared receiver, a cream heat shield with
    round vents over the barrel, a tube magazine below it, a grooved pump,
    a solid stock with a rubber pad and a bead sight on a vented rib."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    recv = Box(v(0, 0.035, -0.08), (0.024, 0.04, 0.15), 0.006)
    for sx in (-1, 1):
        recv = Sub(recv, Box(v(sx * 0.027, 0.075, -0.08), (0.011, 0.011, 0.17), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
    recv = Sub(recv, Box(v(0.024, 0.03, -0.1), (0.004, 0.012, 0.04), 0.003), 0.0015)  # loading port
    barrel = Cone(v(0, 0.052, -0.22), v(0, 0.052, -0.66), 0.0125, 0.0125)
    bore = Capsule(v(0, 0.052, -0.68), v(0, 0.052, -0.62), 0.0085)
    shield = Sub(Box(v(0, 0.06, -0.4), (0.019, 0.013, 0.15), 0.008), Capsule(v(0, 0.052, -0.6), v(0, 0.052, -0.2), 0.013), 0.002)
    shield = Inter([shield, hs((0, 1, 0), 0.054)], 0.002)
    for i in range(6):
        for sx in (-1, 1):
            shield = Sub(shield, Capsule(v(sx * 0.03, 0.064, -0.29 - i * 0.042), v(sx * 0.008, 0.064, -0.29 - i * 0.042), 0.0055), 0.0012)
    rib = Box(v(0, 0.078, -0.4), (0.004, 0.003, 0.25), 0.001)
    tube = Cone(v(0, 0.022, -0.2), v(0, 0.022, -0.6), 0.0115, 0.0115)
    cap = Sphere(v(0, 0.022, -0.605), 0.0125)
    pump = Box(v(0, 0.02, -0.36), (0.02, 0.022, 0.075), 0.01)
    for i in range(7):
        for sx in (-1, 1):
            pump = Sub(pump, Box(v(sx * 0.021, 0.018, -0.31 - i * 0.017), (0.004, 0.016, 0.0028), 0.0012, rot_xyz(0, sx * 0.3, 0)), 0.0008)
    grip = Box(v(0, -0.05, 0.012), (0.0155, 0.052, 0.022), 0.008, rot_xyz(0.28, 0, 0))
    gripsides = Union([Inter([Offset(grip, 0.0008), hs((sx, 0, 0), 0.01), hs((0, 1, 0), -0.09), hs((0, -1, 0), 0.0)], 0.001) for sx in (-1, 1)], 0)
    gripsides = Displace(gripsides, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    guardt = Sub(Box(v(0, 0.0, -0.03), (0.008, 0.017, 0.032), 0.008), Box(v(0, 0.002, -0.028), (0.01, 0.012, 0.025), 0.006), 0.002)
    guardt = Inter([guardt, hs((0, -1, 0), -0.014)], 0.001)
    trigger = Capsule(v(0, 0.01, -0.024), v(0, -0.006, -0.028), 0.0028)
    stock = Union([Box(v(0, 0.04, 0.12), (0.019, 0.03, 0.05), 0.008),
                   Box(v(0, 0.03, 0.22), (0.02, 0.048, 0.06), 0.012, rot_xyz(0.12, 0, 0))], 0.012)
    stock = Sub(stock, Box(v(0, 0.02, 0.21), (0.03, 0.018, 0.03), 0.01, rot_xyz(0.12, 0, 0)), 0.003)
    butt = Box(v(0, 0.026, 0.284), (0.021, 0.052, 0.008), 0.005, rot_xyz(0.12, 0, 0))
    bead = Sphere(v(0, 0.085, -0.645), 0.0028)
    rear = Sub(Box(v(0, 0.082, -0.03), (0.01, 0.007, 0.01), 0.002), Box(v(0, 0.088, -0.03), (0.0025, 0.006, 0.02)), 0.0008)
    light = Inter([Offset(recv, 0.0004), hs((0, 1, 0), 0.012), hs((0, -1, 0), -0.016), hs((0, 0, 1), -0.21), hs((0, 0, -1), 0.04)], 0)
    return [
        Layer("receiver", Union([recv, stock], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("shield", shield, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("steel", Union([barrel, tube, cap, rib, rear], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("bore", Sub(Sphere(v(0, 0.052, -0.66), 0.0001), bore), "rubber", painter(0x050505, 0.9, 0, 1, 0, 0)),
        Layer("polymer", Union([pump, grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("bead", bead, "emissive", glow_paint(0xFFB040)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_breaker():
    right, left, cuffs = pump_hands(-0.36)
    L = breaker() + glove_layers(right, left, cuffs)
    return Prop("breaker", L, (-0.1, -0.16, -0.69), (0.1, 0.14, 0.3), 0.0008, 120000)


def longshot():
    """Zigrant's heavy sniper: a long chassis with a chamfered fore-end, a
    squared barrel shroud with side ports, a large scope with a cyan lens
    ring and turrets, a thumbhole stock with a cheek riser."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    chassis = Box(v(0, 0.04, -0.17), (0.025, 0.038, 0.24), 0.006)
    for sx in (-1, 1):
        chassis = Sub(chassis, Box(v(sx * 0.028, 0.078, -0.17), (0.012, 0.012, 0.26), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
        chassis = Sub(chassis, Box(v(sx * 0.028, 0.004, -0.3), (0.01, 0.01, 0.12), 0, rot_xyz(0, 0, -sx * 0.785)), 0.002)
    for i in range(4):  # lightening slots in the fore-end
        for sx in (-1, 1):
            chassis = Sub(chassis, Box(v(sx * 0.025, 0.035, -0.26 - i * 0.04), (0.004, 0.012, 0.012), 0.004), 0.0015)
    fore = Box(v(0, 0.045, -0.47), (0.022, 0.028, 0.07), 0.008)
    barrel = Cone(v(0, 0.05, -0.4), v(0, 0.05, -0.92), 0.012, 0.011)
    shroud = Sub(Box(v(0, 0.05, -0.95), (0.02, 0.02, 0.045), 0.005), Capsule(v(0, 0.05, -1.02), v(0, 0.05, -0.92), 0.007), 0.001)
    for i in range(3):
        for sx in (-1, 1):
            shroud = Sub(shroud, Box(v(sx * 0.021, 0.05, -0.93 - i * 0.022), (0.005, 0.009, 0.0055), 0.002), 0.001)
    # scope on rings
    sc_y, sc_z = 0.125, -0.1
    tube = Cone(v(0, sc_y, sc_z + 0.12), v(0, sc_y, sc_z - 0.12), 0.017, 0.017)
    bell_r = Cone(v(0, sc_y, sc_z + 0.12), v(0, sc_y, sc_z + 0.16), 0.019, 0.021)
    bell_f = Cone(v(0, sc_y, sc_z - 0.12), v(0, sc_y, sc_z - 0.2), 0.019, 0.027)
    scope = Union([tube, bell_r, bell_f], 0.006)
    scope = Sub(scope, Capsule(v(0, sc_y, sc_z - 0.21), v(0, sc_y, sc_z - 0.19), 0.023), 0.002)
    turrets = Union([Cone(v(0, sc_y, sc_z), v(0, sc_y + 0.028, sc_z), 0.011, 0.011), Cone(v(0, sc_y, sc_z), v(0.028, sc_y, sc_z), 0.011, 0.011)], 0.003)
    # turret caps stand clear of the tube so their colour edge is clean
    turrets = Union([Cone(v(0, sc_y + 0.017, sc_z), v(0, sc_y + 0.029, sc_z), 0.0115, 0.0105),
                     Cone(v(0.017, sc_y, sc_z), v(0.029, sc_y, sc_z), 0.0115, 0.0105)], 0.0)
    turret_base = Union([Cone(v(0, sc_y, sc_z), v(0, sc_y + 0.018, sc_z), 0.0095, 0.0095),
                         Cone(v(0, sc_y, sc_z), v(0.018, sc_y, sc_z), 0.0095, 0.0095)], 0.003)
    rings = Union([Box(v(0, 0.098, sc_z + z), (0.016, 0.022, 0.008), 0.004) for z in (-0.07, 0.07)], 0)
    lens = Inter([Sphere(v(0, sc_y, sc_z - 0.17), 0.026), hs((0, 0, 1), 0.0) if False else hs((0, 0, -1), -(sc_z - 0.19) - 0.002 - 0.0)], 0)
    lens = Inter([Cone(v(0, sc_y, sc_z - 0.19), v(0, sc_y, sc_z - 0.2), 0.022, 0.022), Cone(v(0, sc_y, sc_z - 0.19), v(0, sc_y, sc_z - 0.2), 0.022, 0.022)], 0)
    lensring = Sub(Cone(v(0, sc_y, sc_z - 0.198), v(0, sc_y, sc_z - 0.202), 0.0262, 0.0262), Capsule(v(0, sc_y, sc_z - 0.25), v(0, sc_y, sc_z - 0.15), 0.0232), 0)
    mag = Union([Box(v(0, -0.03, -0.12), (0.016, 0.04, 0.034), 0.005)], 0)
    grip = Box(v(0, -0.05, 0.012), (0.0155, 0.052, 0.022), 0.008, rot_xyz(0.28, 0, 0))
    gripsides = Union([Inter([Offset(grip, 0.0008), hs((sx, 0, 0), 0.01), hs((0, 1, 0), -0.09), hs((0, -1, 0), 0.0)], 0.001) for sx in (-1, 1)], 0)
    gripsides = Displace(gripsides, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    guardt = Sub(Box(v(0, 0.0, -0.03), (0.008, 0.017, 0.032), 0.008), Box(v(0, 0.002, -0.028), (0.01, 0.012, 0.025), 0.006), 0.002)
    guardt = Inter([guardt, hs((0, -1, 0), -0.014)], 0.001)
    trigger = Capsule(v(0, 0.01, -0.024), v(0, -0.006, -0.028), 0.0028)
    stock = Union([Box(v(0, 0.035, 0.12), (0.02, 0.035, 0.05), 0.008),
                   Box(v(0, 0.02, 0.24), (0.02, 0.06, 0.075), 0.012, rot_xyz(0.08, 0, 0))], 0.012)
    stock = Sub(stock, Box(v(0, 0.005, 0.165), (0.03, 0.03, 0.03), 0.014, rot_xyz(0.28, 0, 0)), 0.003)  # thumbhole
    riser = Box(v(0, 0.088, 0.24), (0.016, 0.012, 0.06), 0.006)
    butt = Box(v(0, 0.018, 0.317), (0.021, 0.064, 0.008), 0.005, rot_xyz(0.08, 0, 0))
    light = Union([Inter([Offset(chassis, 0.0004), hs((0, 1, 0), 0.048), hs((0, -1, 0), -0.052), hs((0, 0, 1), -0.4), hs((0, 0, -1), 0.04)], 0)], 0)
    return [
        Layer("chassis", Union([chassis, stock], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("fore", Union([fore, riser], 0), "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("scope", Union([scope, rings, turret_base], 0.003), "metal", painter(0x33363C, 0.35, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("turrets", turrets, "metal", painter(cream, 0.45, 0.02, 30, 0.1, 0.3)),
        Layer("steel", Union([barrel, shroud], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([mag, grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("lens", lens, "eye", painter(0x0E2A3A, 0.05, 0.0, 1, 0, 0)),
        Layer("lens ring", lensring, "emissive", glow_paint(0x46E0FF)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_longshot():
    right, left, cuffs = pump_hands(-0.42)
    L = longshot() + glove_layers(right, left, cuffs)
    return Prop("longshot", L, (-0.1, -0.16, -1.01), (0.1, 0.17, 0.33), 0.0009, 140000)


def common_lower():
    """Grip, stippled grip panels, trigger guard and trigger shared by the
    long guns (grip at the origin)."""
    grip = Box(v(0, -0.05, 0.012), (0.0155, 0.052, 0.022), 0.008, rot_xyz(0.28, 0, 0))
    gripsides = Union([Inter([Offset(grip, 0.0008), hs((sx, 0, 0), 0.01), hs((0, 1, 0), -0.09), hs((0, -1, 0), 0.0)], 0.001) for sx in (-1, 1)], 0)
    gripsides = Displace(gripsides, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    guardt = Sub(Box(v(0, 0.0, -0.03), (0.008, 0.017, 0.032), 0.008), Box(v(0, 0.002, -0.028), (0.01, 0.012, 0.025), 0.006), 0.002)
    guardt = Inter([guardt, hs((0, -1, 0), -0.014)], 0.001)
    trigger = Capsule(v(0, 0.01, -0.024), v(0, -0.006, -0.028), 0.0028)
    return grip, gripsides, guardt, trigger


def mason():
    """Zigrant's burst rifle: a squared shell with a raised top spine that
    carries the sights, a short handguard with an open window over the
    barrel, a straight magazine, a fixed stock with a cheek step and a
    three-dot burst indicator."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    shell = Box(v(0, 0.045, -0.1), (0.024, 0.044, 0.19), 0.01)
    shell = Sub(shell, Box(v(0, 0.0, -0.13), (0.016, 0.012, 0.028), 0.003), 0.002)  # magwell
    shell = Sub(shell, Box(v(0.024, 0.055, -0.03), (0.004, 0.009, 0.03), 0.002), 0.0015)  # port
    spine = Box(v(0, 0.098, -0.14), (0.012, 0.01, 0.2), 0.004)
    for i in range(6):
        spine = Sub(spine, Box(v(0, 0.098, -0.3 + i * 0.05), (0.016, 0.005, 0.012), 0.002), 0.001)  # spine cut-outs
    guard = Box(v(0, 0.045, -0.37), (0.022, 0.03, 0.09), 0.008)
    for sx in (-1, 1):
        guard = Sub(guard, Box(v(sx * 0.022, 0.05, -0.37), (0.008, 0.012, 0.06), 0.005), 0.002)  # window
    barrel = Cone(v(0, 0.05, -0.28), v(0, 0.05, -0.58), 0.0105, 0.0105)
    comp = Sub(Box(v(0, 0.05, -0.56), (0.0135, 0.0135, 0.022), 0.004), Capsule(v(0, 0.05, -0.62), v(0, 0.05, -0.54), 0.006), 0.001)
    comp = Sub(comp, Box(v(0, 0.064, -0.56), (0.004, 0.004, 0.012), 0.001), 0.0008)
    mag = Union([Box(v(0, -0.04, -0.135), (0.0125, 0.05, 0.024), 0.005), Box(v(0, -0.093, -0.135), (0.014, 0.008, 0.027), 0.004)], 0.004)
    grip, gripsides, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.045, 0.13), (0.02, 0.035, 0.05), 0.008), Box(v(0, 0.035, 0.22), (0.02, 0.055, 0.05), 0.012)], 0.012)
    cheek = Box(v(0, 0.084, 0.215), (0.017, 0.01, 0.045), 0.005)
    butt = Box(v(0, 0.035, 0.275), (0.021, 0.058, 0.008), 0.005)
    sights = Union([Box(v(0, 0.118, -0.03), (0.01, 0.012, 0.012), 0.003), Box(v(0, 0.116, -0.42), (0.007, 0.013, 0.005), 0.002)], 0)
    sights = Sub(sights, Union([Capsule(v(0, 0.122, -0.06), v(0, 0.122, 0.0), 0.0055), Box(v(0, 0.124, -0.42), (0.0028, 0.01, 0.01))], 0), 0.001)
    dots = Union([Sphere(v(0.0245, 0.07, 0.02 + i * 0.012), 0.0024) for i in range(3)], 0)
    light = Inter([Offset(guard, 0.0004), hs((0, 1, 0), 0.068), hs((0, -1, 0), -0.072), hs((0, 0, 1), -0.45), hs((0, 0, -1), 0.29)], 0)
    return [
        Layer("shell", Union([shell, stock], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("guard", Union([guard, cheek], 0), "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("steel", Union([barrel, comp, spine, sights], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([mag, grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("dots", dots, "emissive", glow_paint(0x46E0FF)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_mason():
    right, left, cuffs = rifle_hands()
    # rifle_hands puts the left hand at z -0.33; the Mason's support is -0.3
    L = mason() + glove_layers(right, left, cuffs)
    return Prop("mason", L, (-0.1, -0.16, -0.6), (0.1, 0.15, 0.3), 0.0008, 120000)


def mistral():
    """Zigrant's suppressed rifle: a slim receiver with a rounded top, a
    long ribbed integral suppressor sleeve, a low sight rail and a strut
    stock."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    recv = Union([Box(v(0, 0.035, -0.08), (0.021, 0.035, 0.17), 0.006),
                  Capsule(v(0, 0.062, -0.24), v(0, 0.062, 0.07), 0.02)], 0.01)
    recv = Inter([recv, hs((0, -1, 0), -0.085)], 0.004)
    recv = Sub(recv, Box(v(0, 0.0, -0.13), (0.016, 0.012, 0.028), 0.003), 0.002)
    recv = Sub(recv, Box(v(0.021, 0.05, -0.03), (0.004, 0.009, 0.03), 0.002), 0.0015)
    sleeve = Cone(v(0, 0.052, -0.3), v(0, 0.052, -0.78), 0.02, 0.019)
    for i in range(11):
        sleeve = Sub(sleeve, Torus(v(0, 0.052, -0.36 - i * 0.034), (0, 0, 1), 0.021, 0.0028), 0.0012)
    endcap = Sub(Cone(v(0, 0.052, -0.775), v(0, 0.052, -0.79), 0.0205, 0.0185), Capsule(v(0, 0.052, -0.82), v(0, 0.052, -0.76), 0.005), 0.001)
    rail = Box(v(0, 0.088, -0.12), (0.009, 0.004, 0.14), 0.0015)
    mag = Union([Box(v(0, -0.045, -0.14), (0.012, 0.055, 0.022), 0.005, rot_xyz(-0.22, 0, 0)), Box(v(0, -0.103, -0.125), (0.0135, 0.008, 0.025), 0.004, rot_xyz(-0.22, 0, 0))], 0.004)
    grip, gripsides, guardt, trigger = common_lower()
    stock = Union([Capsule(v(0, 0.065, 0.06), v(0, 0.06, 0.25), 0.008), Capsule(v(0, 0.01, 0.06), v(0, 0.0, 0.25), 0.007),
                   Capsule(v(0, 0.06, 0.25), v(0, 0.0, 0.25), 0.008)], 0.004)
    butt = Box(v(0, 0.03, 0.262), (0.019, 0.05, 0.008), 0.005)
    sights = Union([Box(v(0, 0.098, -0.02), (0.01, 0.011, 0.012), 0.003), Box(v(0, 0.098, -0.2), (0.007, 0.013, 0.005), 0.002)], 0)
    sights = Sub(sights, Union([Capsule(v(0, 0.103, -0.05), v(0, 0.103, 0.01), 0.005), Box(v(0, 0.106, -0.2), (0.0028, 0.01, 0.01))], 0), 0.001)
    light = Inter([Offset(recv, 0.0004), hs((0, 1, 0), 0.042), hs((0, -1, 0), -0.046), hs((0, 0, 1), -0.24), hs((0, 0, -1), 0.04)], 0)
    return [
        Layer("receiver", Union([recv, stock], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("sleeve", sleeve, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("steel", Union([endcap, rail, sights], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([mag, grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_mistral():
    right, left, cuffs = rifle_hands()
    return Prop("mistral", mistral() + glove_layers(right, left, cuffs), (-0.1, -0.16, -0.8), (0.1, 0.15, 0.29), 0.0008, 130000)


def thresher():
    """Zigrant's auto shotgun: a tall boxy body, a short wide barrel
    shroud, a round drum magazine with a cream face and a cyan round
    counter, a vertical foregrip and a solid stock."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    body = Box(v(0, 0.035, -0.11), (0.026, 0.047, 0.17), 0.01)
    for sx in (-1, 1):
        body = Sub(body, Box(v(sx * 0.029, 0.082, -0.11), (0.012, 0.012, 0.19), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
    body = Sub(body, Box(v(0.026, 0.05, -0.04), (0.004, 0.012, 0.035), 0.003), 0.0015)
    shroud = Box(v(0, 0.05, -0.42), (0.024, 0.026, 0.15), 0.01)
    for i in range(5):
        for sx in (-1, 1):
            shroud = Sub(shroud, Box(v(sx * 0.024, 0.05, -0.32 - i * 0.045), (0.006, 0.014, 0.012), 0.005), 0.0015)
    bore = Capsule(v(0, 0.05, -0.62), v(0, 0.05, -0.55), 0.0105)
    shroud = Sub(shroud, bore, 0.001)
    drum_c = v(0, -0.045, -0.15)
    drum = Cone(drum_c + v(-0.03, 0, 0), drum_c + v(0.03, 0, 0), 0.058, 0.058)
    drum = Sub(drum, Union([Torus(drum_c + v(sx * 0.03, 0, 0), (1, 0, 0), 0.044, 0.0035) for sx in (-1, 1)], 0), 0.0015)
    face = Inter([Offset(drum, 0.0004), hs((1, 0, 0), 0.026)], 0.0)
    face = Sub(face, Sphere(drum_c + v(0.032, 0, 0), 0.02), 0.002)
    counter = Union([Sphere(drum_c + v(0.031, np.sin(a) * 0.036, np.cos(a) * 0.036), 0.0028) for a in np.linspace(0.3, 2.2, 6)], 0)
    hub = Cone(drum_c + v(0.02, 0, 0), drum_c + v(0.034, 0, 0), 0.012, 0.01)
    fgrip = Union([Capsule(v(0, 0.01, -0.33), v(0, -0.09, -0.325), 0.0135), Box(v(0, -0.098, -0.325), (0.016, 0.006, 0.018), 0.004)], 0.004)
    for i in range(4):
        fgrip = Sub(fgrip, Box(v(0, -0.02 - i * 0.02, -0.343), (0.02, 0.0028, 0.004), 0.001), 0.0008)
    grip, gripsides, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.035, 0.12), (0.021, 0.035, 0.05), 0.008), Box(v(0, 0.025, 0.22), (0.021, 0.055, 0.055), 0.012, rot_xyz(0.1, 0, 0))], 0.012)
    butt = Box(v(0, 0.022, 0.281), (0.022, 0.06, 0.008), 0.005, rot_xyz(0.1, 0, 0))
    rail = Box(v(0, 0.087, -0.13), (0.008, 0.004, 0.14), 0.0015)
    bead = Sphere(v(0, 0.082, -0.56), 0.0028)
    rear = Sub(Box(v(0, 0.094, -0.01), (0.01, 0.007, 0.01), 0.002), Box(v(0, 0.1, -0.01), (0.0025, 0.006, 0.02)), 0.0008)
    light = Inter([Offset(body, 0.0004), hs((0, 1, 0), 0.052), hs((0, -1, 0), -0.056), hs((0, 0, 1), -0.26), hs((0, 0, -1), 0.06)], 0)
    return [
        Layer("body", Union([body, stock], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("shroud", shroud, "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("drum", drum, "rubber", painter(0x2A2C30, 0.6, 0.02, 30, 0.1, 0.3, wear=0.25)),
        Layer("drum face", face, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("hub", Union([hub, rail, rear], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4)),
        Layer("polymer", Union([grip, guardt, butt, fgrip], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("bead", bead, "emissive", glow_paint(0xFFB040)),
        Layer("counter", counter, "emissive", glow_paint(0x46E0FF)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_thresher():
    right, left, cuffs = smg_hands(-0.325)
    return Prop("thresher", thresher() + glove_layers(right, left, cuffs), (-0.1, -0.2, -0.6), (0.1, 0.14, 0.3), 0.0008, 130000)


def needle():
    """Zigrant's light sniper: a slim action with a bolt handle and a cyan
    knob, a fluted cream barrel sleeve, a compact scope with one turret and
    a skeletonised cream stock."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    action = Union([Capsule(v(0, 0.055, -0.2), v(0, 0.055, 0.05), 0.019), Box(v(0, 0.025, -0.08), (0.019, 0.028, 0.14), 0.006)], 0.008)
    action = Sub(action, Box(v(0.019, 0.06, -0.02), (0.005, 0.008, 0.035), 0.002), 0.0015)
    bolt = Union([Capsule(v(0.012, 0.06, 0.03), v(0.045, 0.045, 0.045), 0.0045)], 0)
    knob = Sphere(v(0.048, 0.044, 0.046), 0.008)
    sleeve = Cone(v(0, 0.055, -0.22), v(0, 0.055, -0.62), 0.016, 0.0135)
    for i in range(8):
        a_ = i / 8 * np.pi * 2
        sleeve = Sub(sleeve, Capsule(v(np.cos(a_) * 0.0165, 0.055 + np.sin(a_) * 0.0165, -0.26), v(np.cos(a_) * 0.0145, 0.055 + np.sin(a_) * 0.0145, -0.58), 0.003), 0.001)
    barrel = Cone(v(0, 0.055, -0.6), v(0, 0.055, -0.86), 0.009, 0.0085)
    crown = Sub(Cone(v(0, 0.055, -0.84), v(0, 0.055, -0.865), 0.012, 0.012), Capsule(v(0, 0.055, -0.9), v(0, 0.055, -0.83), 0.0045), 0.001)
    sc_y, sc_z = 0.118, -0.06
    scope = Union([Cone(v(0, sc_y, sc_z + 0.08), v(0, sc_y, sc_z - 0.08), 0.0135, 0.0135),
                   Cone(v(0, sc_y, sc_z + 0.08), v(0, sc_y, sc_z + 0.11), 0.015, 0.016),
                   Cone(v(0, sc_y, sc_z - 0.08), v(0, sc_y, sc_z - 0.14), 0.015, 0.02)], 0.005)
    scope = Sub(scope, Capsule(v(0, sc_y, sc_z - 0.16), v(0, sc_y, sc_z - 0.135), 0.017), 0.002)
    turret_base = Cone(v(0, sc_y, sc_z), v(0, sc_y + 0.015, sc_z), 0.008, 0.008)
    turret = Cone(v(0, sc_y + 0.014, sc_z), v(0, sc_y + 0.024, sc_z), 0.0095, 0.0088)
    rings = Union([Box(v(0, 0.088, sc_z + z), (0.012, 0.018, 0.006), 0.003) for z in (-0.05, 0.05)], 0)
    lensring = Sub(Cone(v(0, sc_y, sc_z - 0.138), v(0, sc_y, sc_z - 0.141), 0.0195, 0.0195), Capsule(v(0, sc_y, sc_z - 0.2), v(0, sc_y, sc_z - 0.1), 0.0172), 0)
    lens = Cone(v(0, sc_y, sc_z - 0.133), v(0, sc_y, sc_z - 0.136), 0.0172, 0.0172)
    mag = Box(v(0, -0.02, -0.1), (0.014, 0.03, 0.03), 0.005)
    grip, gripsides, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.035, 0.13), (0.019, 0.03, 0.06), 0.008), Box(v(0, 0.02, 0.24), (0.019, 0.058, 0.07), 0.012, rot_xyz(0.08, 0, 0))], 0.012)
    stock = Sub(stock, Box(v(0, 0.02, 0.235), (0.03, 0.03, 0.04), 0.014, rot_xyz(0.08, 0, 0)), 0.003)
    stock = Sub(stock, Box(v(0, 0.0, 0.16), (0.03, 0.022, 0.025), 0.012, rot_xyz(0.28, 0, 0)), 0.003)
    butt = Box(v(0, 0.018, 0.316), (0.02, 0.062, 0.008), 0.005, rot_xyz(0.08, 0, 0))
    light = Inter([Offset(action, 0.0004), hs((0, 1, 0), 0.03), hs((0, -1, 0), -0.034), hs((0, 0, 1), -0.2), hs((0, 0, -1), 0.04)], 0)
    return [
        Layer("action", Union([action, bolt], 0.003), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("stock", stock, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("sleeve", sleeve, "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
        Layer("scope", Union([scope, rings, turret_base], 0.003), "metal", painter(0x33363C, 0.35, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("turret", turret, "metal", painter(cream, 0.45, 0.02, 30, 0.1, 0.3)),
        Layer("steel", Union([barrel, crown], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([mag, grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("lens", lens, "eye", painter(0x0E2A3A, 0.05, 0.0, 1, 0, 0)),
        Layer("glow", Union([knob, lensring], 0), "emissive", glow_paint(0x46E0FF)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_needle():
    right, left, cuffs = barrel_hands(-0.4, 0.055, 0.015)
    return Prop("needle", needle() + glove_layers(right, left, cuffs), (-0.1, -0.16, -0.88), (0.1, 0.16, 0.33), 0.0008, 130000)


def rumble():
    """Zigrant's light machine gun: a long receiver with a raised feed
    cover, a cream ammo box hung on the left side, a top carry handle, a
    perforated barrel jacket and a folded bipod."""
    graphite, cream, steel = 0x4A4F57, 0xCFC6B2, 0x2A2D32
    recv = Box(v(0, 0.045, -0.1), (0.027, 0.045, 0.2), 0.008)
    cover = Box(v(0, 0.094, -0.11), (0.024, 0.01, 0.12), 0.006)
    for i in range(5):
        cover = Sub(cover, Box(v(0, 0.104, -0.2 + i * 0.045), (0.028, 0.003, 0.008), 0.0015), 0.001)
    handle = Union([Capsule(v(0, 0.125, -0.2), v(0, 0.125, -0.06), 0.008), Capsule(v(0, 0.1, -0.2), v(0, 0.125, -0.2), 0.007), Capsule(v(0, 0.1, -0.06), v(0, 0.125, -0.06), 0.007)], 0.004)
    box_ = Box(v(-0.06, -0.035, -0.13), (0.034, 0.05, 0.05), 0.008)
    box_ = Sub(box_, Box(v(-0.095, -0.035, -0.13), (0.004, 0.035, 0.035), 0.004), 0.0015)
    chute = Box(v(-0.03, 0.025, -0.13), (0.012, 0.012, 0.03), 0.004)
    jacket = Cone(v(0, 0.052, -0.3), v(0, 0.052, -0.7), 0.02, 0.02)
    for i in range(7):
        for a_ in (0.0, np.pi):
            jacket = Sub(jacket, Capsule(v(np.cos(a_) * 0.021, 0.052, -0.34 - i * 0.05), v(np.cos(a_) * 0.021, 0.052, -0.36 - i * 0.05), 0.0055), 0.0012)
    barrel = Cone(v(0, 0.052, -0.68), v(0, 0.052, -0.78), 0.011, 0.011)
    hider = Sub(Box(v(0, 0.052, -0.765), (0.014, 0.014, 0.02), 0.005), Capsule(v(0, 0.052, -0.8), v(0, 0.052, -0.74), 0.006), 0.001)
    bipod = Union([Capsule(v(sx * 0.012, 0.022, -0.6), v(sx * 0.012, 0.024, -0.44), 0.0045) for sx in (-1, 1)] +
                  [Box(v(0, 0.028, -0.605), (0.017, 0.008, 0.01), 0.003)], 0.002)
    grip, gripsides, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.04, 0.14), (0.022, 0.035, 0.05), 0.008), Box(v(0, 0.03, 0.23), (0.022, 0.06, 0.05), 0.012)], 0.012)
    butt = Box(v(0, 0.03, 0.285), (0.023, 0.064, 0.008), 0.005)
    sights = Union([Box(v(0, 0.112, -0.0), (0.01, 0.012, 0.012), 0.003), Box(v(0, 0.088, -0.66), (0.006, 0.016, 0.005), 0.002)], 0)
    sights = Sub(sights, Union([Capsule(v(0, 0.12, -0.03), v(0, 0.12, 0.03), 0.0055), Box(v(0, 0.1, -0.66), (0.0028, 0.01, 0.01))], 0), 0.001)
    light = Inter([Offset(recv, 0.0004), hs((0, 1, 0), 0.028), hs((0, -1, 0), -0.032), hs((0, 0, 1), -0.28), hs((0, 0, -1), 0.06)], 0)
    counter = Union([Sphere(v(-0.0955, -0.07 + i * 0.012, -0.13), 0.0026) for i in range(5)], 0)
    return [
        Layer("receiver", Union([recv, stock, cover], 0.004), "metal", painter(graphite, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
        Layer("box", Union([box_, chute], 0.004), "rubber", painter(cream, 0.6, 0.02, 25, 0.1, 0.35, wear=0.25)),
        Layer("steel", Union([jacket, barrel, hider, bipod, handle, sights], 0.0015), "metal", painter(steel, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
        Layer("polymer", Union([grip, guardt, butt], 0.003), "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
        Layer("grip panels", gripsides, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
        Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
        Layer("counter", counter, "emissive", glow_paint(0x46E0FF)),
        Layer("light", light, "emissive", glow_paint(0x46E0FF)),
    ]


def make_rumble():
    right, left, cuffs = pump_hands(-0.36, 0.005)
    return Prop("rumble", rumble() + glove_layers(right, left, cuffs), (-0.11, -0.16, -0.8), (0.1, 0.16, 0.3), 0.0008, 140000)


GRAPHITE, CREAM, STEEL = 0x4A4F57, 0xCFC6B2, 0x2A2D32


def pistol_frame(grip_rake=-0.3, mag_ext=0.0):
    """Lower frame shared by Zigrant's sidearms: dust cover, trigger guard,
    raked grip (optionally an extended magazine) and stippled panels."""
    frame = Box(v(0, 0.016, -0.06), (0.0115, 0.009, 0.088), 0.003)
    guard = Sub(Box(v(0, -0.002, -0.028), (0.0075, 0.016, 0.028), 0.008), Box(v(0, -0.0, -0.025), (0.009, 0.011, 0.021), 0.006), 0.002)
    guard = Inter([guard, hs((0, -1, 0), -0.012)], 0.001)
    grip = Box(v(0, -0.04, 0.032), (0.0135, 0.05, 0.022), 0.008, rot_xyz(grip_rake, 0, 0))
    parts = [frame, guard, grip]
    mag = None
    if mag_ext:
        mag = Box(v(0, -0.09 - mag_ext * 0.5, 0.047 + mag_ext * 0.15), (0.011, mag_ext * 0.5 + 0.006, 0.017), 0.004, rot_xyz(grip_rake, 0, 0))
    panel = Union([Inter([Offset(grip, 0.0007), hs((sx, 0, 0), 0.009), hs((0, 1, 0.3), -0.075), hs((0, -1, -0.3), 0.0)], 0.001) for sx in (-1, 1)], 0)
    panel = Displace(panel, lambda p: (vnoise(p * 2200) - 0.5) * 0.0005)
    trigger = Capsule(v(0, 0.008, -0.022), v(0, -0.008, -0.026), 0.0028)
    return Union(parts, 0.004), panel, trigger, mag


def sidearm_layers(top, frame, panel, trigger, extra_steel=None, cream_part=None, glow=None, mag=None, top_mat="metal"):
    L = [Layer("top", top, top_mat, painter(GRAPHITE, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
         Layer("frame", frame, "rubber", painter(0x2A2C30, 0.6, 0.02, 25, 0.1, 0.3, wear=0.2)),
         Layer("grip panels", panel, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
         Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2))]
    if extra_steel is not None:
        L.append(Layer("steel", extra_steel, "metal", painter(STEEL, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)))
    if cream_part is not None:
        L.append(Layer("cream", cream_part, "rubber", painter(CREAM, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)))
    if mag is not None:
        L.append(Layer("mag", mag, "rubber", painter(0x1E2024, 0.6, 0.02, 25, 0.1, 0.3, wear=0.2)))
    if glow is not None:
        L.append(Layer("glow", glow, "emissive", glow_paint(0x46E0FF)))
    return L


def sights_for(z_front, y=0.0565):
    s_ = Union([Box(v(0, y, z_front), (0.0022, 0.0028, 0.003), 0.001), Box(v(0, y + 0.0005, 0.03), (0.008, 0.003, 0.004), 0.001)], 0)
    return Sub(s_, Box(v(0, y + 0.0035, 0.03), (0.0022, 0.003, 0.006)), 0.0005)


def talon():
    """Heavier service pistol: squared slide with a deep accent groove,
    front serrations and an under-barrel light."""
    slide = Box(v(0, 0.039, -0.07), (0.013, 0.016, 0.105), 0.0025)
    for sx in (-1, 1):
        slide = Sub(slide, Box(v(sx * 0.0135, 0.04, -0.07), (0.0025, 0.0022, 0.085), 0.001), 0.0008)  # groove
        for i in range(3):
            slide = Sub(slide, Box(v(sx * 0.0138, 0.04, -0.15 + i * 0.008), (0.0022, 0.011, 0.0022), 0.0007), 0.0006)
            slide = Sub(slide, Box(v(sx * 0.0138, 0.04, 0.012 + i * 0.008), (0.0022, 0.011, 0.0022), 0.0007), 0.0006)
    slide = Sub(slide, Box(v(0.012, 0.048, -0.05), (0.004, 0.006, 0.016), 0.001), 0.001)
    slide = Sub(slide, Capsule(v(0, 0.038, -0.2), v(0, 0.038, -0.17), 0.0036), 0.001)
    frame, panel, trigger, _ = pistol_frame()
    lightbox = Box(v(0, 0.006, -0.13), (0.011, 0.009, 0.026), 0.004)
    lens = Inter([Offset(lightbox, 0.0004), hs((0, 0, -1), 0.152)], 0)
    groove = Union([Inter([Offset(slide, 0.0003), hs((sx, 0, 0), 0.012), hs((0, 1, 0), 0.0385), hs((0, -1, 0), -0.0415), hs((0, 0, 1), -0.15), hs((0, 0, -1), 0.0)], 0) for sx in (-1, 1)], 0)
    L = sidearm_layers(slide, frame, panel, trigger, extra_steel=sights_for(-0.168), cream_part=lightbox, glow=Union([lens, groove], 0))
    L.append(Layer("dot", Sphere(v(0, 0.0592, -0.1655), 0.0012), "emissive", glow_paint(0x9CFF6A)))
    return L


def wasp():
    """Machine pistol: a short boxy slide with a ported nose, a long
    extended magazine and a cream frame."""
    slide = Box(v(0, 0.039, -0.08), (0.0125, 0.015, 0.11), 0.003)
    for i in range(3):
        slide = Sub(slide, Box(v(0, 0.056, -0.165 + i * 0.012), (0.0035, 0.004, 0.0035), 0.001), 0.0008)  # ports
    slide = Sub(slide, Box(v(0.012, 0.047, -0.05), (0.004, 0.006, 0.016), 0.001), 0.001)
    slide = Sub(slide, Capsule(v(0, 0.038, -0.22), v(0, 0.038, -0.18), 0.0034), 0.001)
    frame, panel, trigger, mag = pistol_frame(mag_ext=0.06)
    light = Union([Inter([Offset(slide, 0.0004), hs((sx, 0, 0), 0.012), hs((0, 1, 0), 0.0275), hs((0, -1, 0), -0.0305), hs((0, 0, 1), -0.17), hs((0, 0, -1), 0.0)], 0) for sx in (-1, 1)], 0)
    L = sidearm_layers(slide, frame, panel, trigger, extra_steel=sights_for(-0.18), glow=light, mag=mag)
    L[1] = Layer("frame", frame, "rubber", painter(CREAM, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2))
    return L


def whisper():
    """Long-slide pistol with an integral cream suppressor."""
    slide = Box(v(0, 0.039, -0.08), (0.0118, 0.0148, 0.11), 0.003)
    for sx in (-1, 1):
        slide = Sub(slide, Box(v(sx * 0.0135, 0.054, -0.08), (0.005, 0.005, 0.12), 0, rot_xyz(0, 0, sx * 0.785)), 0.0012)
    slide = Sub(slide, Box(v(0.0115, 0.047, -0.05), (0.004, 0.006, 0.016), 0.001), 0.001)
    can = Cone(v(0, 0.038, -0.185), v(0, 0.038, -0.29), 0.0125, 0.0118)
    for i in range(5):
        can = Sub(can, Torus(v(0, 0.038, -0.2 - i * 0.018), (0, 0, 1), 0.0128, 0.0018), 0.0008)
    cap = Sub(Cone(v(0, 0.038, -0.286), v(0, 0.038, -0.293), 0.012, 0.011), Capsule(v(0, 0.038, -0.31), v(0, 0.038, -0.28), 0.0035), 0.0008)
    frame, panel, trigger, _ = pistol_frame(-0.25)
    light = Inter([Offset(slide, 0.0004), hs((0, 1, 0), 0.0275), hs((0, -1, 0), -0.0305), hs((0, 0, 1), -0.17), hs((0, 0, -1), 0.01)], 0)
    return sidearm_layers(slide, frame, panel, trigger, extra_steel=Union([sights_for(-0.17), cap], 0), cream_part=can, glow=light)


def brawler():
    """Revolver: a six-shot fluted cylinder, a heavy barrel with a top
    rib, a spur hammer and a rounded grip."""
    cyl_c, cyl_r = v(0, 0.033, -0.035), 0.019
    cyl = Cone(cyl_c + v(0, 0, 0.022), cyl_c + v(0, 0, -0.022), cyl_r, cyl_r)
    for i in range(6):
        a_ = i / 6 * np.pi * 2 + np.pi / 6
        cyl = Sub(cyl, Capsule(cyl_c + v(np.cos(a_) * cyl_r, np.sin(a_) * cyl_r, 0.014), cyl_c + v(np.cos(a_) * cyl_r, np.sin(a_) * cyl_r, -0.014), 0.0042), 0.001)
    frame_top = Union([Box(v(0, 0.04, -0.035), (0.009, 0.026, 0.03), 0.004), Box(v(0, 0.052, 0.0), (0.008, 0.012, 0.02), 0.004)], 0.004)
    barrel = Union([Box(v(0, 0.04, -0.14), (0.0085, 0.013, 0.075), 0.004), Box(v(0, 0.056, -0.13), (0.0035, 0.004, 0.08), 0.0012)], 0.003)
    barrel = Sub(barrel, Capsule(v(0, 0.04, -0.23), v(0, 0.04, -0.2), 0.0045), 0.001)
    hammer = Union([Box(v(0, 0.06, 0.022), (0.003, 0.008, 0.006), 0.0015, rot_xyz(-0.5, 0, 0))], 0)
    guard = Sub(Box(v(0, -0.002, -0.02), (0.0065, 0.016, 0.024), 0.008), Box(v(0, 0.0, -0.018), (0.008, 0.011, 0.017), 0.006), 0.002)
    guard = Inter([guard, hs((0, -1, 0), -0.012)], 0.001)
    grip = Ellipsoid(v(0, -0.035, 0.035), (0.013, 0.05, 0.022), rot_xyz(-0.35, 0, 0))
    panel = Union([Inter([Offset(grip, 0.0007), hs((sx, 0, 0), 0.008), hs((0, 1, 0.3), -0.07)], 0.001) for sx in (-1, 1)], 0)
    trigger = Capsule(v(0, 0.008, -0.016), v(0, -0.008, -0.02), 0.0028)
    sights = Union([Box(v(0, 0.062, -0.205), (0.0022, 0.004, 0.004), 0.001), Box(v(0, 0.066, 0.01), (0.006, 0.003, 0.004), 0.001)], 0)
    sights = Sub(sights, Box(v(0, 0.069, 0.01), (0.0022, 0.003, 0.006)), 0.0005)
    light = Union([Inter([Offset(barrel, 0.0004), hs((sx, 0, 0), 0.008), hs((0, 1, 0), 0.0385), hs((0, -1, 0), -0.0415), hs((0, 0, 1), -0.2), hs((0, 0, -1), 0.08)], 0) for sx in (-1, 1)], 0)
    L = sidearm_layers(Union([frame_top, barrel], 0.004), Union([guard], 0), Union([panel], 0), trigger, extra_steel=Union([cyl, hammer, sights], 0.002), glow=light)
    L.append(Layer("grip", Sub(grip, Union([panel], 0), 0), "rubber", painter(CREAM, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)))
    return L


def pinch():
    """Pocket shotgun: two stacked stubby barrels in a squared shroud, a
    break-open hinge and a short grip."""
    shroud = Box(v(0, 0.04, -0.1), (0.0145, 0.022, 0.09), 0.004)
    for sy in (0.032, 0.05):
        shroud = Sub(shroud, Capsule(v(0, sy, -0.21), v(0, sy, -0.17), 0.0062), 0.001)
    for i in range(3):
        for sx in (-1, 1):
            shroud = Sub(shroud, Box(v(sx * 0.0145, 0.041, -0.155 + i * 0.022), (0.003, 0.012, 0.006), 0.002), 0.001)
    hinge = Cone(v(-0.016, 0.02, -0.02), v(0.016, 0.02, -0.02), 0.006, 0.006)
    frame, panel, trigger, _ = pistol_frame(-0.32)
    rib = Box(v(0, 0.0625, -0.1), (0.003, 0.0025, 0.08), 0.001)
    bead = Sphere(v(0, 0.066, -0.185), 0.0022)
    light = Union([Inter([Offset(shroud, 0.0004), hs((sx, 0, 0), 0.013), hs((0, 1, 0), 0.0225), hs((0, -1, 0), -0.026), hs((0, 0, 1), -0.18), hs((0, 0, -1), 0.03)], 0) for sx in (-1, 1)], 0)
    L = sidearm_layers(shroud, frame, panel, trigger, extra_steel=Union([hinge, rib], 0), glow=light)
    L.append(Layer("bead", bead, "emissive", glow_paint(0xFFB040)))
    return L


def make_sidearm(name, fn, zlo):
    def mk():
        right, left, cuffs = pistol_hands()
        return Prop(name, fn() + glove_layers(right, left, cuffs), (-0.08, -0.16, zlo), (0.08, 0.09, 0.18), 0.0007, 80000)
    return mk


def long_layers(body, cream_part, steel, polymer, panel, trigger, glow, extra=None):
    L = [Layer("body", body, "metal", painter(GRAPHITE, 0.38, 0.02, 30, 0.12, 0.3, wear=0.45, wear_col=0x8A8F96)),
         Layer("cream", cream_part, "rubber", painter(CREAM, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2)),
         Layer("steel", steel, "metal", painter(STEEL, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4, wear_col=0x8A8F96)),
         Layer("polymer", polymer, "rubber", painter(0x2A2C30, 0.65, 0.02, 30, 0.1, 0.3, wear=0.2)),
         Layer("grip panels", panel, "rubber", painter(0x3A3834, 0.85, 0.03, 60, 0.1, 0.3)),
         Layer("trigger", trigger, "metal", painter(0x1A1B1E, 0.4, 0.02, 30, 0.1, 0.2)),
         Layer("light", glow, "emissive", glow_paint(0x46E0FF))]
    return L + (extra or [])


def side_light(shape, y0, y1, z0, z1):
    return Inter([Offset(shape, 0.0004), hs((0, 1, 0), y0), hs((0, -1, 0), -y1), hs((0, 0, 1), z0), hs((0, 0, -1), -z1)], 0)


def scope_parts(sc_y, sc_z, r, ln):
    sc = Union([Cone(v(0, sc_y, sc_z + ln), v(0, sc_y, sc_z - ln), r, r),
                Cone(v(0, sc_y, sc_z - ln), v(0, sc_y, sc_z - ln - 0.05), r * 1.1, r * 1.4)], 0.004)
    sc = Sub(sc, Capsule(v(0, sc_y, sc_z - ln - 0.07), v(0, sc_y, sc_z - ln - 0.045), r * 1.25), 0.002)
    rings = Union([Box(v(0, sc_y - r - 0.01, sc_z + z), (r * 0.8, 0.012, 0.006), 0.003) for z in (-ln * 0.6, ln * 0.6)], 0)
    ring = Sub(Cone(v(0, sc_y, sc_z - ln - 0.048), v(0, sc_y, sc_z - ln - 0.051), r * 1.42, r * 1.42), Capsule(v(0, sc_y, sc_z - ln - 0.1), v(0, sc_y, sc_z - ln), r * 1.25), 0)
    return Union([sc, rings], 0.003), ring


def hornet():
    body = Box(v(0, 0.04, -0.1), (0.021, 0.04, 0.12), 0.007)
    top = Inter([Offset(body, 0.002), hs((0, 1, 0), 0.06), hs((0, 0, 1), -0.21)], 0.003)
    body = Sub(body, Box(v(0.021, 0.05, -0.06), (0.004, 0.008, 0.022), 0.002), 0.0015)
    barrel = Cone(v(0, 0.048, -0.2), v(0, 0.048, -0.37), 0.0095, 0.0095)
    comp = Sub(Box(v(0, 0.048, -0.35), (0.012, 0.012, 0.02), 0.004), Capsule(v(0, 0.048, -0.4), v(0, 0.048, -0.33), 0.0055), 0.001)
    mag = Box(v(0, -0.035, -0.1), (0.012, 0.04, 0.018), 0.005)
    grip, panel, guardt, trigger = common_lower()
    stock = Union([Capsule(v(0, 0.06, 0.05), v(0, 0.05, 0.19), 0.006), Capsule(v(0, 0.01, 0.05), v(0, 0.02, 0.19), 0.006), Box(v(0, 0.035, 0.195), (0.017, 0.04, 0.007), 0.004)], 0.003)
    sights = Union([Box(v(0, 0.1, -0.05), (0.01, 0.012, 0.014), 0.003), Box(v(0, 0.098, -0.19), (0.006, 0.012, 0.005), 0.002)], 0)
    sights = Sub(sights, Union([Capsule(v(0, 0.103, -0.08), v(0, 0.103, -0.02), 0.0052), Box(v(0, 0.108, -0.19), (0.0026, 0.01, 0.01))], 0), 0.001)
    return long_layers(body, top, Union([barrel, comp, stock, sights], 0.0015), Union([mag, grip, guardt], 0.003), panel, trigger, side_light(body, 0.03, 0.034, -0.2, -0.04))


def marksman(heavy):
    recv = Box(v(0, 0.045, -0.09), (0.023 if heavy else 0.021, 0.042, 0.18), 0.006)
    for sx in (-1, 1):
        recv = Sub(recv, Box(v(sx * 0.026, 0.087, -0.09), (0.011, 0.011, 0.2), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
    recv = Sub(recv, Box(v(0.023, 0.055, -0.03), (0.004, 0.009, 0.03), 0.002), 0.0015)
    fore = Box(v(0, 0.048, -0.38), (0.022, 0.03, 0.12), 0.009)
    if heavy:
        for i in range(4):
            for sx in (-1, 1):
                fore = Sub(fore, Box(v(sx * 0.022, 0.05, -0.3 - i * 0.045), (0.006, 0.012, 0.012), 0.004), 0.0015)
    else:
        for sx in (-1, 1):
            fore = Sub(fore, Box(v(sx * 0.022, 0.05, -0.38), (0.006, 0.006, 0.1), 0.003), 0.0015)
    barrel = Cone(v(0, 0.052, -0.45), v(0, 0.052, -0.72), 0.011, 0.0105)
    tip = Sub(Box(v(0, 0.052, -0.705), (0.016 if heavy else 0.013, 0.014, 0.025), 0.004), Capsule(v(0, 0.052, -0.76), v(0, 0.052, -0.68), 0.006), 0.001)
    if heavy:
        for sx in (-1, 1):
            tip = Sub(tip, Box(v(sx * 0.016, 0.052, -0.705), (0.004, 0.008, 0.014), 0.002), 0.001)
    mag = Box(v(0, -0.03, -0.12), (0.014, 0.035, 0.03), 0.005)
    grip, panel, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.04, 0.13), (0.02, 0.033, 0.05), 0.008), Box(v(0, 0.03, 0.23), (0.02, 0.058, 0.055), 0.012, rot_xyz(0.08, 0, 0))], 0.012)
    if heavy:
        stock = Sub(stock, Box(v(0, 0.025, 0.225), (0.03, 0.026, 0.03), 0.012, rot_xyz(0.08, 0, 0)), 0.003)
    butt = Box(v(0, 0.028, 0.29), (0.021, 0.062, 0.008), 0.005, rot_xyz(0.08, 0, 0))
    scope, ring = scope_parts(0.12, -0.05, 0.0145, 0.07)
    rail = Box(v(0, 0.02, -0.4), (0.008, 0.004, 0.08), 0.0015) if heavy else Sphere(v(0, 0.02, -0.4), 0.0001)
    return long_layers(Union([recv, stock], 0.004), fore, Union([barrel, tip, scope, rail], 0.0015), Union([mag, grip, guardt, butt], 0.003), panel, trigger,
                       Union([side_light(recv, 0.03, 0.034, -0.24, -0.04), ring], 0))


def vulture():
    recv = Box(v(0, 0.045, -0.12), (0.025, 0.045, 0.2), 0.007)
    for sx in (-1, 1):
        recv = Sub(recv, Box(v(sx * 0.028, 0.09, -0.12), (0.012, 0.012, 0.22), 0, rot_xyz(0, 0, sx * 0.785)), 0.002)
    barrels = Union([Cone(v(0, y, -0.3), v(0, y, -0.86), 0.0105, 0.0098) for y in (0.035, 0.062)], 0.004)
    shroud = Box(v(0, 0.048, -0.5), (0.02, 0.028, 0.16), 0.008)
    for i in range(4):
        for sx in (-1, 1):
            shroud = Sub(shroud, Box(v(sx * 0.02, 0.048, -0.39 - i * 0.07), (0.005, 0.016, 0.018), 0.005), 0.0015)
    tip = Sub(Box(v(0, 0.0485, -0.85), (0.016, 0.03, 0.02), 0.005), Union([Capsule(v(0, y, -0.9), v(0, y, -0.82), 0.0055) for y in (0.035, 0.062)], 0), 0.001)
    mag = Box(v(0, -0.03, -0.13), (0.015, 0.035, 0.032), 0.005)
    grip, panel, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.04, 0.13), (0.021, 0.035, 0.05), 0.008), Box(v(0, 0.03, 0.24), (0.021, 0.062, 0.065), 0.012, rot_xyz(0.08, 0, 0))], 0.012)
    stock = Sub(stock, Box(v(0, 0.025, 0.235), (0.03, 0.03, 0.035), 0.014, rot_xyz(0.08, 0, 0)), 0.003)
    butt = Box(v(0, 0.026, 0.31), (0.022, 0.066, 0.008), 0.005, rot_xyz(0.08, 0, 0))
    scope, ring = scope_parts(0.128, -0.08, 0.018, 0.1)
    return long_layers(Union([recv, stock], 0.004), shroud, Union([barrels, tip, scope], 0.0015), Union([mag, grip, guardt, butt], 0.003), panel, trigger,
                       Union([side_light(recv, 0.03, 0.034, -0.3, -0.04), ring], 0))


def torrent():
    recv = Box(v(0, 0.045, -0.1), (0.029, 0.047, 0.21), 0.008)
    for i in range(6):
        for sx in (-1, 1):
            recv = Sub(recv, Box(v(sx * 0.029, 0.07, -0.25 + i * 0.03), (0.004, 0.008, 0.008), 0.003), 0.0012)
    cover = Box(v(0, 0.098, -0.1), (0.026, 0.009, 0.13), 0.006)
    beltbox = Box(v(0, -0.045, -0.15), (0.03, 0.05, 0.06), 0.008)
    beltbox = Sub(beltbox, Union([Box(v(sx * 0.031, -0.045, -0.15), (0.004, 0.035, 0.045), 0.004) for sx in (-1, 1)], 0), 0.0015)
    sink = Cone(v(0, 0.052, -0.31), v(0, 0.052, -0.8), 0.016, 0.016)
    for i in range(14):
        sink = Sub(sink, Torus(v(0, 0.052, -0.34 - i * 0.032), (0, 0, 1), 0.017, 0.0035), 0.001)
    barrel = Cone(v(0, 0.052, -0.78), v(0, 0.052, -0.86), 0.011, 0.011)
    hider = Sub(Box(v(0, 0.052, -0.845), (0.015, 0.015, 0.02), 0.005), Capsule(v(0, 0.052, -0.88), v(0, 0.052, -0.82), 0.006), 0.001)
    handle = Union([Capsule(v(0, 0.13, -0.2), v(0, 0.13, -0.05), 0.008), Capsule(v(0, 0.104, -0.2), v(0, 0.13, -0.2), 0.007), Capsule(v(0, 0.104, -0.05), v(0, 0.13, -0.05), 0.007)], 0.004)
    grip, panel, guardt, trigger = common_lower()
    stock = Union([Box(v(0, 0.04, 0.14), (0.023, 0.036, 0.05), 0.008), Box(v(0, 0.03, 0.235), (0.023, 0.062, 0.05), 0.012)], 0.012)
    butt = Box(v(0, 0.03, 0.29), (0.024, 0.066, 0.008), 0.005)
    counter = Union([Sphere(v(0.0312, -0.08 + i * 0.012, -0.15), 0.0026) for i in range(5)], 0)
    return long_layers(Union([recv, stock, cover], 0.004), beltbox, Union([sink, barrel, hider, handle], 0.0015), Union([grip, guardt, butt], 0.003), panel, trigger,
                       Union([side_light(recv, 0.02, 0.024, -0.3, -0.06), counter], 0))


def blade():
    """Zigrant's knife: a graphite blade with a swept spine and a cyan edge
    line, a cream handle with grip rings, held in the right fist."""
    # blade along -z, edge down, from the guard at z -0.03
    b = Inter([Box(v(0, 0.0, -0.12), (0.0028, 0.02, 0.09), 0.001),
               hs((0, -1, -0.35), 0.0 - 0.02 - 0.17 * 0.35 + 0.005),  # rake the tip
               hs((0, 1, 0.12), -0.024 + 0.012)], 0.002)
    b = Sub(b, Box(v(0, 0.026, -0.18), (0.004, 0.012, 0.05), 0, rot_xyz(0.35, 0, 0)), 0.001)  # swept spine
    edge = Inter([Offset(b, 0.0003), hs((0, -1, 0), 0.013)], 0)
    guard = Box(v(0, 0.0, -0.03), (0.007, 0.026, 0.005), 0.003)
    handle = Capsule(v(0, 0.0, -0.025), v(0, 0.0, 0.08), 0.0125)
    for i in range(4):
        handle = Sub(handle, Torus(v(0, 0, 0.0 + i * 0.018), (0, 0, 1), 0.013, 0.0022), 0.001)
    pommel = Sphere(v(0, 0.0, 0.085), 0.0135)
    # a fist round the handle
    fingers = []
    for i, z in enumerate((-0.012, 0.008, 0.028, 0.046)):
        r0 = 0.0102 - 0.0006 * i
        fingers.append(finger(v(0.026, 0.02, z), v(0.022, -0.018, z), v(-0.008, -0.02, z), r0, r0 * 0.85))
    palm = Ellipsoid(v(0.026, 0.0, 0.018), (0.016, 0.034, 0.045))
    thumb = finger(v(0.016, 0.026, 0.05), v(-0.006, 0.02, 0.02), v(-0.014, 0.008, -0.004), 0.012, 0.0095)
    fist = Union([palm, *fingers, thumb], 0.008)
    # the left hand rests as a loose fist at the support point
    lf = Union([Ellipsoid(v(-0.05, -0.08, 0.1), (0.03, 0.035, 0.045)), *[finger(v(-0.03, -0.06 - 0.016 * i, 0.08), v(-0.02, -0.065 - 0.016 * i, 0.05), v(-0.04, -0.07 - 0.016 * i, 0.04), 0.0098, 0.0082) for i in range(3)]], 0.008)
    cuffs = Union([Capsule(v(0.03, 0.0, 0.08), v(0.035, -0.01, 0.15), 0.034), Capsule(v(-0.055, -0.085, 0.15), v(-0.06, -0.1, 0.2), 0.034)], 0.004)
    L = [Layer("blade", b, "metal", painter(GRAPHITE, 0.3, 0.02, 30, 0.12, 0.3, wear=0.5, wear_col=0x9AA0A8)),
         Layer("edge", edge, "emissive", glow_paint(0x46E0FF)),
         Layer("guard", Union([guard, pommel], 0.002), "metal", painter(STEEL, 0.42, 0.02, 30, 0.12, 0.3, wear=0.4)),
         Layer("handle", handle, "rubber", painter(CREAM, 0.6, 0.02, 25, 0.1, 0.35, wear=0.2))]
    return L + glove_layers(fist, lf, cuffs)


def make_long(name, fn, hands, lo, hi, faces=130000):
    def mk():
        right, left, cuffs = hands()
        return Prop(name, fn() + glove_layers(right, left, cuffs), lo, hi, 0.0008, faces)
    return mk


PROPS = {"sting": make_sting, "halberd": make_halberd, "vesper": make_vesper, "breaker": make_breaker, "longshot": make_longshot, "mason": make_mason,
         "mistral": make_mistral, "thresher": make_thresher, "needle": make_needle, "rumble": make_rumble,
         "talon": make_sidearm("talon", talon, -0.2), "wasp": make_sidearm("wasp", wasp, -0.23), "whisper": make_sidearm("whisper", whisper, -0.31),
         "brawler": make_sidearm("brawler", brawler, -0.25), "pinch": make_sidearm("pinch", pinch, -0.22),
         "hornet": make_long("hornet", hornet, lambda: pump_hands(-0.21, 0.02), (-0.1, -0.16, -0.4), (0.1, 0.14, 0.22)),
         "sentry": make_long("sentry", lambda: marksman(False), rifle_hands, (-0.1, -0.16, -0.75), (0.1, 0.16, 0.31)),
         "lancer": make_long("lancer", lambda: marksman(True), rifle_hands, (-0.1, -0.16, -0.75), (0.1, 0.16, 0.31)),
         "vulture": make_long("vulture", vulture, lambda: pump_hands(-0.4, 0.008), (-0.1, -0.16, -0.89), (0.1, 0.17, 0.33), 150000),
         "torrent": make_long("torrent", torrent, lambda: pump_hands(-0.38, 0.0), (-0.1, -0.16, -0.89), (0.1, 0.16, 0.31), 150000),
         "blade": lambda: Prop("blade", blade(), (-0.11, -0.16, -0.23), (0.08, 0.06, 0.22), 0.0006, 70000)}


def build_prop(prop, out_path):
    t0 = time.time()
    V, Fc = extract(prop.field, prop.lo, prop.hi, prop.h)
    # PROP_FACES scales every prop's triangle budget (download size)
    import os
    V, Fc = decimate(V, Fc, int(prop.faces * float(os.environ.get("PROP_FACES", "0.42"))))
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

    # one primitive per (material, hands or gun): the first-person hands
    # come last and are flagged, so third person can draw the gun alone
    GLOVE = ("gloves", "pads", "cuffs")
    present = set(np.unique(VL).tolist())
    groups = []
    for hand in (False, True):
        for mname in MATERIALS:
            lids = [i for i, L in enumerate(layers) if L.material == mname and (L.name in GLOVE) == hand and i in present]
            if lids:
                groups.append((mname, hand, lids))
    mats = []
    prims = []
    for mname, hand, lids in groups:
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
        prims.append({"attributes": attrs, "indices": ia, "material": len(prims), **({"extras": {"hands": True}} if hand else {})})
        mats.append(mname)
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
