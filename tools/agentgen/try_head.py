import sys, time
import numpy as np
from anatomy import joints, Body, Head
from preview import render
from sdf import v
J = joints(sys.argv[1]); out = sys.argv[2]
t = time.time()
hd = Head()
layers = [("skin", hd.skin, (0.78, 0.56, 0.44)), ("eyes", hd.eyes, (0.92, 0.92, 0.9))]
render(layers, out + "/head_front.png", v(0, 1.71, 0), 0.14, 0.0, 360, 400)
render(layers, out + "/head_34.png", v(0, 1.71, 0), 0.14, 0.7, 360, 400)
render(layers, out + "/head_side.png", v(0, 1.71, 0), 0.14, 1.5708, 360, 400)
bd = Body(J)
render([("body", bd.base, (0.7, 0.7, 0.72)), *layers], out + "/body_front.png", v(0, 0.92, 0), 0.95, 0.0, 400, 400)
render([("body", bd.base, (0.7, 0.7, 0.72)), *layers], out + "/body_34.png", v(0.3, 0.92, 0), 0.95, 0.6, 400, 400)
print("took", time.time() - t)
