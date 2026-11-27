// gpsfast.dll - native helpers for gps_zone_hud.lua (GTA SA-MP / MoonLoader, 32-bit).
// Pure math, no game or ImGui structures are touched, so it cannot crash on a mimgui version mismatch.
// The Lua script loads it through LuaJIT FFI and falls back to its own Lua code when the DLL is missing.
#include <vector>
#include <cstring>
#include <cmath>
#include <algorithm>

#if defined(_WIN32)
  #define GF_API extern "C" __declspec(dllexport)
#else
  #define GF_API extern "C" __attribute__((visibility("default")))
#endif

#define GF_VERSION 2

GF_API int gf_version(void) { return GF_VERSION; }

// Per-frame texture coordinates of the cached radar mesh (replaces MM.meshUV):
//   u = c0 + mu*A + mv*B      v = c1 + mu*B - mv*A
// uv is an interleaved float array (ImVec2[nv]), mu/mv are float[nv].
GF_API void gf_mesh_uv(float* uv, const float* mu, const float* mv, int nv,
                       double c0, double c1, double A, double B) {
    if (!uv || !mu || !mv) return;
    for (int i = 0; i < nv; ++i) {
        const double u = mu[i], v = mv[i];
        uv[2 * i]     = (float)(c0 + u * A + v * B);
        uv[2 * i + 1] = (float)(c1 + u * B - v * A);
    }
}

// Three passes of Chaikin corner cutting (replaces chaikin(chaikin(chaikin(pts)))).
// Each pass turns m points into 2m (end points are kept). For n < 2 the points are just copied.
// Returns the number of output points (n*8 for n >= 2), or -1 if cap is too small / on error.
GF_API int gf_chaikin3(const double* ix, const double* iy, int n, double* ox, double* oy, int cap) {
    if (!ix || !iy || !ox || !oy || n < 0) return -1;
    if (n < 2) {
        if (cap < n) return -1;
        for (int i = 0; i < n; ++i) { ox[i] = ix[i]; oy[i] = iy[i]; }
        return n;
    }
    try {
        std::vector<double> ax(ix, ix + n), ay(iy, iy + n), bx, by;
        for (int pass = 0; pass < 3; ++pass) {
            const int m = (int)ax.size();
            bx.clear(); by.clear();
            bx.reserve(2 * m); by.reserve(2 * m);
            bx.push_back(ax[0]); by.push_back(ay[0]);
            for (int i = 0; i + 1 < m; ++i) {
                bx.push_back(ax[i] * 0.75 + ax[i + 1] * 0.25); by.push_back(ay[i] * 0.75 + ay[i + 1] * 0.25);
                bx.push_back(ax[i] * 0.25 + ax[i + 1] * 0.75); by.push_back(ay[i] * 0.25 + ay[i + 1] * 0.75);
            }
            bx.push_back(ax[m - 1]); by.push_back(ay[m - 1]);
            ax.swap(bx); ay.swap(by);
        }
        const int total = (int)ax.size();
        if (total > cap) return -1;
        std::memcpy(ox, ax.data(), sizeof(double) * total);
        std::memcpy(oy, ay.data(), sizeof(double) * total);
        return total;
    } catch (...) { return -1; }
}

// The part of the smoothed route that is still ahead of the player (replaces the search in routeSmooth).
// *si is the 1-based segment index found last frame (updated). Output starts with the point on the
// segment closest to the player, then the following curve points until one is farther than sqrt(lim2).
// wx/wy must hold at least sn entries. Returns the number of output points.
GF_API int gf_route_ahead(const double* sx, const double* sy, int sn, int* si,
                          double px, double py, double lim2, double* wx, double* wy) {
    if (!sx || !sy || !si || !wx || !wy || sn < 1) return 0;
    if (sn == 1) { wx[0] = sx[0]; wy[0] = sy[0]; *si = 1; return 1; }
    const int s0 = *si - 1;
    int lo = s0 - 6; if (lo < 0) lo = 0;
    int hi = s0 + 60; if (hi > sn - 2) hi = sn - 2;
    int bi = lo; double bd = 1e30, bt = 0;
    for (int i = lo; i <= hi; ++i) {
        const double ax = sx[i], ay = sy[i];
        const double dx = sx[i + 1] - ax, dy = sy[i + 1] - ay;
        const double l2 = dx * dx + dy * dy;
        double t = l2 > 1e-9 ? ((px - ax) * dx + (py - ay) * dy) / l2 : 0.0;
        if (t < 0) t = 0; else if (t > 1) t = 1;
        const double ex = ax + dx * t - px, ey = ay + dy * t - py;
        const double d = ex * ex + ey * ey;
        if (d < bd) { bd = d; bi = i; bt = t; }
    }
    if (bi > sn - 2) bi = sn - 2;
    *si = bi + 1;
    wx[0] = sx[bi] + (sx[bi + 1] - sx[bi]) * bt;
    wy[0] = sy[bi] + (sy[bi + 1] - sy[bi]) * bt;
    int n = 1;
    for (int i = bi + 1; i < sn; ++i) {
        wx[n] = sx[i]; wy[n] = sy[i]; ++n;
        const double dx = sx[i] - px, dy = sy[i] - py;
        if (dx * dx + dy * dy > lim2) break;
    }
    return n;
}

