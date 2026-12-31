"""The base body and head, fitted to the mannequin's skeleton (bind pose).

Stylised-realistic proportions: a slightly heroic build, a defined jaw,
larger eyes. Every agent starts from these parts; clothing is built as
shells over them (see outfits.py).
"""
import numpy as np
import glb
from sdf import (F, v, Sphere, Ellipsoid, Capsule, Cone, Box, Torus, Union, Sub, Inter,
                 Plane, Offset, smin, rot_xyz)


def joints(path):
    j, b = glb.read(path)
    sk = j["skins"][0]
    ibm = glb.accessor(j, b, sk["inverseBindMatrices"]).reshape(-1, 4, 4)
    out = {}
    for n, m in zip(sk["joints"], ibm):
        w = np.linalg.inv(m.T)
        out[j["nodes"][n]["name"].replace("DEF-", "")] = w[:3, 3].astype(F)
    return out


class Body:
    """Named body parts (SDF nodes) for one build, so outfits can wrap
    exactly the parts they cover."""

    def __init__(self, J, build=1.0, female=False):
        self.J = J
        self.female = female
        s = build  # 1 = average; >1 broader (heavies)
        self.s = s

        # ---- torso
        chest_w = 0.158 * s if not female else 0.142 * s
        self.chest = Union([
            Ellipsoid(v(0, 1.335, -0.012), (chest_w, 0.15, 0.108 * (0.95 + 0.05 * s))),
            Ellipsoid(v(0, 1.215, -0.004), (0.142 * s if not female else 0.128, 0.12, 0.1)),
            # pectorals / bust
            *(Ellipsoid(v(sx * 0.072, 1.355 if not female else 1.33, 0.062), (0.072 * s, 0.058, 0.042 if not female else 0.055)) for sx in (-1, 1)),
            # trapezius: neck to shoulders
            *(Capsule(v(sx * 0.03, 1.47, -0.035), v(sx * 0.165 * s, 1.445, -0.055), 0.048) for sx in (-1, 1)),
            # shoulder blades
            *(Ellipsoid(v(sx * 0.075, 1.34, -0.085), (0.07, 0.085, 0.035)) for sx in (-1, 1)),
        ], 0.04)
        waist = 0.122 if not female else 0.108
        self.abdomen = Union([
            Ellipsoid(v(0, 1.08, 0.0), (waist * s, 0.11, 0.092)),
            Ellipsoid(v(0, 1.1, 0.045), (0.085 * s, 0.09, 0.055)),  # abs
        ], 0.03)
        hip_w = 0.152 if not female else 0.165
        self.pelvis = Union([
            Ellipsoid(v(0, 0.95, -0.012), (hip_w * s, 0.105, 0.105)),
            *(Ellipsoid(v(sx * 0.072, 0.9, -0.065), (0.078, 0.085, 0.065)) for sx in (-1, 1)),  # glutes
        ], 0.03)
        self.torso = Union([self.chest, self.abdomen, self.pelvis], 0.05)

        # ---- neck
        self.neck = Union([
            Cone(v(0, 1.44, -0.022), v(0, 1.635, -0.004), 0.064 * s, 0.054),
            # sternocleidomastoid hint
            *(Capsule(v(sx * 0.03, 1.6, 0.025), v(sx * 0.012, 1.48, 0.04), 0.018) for sx in (-1, 1)),
        ], 0.02)

        # ---- arms (per side, +1 = left / +X)
        self.upper_arm, self.forearm, self.hand, self.fingers = {}, {}, {}, {}
        for side, L in ((1, "L"), (-1, "R")):
            sh = J["upper_arm." + L]
            el = J["forearm." + L]
            wr = J["hand." + L]
            self.upper_arm[side] = Union([
                Cone(sh + v(side * 0.005, 0, 0.0), el, 0.055 * s, 0.041 * s),
                Ellipsoid(v(sh[0] + side * 0.005, sh[1] - 0.004, sh[2] + 0.004), (0.068 * s, 0.062 * s, 0.064 * s)),  # deltoid
                Ellipsoid((sh * 0.45 + el * 0.55) + v(0, 0.01, 0.012), (0.08, 0.046 * s, 0.045 * s)),  # biceps
                Ellipsoid((sh * 0.5 + el * 0.5) + v(0, 0.0, -0.018), (0.085, 0.043 * s, 0.042 * s)),  # triceps
            ], 0.025)
            self.forearm[side] = Union([
                Cone(el, wr, 0.041 * s, 0.029 * s),
                Ellipsoid(el * 0.72 + wr * 0.28 + v(0, 0.006, 0), (0.075, 0.042 * s, 0.04 * s)),
            ], 0.025)
            # hand: palm down (Y is the palm's thickness), fingers along X
            fb = [J[f"f_{n}.01.{L}"] for n in ("index", "middle", "ring", "pinky")]
            palm_c = (wr + np.mean(fb, axis=0)) / 2
            palm = Box(palm_c, (abs(fb[1][0] - wr[0]) / 2 + 0.004, 0.0135, 0.043), 0.012)
            fing = []
            for n, rad in (("index", 0.0088), ("middle", 0.0092), ("ring", 0.0086), ("pinky", 0.0076)):
                p1, p2, p3 = (J[f"f_{n}.0{k}.{L}"] for k in (1, 2, 3))
                tip = p3 + (p3 - p2) * 0.95
                fing += [Cone(p1, p2, rad, rad * 0.95), Cone(p2, p3, rad * 0.95, rad * 0.88), Cone(p3, tip, rad * 0.88, rad * 0.78)]
                fing.append(Sphere(p1 + v(0, 0.004, 0), rad * 1.12))  # knuckle
            t1, t2, t3 = (J[f"thumb.0{k}.{L}"] for k in (1, 2, 3))
            ttip = t3 + (t3 - t2) * 0.9
            fing += [Cone(t1, t2, 0.012, 0.0105), Cone(t2, t3, 0.0105, 0.0095), Cone(t3, ttip, 0.0095, 0.0085)]
            fing.append(Ellipsoid(t1 * 0.6 + wr * 0.4 + v(0, -0.006, 0.006), (0.022, 0.012, 0.016)))  # thenar
            self.fingers[side] = Union(fing, 0.004)
            self.hand[side] = Union([palm, self.fingers[side], Cone(wr - v(side * 0.01, 0, 0), palm_c, 0.025, 0.02)], 0.008)

        # ---- legs
        self.thigh, self.shin, self.foot = {}, {}, {}
        for side, L in ((1, "L"), (-1, "R")):
            hp = J["thigh." + L]
            kn = J["shin." + L]
            an = J["foot." + L]
            toe = J["toe." + L]
            self.thigh[side] = Union([
                Cone(hp + v(side * 0.01, 0.02, -0.01), kn, 0.088 * s, 0.054 * s),
                Ellipsoid(hp * 0.55 + kn * 0.45 + v(side * 0.006, 0, 0.03), (0.066 * s, 0.15, 0.062 * s)),  # quads
                Ellipsoid(hp * 0.45 + kn * 0.55 + v(-side * 0.02, 0, -0.01), (0.05, 0.12, 0.055)),  # adductors
                Sphere(kn + v(0, 0.005, 0.018), 0.05 * s),  # knee
            ], 0.03)
            self.shin[side] = Union([
                Cone(kn, an, 0.052 * s, 0.035 * s),
                Ellipsoid(kn * 0.65 + an * 0.35 + v(0, 0.02, -0.03), (0.05 * s, 0.11, 0.05 * s)),  # calf
            ], 0.025)
            heel = an + v(0, -0.07, -0.025)
            self.foot[side] = Union([
                Cone(an, heel, 0.036, 0.032),
                Cone(heel, toe + v(0, -0.002, 0.03), 0.034, 0.026),
                Box(an * 0.4 + toe * 0.6 + v(0, -0.06, 0.01), (0.04, 0.025, 0.08), 0.022),
            ], 0.02)

        self.limbs = Union([*self.upper_arm.values(), *self.forearm.values(), *self.thigh.values(), *self.shin.values()], 0.02)
        self.base = Union([
            Union([self.torso, self.neck], 0.04),
            Union([self.upper_arm[1], self.upper_arm[-1]], 0),
            *self.forearm.values(), *self.hand.values(),
            *self.thigh.values(), *self.shin.values(), *self.foot.values(),
        ], 0.022)


