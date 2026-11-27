"""Compares gf_route_pass0 (C++) with a line-by-line Python transcription of the Lua code in gps_zone_hud.lua (mm3Route pass 0).
    python tools/verify_route.py path/to/libgpsfast.so   (Linux)   |   python tools/verify_route.py path\\to\\gpsfast.dll  (32-bit Python only)
"""
import ctypes, math, random, sys

class GfRoute(ctypes.Structure):
    _fields_ = [(n, ctypes.c_double) for n in "t S R cx cy bp sq hw ca sa mpx mpy pfx pfy d2min base cv rr cw ch rin".split()] + \
               [("rect", ctypes.c_int), ("rfade", ctypes.c_int)]
class GfRouteOut(ctypes.Structure):
    _fields_ = [(n, ctypes.POINTER(ctypes.c_double)) for n in "x1 y1 x2 y2 h1 h2 am nx ny".split()] + [("cap", ctypes.c_int)]

def clip_circle(ax, ay, bx, by, cx, cy, r):
    dx, dy, fx, fy = bx - ax, by - ay, ax - cx, ay - cy
    a = dx * dx + dy * dy
    if a < 1e-12:
        return (ax, ay, ax, ay) if fx * fx + fy * fy <= r * r else None
    b, c = 2 * (fx * dx + fy * dy), fx * fx + fy * fy - r * r
    disc = b * b - 4 * a * c
    if disc < 0: return None
    sq = math.sqrt(disc); t0, t1 = (-b - sq) / (2 * a), (-b + sq) / (2 * a)
    if t1 < 0 or t0 > 1: return None
    t0, t1 = max(t0, 0), min(t1, 1)
    return ax + t0 * dx, ay + t0 * dy, ax + t1 * dx, ay + t1 * dy

def clip_rect(x1, y1, x2, y2, cx, cy, rw, rh):          # MM.clipSegRect, transcribed
    dx, dy = x2 - x1, y2 - y1
    t0, t1 = 0.0, 1.0
    for p, q in ((-dx, x1 - (cx - rw)), (dx, (cx + rw) - x1), (-dy, y1 - (cy - rh)), (dy, (cy + rh) - y1)):
        if p == 0:
            if q < 0: return None
        else:
            t = q / p
            if p < 0:
                if t > t1: return None
                if t > t0: t0 = t
            else:
                if t < t0: return None
                if t < t1: t1 = t
    return x1 + t0 * dx, y1 + t0 * dy, x1 + t1 * dx, y1 + t1 * dy

def smooth01(t): return 0 if t <= 0 else (1 if t >= 1 else t * t * (3 - 2 * t))

def reference(p, wx, wy):
    def ralpha(x, y):
        dx, dy = x - p.cx, y - p.cy
        t = max(abs(dx) / p.cw, abs(dy) / p.ch) if p.rect else math.hypot(dx, dy) / p.R
        a = 1 - smooth01((t - 0.18) / 0.72)
        return a * smooth01(math.hypot(x - p.pfx, y - p.pfy) / (p.R * 0.20))
    n = len(wx); fx, fy = [0.0], [0.0]; lastx = lasty = 0.0
    if not p.rfade:
        dx, dy = wx[0] - p.mpx, wy[0] - p.mpy
        x, y = dx * p.ca - dy * p.sa, dx * p.sa + dy * p.ca
        if x * x + y * y < (0.3 * p.hw) ** 2: fx[0], fy[0] = x, y; lastx, lasty = x, y
    for i in range(n):
        dx, dy = wx[i] - p.mpx, wy[i] - p.mpy
        x, y = dx * p.ca - dy * p.sa, dx * p.sa + dy * p.ca
        if (x - lastx) ** 2 + (y - lasty) ** 2 >= p.d2min or i == n - 1:
            fx.append(x); fy.append(y); lastx, lasty = x, y
    vmin = max(-1.45, -0.7 / p.t) if p.t > 0.0001 else -1.45
    def proj(u, v):
        v = max(v, vmin); w = 1 / (1 + p.t * v)
        return p.cx + (u * w / p.S) * p.R, p.cy + (p.bp - v * p.sq * w / p.S) * p.R, w
    out = []
    for k in range(len(fx) - 1):
        ax, ay, bx, by = fx[k], fy[k], fx[k + 1], fy[k + 1]
        rr, cv = p.rr, p.cv
        if (ax > rr and bx > rr) or (ax < -rr and bx < -rr) or (ay > cv + rr and by > cv + rr) or (ay < cv - rr and by < cv - rr): continue
        c = clip_circle(ax, ay, bx, by, 0, cv, rr)
        if not c: continue
        x1, y1, x2, y2 = c
        sx1, sy1, w1 = proj(x1 / p.hw, y1 / p.hw); sx2, sy2, w2 = proj(x2 / p.hw, y2 / p.hw)
        q = clip_rect(sx1, sy1, sx2, sy2, p.cx, p.cy, p.cw - p.rin, p.ch - p.rin) if p.rect else clip_circle(sx1, sy1, sx2, sy2, p.cx, p.cy, p.R - p.rin)
        if not q: continue
        qx1, qy1, qx2, qy2 = q
        fl = math.hypot(sx2 - sx1, sy2 - sy1); t1, t2 = 0.0, 1.0
        if fl > 0.001: t1 = math.hypot(qx1 - sx1, qy1 - sy1) / fl; t2 = math.hypot(qx2 - sx1, qy2 - sy1) / fl
        h1 = p.base * (w1 + (w2 - w1) * t1) / 2; h2 = p.base * (w1 + (w2 - w1) * t2) / 2
        ddx, ddy = qx2 - qx1, qy2 - qy1; ln = math.hypot(ddx, ddy); am = 1.0
        if p.rfade:
            am = (ralpha(qx1, qy1) + ralpha(qx2, qy2)) * 0.5
            if am < 0.01: ln = 0
        if ln > 0.01:
            ux, uy = ddx / ln, ddy / ln; ns = 1
            if p.rfade: ns = max(1, min(12, math.ceil(ln / (p.R * 0.05))))
            for s in range(1, ns + 1):
                f0, f1 = (s - 1) / ns, s / ns
                a_, b_ = (qx1 + ddx * f0, qy1 + ddy * f0), (qx1 + ddx * f1, qy1 + ddy * f1)
                am_ = (ralpha(*a_) + ralpha(*b_)) * 0.5 if p.rfade else am
                if am_ >= 0.01: out.append((a_[0], a_[1], b_[0], b_[1], h1 + (h2 - h1) * f0, h1 + (h2 - h1) * f1, am_, -uy, ux))
    return out