// ---------------------------------------------------------------------------------------------------------------
// gf_route_pass0: the per-frame "pass 0" of the 3D route in gps_zone_hud.lua (mm3Route):
//   thin the smoothed route, clip every segment against the circle, project it with the tilt (mmProjUV), clip it
//   against the radar (rounded rect or circle), and cut it into short pieces with a perspective width and a fade alpha.
// Output = the same arrays the Lua code builds (MM.RP). The Lua side checks this against its own Lua version first.
// ---------------------------------------------------------------------------------------------------------------
extern "C" {
typedef struct {
    double t, S, R, cx, cy, bp, sq, hw;     // MM.t, MM.S, MM.R, MM.cx, MM.cy, MM.bp, MM.sq, MM.hw
    double ca, sa, mpx, mpy;                // camera sin/cos and player position
    double pfx, pfy;                        // projected player position (MM.pfx / MM.pfy)
    double d2min, base, cv, rr;             // thinning distance^2, line width, circle centre/radius used for the first clip
    double cw, ch, rin;                     // frame half sizes (rect mode) and inner inset
    int rect, rfade;
} GfRoute;
typedef struct { double *x1, *y1, *x2, *y2, *h1, *h2, *am, *nx, *ny; int cap; } GfRouteOut;
}

static bool gf_clip_circle(double ax, double ay, double bx, double by, double cx, double cy, double r,
                           double& x1, double& y1, double& x2, double& y2) {
    const double dx = bx - ax, dy = by - ay, fx = ax - cx, fy = ay - cy;
    const double a = dx * dx + dy * dy;
    if (a < 1e-12) {
        if (fx * fx + fy * fy > r * r) return false;
        x1 = x2 = ax; y1 = y2 = ay; return true;
    }
    const double b = 2 * (fx * dx + fy * dy), c = fx * fx + fy * fy - r * r;
    const double disc = b * b - 4 * a * c;
    if (disc < 0) return false;
    const double sq = std::sqrt(disc);
    double t0 = (-b - sq) / (2 * a), t1 = (-b + sq) / (2 * a);
    if (t1 < 0 || t0 > 1) return false;
    if (t0 < 0) t0 = 0;
    if (t1 > 1) t1 = 1;
    x1 = ax + t0 * dx; y1 = ay + t0 * dy; x2 = ax + t1 * dx; y2 = ay + t1 * dy;
    return true;
}

// Liang-Barsky, same order of edges / early exits as MM.clipSegRect in the script
static bool gf_clip_rect(double x1, double y1, double x2, double y2, double cx, double cy, double rw, double rh,
                         double& ox1, double& oy1, double& ox2, double& oy2) {
    const double dx = x2 - x1, dy = y2 - y1;
    double t0 = 0, t1 = 1;
    const double P[4] = { -dx, dx, -dy, dy };
    const double Q[4] = { x1 - (cx - rw), (cx + rw) - x1, y1 - (cy - rh), (cy + rh) - y1 };
    for (int i = 0; i < 4; ++i) {
        const double p = P[i], q = Q[i];
        if (p == 0) { if (q < 0) return false; }
        else {
            const double t = q / p;
            if (p < 0) { if (t > t1) return false; if (t > t0) t0 = t; }
            else       { if (t < t0) return false; if (t < t1) t1 = t; }
        }
    }
    ox1 = x1 + t0 * dx; oy1 = y1 + t0 * dy; ox2 = x1 + t1 * dx; oy2 = y1 + t1 * dy;
    return true;
}

static inline double gf_smooth01(double t) { return t <= 0 ? 0 : (t >= 1 ? 1 : t * t * (3 - 2 * t)); }

static double gf_route_alpha(const GfRoute* p, double x, double y) {
    const double dx = x - p->cx, dy = y - p->cy;
    const double d = std::sqrt(dx * dx + dy * dy);
    const double t = p->rect ? std::max(std::fabs(dx) / p->cw, std::fabs(dy) / p->ch) : d / p->R;
    const double a = 1 - gf_smooth01((t - 0.18) / 0.72);
    const double pdx = x - p->pfx, pdy = y - p->pfy;
    return a * gf_smooth01(std::sqrt(pdx * pdx + pdy * pdy) / (p->R * 0.20));
}