class Head:
    """Face and skull. `feat` tweaks the face per agent:
    jaw (width), chin, nose (length), brow, eye (size), cheek."""

    def __init__(self, feat=None, female=False):
        f = dict(jaw=1.0, chin=1.0, nose=1.0, brow=1.0, eye=1.0, cheek=1.0, lips=1.0)
        if feat:
            f.update(feat)
        self.f = f
        jw = f["jaw"] * (0.92 if female else 1.0)
        cy = 1.705  # mid face
        self.eye_c = {s: v(s * 0.032, 1.713, 0.077) for s in (-1, 1)}
        self.eye_r = 0.0152 * f["eye"]
        es = self.eye_r / 0.0141
        skull = Ellipsoid(v(0, 1.735, -0.01), (0.084, 0.092, 0.1))
        face = Union([
            Ellipsoid(v(0, 1.675, 0.026), (0.057 * jw, 0.064, 0.074)),  # mid face
            Ellipsoid(v(0, 1.638, 0.052), (0.04 * jw, 0.034, 0.048)),  # jaw front
            *(Capsule(v(s * 0.059 * jw, 1.672, -0.016), v(s * 0.054 * jw, 1.638, 0.004), 0.013 * jw) for s in (-1, 1)),  # jaw angle
            *(Capsule(v(s * 0.054 * jw, 1.64, 0.004), v(s * 0.018 * jw, 1.615, 0.072), 0.0125 * jw) for s in (-1, 1)),  # jawline
            Sphere(v(0, 1.616, 0.079 * f["chin"]), 0.019 * f["chin"]),  # chin
            *(Ellipsoid(v(s * 0.052, 1.699, 0.058), (0.022 * f["cheek"], 0.013, 0.022), rot_xyz(0, 0, s * 0.25)) for s in (-1, 1)),  # cheekbones
            Capsule(v(-0.042, 1.734, 0.084), v(0.042, 1.734, 0.084), 0.0145 * f["brow"]),  # brow ridge
            Capsule(v(0, 1.728, 0.093), v(0, 1.705, 0.097), 0.0072),  # nose bridge
            Ellipsoid(v(0, 1.75, 0.07), (0.07, 0.035, 0.035)),  # forehead
            *(Ellipsoid(v(s * 0.035, 1.668, 0.058), (0.021, 0.023, 0.028)) for s in (-1, 1)),  # cheeks (soft, young)
            *(Ellipsoid(v(s * 0.03, 1.652, 0.078), (0.012, 0.014, 0.013)) for s in (-1, 1)),  # muzzle beside the mouth
        ], 0.02)
        head = Union([skull, face], 0.03)
        # eye sockets
        for s in (-1, 1):
            head = Sub(head, Ellipsoid(self.eye_c[s] + v(0, 0.001, 0.0185), (0.0225 * es, 0.0152 * es, 0.0155)), 0.007)
        # nose
        nl = f["nose"]
        nose = Union([
            Cone(v(0, 1.722, 0.094), v(0, 1.684, 0.104 + 0.014 * nl), 0.0058, 0.0082),
            Sphere(v(0, 1.681, 0.1015 + 0.015 * nl), 0.009),
            *(Sphere(v(s * 0.0108, 1.676, 0.0985 + 0.007 * nl), 0.0068) for s in (-1, 1)),  # alae
        ], 0.008)
        nose = Sub(nose, Union([Sphere(v(s * 0.0068, 1.6705, 0.104 + 0.009 * nl), 0.0032) for s in (-1, 1)]), 0.002)
        head = Union([head, nose], 0.006)
        # lips
        # wide and shallow: they follow the curve of the teeth instead of
        # pushing forward
        lw = 0.0235 * f["lips"]
        lips = Union([
            Ellipsoid(v(0, 1.6495, 0.0905), (lw, 0.0064 if not female else 0.0074, 0.0078)),
            *(Ellipsoid(v(s * lw * 0.4, 1.6505, 0.0905), (lw * 0.5, 0.0058, 0.0075)) for s in (-1, 1)),  # cupid's bow
            Ellipsoid(v(0, 1.639, 0.0885), (lw * 0.8, 0.0078 if not female else 0.009, 0.0082)),
            Cone(v(0, 1.665, 0.102), v(0, 1.655, 0.104), 0.004, 0.005),  # philtrum
        ], 0.006)
        head = Union([head, lips], 0.006)
        head = Sub(head, Capsule(v(-lw * 1.02, 1.645, 0.0975), v(lw * 1.02, 1.645, 0.0975), 0.0015), 0.0012)  # mouth line
        for s in (-1, 1):  # corner dimples
            head = Sub(head, Sphere(v(s * lw * 1.04, 1.6455, 0.0885), 0.0024), 0.002)
        # ears
        for s in (-1, 1):
            ear = Ellipsoid(v(s * 0.08, 1.706, -0.008), (0.009, 0.026, 0.016), rot_xyz(0, s * 0.3, 0))
            ear = Sub(ear, Ellipsoid(v(s * 0.0865, 1.708, -0.005), (0.005, 0.016, 0.009)), 0.003)
            head = Union([head, ear], 0.004)
        self.skin = head
        # eyeballs (own material) and lids (skin)
        self.eyes = Union([Sphere(self.eye_c[s], self.eye_r) for s in (-1, 1)], 0)
        lids = []
        for s in (-1, 1):
            c = self.eye_c[s]
            upper = Inter([Sphere(c, self.eye_r + 0.0022), Plane(v(0, -1, 0), -(c[1] + 0.0042 * f["eye"]))], 0.002)
            fold = Inter([Sphere(c + v(0, 0.002, -0.001), self.eye_r + 0.0034), Plane(v(0, -1, 0), -(c[1] + 0.0092 * f["eye"]))], 0.003)
            lower = Inter([Sphere(c, self.eye_r + 0.0013), Plane(v(0, 1, 0), c[1] - 0.0093 * f["eye"])], 0.002)
            lids += [fold]
            lids += [upper, lower]
        self.lids = Union(lids, 0)
        self.skin = Union([self.skin, self.lids], 0.002)
