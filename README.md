# gpsfast (native helpers for gps_zone_hud.lua)

32-bit C++ DLL for GTA SA-MP / MoonLoader. It only does math (mesh UVs, route smoothing, "route ahead of the player"),
so it never touches game or ImGui memory. `gps_zone_hud.lua` loads it through FFI and falls back to its own Lua code if the DLL is missing.

## Build on GitHub
1. Create a repo and push everything in this folder (keep `.github/workflows/build.yml` and `gpsfast/`).
2. Open the **Actions** tab -> **build-gpsfast** -> wait for the green check (it builds 32-bit Release and runs the tests).
3. Download the **gpsfast** artifact (zip) -> extract `gpsfast.dll`.

## Install
- Native helpers are OPT-IN: put `gpsfast.dll` in `moonloader\resource\gps_radar\` AND create an empty file named `gpsfast.enable` there. Without that file the DLL is never loaded.
- Replace `moonloader\gps_zone_hud.lua` with the one from this folder.
- Reload scripts (Ctrl+R). The MoonLoader console prints either `gpsfast.dll loaded ...` or the reason it was not used.

## Local build (optional, Visual Studio)
    cmake -S gpsfast -B build -A Win32
    cmake --build build --config Release

## Sharper far side of the 3D map (optional)
    pip install pillow
    python tools/make_radar_half.py "C:\path\to\moonloader\resource\gps_radar"
This writes `radar_h.png` / `radar_night_h.png` (half size, pre-filtered) next to your maps. The tilted minimap uses them automatically when they exist.

## What the DLL does now (gpsfast.dll v2)
- mesh texture coordinates, route smoothing, route-ahead search (v1)
- `gf_route_pass0`: the per-frame 3D route math (thin, clip, tilt-project, fade, cut into pieces).
  The script first runs it side by side with its own Lua version for ~120 frames and compares every piece; any difference switches the native part off for good.
- `python tools/verify_route.py <libgpsfast.so>` repeats that comparison offline (random routes) against a transcription of the Lua code.
