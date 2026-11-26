// gpsfast.dll - native helpers for gps_zone_hud.lua (GTA SA-MP / MoonLoader, 32-bit).
// Pure math, no game or ImGui structures are touched, so it cannot crash on a mimgui version mismatch.
// The Lua script loads it through LuaJIT FFI and falls back to its own Lua code when the DLL is missing.
#include <vector>
#include <cstring>

#if defined(_WIN32)
  #define GF_API extern "C" __declspec(dllexport)
#else
  #define GF_API extern "C" __attribute__((visibility("default")))
#endif

#define GF_VERSION 1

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
