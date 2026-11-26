#include <cstdio>
#include <cmath>
#include <vector>
extern "C" {
int gf_version(void);
void gf_mesh_uv(float*, const float*, const float*, int, double, double, double, double);
int gf_chaikin3(const double*, const double*, int, double*, double*, int);
int gf_route_ahead(const double*, const double*, int, int*, double, double, double, double*, double*);
}
static int fails = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL line %d: %s\n", __LINE__, #c); ++fails; } } while (0)
int main() {
    CHECK(gf_version() == 1);
    // mesh uv
    float uv[4]; float mu[2] = {10, -5}, mv[2] = {2, 7};
    gf_mesh_uv(uv, mu, mv, 2, 0.5, 0.25, 0.01, 0.02);
    CHECK(std::fabs(uv[0] - (0.5 + 10 * 0.01 + 2 * 0.02)) < 1e-6);
    CHECK(std::fabs(uv[1] - (0.25 + 10 * 0.02 - 2 * 0.01)) < 1e-6);
    CHECK(std::fabs(uv[2] - (0.5 - 5 * 0.01 + 7 * 0.02)) < 1e-6);
    // chaikin: 3 points -> 24, end points kept, first inner points 0.75/0.25 of the first pass
    double ix[3] = {0, 100, 100}, iy[3] = {0, 0, 100}, ox[64], oy[64];
    int n = gf_chaikin3(ix, iy, 3, ox, oy, 64);
    CHECK(n == 24); CHECK(ox[0] == 0 && oy[0] == 0 && ox[n - 1] == 100 && oy[n - 1] == 100);
    CHECK(gf_chaikin3(ix, iy, 3, ox, oy, 10) == -1);
    CHECK(gf_chaikin3(ix, iy, 1, ox, oy, 64) == 1);
    CHECK(gf_chaikin3(ix, iy, 0, ox, oy, 64) == 0);
    // route ahead on a straight line x = 0..100, player at (30, 5)
    std::vector<double> sx, sy; for (int i = 0; i <= 10; ++i) { sx.push_back(i * 10); sy.push_back(0); }
    double wx[16], wy[16]; int si = 1;
    int k = gf_route_ahead(sx.data(), sy.data(), 11, &si, 30, 5, 1e12, wx, wy);
    CHECK(si == 3);                       // tie between seg 20..30 (t=1) and seg 30..40 (t=0): the first one wins, like the Lua loop
    CHECK(std::fabs(wx[0] - 30) < 1e-9 && std::fabs(wy[0]) < 1e-9);
    CHECK(k == 1 + (11 - si));            // start point + remaining curve points
    CHECK(wx[k - 1] == 100);
    // distance limit cuts the list
    si = 1; k = gf_route_ahead(sx.data(), sy.data(), 11, &si, 0, 0, 15.0 * 15.0, wx, wy);
    CHECK(k == 3);                        // start, 10, 20 (20 is the first one farther than 15)
    // single point
    si = 1; k = gf_route_ahead(sx.data(), sy.data(), 1, &si, 5, 5, 1, wx, wy);
    CHECK(k == 1 && wx[0] == 0);
    std::printf(fails ? "%d test(s) failed\n" : "all tests passed\n", fails);
    return fails ? 1 : 0;
}