// returns the number of pieces written (>= 0), or -1 when the output arrays are too small / on error (the script then uses its Lua code)
GF_API int gf_route_pass0(const GfRoute* p, const double* wx, const double* wy, int n, const GfRouteOut* o) {
    if (!p || !wx || !wy || !o || n < 1 || !o->x1) return -1;
    try {
        static std::vector<double> fx, fy;
        fx.assign((size_t)n + 2, 0.0); fy.assign((size_t)n + 2, 0.0);
        int nf = 1;
        double lastx = 0, lasty = 0;
        if (!p->rfade) {                                    // fading off: no short hook from the arrow to the road
            const double dx = wx[0] - p->mpx, dy = wy[0] - p->mpy;
            const double x = dx * p->ca - dy * p->sa, y = dx * p->sa + dy * p->ca;
            const double lim = 0.3 * p->hw;
            if (x * x + y * y < lim * lim) { fx[0] = x; fy[0] = y; lastx = x; lasty = y; }
        }
        for (int i = 0; i < n; ++i) {
            const double dx = wx[i] - p->mpx, dy = wy[i] - p->mpy;
            const double x = dx * p->ca - dy * p->sa, y = dx * p->sa + dy * p->ca;
            const double ex = x - lastx, ey = y - lasty;
            if (ex * ex + ey * ey >= p->d2min || i == n - 1) { fx[nf] = x; fy[nf] = y; ++nf; lastx = x; lasty = y; }
        }
        const double vmin = (p->t > 0.0001) ? std::max(-1.45, -0.7 / p->t) : -1.45;
        const double rr = p->rr, cv = p->cv, hw = p->hw;
        int np = 0;
        for (int k = 0; k + 1 < nf; ++k) {
            const double ax = fx[k], ay = fy[k], bx = fx[k + 1], by = fy[k + 1];
            if ((ax > rr && bx > rr) || (ax < -rr && bx < -rr) || (ay > cv + rr && by > cv + rr) || (ay < cv - rr && by < cv - rr)) continue;
            double x1, y1, x2, y2;
            if (!gf_clip_circle(ax, ay, bx, by, 0, cv, rr, x1, y1, x2, y2)) continue;
            // mmProjUV for both ends
            double u1 = x1 / hw, v1 = y1 / hw, u2 = x2 / hw, v2 = y2 / hw;
            if (v1 < vmin) v1 = vmin;
            if (v2 < vmin) v2 = vmin;
            const double w1 = 1 / (1 + p->t * v1), w2 = 1 / (1 + p->t * v2);
            const double sx1 = p->cx + (u1 * w1 / p->S) * p->R, sy1 = p->cy + (p->bp - v1 * p->sq * w1 / p->S) * p->R;
            const double sx2 = p->cx + (u2 * w2 / p->S) * p->R, sy2 = p->cy + (p->bp - v2 * p->sq * w2 / p->S) * p->R;
            double qx1, qy1, qx2, qy2;
            const bool ok = p->rect ? gf_clip_rect(sx1, sy1, sx2, sy2, p->cx, p->cy, p->cw - p->rin, p->ch - p->rin, qx1, qy1, qx2, qy2)
                                    : gf_clip_circle(sx1, sy1, sx2, sy2, p->cx, p->cy, p->R - p->rin, qx1, qy1, qx2, qy2);
            if (!ok) continue;
            const double fl = std::sqrt((sx2 - sx1) * (sx2 - sx1) + (sy2 - sy1) * (sy2 - sy1));
            double t1 = 0, t2 = 1;
            if (fl > 0.001) {
                t1 = std::sqrt((qx1 - sx1) * (qx1 - sx1) + (qy1 - sy1) * (qy1 - sy1)) / fl;
                t2 = std::sqrt((qx2 - sx1) * (qx2 - sx1) + (qy2 - sy1) * (qy2 - sy1)) / fl;
            }
            const double h1 = p->base * (w1 + (w2 - w1) * t1) / 2, h2 = p->base * (w1 + (w2 - w1) * t2) / 2;
            const double ddx = qx2 - qx1, ddy = qy2 - qy1;
            double len = std::sqrt(ddx * ddx + ddy * ddy);
            double am = 1;
            if (p->rfade) {
                am = (gf_route_alpha(p, qx1, qy1) + gf_route_alpha(p, qx2, qy2)) * 0.5;
                if (am < 0.01) len = 0;
            }
            if (len > 0.01) {
                const double ux = ddx / len, uy = ddy / len;
                int ns = 1;
                if (p->rfade) { ns = (int)std::ceil(len / (p->R * 0.05)); if (ns < 1) ns = 1; if (ns > 12) ns = 12; }
                for (int s = 1; s <= ns; ++s) {
                    const double f0 = (double)(s - 1) / ns, f1 = (double)s / ns;
                    const double ax_ = qx1 + ddx * f0, ay_ = qy1 + ddy * f0, bx_ = qx1 + ddx * f1, by_ = qy1 + ddy * f1;
                    double am_ = am;
                    if (p->rfade) am_ = (gf_route_alpha(p, ax_, ay_) + gf_route_alpha(p, bx_, by_)) * 0.5;
                    if (am_ >= 0.01) {
                        if (np >= o->cap) return -1;
                        o->x1[np] = ax_; o->y1[np] = ay_; o->x2[np] = bx_; o->y2[np] = by_;
                        o->h1[np] = h1 + (h2 - h1) * f0; o->h2[np] = h1 + (h2 - h1) * f1; o->am[np] = am_;
                        o->nx[np] = -uy; o->ny[np] = ux;
                        ++np;
                    }
                }
            }
        }
        return np;
    } catch (...) { return -1; }
}
