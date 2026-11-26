# gpsfast (native helpers for gps_zone_hud.lua)

32-bit C++ DLL for GTA SA-MP / MoonLoader. It only does math (mesh UVs, route smoothing, "route ahead of the player"),
so it never touches game or ImGui memory. `gps_zone_hud.lua` loads it through FFI and falls back to its own Lua code if the DLL is missing.

## Build on GitHub
1. Create a repo and push everything in this folder (keep `.github/workflows/build.yml` and `gpsfast/`).
2. Open the **Actions** tab -> **build-gpsfast** -> wait for the green check (it builds 32-bit Release and runs the tests).
3. Download the **gpsfast** artifact (zip) -> extract `gpsfast.dll`.

## Install
- Put `gpsfast.dll` in `moonloader\resource\gps_radar\` (or `moonloader\lib\`).
- Replace `moonloader\gps_zone_hud.lua` with the one from this folder.
- Reload scripts (Ctrl+R). The MoonLoader console prints either `gpsfast.dll loaded ...` or the reason it was not used.

## Local build (optional, Visual Studio)
    cmake -S gpsfast -B build -A Win32
    cmake --build build --config Release