lib = ctypes.CDLL(sys.argv[1] if len(sys.argv) > 1 else "/tmp/libgpsfast.so")
lib.gf_route_pass0.argtypes = [ctypes.POINTER(GfRoute), ctypes.POINTER(ctypes.c_double), ctypes.POINTER(ctypes.c_double), ctypes.c_int, ctypes.POINTER(GfRouteOut)]
lib.gf_route_pass0.restype = ctypes.c_int
random.seed(7); worst = 0.0; frames = 0; pieces = 0
for it in range(400):
    p = GfRoute(); hw = random.uniform(80, 300); p.hw = hw; p.R = random.uniform(60, 160)
    p.t = random.choice([0.0, random.uniform(0.05, 0.6)]); p.S = random.uniform(0.7, 1.3); p.bp = random.uniform(0.3, 0.7); p.sq = random.uniform(0.7, 1.0)
    p.cx, p.cy = random.uniform(100, 500), random.uniform(500, 800); a = random.uniform(0, 6.283); p.ca, p.sa = math.cos(a), math.sin(a)
    p.mpx, p.mpy = random.uniform(-3000, 3000), random.uniform(-3000, 3000); p.cv, p.rr = 0.6 * hw, 1.8 * hw
    p.d2min = (1.2 * p.S * hw / p.R) ** 2; p.base = random.uniform(3, 14); p.rect = random.choice([0, 1]); p.rfade = random.choice([0, 1])
    p.cw, p.ch, p.rin = (p.R * 1.35, p.R * 0.85, random.choice([0.0, 2.0])) if p.rect else (0.0, 0.0, random.choice([0.0, 2.0]))
    p.pfx, p.pfy = proj_pf = (p.cx, p.cy + 0.3 * p.R)
    n = random.randint(1, 120); x, y = p.mpx, p.mpy; wx, wy = [], []; hd = random.uniform(0, 6.28)
    for i in range(n):
        hd += random.uniform(-0.4, 0.4); x += math.cos(hd) * random.uniform(5, 40); y += math.sin(hd) * random.uniform(5, 40); wx.append(x); wy.append(y)
    ref = reference(p, wx, wy)
    cap = 8000; cols = [(ctypes.c_double * cap)() for _ in range(9)]; o = GfRouteOut(*[ctypes.cast(c, ctypes.POINTER(ctypes.c_double)) for c in cols], cap)
    W = (ctypes.c_double * n)(*wx); Wy = (ctypes.c_double * n)(*wy)
    got = lib.gf_route_pass0(ctypes.byref(p), W, Wy, n, ctypes.byref(o))
    assert got == len(ref), f"iteration {it}: piece count {got} vs reference {len(ref)}"
    for i, row in enumerate(ref):
        for j in range(9): worst = max(worst, abs(cols[j][i] - row[j]))
    frames += 1; pieces += got
print(f"{frames} random routes, {pieces} pieces compared, largest difference {worst:.3g}")
assert worst < 1e-6, "MISMATCH"
print("OK")
