script_name("GPS Radar + Zone HUD")
script_author("Merged: MoonLoader GPS Radar (minimap + big map + GPS) and FiveM Zone HUD")

require "lib.moonloader"
pcall(function() require('hudmenu').autoHide(require 'mimgui') end)   -- hide while not spawned / paused / frozen

-- Icons: put the "icons" folder in  moonloader\resource\gps_radar\icons\  (default GTA SA radar sprites, radar_*.png).
-- Save this file as UTF-8 (the blip names below contain accents; imgui reads UTF-8).
--
--   Alt                   open / close the big map (or /gpsmap)
--   Mouse drag            pan the map            Space = back to your position
--   Wheel / PgUp / PgDn   zoom
--   Up / Down             select a blip group    Left / Right = pick one inside the group
--   Enter                 set / clear the GPS destination at the CROSS in the middle of the screen
--   Double click          set / clear the GPS destination where you clicked
--   Num+ / Num-           minimap zoom
--   /gpsradar             toggle everything      /gpsradar debug = status
--   /gpsradaredit         move / resize the minimap; also holds the 3D view (GTA V style tilt),
--                         the edge fade options and the GPS line color picker

-- This single script contains both former scripts. Each lives in its own do-block so their
-- local variables never clash (and the 200-locals-per-chunk limit is not hit).
-- Remove the old gps_radar.lua and boxzone.lua from moonloader\ when you use this file.

local SHARED = { bigmapOpen = false,    -- set by the GPS radar, read by the zone HUD
    radarEnabled = true,                 -- the radar's master switch (Minimap option / /gpsradar); the zone box hides with it
    navOnlyInVehicle = true,             -- turn banner / distance pill only while driving (false = also on foot)
    recalcShow = 1.6,                    -- 'Recalculating route' stays on the banner at least this long (seconds)
}
-- region for the zone box subtitle, from the game's own region rectangles (x1, y1, x2, y2): 3 cities first, then counties
SHARED.regions = {
    { 'Los Santos',    44, -2892, 2997,  -768 },
    { 'San Fierro', -2997, -1115, -1213, 1659 },
    { 'Las Venturas', 869,   596, 2997, 2993 },
    { 'Red County', -1213,  -768, 2997,   596 },
    { 'Flint County', -1213, -2892,   44,  -768 },
    { 'Whetstone', -2997, -2892, -1213, -1115 },
    { 'Bone County', -480,   596,  869, 2993 },
    { 'Tierra Robada', -2997, 1659, -480, 2993 },
    { 'Tierra Robada', -1213,  596, -480, 1659 },
}
function SHARED.cityAt(x, y)
    for _, r in ipairs(SHARED.regions) do
        if x >= r[2] and x <= r[4] and y >= r[3] and y <= r[5] then return r[1] end
    end
end
local M = { gps = {}, box = {} }        -- init / tick / terminate of both parts

-- =====================================================================================
--  PART 1 : GPS RADAR
-- =====================================================================================
do
    local imgui  = require 'mimgui'
    local sampev = require 'samp.events'
    local ffi    = require 'ffi'
    local bit    = require 'bit'

    -- "big map is open" flag, read by the Zone HUD below (hides it while the big map is shown)
    -- also published as a Windows atom so the OTHER scripts (hunger.lua, server_info_widget.lua ...) hide while the map is open
    pcall(ffi.cdef, "unsigned short GlobalAddAtomA(const char*); unsigned short GlobalFindAtomA(const char*); unsigned short GlobalDeleteAtom(unsigned short);")
    local ATOM = 'GPSRADAR_BIGMAP_OPEN'
    local function setBigmapFlag(on)
        SHARED.bigmapOpen = on and true or false
        pcall(function()
            if on then
                if ffi.C.GlobalFindAtomA(ATOM) == 0 then ffi.C.GlobalAddAtomA(ATOM) end
            else
                for _ = 1, 8 do                      -- atoms are ref-counted: remove every reference
                    local a = ffi.C.GlobalFindAtomA(ATOM)
                    if a == 0 then break end
                    ffi.C.GlobalDeleteAtom(a)
                end
            end
        end)
    end
    local new    = imgui.new
    local P      = imgui.ImVec2

    local sin, cos, atan2, rad, sqrt = math.sin, math.cos, math.atan2, math.rad, math.sqrt
    local min, max, abs, floor, exp  = math.min, math.max, math.abs, math.floor, math.exp

    -- ====================== CONFIG (from the original config.lua) ======================
    local MINIMAP_X      = 35     -- distance from the left edge   (1920x1080 virtual px)
    local MINIMAP_Y      = 25     -- distance from the bottom edge (1920x1080 virtual px)
    local MINIMAP_SIZE   = 235    -- circle diameter
    local ZOOM_START     = 0.8
    local ZOOM_MIN       = 0.4
    local ZOOM_MAX       = 1.6
    local MAP_TEX_PX     = 1600   -- zoom reference only (keeps the original zoom feel). radar.png itself is now 3072x3072 (12x12 tiles of 256px) and still covers the whole 6000x6000 world
    local BLIP_BASE      = 25     -- blip icon size (virtual px)
    local ARROW_BASE     = 28     -- player arrow size (virtual px)

    local HIDE_DEFAULT_RADAR   = true    -- hide the GTA radar while this one is drawn
    local SHOW_ONLY_IN_VEHICLE = false   -- true = minimap only while driving
    local HIDE_IN_INTERIORS    = true    -- like the original: nothing is drawn / no big map while in an interior

    local NOT_ALLOWED = { [0] = true }   -- blip icon ids that should never be shown (same as config.blips.not_allowed)

    -- big map
    local BIGMAP_KEY       = 0x12    -- alt (virtual-key code)
    local BIGMAP_ZOOM      = 0.7     -- default big-map zoom (the whole world roughly fits the screen height)
    local BIGMAP_ZOOM_MIN  = 0.7     -- can't zoom out further than this: the map never shrinks into a box (original was 0.1)
    local BIGMAP_ZOOM_MAX  = 2.1
    local CROSS_SIZE       = 200     -- config.cross.size
    local HIDE_CHAT_IN_MAP = true    -- hide the SA-MP chat while the big map is open (the MTA version does this too)
    local LIST_ROWS        = 10      -- visible rows of the blip list on the right (bigmap.total)

    -- GPS
    local COLOR            = { 34, 184, 196, 255 }  -- config.color (route + pin colour)
    local ROUTE_THICKNESS  = 7       -- config.minimap.thickness (in map-texture pixels)
    local ROUTE_ON_FOOT    = true    -- draw the route while walking too (false = only while in a vehicle)
    local ROUTE_TO_CHECKPOINT = true -- also route to the checkpoint / race checkpoint the SERVER sets (your own destination wins)
    local ARRIVE_DIST      = 30      -- your own destination is cleared (and the destination HUD hides) when you are this close (straight line)
    local NODE_RADIUS      = 10      -- you "touch" a route node inside this radius (original: 8)
    local REROUTE_DIST     = 45      -- re-plan when you are this far (units) from the route ...
    local REROUTE_DELAY    = 1.0     -- ... for this many seconds
    local PLAN_BUDGET      = 600     -- A* nodes expanded per call ...
    local PLAN_TIME        = 0.001   -- ... repeated until this many seconds of the frame are used (adaptive, keeps FPS stable)
    local FOLLOW_INTERVAL  = 0.05    -- route following / off-route check runs at 20 Hz instead of every frame

    -- texts of the big map (change freely, ASCII or UTF-8)
    local TXT = {
        localLabel = 'Location',
        hint       = 'Use the arrow keys to select the map blips',
        zoom       = 'Zoom',
        select     = 'Select Blip',
        dest       = 'Destination',
        enter      = 'Enter',
        pgup       = 'Page\nUp',
        pgdn       = 'Page\nDown',
        destName   = 'Destination',
        checkpoint = 'Checkpoint',
        unknownCity = 'Unknown',
    }

    local VERSION = 'g3'
    local RES = getWorkingDirectory() .. '\\resource\\gps_radar\\'

    -- optional native helpers (gpsfast.dll, 32-bit). Put it in moonloader\resource\gps_radar\ (or moonloader\lib\).
    -- Missing / wrong version / any error = the script silently keeps using its own Lua code.
    do
        local ok, lib = pcall(function()
            pcall(ffi.cdef, [[
                int  gf_version(void);
                void gf_mesh_uv(float* uv, const float* mu, const float* mv, int nv, double c0, double c1, double A, double B);
                int  gf_chaikin3(const double* ix, const double* iy, int n, double* ox, double* oy, int cap);
                int  gf_route_ahead(const double* sx, const double* sy, int sn, int* si, double px, double py, double lim2, double* wx, double* wy);
            ]])
            pcall(ffi.cdef, [[
                typedef struct { double t, S, R, cx, cy, bp, sq, hw, ca, sa, mpx, mpy, pfx, pfy, d2min, base, cv, rr, cw, ch, rin; int rect, rfade; } GfRoute;
                typedef struct { double *x1, *y1, *x2, *y2, *h1, *h2, *am, *nx, *ny; int cap; } GfRouteOut;
                int  gf_route_pass0(const GfRoute* p, const double* wx, const double* wy, int n, const GfRouteOut* o);
            ]])
            if not doesFileExist(RES .. 'gpsfast.enable') then error('native helpers are opt-in: create an empty file gpsfast.enable next to gpsfast.dll') end
            local p = RES .. 'gpsfast.dll'
            if not doesFileExist(p) then p = getWorkingDirectory() .. '\\lib\\gpsfast.dll' end
            if not doesFileExist(p) then error('gpsfast.dll not found') end
            local l = ffi.load(p)
            local ver = l.gf_version()
            if ver < 1 then error('gpsfast.dll has a different version') end
            SHARED.gfv = ver                                  -- 1 = mesh / smoothing / route-ahead, 2 = + 3D route math
            return l
        end)
        SHARED.gf = ok and lib or nil
        print(ok and '[gps_zone_hud] gpsfast.dll loaded (native mesh/route helpers on)' or '[gps_zone_hud] gpsfast.dll not used: ' .. tostring(lib))
    end

    -- your own fixed blips: { x, y, iconId [, name] }
    local CUSTOM_BLIPS = {
        -- { 1481.0, -1772.0, 62, 'City Hall' },
    }

    -- default GTA SA radar sprites: SA-MP map icon id -> file  icons\radar_<name>.png   (ids 1 and 3 have no sprite in the pack)
    local ICON_DIR = RES .. 'icons\\'          -- 32px pack: drawn pixel-for-pixel, so blips stay sharp and don't shimmer
    do
        local _, scrH = getScreenResolution()
        if doesFileExist(RES .. 'icons_hd\\radar_centre.png') then ICON_DIR = RES .. 'icons_hd\\' end   -- always use the 64px HD pack when it exists (sharp at any blip size)
    end
    local SPRITE = {
        [2] = 'centre', [4] = 'north', [5] = 'airYard', [6] = 'ammugun', [7] = 'barbers', [8] = 'BIGSMOKE',
        [9] = 'boatyard', [10] = 'burgerShot', [11] = 'bulldozer', [12] = 'CATALINAPINK', [13] = 'CESARVIAPANDO',
        [14] = 'chicken', [15] = 'CJ', [16] = 'CRASH1', [17] = 'diner', [18] = 'emmetGun', [19] = 'enemyAttack',
        [20] = 'fire', [21] = 'girlfriend', [22] = 'hostpital', [23] = 'LocoSyndicate', [24] = 'MADDOG',
        [25] = 'mafiaCasino', [26] = 'MCSTRAP', [27] = 'modGarage', [28] = 'OGLOC', [29] = 'pizza', [30] = 'police',
        [31] = 'propertyG', [32] = 'propertyR', [33] = 'race', [34] = 'RYDER', [35] = 'saveGame', [36] = 'school',
        [37] = 'qmark', [38] = 'SWEET', [39] = 'tattoo', [40] = 'THETRUTH', [41] = 'waypoint', [42] = 'TorenoRanch',
        [43] = 'triads', [44] = 'triadsCasino', [45] = 'tshirt', [46] = 'WOOZIE', [47] = 'ZERO', [48] = 'dateDisco',
        [49] = 'dateDrink', [50] = 'dateFood', [51] = 'truck', [52] = 'cash', [53] = 'Flag', [54] = 'gym',
        [55] = 'impound', [56] = 'light', [57] = 'runway', [58] = 'gangB', [59] = 'gangP', [60] = 'gangY',
        [61] = 'gangN', [62] = 'gangG', [63] = 'spray',
    }

    -- name shown in the big-map list for every blip icon id (SetPlayerMapIcon type). Same name = same list entry.
    local BLIP_NAMES = {
        [2] = 'Player', [4] = 'North', [5] = 'Airstrip', [6] = 'Ammu-Nation', [7] = 'Barber Shop', [8] = 'Big Smoke',
        [9] = 'Boatyard', [10] = 'Burger Shot', [11] = 'Construction', [12] = 'Catalina', [13] = 'Cesar',
        [14] = "Cluckin' Bell", [15] = 'CJ', [16] = 'Crash', [17] = 'Diner', [18] = 'Emmet', [19] = 'Enemy',
        [20] = 'Fire', [21] = 'Girlfriend', [22] = 'Hospital', [23] = 'Loco Syndicate', [24] = 'Madd Dogg',
        [25] = 'Casino', [26] = 'MC Strap', [27] = 'Mod Garage', [28] = 'OG Loc', [29] = 'Pizza', [30] = 'Police',
        [31] = 'Property (for sale)', [32] = 'Property (owned)', [33] = 'Race', [34] = 'Ryder', [35] = 'Save Game',
        [36] = 'School', [37] = 'Question Mark', [38] = 'Sweet', [39] = 'Tattoo', [40] = 'The Truth',
        [41] = 'Destination', [42] = "Toreno's Ranch", [43] = 'Triads', [44] = 'Triad Casino', [45] = 'Clothing Store',
        [46] = 'Woozie', [47] = 'Zero', [48] = 'Disco', [49] = 'Bar', [50] = 'Restaurant', [51] = 'Trucking',
        [52] = 'Cash', [53] = 'Flag', [54] = 'Gym', [55] = 'DealerShip', [56] = 'Traffic Light', [57] = 'Runway',
        [58] = 'Gang B', [59] = 'Gang P', [60] = 'Gang Y', [61] = 'Gang N', [62] = 'Gang G', [63] = 'Spray',
    }
    -- ===================================================================================

    local enabled = new.bool(true)
    local T = {}                 -- textures: map mask effect arrow blur bigfx cross ellipse pin key
    T.sea, T.seaDay, T.seaNight = { 44, 186, 214 }, { 44, 186, 214 }, { 10, 38, 60 }   -- water colour baked into radar.png / radar_night.png
    T.iconPx = ICON_DIR:find('icons_hd', 1, true) and 64 or 32      -- pixel size of the icon files
    T.LV = { 16, 24, 32, 48 }                                        -- pre-filtered sizes in icons_hd\s16 s24 s32 s48 (made from the 64px sprites)
    T.ipath = {}                                                     -- icon texture -> { dir, name, [level] = smaller texture }
    function T.snapH(h)                                              -- icon half-size in whole pixels; on a pre-filtered size = exactly 1:1 (perfectly crisp)
        local full = h * 2
        if T.iconPx == 64 then
            for i = 1, 4 do if math.abs(full - T.LV[i]) <= 2.5 then return T.LV[i] / 2 end end
            if math.abs(full - 64) <= 4 then return 32 end
        elseif full >= T.iconPx - 8 and full <= T.iconPx + 8 then return T.iconPx / 2 end
        return floor(h + 0.5)
    end
    function T.pick(tex, full)                                       -- smallest pre-filtered copy that is still >= the drawn size: never shrinks more than ~1.3x, so no jaggies
        local m = tex and T.ipath[tex]
        if not m or full >= 62 then return tex end
        for i = 1, 4 do
            local L = T.LV[i]
            if L >= full - 2.5 then return m[L] or tex end
        end
        return tex
    end
    T.zDiff = 12                 -- a blip this many units above / below you gets an up / down chevron (icons\blip_z_above.png / blip_z_below.png)
    T.fxA   = 0.35               -- strength of the dark vignette over the big map (1 = original, 0 = none)
    local F = {}                 -- fonts by size in "MTA points": F[9] F[10] F[11] F[12]
    F.B = {}                     -- BOLD fonts by size (destination HUD text)
    local UI = 1                 -- big-map UI scale (the original's respc: sh/1080, never below 0.75)
    local blipTex = {}           -- icon id -> texture (default radar sprites)
    local BL = {}                -- flat, pre-filtered list of drawable blips (rebuilt only when blips change)
    local blipsDirty = true
    local mapIcons = {}          -- server map icons (SetPlayerMapIcon), REMEMBERED by type+position so streamed-out icons stay on the map
    local zones = {}             -- server gang zones (the MTA "radararea")
    local radarActive = false
    local GPS                    -- gps_core.lua
    local UV0, UV1 = P(0, 0), P(1, 1)

    -- scratch vectors: ImVec2 is passed to ImGui by value, so these can be reused every call -> no per-frame garbage
    local V1, V2, V3, V4 = P(0, 0), P(0, 0), P(0, 0), P(0, 0)
    local U1, U2         = P(0, 0), P(0, 0)
    local FP_C, FP_A, FP_B, FU_C, FU_A, FU_B = P(0, 0), P(0, 0), P(0, 0), P(0, 0), P(0, 0), P(0, 0)
    local UV_X1, UV_Y1   = P(1, 0), P(0, 1)
    local function sv(v, x, y) v.x, v.y = x, y return v end

    -- GPS state
    local G = {
        db = nil, main = nil, nodes = 0, state = 'loading',   -- node database
        userDest = nil,          -- {x,y} picked on the big map
        cpDest = nil,            -- {x,y} server checkpoint
        clampBlips = true,       -- server icons that are off the minimap stick to its edge (true) instead of only appearing when you get close (false)
        iconKey = {},            -- server icon id -> key in mapIcons
        keepDist = 100,          -- an icon the server removes while you are farther than this is just streamed out: it stays on the map
        key = nil,               -- what the current plan / route was built for
        plan = nil,              -- running A* search
        route = nil, cur = 1,    -- finished route (list of nodes) and index of the next node
        baseOff = 0, offSince = nil,
    }

    -- big-map state
    local bm = {
        open = false, alpha = 0,
        px = 0, py = 0, pz = 0,              -- smoothed player position
        camX = 0, camY = 0, tx = 0, ty = 0, free = false,
        zoom = BIGMAP_ZOOM, zoomCur = BIGMAP_ZOOM,
        groups = {}, allGroups = {}, cat = nil, sel = 1, inst = 1, scroll = 0,
        mdown = false, moved = false, downX = 0, downY = 0, lastX = 0, lastY = 0,
        chatMode = nil, zoneKey = nil, zoneAt = 0, zoneText = '',
    }
    local S = { mini = false, last = nil, hidden = false }

    imgui.OnInitialize(function()
        local function load(path)
            if doesFileExist(path) then return imgui.CreateTextureFromFile(path) end
        end
        local function loadIcon(path)                                  -- like load(), plus the pre-filtered smaller copies (icons_hd\s16 ... s48)
            local tex = load(path)
            if tex and T.iconPx == 64 then
                local dir, name = path:match('^(.*\\)([^\\]+)$')
                local m = { dir = dir, name = name }
                for i = 1, 4 do
                    local L = T.LV[i]
                    m[L] = load(dir .. 's' .. L .. '\\' .. name)
                end
                T.ipath[tex] = m
            end
            return tex
        end
        T.map     = load(RES .. 'radar.png')
        T.mapDay  = T.map
        T.mapNight = load(RES .. 'radar_night.png')   -- optional; used from 20:00 to 06:00 IN-GAME time
        T.hmap = {}                                   -- optional pre-filtered half-size maps (tools\make_radar_half.py): the far side of the tilted map is minified 3-6x and shimmers without them
        do
            local hd, hn = load(RES .. 'radar_h.png'), load(RES .. 'radar_night_h.png')
            if hd and T.mapDay then T.hmap[T.mapDay] = hd end
            if hn and T.mapNight then T.hmap[T.mapNight] = hn end
        end
        T.mask    = load(RES .. 'minimap_circle.png')
        T.effect  = load(RES .. 'circle_effect.png')
        T.rfx     = load(RES .. 'rect_effect.png')      -- vignette of the rounded-rectangle radar (optional, falls back to drawn rings)
        T.blur    = load(RES .. 'blur.png')
        T.bigfx   = load(RES .. 'big_effect.png')
        T.cross   = load(RES .. 'cross.png')
        T.ellipse = load(RES .. 'ellipse.png')
        T.pin     = load(RES .. 'icon_pin.png')
        T.wps = {}                                   -- pre-filtered sizes radar_waypoint_<n>.png (drawn 1:1 = sharp, no shimmer)
        for _, n in ipairs({ 40, 48, 56, 64, 80, 96 }) do
            local t_ = load(RES .. 'radar_waypoint_' .. n .. '.png')
            if t_ then T.wps[#T.wps + 1] = { n = n, tex = t_ } end
        end
        T.wp      = load(RES .. 'radar_waypoint.png') or load(RES .. 'icons\\radar_waypoint.png')   -- teal waypoint pin used for the in-world destination marker
        T.key     = load(RES .. 'key_arrow.png')
        T.cat = {}
        for i, n in ipairs({ 'nav', 'money', 'shop', 'car', 'gun', 'shirt', 'food' }) do T.cat[i] = load(RES .. 'cat_' .. n .. '.png') end
        for id, name in pairs(SPRITE) do blipTex[id] = loadIcon(ICON_DIR .. 'radar_' .. name .. '.png') end
        -- custom turn icons: moonloader\resource\gps_radar\nav_<name>.png (white on transparent; falls back to the drawn arrow)
        T.nav = {}
        for _, n in ipairs({ 'straight', 'bear_left', 'bear_right', 'left', 'right', 'sharp_left', 'sharp_right', 'uturn', 'arrive', 'recalc' }) do
            T.nav[n] = load(RES .. 'nav_' .. n .. '.png')
        end
        T.arrow = blipTex[2]                         -- radar_centre.png = the default player arrow
        -- blips live in the same folder as the icons: icons\blip_*.png  (all optional, the default sprites are used when missing)
        T.bPlayer, T.bWanted = loadIcon(ICON_DIR .. 'blip_player.png'), loadIcon(ICON_DIR .. 'blip_player_wanted.png')
        do local pa_ = loadIcon(ICON_DIR .. 'player_arrow.png'); if pa_ then T.bPlayer = pa_ end end   -- new name: your navigation icon
        print('[gps_zone_hud] player arrow: ' .. ICON_DIR .. 'player_arrow.png ' .. (T.bPlayer and '(loaded)' or '(MISSING)'))   -- check moonloader.log if the arrow looks wrong
        T.bNorth,  T.bMission = loadIcon(ICON_DIR .. 'blip_north.png'), loadIcon(ICON_DIR .. 'blip_mission.png')
        T.bAbove,  T.bBelow = loadIcon(ICON_DIR .. 'blip_z_above.png'), loadIcon(ICON_DIR .. 'blip_z_below.png')
        if T.bPlayer then T.arrow = T.bPlayer end
        if T.bNorth then blipTex[4] = T.bNorth end   -- server map icon 4 (north) too

        local _, sh = getScreenResolution()
        UI = max(0.75, sh / 1080)
        local io = imgui.GetIO()
        io.Fonts:AddFontDefault()
        local path = RES .. 'fonts\\medium.ttf'
        if doesFileExist(path) then
            local ranges = io.Fonts:GetGlyphRangesDefault()   -- basic Latin + Latin-1 (accents)
            for _, pt in ipairs({ 8, 9, 10, 11, 12, 16, 20 }) do
                F[pt] = io.Fonts:AddFontFromFileTTF(path, floor(pt * 4 / 3 * UI + 0.5), nil, ranges)
            end
        end
        -- bold fonts: resource/fonts/bold.ttf if you have one, otherwise Windows' Segoe UI Bold / Arial Bold / Tahoma Bold
        local winFonts = (os.getenv('windir') or 'C:\\Windows') .. '\\Fonts\\'
        local boldPath
        for _, p in ipairs({ RES .. 'fonts\\bold.ttf', winFonts .. 'segoeuib.ttf', winFonts .. 'arialbd.ttf', winFonts .. 'tahomabd.ttf' }) do
            if doesFileExist(p) then boldPath = p break end
        end
        if boldPath then
            local ranges = io.Fonts:GetGlyphRangesDefault()
            for _, pt in ipairs({ 10, 12 }) do
                F.B[pt] = io.Fonts:AddFontFromFileTTF(boldPath, floor(pt * 4 / 3 * UI + 0.5), nil, ranges)
            end
        end
        -- condensed bold for the GTA VI style big map: resource/fonts/condensed.ttf if you have one, else Arial Narrow Bold / Bahnschrift
        local condPath
        for _, p in ipairs({ RES .. 'fonts\\condensed.ttf', winFonts .. 'arialnb.ttf', winFonts .. 'bahnschrift.ttf', boldPath }) do
            if p and doesFileExist(p) then condPath = p break end
        end
        if condPath then
            local ranges = io.Fonts:GetGlyphRangesDefault()
            for _, pt in ipairs({ 15, 18, 21, 40 }) do
                F['c' .. pt] = io.Fonts:AddFontFromFileTTF(condPath, floor(pt * 4 / 3 * UI + 0.5), nil, ranges)
            end
        end
    end)

    -- ---- player arrow: flashes the white 'wanted' arrow while you have a wanted level ----
    G.wantedLvl, G.wantedAt = 0, 0
    function sampev.onSetPlayerWantedLevel(level) G.wantedLvl = level or 0 end
    function T.pickMap()                                  -- day / night map from the in-game clock (not your real time)
        local now = os.clock()
        if now - (T.pickAt or 0) < 1 then return end
        T.pickAt = now
        local ok, h, mi = pcall(getTimeOfDay)
        if not ok or type(h) ~= 'number' then return end
        -- GTA VI dusk / dawn: the map darkens from 19:30 to 21:00 and lightens from 05:30 to 07:00 (game clock);
        -- with 'Gradual dusk / dawn' off it switches at once at 20:00 / 06:00 like before
        local t = h + (tonumber(mi) or 0) / 60
        local mix
        local hud = T.HUD
        if hud and hud.fxDusk[0] then
            if t >= 19.5 then mix = (t - 19.5) / 1.5
            elseif t < 7 then mix = 1 - (t - 5.5) / 1.5
            else mix = 0 end
            mix = mix < 0 and 0 or (mix > 1 and 1 or mix)
        else
            mix = (h >= 20 or h < 6) and 1 or 0
        end
        T.nightMix = mix
        T.mapB, T.mixB = nil, 0
        if T.mapNight then
            -- the dominant map is drawn solid, the other one is blended over it (3D / fading radar); flat radars simply switch halfway
            local nightFirst = mix >= 0.5
            T.map = nightFirst and T.mapNight or T.mapDay
            if mix > 0.02 and mix < 0.98 then
                T.mapB = nightFirst and T.mapDay or T.mapNight
                T.mixB = nightFirst and (1 - mix) or mix
            end
        else
            T.map = T.mapDay                      -- no radar_night.png: the day map is darkened by the tint instead (see MM.moodUpdate)
        end
        local night = mix >= 0.5
        T.sea = night and T.seaNight or T.seaDay
    end

    T.WANTED_FNS = { 'storeWantedLevel', 'getWantedLevel', 'getPlayerWantedLevel' }
    function T.playerArrow()
        if not T.bWanted then return T.arrow end
        local now = os.clock()
        if now - G.wantedAt > 0.5 then                      -- also ask the game itself (twice a second), whichever function this MoonLoader has
            G.wantedAt = now
            for _, fn in ipairs(T.WANTED_FNS) do
                local f = rawget(_G, fn)
                if f then
                    local ok, v = pcall(f, PLAYER_HANDLE)
                    if ok and type(v) == 'number' then G.wantedLvl = v break end
                end
            end
        end
        if G.wantedLvl > 0 and (now % 1.0) < 0.5 then return T.bWanted end
        return T.arrow
    end

    -- ---- server-side blips / checkpoints / gang zones ----
    -- Servers (streamer plugin) only send a map icon while you are within its stream distance and remove it again when you
    -- leave, so the radar used to forget it.  We keep what we have seen: an icon removed while you are FAR away is only
    -- streamed out and stays; one removed while you are close is really gone and is dropped.
    function sampev.onSetMapIcon(iconId, position, type, color, style)
        local key = ('%d:%d:%d'):format(type, floor(position.x + 0.5), floor(position.y + 0.5))
        mapIcons[key] = { x = position.x, y = position.y, z = position.z, icon = type }
        G.iconKey[iconId] = key
        blipsDirty = true
    end
    function sampev.onRemoveMapIcon(iconId)
        local key = G.iconKey[iconId]
        G.iconKey[iconId] = nil
        local b = key and mapIcons[key]
        if not b then return end
        local ok, px, py = pcall(getCharCoordinates, PLAYER_PED)
        if not ok or (b.x - px) ^ 2 + (b.y - py) ^ 2 <= G.keepDist * G.keepDist then
            mapIcons[key] = nil
            blipsDirty = true
        end
    end
    function sampev.onSetCheckpoint(position, radius) G.cpDest = { x = position.x, y = position.y } end
    function sampev.onDisableCheckpoint() G.cpDest = nil end
    function sampev.onSetRaceCheckpoint(type, position, nextPosition, size) G.cpDest = { x = position.x, y = position.y } end
    function sampev.onDisableRaceCheckpoint() G.cpDest = nil end

    -- gang zone colour arrives as 0xAARRGGBB
    local function argb(c)
        return bit.band(bit.rshift(c, 16), 255), bit.band(bit.rshift(c, 8), 255), bit.band(c, 255), bit.band(bit.rshift(c, 24), 255)
    end
    function sampev.onCreateGangZone(zoneId, squareStart, squareEnd, color)
        zones[zoneId] = {
            x1 = min(squareStart.x, squareEnd.x), y1 = min(squareStart.y, squareEnd.y),
            x2 = max(squareStart.x, squareEnd.x), y2 = max(squareStart.y, squareEnd.y),
            color = color, flash = nil,
        }
    end
    function sampev.onGangZoneDestroy(zoneId) zones[zoneId] = nil end
    function sampev.onGangZoneFlash(zoneId, color) if zones[zoneId] then zones[zoneId].flash = color end end
    function sampev.onGangZoneStopFlash(zoneId) if zones[zoneId] then zones[zoneId].flash = nil end end

    -- ---- movable / resizable layout (saved to moonloader/config/gps_radar.cfg) ----
    local DEFAULT_X     = (MINIMAP_X + MINIMAP_SIZE / 2) / 1920
    local DEFAULT_Y     = (1080 - MINIMAP_Y - MINIMAP_SIZE / 2) / 1080
    local posX, posY    = new.float(DEFAULT_X), new.float(DEFAULT_Y)
    local sizeMul       = new.float(1.0)
    local blipMul       = new.float(1.0)
    local zoomBuf       = new.float(ZOOM_START)
    local rotateBuf     = new.bool(true)     -- false = north-up like the original, true = rotate with camera
    local view3dBuf     = new.bool(true)      -- GTA V style tilted 3D view (always rotates with the camera)
    local tiltBuf       = new.float(58)       -- 3D tilt in degrees (0 = flat top-down)
    local lineBuf       = new.float(1.0)      -- GPS line size multiplier (minimap + big map)
    local DEFAULT_COLOR = { COLOR[1], COLOR[2], COLOR[3] }
    local colorBuf      = new.float[3](COLOR[1] / 255, COLOR[2] / 255, COLOR[3] / 255)
    local COLOR_PRESETS = {
        { 'Blue', 88, 147, 243 }, { 'Red', 235, 64, 52 }, { 'Green', 60, 200, 90 }, { 'Yellow', 255, 215, 0 },
        { 'Purple', 160, 90, 230 }, { 'Pink', 255, 105, 180 }, { 'White', 255, 255, 255 },
    }
    local editMode, dragging = false, false

    -- ---- destination HUD (right side of the screen: blue pin icon + name + distance in meters) ----
    local HUD = {
        show = new.bool(true),     -- "Destination HUD"
        x    = new.float(0.79),    -- left edge of the icon (fraction of screen width)
        y    = new.float(0.40),    -- top edge of the icon (fraction of screen height)
        mul  = new.float(1.0),     -- size multiplier
        sameCol = new.bool(true),  -- "Same color as the GPS line"
        col  = { 255, 140, 0 },    -- own color (0-255), used when sameCol is off
        colBuf = new.float[3](255 / 255, 140 / 255, 0 / 255),
        rect = new.bool(true),     -- minimap shape: false = circle, true = rounded rectangle (flat map, dark border, white teardrop marker)
        rectW = new.float(1.0),    -- rectangle width multiplier
        blipEdge = new.bool(true),  -- blips that are off the map stick to its border (false = they simply stay hidden until they are on the map)
        blipClean = new.bool(true), -- cleaner blips: far ones fade out smoothly, blips that would sit on top of a nearer one are hidden
        blipRange = new.float(30), -- server blips only show on the radar when you are this close (meters); 0 = always
        rfade = new.bool(true),    -- GPS line fades out toward the radar edge and in under the player
        navUI = new.bool(true),    -- turn-by-turn banner on the minimap
        chip  = new.bool(true),    -- remaining-distance pill on the minimap
        metric = new.bool(false),  -- km / m instead of mi / ft
        fade  = new.bool(false),   -- soft fading edges: no frame, the map dissolves into the game world
        fadeW = new.float(0.30),   -- width of the fade (fraction of the radar radius)
        edgeSoft = new.float(2.6), -- rounded-rect map: width (px) of the soft anti-aliased edge (0 = hard edge)
        q3 = new.int(10),          -- 3D map detail: mesh bands (more = truer perspective on the far side, a little more CPU)
        dynTilt = new.float(8),    -- extra tilt (degrees) reached while driving fast, eased in / out (0 = fixed tilt)
        fadeDark = new.float(0.0), -- edge darkening: how much the map darkens toward its faded edge (0 = pure transparency fade)
        fog = new.float(0.0),      -- 3D view: how much the far (top) side of the tilted map is shaded (0 = none)
        persp = new.float(0.9),    -- 3D view: perspective strength (0 = no convergence, 3 = extreme far-side shrink)
        vtop  = new.float(1.5),    -- 3D view: how far ahead the top edge of the radar sees (view distance)
        ppos  = new.float(0.0),    -- 3D view: moves the player up (+) / down (-) on the radar
        fadeBase = new.float(0.0), -- dark base layer under the map (shows through the see-through land); 0 = none. It fades out before the map does
        fxDusk   = new.bool(true), -- GTA VI systems: gradual dusk / dawn instead of a hard day / night switch
        fxWanted = new.bool(true), -- GTA VI systems: the map is tinted blue / red while you have a wanted level
        fxRings  = new.bool(true), -- GTA VI systems: rings spread out from your marker while you sprint
        fxHeight = new.bool(true), -- GTA VI systems: the map pulls back while you are high above the ground (jump, parachute, jetpack)
        gtaTile  = new.bool(true), -- GTA VI HUD: mint turn tile with a dark glyph (banner) and mint destination tile; off = your GPS line colour
        pinStyle = new.bool(true), -- Destination marker: true = teardrop map pin (new), false = rounded square tile (old)
        follow = new.bool(true),   -- "Follow destination in the world" (marker sits ON the real location, like Reduto RP)
        a = 0, title = '', dist = -1, distStr = '',
    }
    T.HUD = HUD                  -- T.pickMap (defined earlier in the file) reads the radar settings through this

    -- ---- US speed limit sign (top-right of the minimap) ----
    local SIGN = {
        unit          = 'mph',     -- 'mph' or 'kmh': unit of the numbers below AND of your speed
        onlyInVehicle = true,      -- only show the sign while driving
        tolerance     = 2,         -- blink only when you are more than this over the limit
        default       = 55,        -- limit used outside every city / zone below
        cities = {                 -- limit per city (name returned by the GPS core)
            ['Los Santos'] = 35, ['San Fierro'] = 35, ['Las Venturas'] = 35,
        },
        zones = {                  -- your own rectangles, they win over the city: { x1, y1, x2, y2, limit }
            -- { 1400.0, -1900.0, 1700.0, -1600.0, 25 },
        },
        show  = new.bool(true),    -- "Speed limit sign"
        blink = new.bool(true),    -- "Blink when speeding"
        mul   = new.float(1.0),    -- sign scale (on top of the minimap size)
        ox    = new.float(0),      -- sign offset from its default spot (pixels at 1080p, scaled with the minimap)
        oy    = new.float(0),
        at = 0, lim = 55,
    }
    local dragOffX, dragOffY = 0, 0
    local CFG_DIR  = getWorkingDirectory() .. '\\config'
    local CFG_FILE = CFG_DIR .. '\\gps_radar.cfg'

    local function clamp(v, lo, hi) return max(lo, min(hi, v)) end

    local function loadLayout()
        local f = io.open(CFG_FILE, 'r')
        if not f then return end
        for line in f:lines() do
            local key, val = line:match('^(%w+)%s*=%s*([%d%.%-]+)')
            val = tonumber(val)
            if key and val then
                if key == 'x' then posX[0] = clamp(val, 0, 1)
                elseif key == 'y' then posY[0] = clamp(val, 0, 1)
                elseif key == 'size' then sizeMul[0] = clamp(val, 0.5, 2.5)
                elseif key == 'blip' then blipMul[0] = clamp(val, 0.5, 3.0)
                elseif key == 'blipedge' then HUD.blipEdge[0] = (val ~= 0)
                elseif key == 'blipclean' then HUD.blipClean[0] = (val ~= 0)
                elseif key == 'pinstyle' then HUD.pinStyle[0] = (val ~= 0)
                elseif key == 'bliprange' then HUD.blipRange[0] = clamp(val, 0, 500)
                elseif key == 'zoom' then zoomBuf[0] = clamp(val, ZOOM_MIN, ZOOM_MAX)
                elseif key == 'rotate2' then rotateBuf[0] = (val ~= 0)
                elseif key == 'view3d2' then view3dBuf[0] = (val ~= 0)
                elseif key == 'rectshape' then HUD.rect[0] = (val ~= 0)
                elseif key == 'rectw' then HUD.rectW[0] = clamp(val, 0.7, 1.6)
                elseif key == 'fade' then HUD.fade[0] = (val ~= 0)
                elseif key == 'fadew' then HUD.fadeW[0] = clamp(val, 0.1, 0.5)
                elseif key == 'edgesoft' then HUD.edgeSoft[0] = clamp(val, 0, 8)
                elseif key == 'q3' then HUD.q3[0] = clamp(floor(val + 0.5), 6, 20)
                elseif key == 'dyntilt' then HUD.dynTilt[0] = clamp(val, 0, 20)
                elseif key == 'edgedark4' then HUD.fadeDark[0] = clamp(val, 0, 1)
                elseif key == 'fog3' then HUD.fog[0] = clamp(val, 0, 1)
                elseif key == 'edgebase2' then HUD.fadeBase[0] = clamp(val, 0, 1)
                elseif key == 'routefade' then HUD.rfade[0] = (val ~= 0)
                elseif key == 'fxdusk' then HUD.fxDusk[0] = (val ~= 0)
                elseif key == 'fxwanted' then HUD.fxWanted[0] = (val ~= 0)
                elseif key == 'fxrings' then HUD.fxRings[0] = (val ~= 0)
                elseif key == 'fxheight' then HUD.fxHeight[0] = (val ~= 0)
                elseif key == 'gtatile' then HUD.gtaTile[0] = (val ~= 0)
                elseif key == 'navui' then HUD.navUI[0] = (val ~= 0)
                elseif key == 'navchip' then HUD.chip[0] = (val ~= 0)
                elseif key == 'metric' then HUD.metric[0] = (val ~= 0)
                elseif key == 'tilt' then tiltBuf[0] = clamp(val, 0, 70)
                elseif key == 'persp' then HUD.persp[0] = clamp(val, 0, 3.0)
                elseif key == 'vtop' then HUD.vtop[0] = clamp(val, 0.8, 3.0)
                elseif key == 'ppos' then HUD.ppos[0] = clamp(val, -0.15, 0.2)
                elseif key == 'line' then lineBuf[0] = clamp(val, 0.3, 3.0)
                elseif key == 'cr' or key == 'cg' or key == 'cb' then
                    local i = (key == 'cr' and 1) or (key == 'cg' and 2) or 3
                    COLOR[i] = clamp(floor(val + 0.5), 0, 255)
                    colorBuf[i - 1] = COLOR[i] / 255
                elseif key == 'hud' then HUD.show[0] = (val ~= 0)
                elseif key == 'hudx' then HUD.x[0] = clamp(val, 0, 1)
                elseif key == 'hudy' then HUD.y[0] = clamp(val, 0, 1)
                elseif key == 'hudsize' then HUD.mul[0] = clamp(val, 0.5, 2.5)
                elseif key == 'hudfollow' then HUD.follow[0] = (val ~= 0)
                elseif key == 'hudsame' then HUD.sameCol[0] = (val ~= 0)
                elseif key == 'hudr' or key == 'hudg' or key == 'hudb' then
                    local i = (key == 'hudr' and 1) or (key == 'hudg' and 2) or 3
                    HUD.col[i] = clamp(floor(val + 0.5), 0, 255)
                    HUD.colBuf[i - 1] = HUD.col[i] / 255
                elseif key == 'sign' then SIGN.show[0] = (val ~= 0)
                elseif key == 'signblink' then SIGN.blink[0] = (val ~= 0)
                elseif key == 'signx' then SIGN.ox[0] = clamp(val, -800, 800)
                elseif key == 'signy' then SIGN.oy[0] = clamp(val, -800, 800)
                elseif key == 'signsize' then SIGN.mul[0] = clamp(val, 0.5, 2.0) end
            end
        end
        f:close()
    end

    local function saveLayout()
        pcall(createDirectory, CFG_DIR)
        local f = io.open(CFG_FILE, 'w')
        if not f then return false end
        f:write(('x=%.5f\ny=%.5f\nsize=%.3f\nblip=%.3f\nzoom=%.3f\nrotate2=%d\nsign=%d\nsignblink=%d\nsignsize=%.3f\n'):format(
            posX[0], posY[0], sizeMul[0], blipMul[0], zoomBuf[0], rotateBuf[0] and 1 or 0,
            SIGN.show[0] and 1 or 0, SIGN.blink[0] and 1 or 0, SIGN.mul[0]))
        f:write(('rectshape=%d\nrectw=%.3f\nsignx=%.1f\nsigny=%.1f\n'):format(HUD.rect[0] and 1 or 0, HUD.rectW[0], SIGN.ox[0], SIGN.oy[0]))
        f:write(('fade=%d\nfadew=%.3f\nedgedark4=%.3f\nedgebase2=%.3f\nfog3=%.3f\n'):format(HUD.fade[0] and 1 or 0, HUD.fadeW[0], HUD.fadeDark[0], HUD.fadeBase[0], HUD.fog[0]))
        f:write(('routefade=%d\nbliprange=%.1f\nblipedge=%d\npinstyle=%d\nblipclean=%d\n'):format(HUD.rfade[0] and 1 or 0, HUD.blipRange[0], HUD.blipEdge[0] and 1 or 0, HUD.pinStyle[0] and 1 or 0, HUD.blipClean[0] and 1 or 0))
        f:write(('fxdusk=%d\nfxwanted=%d\nfxrings=%d\nfxheight=%d\ngtatile=%d\n'):format(HUD.fxDusk[0] and 1 or 0, HUD.fxWanted[0] and 1 or 0, HUD.fxRings[0] and 1 or 0, HUD.fxHeight[0] and 1 or 0, HUD.gtaTile[0] and 1 or 0))
        f:write(('navui=%d\nnavchip=%d\nmetric=%d\n'):format(HUD.navUI[0] and 1 or 0, HUD.chip[0] and 1 or 0, HUD.metric[0] and 1 or 0))
        f:write(('vtop=%.2f\nppos=%.3f\nedgesoft=%.2f\nq3=%d\ndyntilt=%.1f\n'):format(HUD.vtop[0], HUD.ppos[0], HUD.edgeSoft[0], HUD.q3[0], HUD.dynTilt[0]))
        f:write(('view3d2=%d\ntilt=%.1f\npersp=%.2f\nline=%.2f\ncr=%d\ncg=%d\ncb=%d\n'):format(view3dBuf[0] and 1 or 0, tiltBuf[0], HUD.persp[0], lineBuf[0], COLOR[1], COLOR[2], COLOR[3]))
        f:write(('hud=%d\nhudx=%.5f\nhudy=%.5f\nhudsize=%.3f\nhudfollow=%d\nhudsame=%d\nhudr=%d\nhudg=%d\nhudb=%d\n'):format(HUD.show[0] and 1 or 0, HUD.x[0], HUD.y[0], HUD.mul[0], HUD.follow[0] and 1 or 0,
            HUD.sameCol[0] and 1 or 0, HUD.col[1], HUD.col[2], HUD.col[3]))
        f:close()
        return true
    end

    local function resetLayout()
        posX[0], posY[0], sizeMul[0], blipMul[0], zoomBuf[0] = DEFAULT_X, DEFAULT_Y, 1.0, 1.0, ZOOM_START
        rotateBuf[0] = true
        view3dBuf[0], tiltBuf[0], HUD.persp[0], lineBuf[0] = true, 58, 0.9, 1.0
        HUD.vtop[0], HUD.ppos[0] = 1.5, 0.0
        HUD.rect[0], HUD.rectW[0] = true, 1.0
        HUD.edgeSoft[0], HUD.q3[0], HUD.dynTilt[0] = 2.6, 10, 8
        HUD.fade[0], HUD.fadeW[0], HUD.fadeDark[0], HUD.fadeBase[0], HUD.fog[0] = false, 0.30, 0.0, 0.0, 0.0
        HUD.rfade[0] = true
        HUD.blipRange[0], HUD.blipEdge[0] = 30, true
        HUD.blipClean[0] = true
        HUD.pinStyle[0] = true
        HUD.fxDusk[0], HUD.fxWanted[0], HUD.fxRings[0], HUD.fxHeight[0] = true, true, true, true
        HUD.gtaTile[0] = true
        HUD.navUI[0], HUD.chip[0], HUD.metric[0] = true, true, false
        for i = 1, 3 do COLOR[i] = DEFAULT_COLOR[i]; colorBuf[i - 1] = COLOR[i] / 255 end
        SIGN.show[0], SIGN.blink[0], SIGN.mul[0] = true, true, 1.0
        SIGN.ox[0], SIGN.oy[0] = 0, 0
        HUD.show[0], HUD.x[0], HUD.y[0], HUD.mul[0] = true, 0.79, 0.40, 1.0
        HUD.follow[0] = true
        HUD.sameCol[0] = true
        HUD.col[1], HUD.col[2], HUD.col[3] = 255, 140, 0
        for i = 1, 3 do HUD.colBuf[i - 1] = HUD.col[i] / 255 end
    end

    pcall(loadLayout)

    local function col32(r, g, b, a) return r + g * 256 + b * 65536 + a * 16777216 end
    local function colA(r, g, b, a) return col32(r, g, b, clamp(floor(a + 0.5), 0, 255)) end

    local SEG = 48
    local CIRC = {}
    for i = 0, SEG do CIRC[i] = { cos(rad(i * 360 / SEG)), sin(rad(i * 360 / SEG)) } end

    local function say(t) sampAddChatMessage('{FFFFFF} ' .. t, -1) end

    -- ======================================================================================
    --  GPS : destination -> A* route over the vehicle path nodes -> follow / re-route
    -- ======================================================================================
    local function currentDest()
        if G.userDest then return G.userDest end
        if ROUTE_TO_CHECKPOINT and G.cpDest then return G.cpDest end
    end

    local wantD, wantStr, lastFollow = nil, nil, 0

    local function updateGps()
        if G.userDest then                           -- arrived (straight-line check, works even if the pin is off the road)
            local px, py = getCharCoordinates(PLAYER_PED)
            local dx, dy = G.userDest.x - px, G.userDest.y - py
            if dx * dx + dy * dy <= ARRIVE_DIST * ARRIVE_DIST then
                G.userDest, G.key, G.route, G.plan = nil, nil, nil, nil
                say('You have arrived at your destination.')
            end
        end
        if not (GPS and G.db) then return end
        local d = currentDest()
        local allowed = d and (ROUTE_ON_FOOT or isCharInAnyCar(PLAYER_PED))
        if d ~= wantD then                           -- build the key string only when the destination changes
            wantD = d
            wantStr = d and ('%.1f:%.1f'):format(d.x, d.y) or nil
        end
        local want = allowed and wantStr or nil

        if want ~= G.key then                        -- destination (or "allowed") changed -> new plan
            G.key, G.route, G.plan, G.cur, G.offSince, G.baseOff = want, nil, nil, 1, nil, 0
            if not want then G.recalcUntil = nil end
            if want then
                local px, py = getCharCoordinates(PLAYER_PED)
                G.plan = GPS.newPlan(G.db, G.main, px, py, d.x, d.y)
                if not G.plan then
                    say('Could not create the route.')
                    G.userDest = nil
                end
            end
        end

        if G.plan then
            -- time-boxed A*: small slices repeated until PLAN_TIME is used, so a slow PC never hitches
            local st, t0 = nil, os.clock()
            repeat
                st = GPS.stepPlan(G.plan, PLAN_BUDGET)
            until st == 'done' or st == 'failed' or os.clock() - t0 >= PLAN_TIME
            if st == 'done' then
                G.route, G.cur, G.plan = G.plan.path, 1, nil
                local px, py = getCharCoordinates(PLAYER_PED)
                G.baseOff = GPS.offRouteDistance(G.route, 1, px, py, 10)
            elseif st == 'failed' then
                G.plan = nil
                say('No route found to the destination.')
                G.userDest = nil                     -- same as the original: no path -> destination cleared
            end
        end

        if G.route then
            local now = os.clock()
            if now - lastFollow >= FOLLOW_INTERVAL then      -- 20 Hz is plenty for node following
                lastFollow = now
                local px, py, pz = getCharCoordinates(PLAYER_PED)
                local cur, arrived = GPS.advanceRoute(G.route, G.cur, px, py, pz, NODE_RADIUS, 8)
                G.cur = cur
                if arrived then
                    G.route = nil
                    if G.userDest then
                        G.userDest = nil
                        G.key = nil
                        say('You have arrived at your destination.')
                    end                               -- (a server checkpoint stays until the server removes it)
                else
                    local off = GPS.offRouteDistance(G.route, G.cur, px, py, 10)
                    if off > G.baseOff + REROUTE_DIST then
                        G.offSince = G.offSince or now
                        if now - G.offSince > REROUTE_DELAY then
                            G.key = nil                                         -- forces a new plan next frame
                            G.recalcUntil = now + SHARED.recalcShow
                        end
                    else
                        G.offSince = nil
                    end
                end
            end
        end
    end

    local function toggleDestination(x, y)
        if G.userDest then
            G.userDest = nil
            return
        end
        if abs(x) > 3000 or abs(y) > 3000 then return end
        G.userDest = { x = x, y = y }
    end

    -- ======================================================================================
    --  small drawing helpers
    -- ======================================================================================
    local function pushFont(pt)
        local f = F[pt]
        if f then imgui.PushFont(f) end
        return f
    end

    -- text width / line height are cached: the font never changes, CalcTextSize every frame is wasted work
    local TWm, TWn, LH = {}, 0, {}
    local function textW(pt, s)
        local m = TWm[pt]
        if not m then m = {}; TWm[pt] = m end
        local w = m[s]
        if w then return w end
        local f = pushFont(pt)
        w = imgui.CalcTextSize(s).x
        if f then imgui.PopFont() end
        TWn = TWn + 1
        if TWn > 400 then TWm, TWn = {}, 0; m = {}; TWm[pt] = m end
        m[s] = w
        return w
    end

    local function lineH(pt)
        local h = LH[pt]
        if not h then
            local f = pushFont(pt)
            h = imgui.GetTextLineHeight()
            if f then imgui.PopFont() end
            LH[pt] = h
        end
        return h
    end

    local SPLIT = {}   -- multi-line strings split once
    -- dxDrawText-like: text inside the box (x,y,w,h), 'left' | 'right' | 'center', vertically centred, "\n" allowed
    local function drawText(dl, pt, s, x, y, w, h, col, align)
        local lh = lineH(pt)
        local f = pushFont(pt)
        if not s:find('\n', 1, true) then            -- fast path: single line, no tables
            local tx = x
            if align ~= 'left' then
                local tw = textW(pt, s)
                tx = (align == 'right') and (x + w - tw) or (x + (w - tw) / 2)
            end
            dl:AddText(sv(V1, tx, y + (h - lh) / 2), col, s)
        else
            local lines = SPLIT[s]
            if not lines then
                lines = {}
                for line in (s .. '\n'):gmatch('(.-)\n') do lines[#lines + 1] = line end
                SPLIT[s] = lines
            end
            local n = #lines
            local ty = y + (h - lh * n) / 2
            for i = 1, n do
                local tx = x
                if align ~= 'left' then
                    local tw = textW(pt, lines[i])
                    tx = (align == 'right') and (x + w - tw) or (x + (w - tw) / 2)
                end
                dl:AddText(sv(V1, tx, ty + (i - 1) * lh), col, lines[i])
            end
        end
        if f then imgui.PopFont() end
    end

    local function wrapText(pt, s, maxW)
        local lines, cur = {}, ''
        for word in s:gmatch('%S+') do
            local try = (cur == '') and word or (cur .. ' ' .. word)
            if cur ~= '' and textW(pt, try) > maxW then
                lines[#lines + 1] = cur
                cur = word
            else
                cur = try
            end
        end
        if cur ~= '' then lines[#lines + 1] = cur end
        return lines
    end

    local function rrect(dl, x, y, w, h, r, col)
        dl:AddRectFilled(sv(V1, x, y), sv(V2, x + w, y + h), col, r)
    end

    -- image rotated clockwise by `deg` around its centre (cx, cy)
    local function rotImage(dl, tex, cx, cy, w, h, deg, col)
        local a = rad(deg)
        local c, s = cos(a), sin(a)
        local hw, hh = w / 2, h / 2
        dl:AddImageQuad(tex,
            sv(V1, cx - hw * c + hh * s, cy - hw * s - hh * c), sv(V2, cx + hw * c + hh * s, cy + hw * s - hh * c),
            sv(V3, cx + hw * c - hh * s, cy + hw * s + hh * c), sv(V4, cx - hw * c - hh * s, cy - hw * s + hh * c),
            UV0, UV_X1, UV1, UV_Y1, col)
    end

    -- convex polygon fill: one reusable ImVec2 buffer, no closure / pcall per call (falls back to a triangle fan if the binding refuses it)
    local polyBuf, polyOk, polyChecked = ffi.new('ImVec2[128]'), true, false
    local function fillPoly(dl, pts, col)
        local n = #pts
        if n < 3 or n > 128 then return end
        if polyOk then
            for i = 1, n do
                local p = pts[i]
                polyBuf[i - 1].x, polyBuf[i - 1].y = p[1], p[2]
            end
            if polyChecked then dl:AddConvexPolyFilled(polyBuf, n, col) return end
            polyChecked = true
            if pcall(function() dl:AddConvexPolyFilled(polyBuf, n, col) end) then return end
            polyOk = false
        end
        for i = 2, n - 1 do
            dl:AddTriangleFilled(sv(V1, pts[1][1], pts[1][2]), sv(V2, pts[i][1], pts[i][2]), sv(V3, pts[i + 1][1], pts[i + 1][2]), col)
        end
    end

    local function zoneColor(z, alphaMul)
        local c = z.color
        if z.flash and floor(os.clock() * 2) % 2 == 0 then c = z.flash end
        local r, g, b, a = argb(c)
        if a > 150 then a = 150 end                  -- keep the map readable under fully opaque zones
        return colA(r, g, b, a * alphaMul)
    end

    local function iconTex(icon) return blipTex[icon] end

    -- flat list of blips that are allowed AND have a texture; rebuilt only when the server adds / removes a blip
    local function rebuildBlips()
        blipsDirty = false
        local n = 0
        BL = {}
        for _, b in pairs(mapIcons) do
            local tex = not NOT_ALLOWED[b.icon] and (blipTex[b.icon] or T.bMission or blipTex[41])   -- custom / unknown server icon type: generic pin instead of nothing
            if tex then n = n + 1; BL[n] = { x = b.x, y = b.y, z = b.z, tex = tex } end
        end
        for _, b in ipairs(CUSTOM_BLIPS) do
            local tex = not NOT_ALLOWED[b[3]] and blipTex[b[3]]
            if tex then n = n + 1; BL[n] = { x = b[1], y = b[2], z = b[5], tex = tex } end
        end
    end

    -- ======================================================================================
    --  MINIMAP
    -- ======================================================================================
    -- ---- US style speed limit sign ----
    function SIGN.limitAt(x, y)
        for _, z in ipairs(SIGN.zones) do
            if x >= z[1] and x <= z[3] and y >= z[2] and y <= z[4] then return z[5] end
        end
        if GPS and GPS.cityName then
            local ok, city = pcall(GPS.cityName, x, y)
            if ok and city and SIGN.cities[city] then return SIGN.cities[city] end
        end
        return SIGN.default
    end

    function SIGN.draw(dl, cx, cy, R, scale, rectRight, rectTop)
        SIGN.hover = false
        SIGN.bx = nil
        if not SIGN.show[0] then return end
        local inCar = isCharInAnyCar(PLAYER_PED)
        if not inCar and SIGN.onlyInVehicle and not editMode then return end

        local now = os.clock()
        if now - SIGN.at > 0.5 then                  -- the limit is looked up 2x per second only
            SIGN.at = now
            local px, py = getCharCoordinates(PLAYER_PED)
            SIGN.lim = SIGN.limitAt(px, py)
        end
        local limit = SIGN.lim

        local speeding = false
        if inCar then
            local car = storeCarCharIsInNoSave(PLAYER_PED)
            local spd = getCarSpeed(car) * (SIGN.unit == 'mph' and 2.236936 or 3.6)
            speeding = spd > limit + SIGN.tolerance
        end
        local flash = speeding and SIGN.blink[0] and (floor(now * 3) % 2 == 0)

        local s = scale * SIGN.mul[0]
        local W, H = 46 * s, 58 * s
        local x = cx + R * 0.70
        local y = max(2, cy - R * 0.70 - H)
        if rectRight then
            if HUD.navUI[0] then
                local d = max(8 * s, (SIGN.frr or 0) * 0.30 + 7 * s)           -- inset so the sign clears the corner arc
                x, y = rectRight - W - d, rectTop + d   -- inside the map, the banner owns the top edge
            else x, y = rectRight - W * 0.75, max(2, rectTop - H * 0.7) end
        elseif HUD.navUI[0] then
            x, y = cx + R * 0.62, max(2, cy - R * 0.5 - H * 0.5)
        end
        local baseX, baseY = x, y
        x, y = x + SIGN.ox[0] * scale, y + SIGN.oy[0] * scale
        if editMode then                                   -- drag the sign with the mouse (edit mode)
            local io = imgui.GetIO()
            local mp = io.MousePos
            local inside = mp.x >= x and mp.x <= x + W and mp.y >= y and mp.y <= y + H
            SIGN.hover = inside or SIGN.drag
            if imgui.IsMouseClicked(0) and inside and not io.WantCaptureMouse then
                SIGN.drag, SIGN.dgx, SIGN.dgy = true, x - mp.x, y - mp.y
            end
            if SIGN.drag then
                if imgui.IsMouseDown(0) then
                    x, y = mp.x + SIGN.dgx, mp.y + SIGN.dgy
                    SIGN.ox[0] = clamp((x - baseX) / scale, -800, 800)
                    SIGN.oy[0] = clamp((y - baseY) / scale, -800, 800)
                else
                    SIGN.drag = false
                end
            end
        end
        SIGN.bx, SIGN.by, SIGN.bw, SIGN.bh = x, y, W, H
        if SHARED.radar and y < SHARED.radar.top then SHARED.radar.top = y end

        local bg  = flash and colA(255, 70, 70, 255) or colA(255, 255, 255, 255)
        local ink = flash and colA(255, 255, 255, 255) or colA(0, 0, 0, 255)

        rrect(dl, x + 1.5 * s, y + 2 * s, W, H, 6 * s, colA(0, 0, 0, 110))      -- soft shadow
        rrect(dl, x, y, W, H, 6 * s, bg)                                        -- white plate
        dl:AddRect(sv(V1, x + 3 * s, y + 3 * s), sv(V2, x + W - 3 * s, y + H - 3 * s), ink, 4 * s, 15, max(1, 1.6 * s))

        drawText(dl, 8, 'Speed', x, y + 6 * s,  W, 10 * s, ink, 'center')
        drawText(dl, 8, 'Limit', x, y + 15 * s, W, 10 * s, ink, 'center')
        local txt = tostring(limit)
        drawText(dl, #txt >= 3 and 16 or 20, txt, x, y + 26 * s, W, H - 32 * s, ink, 'center')
    end

    local MM = {}   -- per-frame minimap transform

    -- ======================================================================================
    --  3D VIEW (GTA V style tilted radar)
    --  The visible ground is a disc centred a bit AHEAD of the player. Every ground point is
    --  given in "disc units" (u = right, v = forward, 1 = disc radius) and projected with a
    --  simple perspective: far things get smaller and move up the screen.
    -- ======================================================================================
    local SEG3, RINGS3 = 48, 8
    local C3 = {}
    for j = 0, SEG3 do C3[j] = { cos(rad(j * 360 / SEG3)), sin(rad(j * 360 / SEG3)) } end
    local RIMPTS = {}
    for j = 1, SEG3 do RIMPTS[j] = { 0, 0 } end
    local MESH = { x = {}, y = {}, u = {}, v = {}, nv = {} }
    local U3, U4 = P(0, 0), P(0, 0)
    local ARC = { { -1, 1 }, { 1, 1 }, { 1, -1 }, { -1, -1 } }

    -- (u, v) = ground position relative to the PLAYER in "view units" (MM.hw); returns screen x, y and depth scale w
    local function mmProjUV(u, v)
        local vmin = (MM.t > 0.0001) and max(-1.45, -0.7 / MM.t) or -1.45     -- strong perspective: never let a point pass the camera
        if v < vmin then v = vmin end
        local w = 1 / (1 + MM.t * v)
        return MM.cx + (u * w / MM.S) * MM.R, MM.cy + (MM.bp - v * MM.sq * w / MM.S) * MM.R, w
    end

    -- dynamic tilt: while driving fast the radar tilts up to HUD.dynTilt degrees more (it sees further ahead). The speed is sampled 10x a
    -- second, the value is eased, and only WHOLE degrees count: every new tilt rebuilds the cached mesh once, so it must not change every frame.
    MM.TC = { cur = nil, at = 0, chk = 0, tgt = 0 }
    function MM.tiltNow()
        local base, extra, now, C = tiltBuf[0], HUD.dynTilt[0], os.clock(), MM.TC
        if extra <= 0.01 then C.cur = nil return base end
        if now - C.chk > 0.1 then
            C.chk = now
            local tgt = 0
            local okC, inCar = pcall(isCharInAnyCar, PLAYER_PED)
            if okC and inCar then
                local okS, spd = pcall(function() return getCarSpeed(storeCarCharIsInNoSave(PLAYER_PED)) end)
                if okS and type(spd) == 'number' then tgt = extra * clamp(spd / 25, 0, 1) end      -- 25 m/s (90 km/h) = full effect
            end
            C.tgt = tgt
        end
        local dt = clamp(now - C.at, 0, 0.1)
        C.at = now
        local cur = C.cur or C.tgt
        cur = cur + (C.tgt - cur) * min(1, dt * 2.5)
        C.cur = cur
        return clamp(base + floor(cur + 0.5), 0, 70)
    end
    local function mm3Setup(R, topN)
        local tl = rad(MM.tiltNow())
        MM.sq, MM.t = cos(tl), HUD.persp[0] * sin(tl)
        MM.bp = (topN and 0.64 or 0.4) + HUD.ppos[0]  -- player sits this far below the centre (fraction of R). Rectangle: 0.64 = near the bottom edge like GTA VI (was 0.28); raise for lower, lower for higher
        local vtop = HUD.vtop[0]                      -- how far ahead the top edge of the radar sees
        MM.S = vtop * MM.sq / ((topN or 1) + MM.bp) / (1 + MM.t * vtop)
        MM.ahead, MM.aheadW = 0, 0
        if topN then
            MM.rim = MM.RECT.poly                     -- rectangle: zones are clipped to the rounded frame
            return
        end
        for j = 1, SEG3 do
            local c = C3[j - 1]
            RIMPTS[j][1], RIMPTS[j][2] = MM.cx + c[1] * R, MM.cy - c[2] * R
        end
        MM.rim = RIMPTS
    end

    local function clipEdge(poly, axis, bound, keepLess)
        local out, n = {}, #poly
        for i = 1, n do
            local a, b = poly[i], poly[i % n + 1]
            local av, bv = a[axis], b[axis]
            local ain, bin
            if keepLess then ain, bin = av <= bound, bv <= bound else ain, bin = av >= bound, bv >= bound end
            if ain then out[#out + 1] = a end
            if ain ~= bin then
                local t = (bound - av) / (bv - av)
                out[#out + 1] = { a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t }
            end
        end
        return out
    end
    local function clipRect(poly, lim)
        poly = clipEdge(poly, 1, -lim, false); if #poly < 3 then return poly end
        poly = clipEdge(poly, 1, lim, true);   if #poly < 3 then return poly end
        poly = clipEdge(poly, 2, -lim, false); if #poly < 3 then return poly end
        return clipEdge(poly, 2, lim, true)
    end

    -- ======================================================================================
    --  CACHED RADAR MESH
    --  The map is drawn as a mesh of ring bands. Everything that only depends on the layout (screen positions, the
    --  un-projected ground offsets, the colour of every quad) is built ONCE and cached. Every frame only the texture
    --  coordinates change:  u = c0 + x*A + y*B,  v = c1 + x*B - y*A   (A, B come from the camera angle and the zoom).
    -- ======================================================================================
    MM.MC = {}                                   -- cache by kind: 'fade' | 'rect3' | 'circ3'
    MM.H5 = P(0.5, 0.5)
    MM.UR = {}                                   -- uniform rings 0 .. 1 (8 bands) for the non-fading 3D map
    for i = 0, 8 do MM.UR[i + 1] = i / 8 end
    MM.URC = {}
    function MM.bands() return clamp(floor(HUD.q3[0] + 0.5), 6, 20) end
    function MM.urFor(nb)                        -- uniform rings 0 .. 1 in nb bands (cached per band count) + ring count
        local u = MM.URC[nb]
        if not u then u = {}; for i = 0, nb do u[i + 1] = i / nb end; MM.URC[nb] = u end
        return u, nb + 1
    end

    function MM.meshBuild(outline, step, rings, nr, flat, fogDiv, W, fade, nobase)
        local cx, cy, R = MM.cx, MM.cy, MM.R
        local total = #outline
        local segs = floor(total / step)
        local n = segs + 1
        local nv = nr * n
        local PS, UVS = ffi.new('ImVec2[?]', nv), ffi.new('ImVec2[?]', nv)
        local mu, mv, Vn = {}, {}, {}
        for i = 0, nr - 1 do
            local r = rings[i + 1]
            for j = 0, segs do
                local pt = outline[((j * step) % total) + 1]
                local kk = i * n + j
                local x, y = cx + (pt[1] - cx) * r, cy + (pt[2] - cy) * r
                local e = PS[kk]
                e.x, e.y = x, y
                if flat then
                    mu[kk + 1], mv[kk + 1] = x - cx, cy - y
                else
                    local sa_, sb_ = (x - cx) / R, (y - cy) / R
                    local Yp = (sb_ - MM.bp) * MM.S
                    local v = -Yp / (MM.sq + MM.t * Yp)
                    mu[kk + 1], mv[kk + 1] = sa_ * MM.S * (1 + MM.t * v), v
                    Vn[kk + 1] = sb_
                end
            end
        end
        local QV, COL, BCOL, GG, AA, nq, anyBase = {}, {}, {}, {}, {}, 0, false
        local r0 = W and (1 - W) or 1
        local dark, baseK, fogK = 0, nobase and 0 or HUD.fadeBase[0], 0      -- distance fog + edge darkening are OFF: every quad has ONE flat shade, so they showed up as cone / wedge patches
        local hasBlur = T.blur ~= nil
        for i = 0, nr - 2 do
            local al, sm, tint, ba = 255, 0, 1, 0
            if fade then
                local mid = (rings[i + 1] + rings[i + 2]) * 0.5
                if mid > r0 then
                    local t = (mid - r0) / W
                    sm = t * t * (3 - 2 * t)
                    al = floor(255 * (1 - sm) ^ 1.5 + 0.5)     -- steeper: bright road lines must not outlive the dark land at the edge (ghost outlines)
                end
                tint = 1 - dark * 0.5 * sm                              -- slight darkening toward the edge (0 = none)
                local fa = al / 255
                ba = floor(255 * fa * fa * fa * baseK + 0.5)            -- dark base under the map: fades out much sooner than the map
            end
            al = floor(al * (MM.MAP_OPACITY or 1) + 0.5)
            if al > 2 then
                for j = 0, segs - 1 do
                    local a = i * n + j
                    local g = 255
                    if not flat then
                        local t = (-(Vn[a + 1] + Vn[a + n + 2]) / 2 + 0.2) / fogDiv      -- distance fog: the far side gets darker
                        if t < 0 then t = 0 elseif t > 1 then t = 1 end
                        g = floor(255 * (1 - fogK * t * t))
                    end
                    if fade then g = floor(g * tint) end
                    nq = nq + 1
                    QV[nq] = a
                    COL[nq] = col32(g, g, g, al)
                    GG[nq], AA[nq] = g, al
                    if ba > 2 then
                        BCOL[nq] = hasBlur and col32(70, 70, 70, ba) or col32(5, 5, 5, ba)
                        anyBase = true
                    else
                        BCOL[nq] = false
                    end
                end
            end
        end
        local MUf, MVf, UVf
        if SHARED.gf then                                   -- float copies + a float* view of UVS for gpsfast.dll
            MUf, MVf, UVf = ffi.new('float[?]', nv), ffi.new('float[?]', nv), ffi.cast('float*', UVS)
            for k = 1, nv do MUf[k - 1], MVf[k - 1] = mu[k], mv[k] end
        end
        return { PS = PS, UVS = UVS, mu = mu, mv = mv, nv = nv, n = n, nq = nq, QV = QV, COL = COL, BCOL = BCOL, GG = GG, AA = AA, base = anyBase,
                 MUf = MUf, MVf = MVf, UVf = UVf }
    end

    -- the cached mesh for `kind`; rebuilt only when something that shapes it changed (layout, tilt, fade settings ...)
    function MM.meshGet(kind, outline, step, rings, nr, flat, fogDiv, W, fade, nobase)
        local c = MM.MC[kind]
        local dk, bs, fg, bl = HUD.fadeDark[0], HUD.fadeBase[0], HUD.fog[0], T.blur
        local s3 = not flat
        local S, bp, sq, t = 0, 0, 0, 0
        if s3 then S, bp, sq, t = MM.S, MM.bp, MM.sq, MM.t end
        local K = c and c.K
        if not (K and K[1] == outline and K[2] == step and K[3] == (W or 0) and K[4] == flat and K[5] == fogDiv
                and K[6] == MM.cx and K[7] == MM.cy and K[8] == MM.R and K[9] == dk and K[10] == bs and K[11] == fg
                and K[12] == bl and K[13] == S and K[14] == bp and K[15] == sq and K[16] == t and K[17] == nr) then
            c = MM.meshBuild(outline, step, rings, nr, flat, fogDiv, W, fade, nobase)
            c.K = { outline, step, W or 0, flat, fogDiv, MM.cx, MM.cy, MM.R, dk, bs, fg, bl, S, bp, sq, t, nr }
            MM.MC[kind] = c
        end
        return c
    end

    -- per frame: only the texture coordinates (a plain numeric loop, no ImGui calls in it)
    function MM.meshUV(m, c0, c1, A, B)
        if m.MUf and SHARED.gf then SHARED.gf.gf_mesh_uv(m.UVf, m.MUf, m.MVf, m.nv, c0, c1, A, B) return end
        local UVS, mu, mv = m.UVS, m.mu, m.mv
        for k = 0, m.nv - 1 do
            local u, v, e = mu[k + 1], mv[k + 1], UVS[k]
            e.x, e.y = c0 + u * A + v * B, c1 + u * B - v * A
        end
    end

    function MM.meshDraw(dl, m)
        local PS, UVS, QV, COL, BCOL, n, tex = m.PS, m.UVS, m.QV, m.COL, m.BCOL, m.n, T.map
        local hm = MM.d3 and T.hmap
        if hm and hm[tex] then tex = hm[tex] end      -- tilted view: the pre-filtered half-size map when it exists
        if m.base then                           -- dark base layer first, in its own pass: no texture switch between every quad
            local H5, blur = MM.H5, T.blur
            for q = 1, m.nq do
                local bc = BCOL[q]
                if bc then
                    local a = QV[q]
                    local b, d = a + 1, a + n
                    local c = d + 1
                    -- textured (not AddQuadFilled): filled quads get an anti-alias fringe on every edge = the thin streaks
                    if blur then dl:AddImageQuad(blur, PS[a], PS[b], PS[c], PS[d], H5, H5, H5, H5, bc)
                    else dl:AddQuadFilled(PS[a], PS[b], PS[c], PS[d], bc) end
                end
            end
        end
        local tr, tg, tb = MM.tr or 1, MM.tg or 1, MM.tb or 1
        local tinted = tr < 0.999 or tg < 0.999 or tb < 0.999
        local GG, AA = m.GG, m.AA
        for q = 1, m.nq do
            local a = QV[q]
            local b, d = a + 1, a + n
            local c = d + 1
            local col = COL[q]
            if tinted then local g = GG[q]; col = col32(floor(g * tr), floor(g * tg), floor(g * tb), AA[q]) end
            dl:AddImageQuad(tex, PS[a], PS[b], PS[c], PS[d], UVS[a], UVS[b], UVS[c], UVS[d], col)
        end
        local mixB = T.mixB or 0
        if T.mapB and mixB > 0.01 then               -- dusk / dawn: the other map faded in over the first
            local texB = T.mapB
            if hm and hm[texB] then texB = hm[texB] end
            for q = 1, m.nq do
                local al = floor(AA[q] * mixB + 0.5)
                if al > 2 then
                    local a = QV[q]
                    local b, d = a + 1, a + n
                    local c = d + 1
                    local g = GG[q]
                    dl:AddImageQuad(texB, PS[a], PS[b], PS[c], PS[d], UVS[a], UVS[b], UVS[c], UVS[d],
                        col32(floor(g * tr), floor(g * tg), floor(g * tb), al))
                end
            end
        end
    end

    function MM.meshFrame(dl, m, flat)
        local A, B
        if flat then
            local f = 1 / (MM.k * 6000)
            A, B = MM.ca * f, MM.sa * f
        else
            local f = MM.hw / 6000
            A, B = MM.ca * f, MM.sa * f
        end
        MM.meshUV(m, (MM.px + 3000) / 6000, (3000 - MM.py) / 6000, A, B)
        MM.meshDraw(dl, m)
    end

    -- ground extents (player-local, in view units) of the area the radar really shows; lets us skip gang zones that cannot be seen
    function MM.zoneExt()
        local rim, e = MM.rim, MM.ZE
        if e and e.rim == rim and e.cx == MM.cx and e.cy == MM.cy and e.R == MM.R and e.S == MM.S and e.bp == MM.bp and e.sq == MM.sq and e.t == MM.t then
            return e
        end
        e = e or {}
        MM.ZE = e
        e.rim, e.cx, e.cy, e.R, e.S, e.bp, e.sq, e.t = rim, MM.cx, MM.cy, MM.R, MM.S, MM.bp, MM.sq, MM.t
        local umax, vmin, vmax, ok = 0, 1e9, -1e9, true
        for i = 1, #rim do
            local pt = rim[i]
            local sa_, sb_ = (pt[1] - MM.cx) / MM.R, (pt[2] - MM.cy) / MM.R
            local Yp = (sb_ - MM.bp) * MM.S
            local den = MM.sq + MM.t * Yp
            if den <= 0.02 then ok = false break end
            local v = -Yp / den
            local u = abs(sa_ * MM.S * (1 + MM.t * v))
            if u > umax then umax = u end
            if v < vmin then vmin = v end
            if v > vmax then vmax = v end
        end
        e.ok, e.umax, e.vmin, e.vmax = ok, umax, vmin, vmax
        return e
    end

    -- the circle stays a perfect circle: its mesh is built in SCREEN space, every vertex is un-projected to the ground for the texture coords
    local function mm3Map(dl)
        if not T.map then return end
        dl:AddCircleFilled(sv(V1, MM.cx, MM.cy), MM.R, col32(24, 24, 24, 255), 48)
        local ur, urn = MM.urFor(MM.bands())
        local m = MM.meshGet('circ3', MM.circPoly(MM.cx, MM.cy, MM.R), 1, ur, urn, false, 1.2, nil, false)
        MM.meshFrame(dl, m, false)
    end

    -- gang zones on a fading radar: the zone is filled in M+1 layers, each clipped to a slightly bigger copy of the radar outline,
    -- with layer alphas chosen so the stacked result eases out to 0 at the edge exactly like the map does
    MM.ZM = 4
    MM.ZC = {}
    function MM.zoneClips(rim)
        local C, W = MM.ZC, HUD.fadeW[0]
        if C.rim ~= rim or C.cx ~= MM.cx or C.cy ~= MM.cy or C.R ~= MM.R or C.W ~= W or C.n ~= #rim then
            local cx, cy, r0 = MM.cx, MM.cy, 1 - W
            for j = 0, MM.ZM do
                local rho = r0 + W * j / MM.ZM
                local pl = {}
                for i = 1, #rim do
                    local pt = rim[i]
                    pl[i] = { cx + (pt[1] - cx) * rho, cy + (pt[2] - cy) * rho }
                end
                C[j] = pl
            end
            C.rim, C.cx, C.cy, C.R, C.W, C.n = rim, MM.cx, MM.cy, MM.R, W, #rim
        end
        return C
    end

    local function zoneMul(j, M)               -- wanted opacity (0..1) of the region covered first by layer j
        if j == 0 then return 1 end
        if j > M then return 0 end
        local t = (j - 0.5) / M
        return 1 - t * t * (3 - 2 * t)
    end

    function MM.fillZone(dl, poly, z, rim)
        local col = zoneColor(z, 1)
        if not (HUD.fade[0] and T.map) then
            local cp = GPS.clipPolygon(poly, rim)
            if cp then fillPoly(dl, cp, col) end
            return
        end
        local A = floor(col / 16777216) / 255
        local rgb = col % 16777216
        local C, M = MM.zoneClips(rim), MM.ZM
        for j = 0, M do
            local Aj, Ak = A * zoneMul(j, M), A * zoneMul(j + 1, M)
            local a = 1 - (1 - Aj) / (1 - Ak)
            if a > 0.004 then
                local cp = GPS.clipPolygon(poly, C[j])
                if cp then fillPoly(dl, cp, rgb + floor(a * 255 + 0.5) * 16777216) end
            end
        end
    end

    local function mm3Zones(dl)
        local hw = MM.hw
        local cv, lim = 0.6 * hw, 1.8 * hw
        local reach2 = (lim + cv) ^ 2
        local mpx, mpy, ca, sa = MM.px, MM.py, MM.ca, MM.sa
        local ext = MM.zoneExt()
        local xh, yl, yh = 0, 0, 0
        if ext.ok then
            local span = (ext.vmax - ext.vmin) * hw * 0.15 + 40
            xh = ext.umax * hw * 1.15 + 40
            yl, yh = ext.vmin * hw - span, ext.vmax * hw + span
        end
        for _, z in pairs(zones) do
            local ddx = max(z.x1 - mpx, 0, mpx - z.x2)
            local ddy = max(z.y1 - mpy, 0, mpy - z.y2)
            local seen = ddx * ddx + ddy * ddy <= reach2
            if seen and ext.ok then                          -- tighter test: does the zone's box overlap the ground that is really on the radar?
                local x1, y1, x2, y2 = z.x1 - mpx, z.y1 - mpy, z.x2 - mpx, z.y2 - mpy
                local ax, ay = x1 * ca - y1 * sa, x1 * sa + y1 * ca
                local bx, by = x2 * ca - y1 * sa, x2 * sa + y1 * ca
                local cx_, cy_ = x2 * ca - y2 * sa, x2 * sa + y2 * ca
                local ex_, ey_ = x1 * ca - y2 * sa, x1 * sa + y2 * ca
                if min(ax, bx, cx_, ex_) > xh or max(ax, bx, cx_, ex_) < -xh or min(ay, by, cy_, ey_) > yh or max(ay, by, cy_, ey_) < yl then seen = false end
            end
            if seen then                                     -- zones that cannot reach the radar are skipped before any table is built
                local cs = { { z.x1, z.y1 }, { z.x2, z.y1 }, { z.x2, z.y2 }, { z.x1, z.y2 } }
                local poly = {}
                for i = 1, 4 do
                    local dx, dy = cs[i][1] - mpx, cs[i][2] - mpy
                    poly[i] = { dx * ca - dy * sa, dx * sa + dy * ca - cv }
                end
                poly = clipRect(poly, lim)
                if #poly >= 3 then
                    for i = 1, #poly do
                        local sx, sy = mmProjUV(poly[i][1] / hw, (poly[i][2] + cv) / hw)
                        poly[i] = { sx, sy }
                    end
                    MM.fillZone(dl, poly, z, MM.rim)
                end
            end
        end
    end

    -- one pass of corner cutting: turns the sharp node-to-node polyline into a smooth curve (end points stay)
    local function chaikin(p)
        local o = { p[1] }
        for i = 1, #p - 1 do
            local a, b = p[i], p[i + 1]
            o[#o + 1] = { a[1] * 0.75 + b[1] * 0.25, a[2] * 0.75 + b[2] * 0.25 }
            o[#o + 1] = { a[1] * 0.25 + b[1] * 0.75, a[2] * 0.25 + b[2] * 0.75 }
        end
        o[#o + 1] = p[#p]
        return o
    end

    -- The smoothed curve is built ONCE per planned route (it no longer depends on which node is "next"), so its shape
    -- never changes while you drive: before, it was re-smoothed from a different start node all the time = the line wobbled.
    -- Every frame we only find where the player is on that fixed curve and hand out the part ahead of it.
    MM.RC = { wx = {}, wy = {}, lx = {}, ly = {}, fx = {}, fy = {}, n = 0, sx = {}, sy = {}, sn = 0, si = 1 }
    local function routeSmooth(route)
        local rc = MM.RC
        local gf = SHARED.gf
        if rc.route ~= route or rc.len ~= #route then
            rc.route, rc.len, rc.si = route, #route, 1
            rc.gfOK = false
            if gf then                                       -- native: smoothing once per planned route (gpsfast.dll)
                local nr = #route
                local ix, iy = ffi.new('double[?]', nr + 1), ffi.new('double[?]', nr + 1)
                for i = 1, nr do ix[i - 1], iy[i - 1] = route[i].x, route[i].y end
                local cap = nr * 8 + 8
                local ox, oy = ffi.new('double[?]', cap), ffi.new('double[?]', cap)
                local cnt = gf.gf_chaikin3(ix, iy, nr, ox, oy, cap)
                if cnt >= 0 then
                    rc.gfOK, rc.sn, rc.gsx, rc.gsy = true, cnt, ox, oy
                    rc.gwx, rc.gwy = ffi.new('double[?]', cnt + 2), ffi.new('double[?]', cnt + 2)   -- wx[1] is element 0 + 1 (see below)
                    rc.wx, rc.wy = rc.gwx, rc.gwy
                    rc.siB = rc.siB or ffi.new('int[1]')
                    rc.siB[0] = 1
                end
            end
            if not rc.gfOK then
                if type(rc.wx) ~= 'table' then rc.wx, rc.wy = {}, {} end
                local pts = {}
                for i = 1, #route do pts[i] = { route[i].x, route[i].y } end
                if #pts >= 2 then pts = chaikin(chaikin(chaikin(pts))) end
                rc.sn = #pts
                for i = 1, rc.sn do rc.sx[i], rc.sy[i] = pts[i][1], pts[i][2] end
            end
        end
        if rc.gfOK then
            local n = 0
            if rc.sn >= 1 then
                n = gf.gf_route_ahead(rc.gsx, rc.gsy, rc.sn, rc.siB, MM.px, MM.py, (MM.hw * 3) ^ 2, rc.gwx + 1, rc.gwy + 1)
            end
            rc.n = n
            return rc
        end
        local sn, sx, sy = rc.sn, rc.sx, rc.sy
        local n = 0
        if sn >= 1 then
            local px, py = MM.px, MM.py
            -- nearest segment around the last known position (the player moves forward along the curve)
            local lo, hi = max(1, rc.si - 6), min(sn - 1, rc.si + 60)
            local bi, bd, bt = lo, 1e30, 0
            if sn == 1 then lo, hi = 1, 0 end
            for i = lo, hi do
                local ax, ay, bx, by = sx[i], sy[i], sx[i + 1], sy[i + 1]
                local dx, dy = bx - ax, by - ay
                local l2 = dx * dx + dy * dy
                local t = l2 > 1e-9 and ((px - ax) * dx + (py - ay) * dy) / l2 or 0
                if t < 0 then t = 0 elseif t > 1 then t = 1 end
                local ex, ey = ax + dx * t - px, ay + dy * t - py
                local d = ex * ex + ey * ey
                if d < bd then bd, bi, bt = d, i, t end
            end
            rc.si = bi
            local lim = (MM.hw * 3) ^ 2
            if sn == 1 then
                n = 1; rc.wx[1], rc.wy[1] = sx[1], sy[1]
            else
                n = 1
                rc.wx[1], rc.wy[1] = sx[bi] + (sx[bi + 1] - sx[bi]) * bt, sy[bi] + (sy[bi + 1] - sy[bi]) * bt
                for i = bi + 1, sn do
                    n = n + 1
                    rc.wx[n], rc.wy[n] = sx[i], sy[i]
                    local dx, dy = sx[i] - px, sy[i] - py
                    if dx * dx + dy * dy > lim then break end      -- far outside the radar: nothing more to draw
                end
            end
        end
        rc.n = n
        return rc
    end

    MM.RV = { x = {}, y = {}, h = {}, a = {}, brk = {}, sx = {}, sy = {}, mx = {}, my = {} }
    MM.RP = { x1 = {}, y1 = {}, x2 = {}, y2 = {}, h1 = {}, h2 = {}, am = {}, nx = {}, ny = {}, cs = {}, ce = {} }
    -- native 3D route math (gpsfast.dll v2). It is first run side by side with the Lua code below for ~120 frames with a visible route and
    -- compared piece by piece; any difference switches it off for good (the Lua code keeps doing the work), so it can never change the picture.
    MM.GFR = { off = false, verify = true, okN = 0 }
    MM.GFC = { 'x1', 'y1', 'x2', 'y2', 'h1', 'h2', 'am', 'nx', 'ny' }
    function MM.gfRoutePass0(gf, rc, hw, cv, rr, base, rfade)
        local F = MM.RPF
        if not F then
            F = { p = ffi.new('GfRoute'), o = ffi.new('GfRouteOut') }
            local cap = 4096
            for _, k in ipairs(MM.GFC) do
                F[k] = ffi.new('double[?]', cap + 2)           -- element 1 = C index 0, so the Lua code reads P.x1[i] exactly like a table
                F.o[k] = F[k] + 1
            end
            F.o.cap = cap
            MM.RPF = F
        end
        MM.pfx, MM.pfy = mmProjUV(0, 0)
        local p = F.p
        p.t, p.S, p.R, p.cx, p.cy, p.bp, p.sq, p.hw = MM.t, MM.S, MM.R, MM.cx, MM.cy, MM.bp, MM.sq, hw
        p.ca, p.sa, p.mpx, p.mpy, p.pfx, p.pfy = MM.ca, MM.sa, MM.px, MM.py, MM.pfx, MM.pfy
        p.d2min, p.base, p.cv, p.rr = (1.2 * MM.S * hw / MM.R) ^ 2, base, cv, rr
        p.cw, p.ch, p.rin = MM.cw or 0, MM.ch or 0, MM.rin or 0
        p.rect, p.rfade = MM.rect and 1 or 0, rfade and 1 or 0
        return gf.gf_route_pass0(p, rc.gwx + 1, rc.gwy + 1, rc.n, F.o)
    end
    function MM.gfVerify(npL, npN)
        local GFR, A, B = MM.GFR, MM.RP, MM.RPF
        local bad
        if npL ~= npN then
            bad = 'piece count ' .. npL .. ' vs ' .. npN
        else
            for _, k in ipairs(MM.GFC) do
                local ta, tb = A[k], B[k]
                for i = 1, npL do
                    if math.abs(ta[i] - tb[i]) > 0.02 then bad = k .. '[' .. i .. '] ' .. ta[i] .. ' vs ' .. tb[i] break end
                end
                if bad then break end
            end
        end
        if bad then
            GFR.off = true
            print('[gps_zone_hud] native route math differed from the Lua version (' .. bad .. '): native route switched off, using Lua')
        elseif npL > 0 then
            GFR.okN = GFR.okN + 1
            if GFR.okN >= 120 then GFR.verify = false; print('[gps_zone_hud] native route math matched the Lua version for 120 frames: now active') end
        end
    end
    local function mm3Route(dl, route, col)
        local hw = MM.hw
        local cv, rr = 0.6 * hw, 1.8 * hw
        local base = max(3, ROUTE_THICKNESS * lineBuf[0] * MM.scale * 2.2)

        -- route in player-local ground coordinates (starts under the player), smoothed
        local rc = routeSmooth(route)
        if rc.n < 1 then return end
        local wx, wy, fx, fy = rc.wx, rc.wy, rc.fx, rc.fy
        local ca, sa, mpx, mpy = MM.ca, MM.sa, MM.px, MM.py

        local rfade = HUD.rfade[0]
        local P, np, natNp = nil, 0, nil
        local GFR, gf = MM.GFR, SHARED.gf
        if gf and (SHARED.gfv or 0) >= 2 and rc.gfOK and not GFR.off then      -- native (gpsfast.dll), checked against the Lua code first
            local okN, res = pcall(MM.gfRoutePass0, gf, rc, hw, cv, rr, base, rfade)
            if okN and res and res >= 0 then natNp = res
            elseif not okN then GFR.off = true; print('[gps_zone_hud] native route math failed (' .. tostring(res) .. '): using Lua') end
            if natNp and not GFR.verify then P, np = MM.RPF, natNp end
        end
        if not P then
        -- thin the polyline: pieces shorter than ~3 px on screen add nothing but draw calls
        local d2min = (1.2 * MM.S * hw / MM.R) ^ 2
        local nf, nn = 1, rc.n
        local lastx, lasty = 0, 0
        fx[1], fy[1] = 0, 0                                  -- starts under the player
        MM.pfx, MM.pfy = mmProjUV(0, 0)
        if not HUD.rfade[0] and rc.n >= 1 then               -- fading off: don't draw the short hook from the arrow to the road
            local dx, dy = wx[1] - mpx, wy[1] - mpy
            local x, y = dx * ca - dy * sa, dx * sa + dy * ca
            if x * x + y * y < (0.3 * hw) ^ 2 then fx[1], fy[1] = x, y; lastx, lasty = x, y end
        end
        for i = 1, nn do
            local dx, dy = wx[i] - mpx, wy[i] - mpy
            local x, y = dx * ca - dy * sa, dx * sa + dy * ca
            local ex, ey = x - lastx, y - lasty
            if ex * ex + ey * ey >= d2min or i == nn then
                nf = nf + 1
                fx[nf], fy[nf] = x, y
                lastx, lasty = x, y
            end
        end

        -- pass 0: collect the visible pieces (screen space, perspective width, fade alpha)
        P = MM.RP
        np = 0
        local pdx, pdy, pjoin = 0, 0, false
        for k = 1, nf - 1 do
            local ax, ay, bx, by = fx[k], fy[k], fx[k + 1], fy[k + 1]
            local x1, y1, x2, y2
            local join = false
            if not ((ax > rr and bx > rr) or (ax < -rr and bx < -rr) or (ay > cv + rr and by > cv + rr) or (ay < cv - rr and by < cv - rr)) then
                x1, y1, x2, y2 = GPS.clipSegmentCircle(ax, ay, bx, by, 0, cv, rr)
            end
            if x1 then
                local sx1, sy1, w1 = mmProjUV(x1 / hw, y1 / hw)
                local sx2, sy2, w2 = mmProjUV(x2 / hw, y2 / hw)
                local qx1, qy1, qx2, qy2
                if MM.rect then qx1, qy1, qx2, qy2 = MM.clipSegRect(sx1, sy1, sx2, sy2, MM.cx, MM.cy, MM.cw - (MM.rin or 0), MM.ch - (MM.rin or 0))
                else qx1, qy1, qx2, qy2 = GPS.clipSegmentCircle(sx1, sy1, sx2, sy2, MM.cx, MM.cy, MM.R - (MM.rin or 0)) end
                if qx1 then
                    local fl = sqrt((sx2 - sx1) ^ 2 + (sy2 - sy1) ^ 2)
                    local t1, t2 = 0, 1
                    if fl > 0.001 then
                        t1 = sqrt((qx1 - sx1) ^ 2 + (qy1 - sy1) ^ 2) / fl
                        t2 = sqrt((qx2 - sx1) ^ 2 + (qy2 - sy1) ^ 2) / fl
                    end
                    local h1 = base * (w1 + (w2 - w1) * t1) / 2
                    local h2 = base * (w1 + (w2 - w1) * t2) / 2
                    local ddx, ddy = qx2 - qx1, qy2 - qy1
                    local len = sqrt(ddx * ddx + ddy * ddy)
                    local am, capOk = 1, true
                    if rfade then
                        am = (MM.routeAlpha(qx1, qy1) + MM.routeAlpha(qx2, qy2)) * 0.5
                        capOk = am > 0.97
                        if am < 0.01 then len = 0 end
                    end
                    if len > 0.01 then
                        local ux, uy = ddx / len, ddy / len
                        local ns = 1
                        if rfade then ns = clamp(math.ceil(len / (MM.R * 0.05)), 1, 12) end    -- sub-pieces: the fade becomes a smooth gradient
                        for sI = 1, ns do
                            local f0, f1 = (sI - 1) / ns, sI / ns
                            local ax_, ay_ = qx1 + ddx * f0, qy1 + ddy * f0
                            local bx_, by_ = qx1 + ddx * f1, qy1 + ddy * f1
                            local am_ = am
                            if rfade then am_ = (MM.routeAlpha(ax_, ay_) + MM.routeAlpha(bx_, by_)) * 0.5 end
                            if am_ >= 0.01 then
                                np = np + 1
                                P.x1[np], P.y1[np], P.x2[np], P.y2[np] = ax_, ay_, bx_, by_
                                P.h1[np], P.h2[np], P.am[np] = h1 + (h2 - h1) * f0, h1 + (h2 - h1) * f1, am_
                                P.nx[np], P.ny[np] = -uy, ux
                                P.cs[np] = capOk and sI == 1 and t1 < 0.001 and (k == 1 or not pjoin or ux * pdx + uy * pdy < 0.985)
                                P.ce[np] = capOk and sI == ns and k == nf - 1 and t2 > 0.999
                            end
                        end
                        pdx, pdy = ux, uy
                        join = t2 > 0.999
                    end
                end
            end
            pjoin = join
        end
            P = MM.RP
            if natNp then MM.gfVerify(np, natNp) end                         -- Lua result vs native result
        end
        if np < 1 then return end

        -- build ONE continuous strip: shared vertices with mitered offsets, so neighbouring quads never overlap
        -- (overlapping translucent quads were what made the line look dotted / hatched)
        local V = MM.RV
        local nv = 0
        for i = 1, np do
            local cont = i > 1 and abs(P.x1[i] - P.x2[i - 1]) < 0.05 and abs(P.y1[i] - P.y2[i - 1]) < 0.05
            if not cont then
                nv = nv + 1
                V.x[nv], V.y[nv], V.h[nv], V.a[nv], V.brk[nv] = P.x1[i], P.y1[i], P.h1[i], P.am[i], true
                V.sx[nv], V.sy[nv] = P.nx[i], P.ny[i]
            end
            nv = nv + 1
            V.x[nv], V.y[nv], V.h[nv], V.a[nv], V.brk[nv] = P.x2[i], P.y2[i], P.h2[i], P.am[i], false
            V.sx[nv], V.sy[nv] = P.nx[i], P.ny[i]
        end
        -- miter vector per vertex (V.sx/V.sy hold the normal of the segment that ENDS at the vertex)
        for v = 1, nv do
            local n1x, n1y = V.sx[v], V.sy[v]
            local mx, my = n1x, n1y
            if V.brk[v] then
                -- chain start: normal of the segment that starts here
                if v < nv and not V.brk[v + 1] then mx, my = V.sx[v + 1], V.sy[v + 1] end
            elseif v < nv and not V.brk[v + 1] then
                local n2x, n2y = V.sx[v + 1], V.sy[v + 1]
                local sxm, sym = n1x + n2x, n1y + n2y
                local l = sqrt(sxm * sxm + sym * sym)
                if l > 0.01 then
                    sxm, sym = sxm / l, sym / l
                    local d = max(0.45, sxm * n1x + sym * n1y)      -- limit the miter on very sharp turns
                    mx, my = sxm / d, sym / d
                end
            end
            V.mx[v], V.my[v] = mx, my
        end

        local r, g, b, A = COLOR[1], COLOR[2], COLOR[3], COLOR[4]
        local function pass(wm, cr, cg, cb, ca, caps)
            for v = 2, nv do
                if not V.brk[v] then
                    local al = ca * V.a[v]
                    if al > 0.5 then
                        local c = colA(cr, cg, cb, al)
                        local h0, h1 = V.h[v - 1] * wm, V.h[v] * wm
                        local x0, y0, x1, y1 = V.x[v - 1], V.y[v - 1], V.x[v], V.y[v]
                        local m0x, m0y, m1x, m1y = V.mx[v - 1] * h0, V.my[v - 1] * h0, V.mx[v] * h1, V.my[v] * h1
                        dl:AddQuadFilled(sv(V1, x0 + m0x, y0 + m0y), sv(V2, x1 + m1x, y1 + m1y),
                                         sv(V3, x1 - m1x, y1 - m1y), sv(V4, x0 - m0x, y0 - m0y), c)
                    end
                end
            end
            if caps then                                    -- round caps only at the two ends of each chain
                for v = 1, nv do
                    if V.brk[v] or v == nv or V.brk[v + 1] then
                        local al = ca * V.a[v]
                        if al > 0.5 and V.a[v] > 0.97 then dl:AddCircleFilled(sv(V1, V.x[v], V.y[v]), V.h[v] * wm, colA(cr, cg, cb, al), 16) end
                    end
                end
            end
        end
        local lr, lg, lb = r + (255 - r) * 0.6, g + (255 - g) * 0.6, b + (255 - b) * 0.6
        -- CLEAN LINE: every fully visible stretch of the route is ONE ImGui polyline (ImGui does joins + anti-aliasing),
        -- only the faded parts (near the arrow / radar edge) are short pieces with alpha from the fade
        local PL = HUD.PL
        if not PL then PL = { buf = ffi.new('ImVec2[1024]'), mode = 0 }; HUD.PL = PL end
        local function polyline(i0, i1, ca, thick)
            local n = i1 - i0 + 1
            if n > 1024 then n = 1024 end
            if n < 2 then return true end
            for k = 0, n - 1 do PL.buf[k].x, PL.buf[k].y = V.x[i0 + k], V.y[i0 + k] end
            local c = colA(r, g, b, ca)
            if PL.mode == 0 then
                if pcall(function() dl:AddPolyline(PL.buf, n, c, 0, thick) end) then PL.mode = 1 return true end
                if pcall(function() dl:AddPolyline(PL.buf, n, c, false, thick) end) then PL.mode = 2 return true end
                PL.mode = -1
                return false
            elseif PL.mode == 1 then dl:AddPolyline(PL.buf, n, c, 0, thick) return true
            elseif PL.mode == 2 then dl:AddPolyline(PL.buf, n, c, false, thick) return true end
            return false
        end
        local function emit(i0, i1, alpha, round)
            local hs, cnt = 0, 0
            for v = i0, i1 do hs = hs + V.h[v]; cnt = cnt + 1 end
            local hm = hs / cnt
            if not polyline(i0, i1, alpha, hm * 2) then return false end
            if round then                                   -- round ends
                dl:AddCircleFilled(sv(V1, V.x[i0], V.y[i0]), hm, colA(r, g, b, alpha), 20)
                dl:AddCircleFilled(sv(V1, V.x[i1], V.y[i1]), hm, colA(r, g, b, alpha), 20)
            end
            return true
        end
        -- smooth fade: the faded parts are ONE triangle strip with a real per-vertex alpha gradient (+ a 1px feathered edge),
        -- so there are no separate pieces / overlaps any more -> no dots, no steps
        local function gradStrip(i0, i1)
            if PL.prim == false then return false end
            local n = i1 - i0 + 1
            if n < 2 then return true end
            if n > 200 then n = 200; i1 = i0 + 199 end
            local ok = pcall(function()
                if not PL.uv then PL.uv = imgui.GetFontTexUvWhitePixel() end
                local uv = PL.uv
                local base = dl._VtxCurrentIdx
                dl:PrimReserve(( n - 1) * 18, n * 4)
                local f = 1.2
                for k = 0, n - 1 do
                    local v = i0 + k
                    local al = A * (MM.routeAlpha(V.x[v], V.y[v]))
                    if al > A then al = A end
                    local hx, hy = V.mx[v] * V.h[v], V.my[v] * V.h[v]
                    local hl = sqrt(hx * hx + hy * hy)
                    local ex, ey = 0, 0
                    if hl > 0.001 then ex, ey = hx / hl * f, hy / hl * f end
                    local cE, cA = colA(r, g, b, 0), colA(r, g, b, al)
                    dl:PrimWriteVtx(sv(V1, V.x[v] - hx - ex, V.y[v] - hy - ey), uv, cE)
                    dl:PrimWriteVtx(sv(V1, V.x[v] - hx, V.y[v] - hy), uv, cA)
                    dl:PrimWriteVtx(sv(V1, V.x[v] + hx, V.y[v] + hy), uv, cA)
                    dl:PrimWriteVtx(sv(V1, V.x[v] + hx + ex, V.y[v] + hy + ey), uv, cE)
                end
                for k = 0, n - 2 do
                    local c0, c1 = base + k * 4, base + (k + 1) * 4
                    for row = 0, 2 do
                        local a0, a1, b0, b1 = c0 + row, c0 + row + 1, c1 + row, c1 + row + 1
                        dl:PrimWriteIdx(a0); dl:PrimWriteIdx(a1); dl:PrimWriteIdx(b1)
                        dl:PrimWriteIdx(a0); dl:PrimWriteIdx(b1); dl:PrimWriteIdx(b0)
                    end
                end
            end)
            if not ok then PL.prim = false return false end
            PL.prim = true
            return true
        end
        local function fadeRun(i0, i1)
            if gradStrip(i0, i1) then return true end
            local ok = true
            for v = i0 + 1, i1 do ok = emit(v - 1, v, A * V.a[v], false) and ok end   -- old behaviour if the binding has no Prim API
            return ok
        end
        local okPoly = true
        local runS, runE, fS, fE
        for v = 1, nv + 1 do
            local opaque = v <= nv and (not V.brk[v]) and V.a[v] > 0.97
            local isFade = v <= nv and (not V.brk[v]) and V.a[v] > 0.01 and V.a[v] <= 0.97
            if opaque then
                if fS then okPoly = fadeRun(fS, fE) and okPoly; fS = nil end
                if not runS then runS = v - 1 end
                runE = v
            else
                if runS then okPoly = emit(runS, runE, A, true) and okPoly; runS = nil end
                if isFade then
                    if not fS then fS = v - 1 end
                    fE = v
                elseif fS then
                    okPoly = fadeRun(fS, fE) and okPoly; fS = nil
                end
            end
            if not okPoly then break end
        end
        if not okPoly then pass(1.0, r, g, b, A, true) end    -- binding without AddPolyline: old quad renderer
    end

    -- player arrow lying on the ground (tilts together with the map)
    local function mm3Arrow(dl, tex, s, rel)
        local hs = s * 0.5 * MM.S / MM.R
        local r = rad(rel)
        local c, sn = cos(r), sin(r)
        local sx, sy = {}, {}
        for i = 1, 4 do
            local x, y = ARC[i][1] * hs, ARC[i][2] * hs
            sx[i], sy[i] = mmProjUV(x * c + y * sn, -x * sn + y * c)
        end
        dl:AddImageQuad(tex, sv(V1, sx[1], sy[1]), sv(V2, sx[2], sy[2]), sv(V3, sx[3], sy[3]), sv(V4, sx[4], sy[4]),
            UV0, UV_X1, UV1, UV_Y1, 0xFFFFFFFF)
    end

    -- ---- rounded-rectangle minimap (GTA V / FiveM style) ----
    MM.RECT = {}
    MM.RECT_RADIUS = 34 / 128  -- = the corner radius drawn in the NEW rect_effect.png (34px in its 128px cell, was 50). Must match the png.
    function MM.rectGeom(R, scale)
        local rw, rh = R * 1.35 * HUD.rectW[0], R * 0.85
        return rw, rh, rh * MM.RECT_RADIUS, 0               -- half width, half height, corner radius (= the corner radius drawn in rect_effect.png, so frame and map fit exactly), border thickness (none)
    end
    -- outline of the rounded rectangle, visually counter-clockwise (same order as the circle polygon), cached
    function MM.rectPoly(cx, cy, rw, rh, rr)
        local c = MM.RECT
        if c.cx ~= cx or c.cy ~= cy or c.rw ~= rw or c.rh ~= rh or c.rr ~= rr then
            local poly, N = {}, 40                 -- 40 pieces per corner arc: the map edge follows a really round corner
            local cs = { { cx + rw - rr, cy - rh + rr, 0 }, { cx - rw + rr, cy - rh + rr, 90 },
                         { cx - rw + rr, cy + rh - rr, 180 }, { cx + rw - rr, cy + rh - rr, 270 } }
            -- The straight sides used to be ONE polygon segment each. The 3D radar is a fan mesh over this outline and the
            -- texture is interpolated linearly across every segment, but the ground<->screen map is projective, so a long
            -- side warped the map: roads bent into V / arc shapes and wedge-shaped (cone) patches showed up in the middle.
            -- Cut each straight side into short pieces (an even number in total, the fading mesh walks the outline 2 at a time).
            local segLen = max(8, rh * 0.16)
            local mh = max(2, math.ceil(2 * (rw - rr) / segLen))     -- pieces on the top / bottom side
            local mv = max(2, math.ceil(2 * (rh - rr) / segLen))     -- pieces on the left / right side
            local pieces = { mh, mv, mh, mv }
            for ci, k in ipairs(cs) do
                for i = 0, N do
                    local a = rad(k[3] + 90 * i / N)
                    poly[#poly + 1] = { k[1] + rr * cos(a), k[2] - rr * sin(a) }
                end
                local m = pieces[ci]
                local nk = cs[ci % 4 + 1]
                local a0, a1 = rad(k[3] + 90), rad(nk[3])
                local x0, y0 = k[1] + rr * cos(a0), k[2] - rr * sin(a0)       -- end of this corner arc
                local x1, y1 = nk[1] + rr * cos(a1), nk[2] - rr * sin(a1)     -- start of the next one
                for q = 1, m - 1 do
                    local f = q / m
                    poly[#poly + 1] = { x0 + (x1 - x0) * f, y0 + (y1 - y0) * f }
                end
            end
            c.cx, c.cy, c.rw, c.rh, c.rr, c.poly = cx, cy, rw, rh, rr, poly
        end
        return c.poly
    end
    -- liang-barsky: segment clipped to the rectangle (nil when fully outside). Unrolled: no tables are created per call.
    function MM.clipSegRect(x1, y1, x2, y2, cx, cy, rw, rh)
        local dx, dy = x2 - x1, y2 - y1
        local t0, t1 = 0, 1
        local p, q, t
        p, q = -dx, x1 - (cx - rw)                       -- left
        if p == 0 then if q < 0 then return nil end
        else
            t = q / p
            if p < 0 then if t > t1 then return nil end if t > t0 then t0 = t end
            else if t < t0 then return nil end if t < t1 then t1 = t end end
        end
        p, q = dx, (cx + rw) - x1                        -- right
        if p == 0 then if q < 0 then return nil end
        else
            t = q / p
            if p < 0 then if t > t1 then return nil end if t > t0 then t0 = t end
            else if t < t0 then return nil end if t < t1 then t1 = t end end
        end
        p, q = -dy, y1 - (cy - rh)                       -- top
        if p == 0 then if q < 0 then return nil end
        else
            t = q / p
            if p < 0 then if t > t1 then return nil end if t > t0 then t0 = t end
            else if t < t0 then return nil end if t < t1 then t1 = t end end
        end
        p, q = dy, (cy + rh) - y1                        -- bottom
        if p == 0 then if q < 0 then return nil end
        else
            t = q / p
            if p < 0 then if t > t1 then return nil end if t > t0 then t0 = t end
            else if t < t0 then return nil end if t < t1 then t1 = t end end
        end
        return x1 + t0 * dx, y1 + t0 * dy, x1 + t1 * dx, y1 + t1 * dy
    end
    -- the map texture on the rounded rectangle: triangle fan from the centre, UVs rotated with the camera
    MM.MAP_OPACITY = 0.68     -- radar map opacity (1 = solid, lower = more see-through like the GTA VI radar)
    function MM.mmFanRect(dl, cx, cy, k, px, py, sa, ca, poly)
        local white = MM.tcol or 0xFFFFFFFF
        white = white % 16777216 + floor(255 * MM.MAP_OPACITY + 0.5) * 16777216      -- keep the tint, set the alpha
        local function uv(x, y, out)
            local lx, ly = (x - cx) / k, -(y - cy) / k
            out.x = (px + lx * ca + ly * sa + 3000) / 6000
            out.y = (3000 - (py - lx * sa + ly * ca)) / 6000
        end
        sv(FP_C, cx, cy); uv(cx, cy, FU_C)
        local n = #poly
        local a = poly[1]
        sv(FP_A, a[1], a[2]); uv(a[1], a[2], FU_A)
        for i = 1, n do
            local b = poly[i % n + 1]
            sv(FP_B, b[1], b[2]); uv(b[1], b[2], FU_B)
            dl:AddImageQuad(T.map, FP_C, FP_A, FP_B, FP_B, FU_C, FU_A, FU_B, FU_B, white)
            FP_A.x, FP_A.y, FU_A.x, FU_A.y = FP_B.x, FP_B.y, FU_B.x, FU_B.y
        end
    end
    function MM.rectPolyRef() return MM.RECT.poly end

    -- tilted (3D) map on the rounded rectangle: rings of the rectangle outline scaled toward the centre, every vertex un-projected to the ground
    -- The map is a textured mesh and a mesh boundary has no anti-aliasing = stair-steps on the corner arcs. So the outermost
    -- 2-3 px of the map are a soft alpha ramp (same ring-fade machinery as the "fading edge" look, only a few px wide, no dark base).
    MM.FE = { ring = {}, w = -1, n = 0 }
    function MM.featherRings(W)
        local F = MM.FE
        local nb = MM.bands()
        if F.w == W and F.nb == nb then return F end
        F.w, F.nb = W, nb
        local r0, ring = 1 - W, F.ring
        for i = 0, nb - 1 do ring[i + 1] = r0 * i / nb end    -- body of the map: nb uniform bands
        ring[nb + 1] = r0
        local steps = 5                                          -- feather: equal ALPHA steps (inverse smoothstep)
        for i = 1, steps do
            ring[nb + 1 + i] = r0 + W * (0.5 - math.sin(math.asin(1 - 2 * i / steps) / 3))
        end
        F.n = nb + 1 + steps
        return F
    end
    function MM.featherW() return clamp(HUD.edgeSoft[0] * MM.scale / max(1, MM.frh or 100), 0.003, 0.2) end

    function MM.map3Rect(dl)
        if not T.map then return end
        if HUD.edgeSoft[0] < 0.05 then                          -- 0 = the old hard edge
            local ur, urn = MM.urFor(MM.bands())
            MM.meshFrame(dl, MM.meshGet('rect3', MM.RECT.poly, 1, ur, urn, false, 1.05, nil, false), false)
            return
        end
        local W = MM.featherW()
        local F = MM.featherRings(W)
        local m = MM.meshGet('rect3f', MM.RECT.poly, 2, F.ring, F.n, false, 1.05, W, true, true)
        MM.meshFrame(dl, m, false)
    end
    function MM.map2Rect(dl)                                    -- flat (top-down) rounded-rect map, same soft edge
        if not T.map then return end
        if HUD.edgeSoft[0] < 0.05 then MM.mmFanRect(dl, MM.cx, MM.cy, MM.k, MM.px, MM.py, MM.sa, MM.ca, MM.RECT.poly) return end
        local W = MM.featherW()
        local F = MM.featherRings(W)
        local m = MM.meshGet('rect2f', MM.RECT.poly, 2, F.ring, F.n, true, 1.05, W, true, true)
        MM.meshFrame(dl, m, true)
    end

    -- ---- soft fading edge (no frame) ----
    -- the map is a mesh of rings (outline scaled toward the centre): solid in the middle, alpha eases to 0 on the last rings
    MM.F = { ring = {}, w = -1, steps = 16, n = 0 }
    function MM.fadeRings(W)
        local F = MM.F
        if F.w == W then return end
        F.w = W
        local r0, ring = 1 - W, F.ring
        ring[1], ring[2], ring[3] = 0, r0 * 0.5, r0
        -- ring spacing = equal ALPHA steps (inverse smoothstep): every band changes by the same small amount -> no visible stepping
        for i = 1, F.steps do
            local x = i / F.steps
            ring[3 + i] = r0 + W * (0.5 - math.sin(math.asin(1 - 2 * x) / 3))
        end
        F.n = 3 + F.steps
    end

    function MM.circPoly(cx, cy, R)
        local c = MM.CIRC
        if not c then c = {}; MM.CIRC = c end
        if c.cx ~= cx or c.cy ~= cy or c.R ~= R then
            local poly = {}
            for j = 0, 47 do
                local a = rad(j * 7.5)
                poly[j + 1] = { cx + R * cos(a), cy - R * sin(a) }
            end
            c.cx, c.cy, c.R, c.poly = cx, cy, R, poly
        end
        return c.poly
    end

    -- outline = screen-space polygon (rounded rectangle or circle), flat = top-down map, otherwise the tilted 3D map
    function MM.fadeMap(dl, outline, step, W, flat, fogDiv)
        if not T.map then return end
        MM.fadeRings(W)
        local m = MM.meshGet('fade', outline, step, MM.F.ring, MM.F.n, flat, fogDiv, W, true)
        MM.meshFrame(dl, m, flat)
    end

    -- rect_effect.png (264x256: two 128px corner cells + an 8px stretchy middle strip, top half / bottom half) drawn as a 6-piece 9-slice
    MM.FXU, MM.FXV = { 0, 128 / 264, 136 / 264, 1 }, { 0, 0.5, 1 }     -- constant UV cuts, built once
    MM.FXS, MM.FYS = { 0, 0, 0, 0 }, { 0, 0, 0 }                         -- reused screen cuts (no per-frame garbage)
    function MM.rectFx(dl, cx, cy, rw, rh)
        local cw = min(rh, rw)
        local xs, ys, us, vs = MM.FXS, MM.FYS, MM.FXU, MM.FXV
        xs[1], xs[2], xs[3], xs[4] = cx - rw, cx - rw + cw, cx + rw - cw, cx + rw
        ys[1], ys[2], ys[3] = cy - rh, cy, cy + rh
        for r = 1, 2 do
            for c = 1, 3 do
                sv(V1, xs[c], ys[r]); sv(V2, xs[c + 1], ys[r + 1])
                sv(U1, us[c], vs[r]); sv(U2, us[c + 1], vs[r + 1])
                dl:AddImage(T.rfx, V1, V2, U1, U2, 0xFFFFFFFF)
            end
        end
    end

    -- thin light rounded border (GTA VI radar): no vignette, no fill
    function MM.rectBorder(dl, cx, cy, rw, rh, rr, scale)
        local th = max(1.5, 2 * scale)
        dl:AddRect(sv(V1, cx - rw + th / 2, cy - rh + th / 2), sv(V2, cx + rw - th / 2, cy + rh - th / 2),
                   colA(235, 235, 235, 235), max(1, rr - th / 2), 15, th)
    end

    -- anti-aliased stroke along the map's rounded-rectangle edge. The (tilted) map is a textured mesh and a mesh boundary has no
    -- anti-aliasing, so the corner arcs show stair-steps ("jaggies"). One closed AA polyline on the SAME outline hides them.
    -- /gpsedge = toggle, /gpsedge 0..255 = line opacity
    MM.EDGE = { on = false, a = 190, buf = ffi.new('ImVec2[1024]'), src = nil, n = 0, mode = 0 }
    function MM.edgeAA(dl, scale)
        local E = MM.EDGE
        if not E.on or E.mode < 0 then return end
        local poly = MM.RECT.poly
        if not poly then return end
        if E.src ~= poly then                                  -- the outline is cached: copy it to the ImVec2 buffer only when it changed
            local n = #poly
            if n > 1024 then E.mode = -1 return end
            for i = 1, n do E.buf[i - 1].x, E.buf[i - 1].y = poly[i][1], poly[i][2] end
            E.src, E.n = poly, n
        end
        local th, col = max(1.6, 1.8 * scale), colA(235, 235, 235, E.a)
        if E.mode == 1 then dl:AddPolyline(E.buf, E.n, col, 1, th) return end     -- 1 = closed (works for the bool and the ImDrawFlags signature)
        if pcall(function() dl:AddPolyline(E.buf, E.n, col, 1, th) end) then E.mode = 1 else E.mode = -1 end
    end

    -- fallback (no rect_effect.png): soft dark fade along the inside of the frame
    function MM.rectFade(dl, cx, cy, rw, rh, rr, scale)
        -- many hair-thin rounded-rect rings whose alpha eases out toward the centre -> a smooth gradient, no visible steps
        local W = rh * 0.22                      -- width of the fade (inside the frame)
        local N = 28
        local step = W / N
        for i = 0, N - 1 do
            local f = 1 - i / N
            local al = floor(115 * f * f * f * (0.6 + 0.4 * f) + 0.5)   -- soft shoulder, darkest right at the frame
            if al > 0 then
                local inset = i * step + step * 0.5
                local rnd = rr - inset
                if rnd < 1 then rnd = 1 end
                dl:AddRect(sv(V1, cx - rw + inset, cy - rh + inset), sv(V2, cx + rw - inset, cy + rh - inset),
                    col32(8, 7, 6, al), rnd, 15, step + 0.6)
            end
        end
    end

    local function mmPoint(wx, wy)
        local dx, dy = wx - MM.px, wy - MM.py
        local lx = dx * MM.ca - dy * MM.sa
        local ly = dx * MM.sa + dy * MM.ca
        if MM.d3 then return mmProjUV(lx / MM.hw, (ly - MM.aheadW) / MM.hw) end
        return MM.cx + lx * MM.k, MM.cy - ly * MM.k
    end

    -- rounded-rectangle edge for blips: returns the (offset) position, or nil when the blip is outside the frame and
    -- should not be drawn. Off-frame blips (clampToEdge) land exactly ON the real frame border, rounded corners included
    -- (same ray as the N badge), instead of sitting inside the map on the old 90% inset.
    function MM.rectEdge(ox, oy, clampToEdge, rot)
        local rw, rh, rr = MM.frw or MM.rw, MM.frh or MM.rh, MM.frr or 0
        local ax, ay = abs(ox), abs(oy)
        local qx, qy = ax - (rw - rr), ay - (rh - rr)
        local outside
        if qx > 0 and qy > 0 then outside = (qx * qx + qy * qy) > rr * rr else outside = ax > rw or ay > rh end
        if not outside then return ox, oy, false end
        if not clampToEdge then return nil end
        local len = sqrt(ox * ox + oy * oy)
        if len < 0.001 then return ox, oy, false end
        local dx, dy = ox / len, oy / len
        if rot and rot ~= 0 then local cr, sr = cos(rot), sin(rot); dx, dy = dx * cr - dy * sr, dx * sr + dy * cr end   -- slide along the border
        local f = max(abs(dx) / rw, abs(dy) / rh)
        local bx, by = dx / f, dy / f
        local ccx, ccy = rw - rr, rh - rr
        if abs(bx) > ccx and abs(by) > ccy and rr > 0 then
            local adx, ady = abs(dx), abs(dy)
            local b = adx * ccx + ady * ccy
            local disc = b * b - (ccx * ccx + ccy * ccy - rr * rr)
            if disc > 0 then
                local t = b + sqrt(disc)
                bx, by = (dx < 0 and -1 or 1) * adx * t, (dy < 0 and -1 or 1) * ady * t
            end
        end
        return bx, by, true
    end

    -- blips stuck to the border: fixed size (like the N), spread along the border so they never pile up
    function MM.edgeBlip(dl, ox, oy, tex)
        local h = T.snapH(MM.bh)
        local px, py = MM.epx, MM.epy
        if not px then px, py = {}, {}; MM.epx, MM.epy = px, py end
        local n, lim = MM.epn or 0, h * 1.9
        local bx, by = MM.rectEdge(ox, oy, true)
        for t = 1, 14 do
            local ok = true
            for i = 1, n do
                local dx, dy = bx - px[i], by - py[i]
                if dx * dx + dy * dy < lim * lim then ok = false; break end
            end
            if ok then break end
            local step = math.ceil(t / 2) * 0.1 * ((t % 2 == 1) and 1 or -1)
            bx, by = MM.rectEdge(ox, oy, true, step)
        end
        n = n + 1; px[n], py[n] = bx, by; MM.epn = n
        -- push the icon just OUTSIDE the frame (along the outward normal), so it never overlaps the map or the border
        local rw, rh, rr = MM.frw or MM.rw, MM.frh or MM.rh, MM.frr or 0
        local ccx, ccy = rw - rr, rh - rr
        local nx, ny
        if abs(bx) > ccx and abs(by) > ccy and rr > 0 then
            nx, ny = bx - (bx < 0 and -ccx or ccx), by - (by < 0 and -ccy or ccy)
            local nl = sqrt(nx * nx + ny * ny)
            if nl > 0.001 then nx, ny = nx / nl, ny / nl else nx, ny = 0, 1 end
        elseif abs(bx) / rw > abs(by) / rh then nx, ny = (bx < 0 and -1 or 1), 0
        else nx, ny = 0, (by < 0 and -1 or 1) end
        local OUT = 0                      -- 0 = centred ON the border line exactly like the N badge; > 0 pushes the icon outward (x icon radius)
        bx, by = bx + nx * h * OUT, by + ny * h * OUT
        bx, by = floor(MM.cx + bx + 0.5), floor(MM.cy + by + 0.5)
        local q = MM.eq                                -- drawn AFTER the frame (MM.flushEdge) so the border never covers them
        if not q then q = {}; MM.eq = q end
        local m = (MM.eqn or 0) + 1
        local e = q[m]
        if not e then e = {}; q[m] = e end
        e.tex, e.x, e.y, e.h = tex, bx, by, h
        MM.eqn = m
        return bx, by, h
    end
    function MM.flushEdge(dl)
        local q = MM.eq
        for i = 1, (MM.eqn or 0) do
            local e = q[i]
            local h, bx, by = e.h, e.x, e.y
            dl:AddImage(T.pick(e.tex, h * 2), sv(V1, bx - h, by - h), sv(V2, bx + h, by + h))
        end
        MM.eqn = 0
    end

    -- cleaner blips: (1) alpha for blips near the edge of the show-distance, (2) a blip that would cover one that is already drawn
    -- this frame (nearer ones are drawn first) is skipped. MM.dc / MM.ba are only set while the normal blip list is drawn.
    MM.bpx, MM.bpy, MM.bn, MM.BO = {}, {}, 0, {}
    MM.byD2 = function(a, b) return a.d2 < b.d2 end
    function MM.blipOrder(list, px, py)                           -- nearest first; re-sorted twice a second (not every frame)
        local bo, now = MM.BO, os.clock()
        if MM.boSrc ~= list or now - (MM.boAt or 0) > 0.5 then
            MM.boSrc, MM.boAt = list, now
            local n = #list
            for i = 1, n do
                local b = list[i]
                local dx, dy = b.x - px, b.y - py
                b.d2 = dx * dx + dy * dy
                bo[i] = b
            end
            for i = n + 1, #bo do bo[i] = nil end
            table.sort(bo, MM.byD2)
        end
        return bo
    end
    function MM.bhit(bx, by, h)
        local n, xs, ys = MM.bn, MM.bpx, MM.bpy
        local lim = h * 1.2
        lim = lim * lim
        for i = 1, n do
            local dx, dy = xs[i] - bx, ys[i] - by
            if dx * dx + dy * dy < lim then return true end
        end
        if n < 128 then n = n + 1; xs[n], ys[n] = bx, by; MM.bn = n end
        return false
    end
    function MM.bimg(dl, tex, h, bx, by)
        local a = MM.ba
        if a then
            dl:AddImage(T.pick(tex, h * 2), sv(V1, bx - h, by - h), sv(V2, bx + h, by + h), UV0, UV1, colA(255, 255, 255, a))
        else
            dl:AddImage(T.pick(tex, h * 2), sv(V1, bx - h, by - h), sv(V2, bx + h, by + h))
        end
    end

    local function mmBlip(dl, wx, wy, tex, clampToEdge)
        if MM.d3 then
            local x, y, w = mmPoint(wx, wy)
            local ox, oy = x - MM.cx, y - MM.cy
            if MM.rect then
                local rx, ry, cl = MM.rectEdge(ox, oy, clampToEdge)
                if not rx then return end
                if cl then
                    -- 3D: the perspective squashes everything behind you onto one row, so the projected direction jumped around
                    -- while the camera turned. Use the plain bearing (relative to the camera heading) for the border position instead.
                    local ddx, ddy = wx - MM.px, wy - MM.py
                    local lx, ly = ddx * MM.ca - ddy * MM.sa, ddx * MM.sa + ddy * MM.ca
                    local ln = sqrt(lx * lx + ly * ly)
                    if ln > 0.001 then ox, oy = lx / ln * 1000, -ly / ln * 1000 end
                    return MM.edgeBlip(dl, ox, oy, tex)
                end
                ox, oy = rx, ry
                local h = MM.bh * min(max(w, 0.7), 1.3)
                local bx, by = MM.cx + ox, MM.cy + oy
                bx, by, h = floor(bx + 0.5), floor(by + 0.5), T.snapH(h)   -- whole pixels, 1:1 with the icon file: no shimmer
                if MM.dc and MM.bhit(bx, by, h) then return end MM.bimg(dl, tex, h, bx, by)
                return bx, by, h
            end
            local d2 = ox * ox + oy * oy
            if d2 > MM.maxR2 then
                if not clampToEdge then return end
                local k = MM.maxR / sqrt(d2)
                ox, oy = ox * k, oy * k
            end
            local h = MM.bh * min(max(w, 0.7), 1.3)
            local bx, by = MM.cx + ox, MM.cy + oy
            bx, by, h = floor(bx + 0.5), floor(by + 0.5), T.snapH(h)   -- whole pixels, 1:1 with the icon file: no shimmer
            if MM.dc and MM.bhit(bx, by, h) then return end MM.bimg(dl, tex, h, bx, by)
            return bx, by, h
        end
        local x, y = mmPoint(wx, wy)
        local ox, oy = x - MM.cx, y - MM.cy
        if MM.rect then
            local rx, ry, cl = MM.rectEdge(ox, oy, clampToEdge)
            if not rx then return end
            if cl then return MM.edgeBlip(dl, ox, oy, tex) end
            ox, oy = rx, ry
            local bx, by, h = MM.cx + ox, MM.cy + oy, MM.bh
            bx, by, h = floor(bx + 0.5), floor(by + 0.5), T.snapH(h)   -- whole pixels, 1:1 with the icon file: no shimmer
            if MM.dc and MM.bhit(bx, by, h) then return end MM.bimg(dl, tex, h, bx, by)
            return bx, by, h
        end
        local d2 = ox * ox + oy * oy
        if d2 > MM.maxR2 then
            if not clampToEdge then return end
            local k = MM.maxR / sqrt(d2)
            ox, oy = ox * k, oy * k
        end
        local bx, by, h = MM.cx + ox, MM.cy + oy, MM.bh
        bx, by, h = floor(bx + 0.5), floor(by + 0.5), T.snapH(h)   -- whole pixels, 1:1 with the icon file: no shimmer
        if MM.dc and MM.bhit(bx, by, h) then return end MM.bimg(dl, tex, h, bx, by)
        return bx, by, h
    end

    -- "N" on the rim at the true direction of north. Fixed size and always exactly on the rim: it is NOT scaled by the 3D depth
    -- and not projected from a far-away point (that made it drift / change size while the map turned)
    function MM.northBlip(dl, tex)
        local x, y = mmPoint(MM.px, MM.py + MM.hw * 0.5)
        local ox, oy = x - MM.cx, y - MM.cy
        local len = sqrt(ox * ox + oy * oy)
        if len < 0.001 then return end
        ox, oy = ox / len, oy / len
        if MM.rect then
            -- ray from the centre to the TRUE frame border (rounded corners included) -> the N straddles the border line
            local rw, rh, rr = MM.frw or MM.rw, MM.frh or MM.rh, MM.frr or 0
            local f = max(abs(ox) / rw, abs(oy) / rh)
            local bx_, by_ = ox / f, oy / f
            local ccx, ccy = rw - rr, rh - rr
            if abs(bx_) > ccx and abs(by_) > ccy and rr > 0 then
                local ax, ay = abs(ox), abs(oy)
                local b = ax * ccx + ay * ccy
                local disc = b * b - (ccx * ccx + ccy * ccy - rr * rr)
                if disc > 0 then
                    local t = b + sqrt(disc)
                    bx_, by_ = (ox < 0 and -1 or 1) * ax * t, (oy < 0 and -1 or 1) * ay * t
                end
            end
            ox, oy = bx_, by_
        else
            ox, oy = ox * MM.maxR, oy * MM.maxR
        end
        local h = T.snapH(MM.bh)
        local bx, by = floor(MM.cx + ox + 0.5), floor(MM.cy + oy + 0.5)
        dl:AddImage(T.pick(tex, h * 2), sv(V1, bx - h, by - h), sv(V2, bx + h, by + h))
    end

    local CLIP = {}   -- cached circle polygon used to clip gang zones (only rebuilt if the minimap moves / resizes)
    local function circlePoly(cx, cy, R)
        if CLIP.cx ~= cx or CLIP.cy ~= cy or CLIP.R ~= R then
            local poly = {}
            for i = 0, SEG - 1 do poly[i + 1] = { cx + CIRC[i][1] * R, cy - CIRC[i][2] * R } end
            CLIP.cx, CLIP.cy, CLIP.R, CLIP.poly = cx, cy, R, poly
        end
        return CLIP.poly
    end

    local function mmZones(dl)
        local cx, cy, R = MM.cx, MM.cy, MM.R
        local clip
        if MM.d3 then mm3Zones(dl) return end
        for _, z in pairs(zones) do
            local x1, y1 = mmPoint(z.x1, z.y1)
            local x2, y2 = mmPoint(z.x2, z.y1)
            local x3, y3 = mmPoint(z.x2, z.y2)
            local x4, y4 = mmPoint(z.x1, z.y2)
            local minx, maxx = min(x1, x2, x3, x4), max(x1, x2, x3, x4)
            local miny, maxy = min(y1, y2, y3, y4), max(y1, y2, y3, y4)
            local hx, hy = R, R
            if MM.rect then hx, hy = MM.cw, MM.ch end
            if maxx >= cx - hx and minx <= cx + hx and maxy >= cy - hy and miny <= cy + hy then
                clip = clip or (MM.rect and MM.rectPolyRef() or circlePoly(cx, cy, R))
                MM.fillZone(dl, { { x1, y1 }, { x2, y2 }, { x3, y3 }, { x4, y4 } }, z, clip)
            end
        end
    end

    -- ======================================================================================
    --  TURN-BY-TURN BANNER + REMAINING DISTANCE PILL  (drawn on top of the minimap)
    -- ======================================================================================
    MM.nv = { at = -1, ok = false }

    -- one pass over a freshly planned route: cumulative length + list of real corners (>= 35 deg, measured over ~12 m on each side)
    function MM.navBuild(route)
        local n = #route
        local cum, turns = { 0 }, {}
        for i = 2, n do
            local dx, dy = route[i].x - route[i - 1].x, route[i].y - route[i - 1].y
            cum[i] = cum[i - 1] + sqrt(dx * dx + dy * dy)
        end
        for i = 2, n - 1 do
            local a = i - 1
            while a > 1 and cum[i] - cum[a] < 12 do a = a - 1 end
            local b = i + 1
            while b < n and cum[b] - cum[i] < 12 do b = b + 1 end
            local ix, iy = route[i].x - route[a].x, route[i].y - route[a].y
            local ox, oy = route[b].x - route[i].x, route[b].y - route[i].y
            local il, ol = sqrt(ix * ix + iy * iy), sqrt(ox * ox + oy * oy)
            if il > 2 and ol > 2 then
                local ang = math.deg(atan2((ix * oy - iy * ox) / (il * ol), (ix * ox + iy * oy) / (il * ol)))   -- + = left, - = right
                if abs(ang) >= 35 then
                    local last = turns[#turns]
                    if last and cum[i] - cum[last.i] < 20 then       -- same junction: keep the sharper reading
                        if abs(ang) > abs(last.ang) then last.i, last.ang = i, ang end
                    else
                        turns[#turns + 1] = { i = i, ang = ang }
                    end
                end
            end
        end
        return { route = route, n = n, cum = cum, turns = turns }
    end

    function MM.fmtDist(m)
        if HUD.metric[0] then
            if m < 950 then return ('%d m'):format(floor(m / 10 + 0.5) * 10) end
            local k = m / 1000
            return (k < 10 and '%.2f km' or '%.1f km'):format(k)
        end
        local ft = m * 3.28084
        if ft < 950 then return ('%d ft'):format(floor(ft / 50 + 0.5) * 50) end
        local mi = ft / 5280
        return (mi < 10 and '%.2f mi' or '%.1f mi'):format(mi)
    end

    -- 10x per second: distance to the next corner / to the destination, plus the texts (no string work in the draw path)
    function MM.navUpdate()
        local nv = MM.nv
        local now = os.clock()
        if now - nv.at < 0.1 then return nv.ok end
        nv.at = now
        nv.ok = false
        if SHARED.navOnlyInVehicle and not isCharInAnyCar(PLAYER_PED) then return false end
        -- Recalculating: a new route is being planned, or the player has been off the route for a moment
        if (G.plan or G.offSince or (G.recalcUntil and now < G.recalcUntil)) and (G.userDest or G.plan or G.route) then
            nv.ang, nv.state, nv.title, nv.sub = nil, 'recalc', 'Recalculating route', nil
            nv.chip = nv.chip or ''
            nv.ok = true
            return true
        end
        nv.state = nil
        local route, cur = G.route, G.cur
        if not route or #route < 2 or not cur or cur > #route then return false end
        if not nv.b or nv.b.route ~= route or nv.b.n ~= #route then nv.b = MM.navBuild(route) end
        local b = nv.b
        local px, py = getCharCoordinates(PLAYER_PED)
        local dx, dy = route[cur].x - px, route[cur].y - py
        local d0 = sqrt(dx * dx + dy * dy)
        local total = d0 + b.cum[b.n] - b.cum[cur]
        local turn, tdist
        for k = 1, #b.turns do
            local t = b.turns[k]
            if t.i >= cur then turn, tdist = t, d0 + b.cum[t.i] - b.cum[cur]; break end
        end
        nv.chip = MM.fmtDist(total)
        if total < 25 then
            nv.ang, nv.title, nv.sub = nil, 'Arriving', 'Destination reached'
        elseif turn then
            local a = abs(turn.ang)
            nv.ang = turn.ang
            local side = turn.ang > 0 and 'left' or 'right'
            if a >= 165 then nv.title = 'Make a U-turn'
            elseif a < 60 then nv.title = 'Bear ' .. side
            elseif a < 125 then nv.title = 'Turn ' .. side
            else nv.title = 'Sharp ' .. side end
            nv.sub = tdist < 25 and 'Now' or MM.fmtDist(tdist)
            if tdist >= 250 then nv.ang, nv.title, nv.sub = nil, 'Keep Straight', nil end   -- next turn is still far away
        else
            nv.ang, nv.title, nv.sub = nil, 'Follow the route', nil
        end
        nv.ok = true
        return true
    end

    -- maneuver icon: stem + bent arm + arrow head, drawn with lines. The whole shape is centered on (x, y) by its bounding box.
    function MM.navIconName(nv)
        local ang = nv.ang
        if nv.state == 'recalc' then return 'recalc' end
        if nv.title == 'Arriving' then return 'arrive' end
        if not ang then return 'straight' end
        local a, side = abs(ang), ang > 0 and 'left' or 'right'
        if a >= 165 then return 'uturn' end
        if a < 60 then return 'bear_' .. side end
        if a < 125 then return side end
        return 'sharp_' .. side
    end

    function MM.navIcon(dl, x, y, r, ang, nv)
        local tex = nv and T.nav and T.nav[MM.navIconName(nv)]
        if tex then
            local h = r * 2.5
            dl:AddImage(tex, sv(V1, floor(x - h / 2 + 0.5), floor(y - h / 2 + 0.5)), sv(V2, floor(x + h / 2 + 0.5), floor(y + h / 2 + 0.5)), UV0, UV1, MM.glyphCol or 0xFFFFFFFF)
            return
        end
        local pts
        if not ang then
            pts = { { 0, 0.95 }, { 0, -0.45 } }
        elseif abs(ang) >= 165 then
            local sd = ang > 0 and -1 or 1
            pts = { { -0.42 * sd, 0.95 }, { -0.42 * sd, -0.30 }, { 0.42 * sd, -0.30 }, { 0.42 * sd, 0.30 } }
        else
            local ar = rad(-ang)                                    -- degrees to the right on screen
            pts = { { 0, 0.95 }, { 0, 0.10 }, { sin(ar) * 0.80, 0.10 - cos(ar) * 0.80 } }
        end
        local n = #pts
        local ex, ey = pts[n][1], pts[n][2]
        local dx, dy = ex - pts[n - 1][1], ey - pts[n - 1][2]
        local len = sqrt(dx * dx + dy * dy)
        dx, dy = dx / len, dy / len
        local hl, hw = 0.58, 0.52                                   -- arrow head length / half width
        local tx, ty = ex + dx * 0.14, ey + dy * 0.14
        local b1x, b1y = tx - dx * hl - dy * hw, ty - dy * hl + dx * hw
        local b2x, b2y = tx - dx * hl + dy * hw, ty - dy * hl - dx * hw
        local x0, x1, y0, y1 = tx, tx, ty, ty
        for i = 1, n do
            local px, py = pts[i][1], pts[i][2]
            if px < x0 then x0 = px elseif px > x1 then x1 = px end
            if py < y0 then y0 = py elseif py > y1 then y1 = py end
        end
        if b1x < x0 then x0 = b1x elseif b1x > x1 then x1 = b1x end
        if b2x < x0 then x0 = b2x elseif b2x > x1 then x1 = b2x end
        if b1y < y0 then y0 = b1y elseif b1y > y1 then y1 = b1y end
        if b2y < y0 then y0 = b2y elseif b2y > y1 then y1 = b2y end
        local ox, oy = -(x0 + x1) / 2, -(y0 + y1) / 2             -- shift so the bounding box is centered
        local w = max(1.8, r * 0.30)
        local white = MM.glyphCol or colA(255, 255, 255, 255)
        local px, py = x + (pts[1][1] + ox) * r, y + (pts[1][2] + oy) * r
        dl:AddCircleFilled(sv(V1, px, py), w / 2, white, 10)           -- round start cap
        for i = 1, n - 1 do
            local qx, qy = x + (pts[i + 1][1] + ox) * r, y + (pts[i + 1][2] + oy) * r
            dl:AddLine(sv(V1, px, py), sv(V2, qx, qy), white, w)
            if i < n - 1 then dl:AddCircleFilled(sv(V1, qx, qy), w / 2, white, 10) end   -- round joint
            px, py = qx, qy
        end
        dl:AddTriangleFilled(sv(V1, x + (tx + ox) * r, y + (ty + oy) * r), sv(V2, x + (b1x + ox) * r, y + (b1y + oy) * r), sv(V3, x + (b2x + ox) * r, y + (b2y + oy) * r), white)
    end

    function MM.navBg(dl, x, y, w, h, r)
        if M.box.drawBg then M.box.drawBg(dl, x, y, w, h, r)
        else
            rrect(dl, x + 1, y + 2, w, h, r, colA(0, 0, 0, 90))
            rrect(dl, x, y, w, h, r, colA(14, 14, 16, 225))
        end
    end

    -- text in the zone box fonts (bold = street name style, small = district style); cached widths, reset when the box size changes
    MM.mw = { {}, {}, n = 0, sc = 0 }
    function MM.navW(m, which, str)
        local mw = MM.mw
        if mw.sc ~= m.scale then mw[1], mw[2], mw.n, mw.sc = {}, {}, 0, m.scale end
        local w = mw[which][str]
        if w then return w end
        if m.bold then
            imgui.PushFont(which == 1 and m.bold or m.small)
            w = imgui.CalcTextSize(str).x
            imgui.PopFont()
        else
            w = textW(which == 1 and 12 or 10, str)
        end
        mw.n = mw.n + 1
        if mw.n > 200 then mw[1], mw[2], mw.n = {}, {}, 0 end
        mw[which][str] = w
        return w
    end
    function MM.navText(dl, m, which, str, x, y, col)
        if m.bold then
            imgui.PushFont(which == 1 and m.bold or m.small)
            dl:AddText(sv(V1, floor(x + 0.5), floor(y + 0.5)), col, str)
            imgui.PopFont()
        else
            drawText(dl, which == 1 and 12 or 10, str, x, y, 9999, which == 1 and m.streetH or m.subH, col, 'left')
        end
    end

    MM.fb = {}
    function MM.navMetrics(scale)
        local m = M.box.metrics()
        if m then return m end
        m = MM.fb                                                    -- zone box not drawn yet: same proportions, built-in fonts
        m.scale, m.h, m.rounding, m.pad, m.badge = scale, 56 * scale, 12 * scale, 12 * scale, 38 * scale
        m.streetH, m.subH, m.bold, m.small, m.text, m.sub = 18 * scale, 14 * scale, nil, nil, colA(255, 255, 255, 235), colA(190, 190, 198, 235)
        return m
    end

    -- box minimap: banner panel right above the map (same height, rounding, padding, fonts and background as the zone box)
    -- round minimap: banner hugging the top of the circle.  The distance pill sits inside the map, top-left.
    function MM.navDraw(dl, cx, cy, R, scale, isRect, rw, rh)
        if not (HUD.navUI[0] or HUD.chip[0]) then return end
        if not MM.navUpdate() then return end
        local nv, ins = MM.nv, MM.ins or 0
        local m = MM.navMetrics(scale)
        local sc = m.scale
        local tileR, tileG, tileB = COLOR[1], COLOR[2], COLOR[3]         -- turn tile colour: your GPS colour, or the GTA VI HUD's mint block with a dark glyph
        MM.glyphCol = nil
        if HUD.gtaTile[0] and (0.299 * tileR + 0.587 * tileG + 0.114 * tileB) > 150 then MM.glyphCol = colA(18, 20, 22, 255) end   -- same colour as the GPS line; dark glyph only on light colours

        if HUD.navUI[0] then
            local bh, pad = m.h, m.pad
            local bw, bx, by
            if isRect then
                bw = rw * 2 - ins * 1.2
                bx, by = cx - bw / 2, cy - rh + ins - bh - 6 * sc
            else
                bw = R * 1.75
                bx, by = cx - bw / 2, cy - R - bh * 0.5
            end
            MM.navBg(dl, bx, by, bw, bh, m.rounding)
            -- maneuver tile: full card height, flush to the right edge, only the outer (right) corners rounded
            local tw = min(bh * 1.2, bw * 0.32)
            local ins2 = max(2, floor(3 * sc + 0.5))                 -- dark rim between the tile and the card edge (top / right / bottom)
            local tx, ty = bx + bw - tw, by + ins2
            dl:AddRectFilled(sv(V1, tx, ty), sv(V2, bx + bw - ins2, by + bh - ins2), colA(tileR, tileG, tileB, 255), max(2, m.rounding - ins2), 10)
            MM.navIcon(dl, tx + (tw - ins2) / 2, by + bh / 2, bh * 0.27, nv.ang, nv)
            local top = by + (bh - (m.streetH + m.subH + 3 * sc)) / 2          -- the same vertical layout as the street / district lines
            if nv.sub then
                MM.navText(dl, m, 1, nv.title, bx + pad, top, m.text)
                MM.navText(dl, m, 2, nv.sub, bx + pad, top + m.streetH + 3 * sc, m.sub)
            else                                                              -- single line (Keep Straight / Follow the route / Recalculating)
                MM.navText(dl, m, 1, nv.title, bx + pad, by + (bh - m.streetH) / 2, m.text)
            end
            if SHARED.radar and by < SHARED.radar.top then SHARED.radar.top = by end   -- the zone box (/boxcenter) sits above the banner
        end

        if HUD.chip[0] then
            local tw = MM.navW(m, 1, nv.chip)
            local ch = m.streetH + 10 * sc
            local cw = tw + 34 * sc
            local px, py
            if isRect then
                local d = max(8 * sc, rh * MM.RECT_RADIUS * 0.30 + 7 * sc)      -- inset so the pill clears the corner arc
                px, py = cx - rw + d, cy - rh + d
            else px, py = cx - R * 0.42 - cw / 2, cy - R * 0.58 - ch / 2 end
            MM.navBg(dl, px, py, cw, ch, ch / 2)
            dl:AddCircleFilled(sv(V1, px + ch / 2, py + ch / 2), 3.4 * sc, colA(tileR, tileG, tileB, 255), 10)
            MM.navText(dl, m, 1, nv.chip, px + ch / 2 + 9 * sc, py + (ch - m.streetH) / 2, m.text)
        end
    end

    -- route fade: 1 in the middle, eases to 0 toward the radar edge, and eases in under the player arrow
    local function smooth01(t) if t <= 0 then return 0 elseif t >= 1 then return 1 end return t * t * (3 - 2 * t) end
    function MM.routeAlpha(x, y)
        local dx, dy = x - MM.cx, y - MM.cy
        local d = sqrt(dx * dx + dy * dy)
        local t
        if MM.rect then t = max(abs(dx) / MM.cw, abs(dy) / MM.ch) else t = d / MM.R end
        local a = 1 - smooth01((t - 0.18) / 0.72)
        local pdx, pdy = x - (MM.pfx or MM.cx), y - (MM.pfy or MM.cy)
        return a * smooth01(sqrt(pdx * pdx + pdy * pdy) / (MM.R * 0.20))     -- invisible right under the arrow, solid a little way out
    end
    -- one clipped segment drawn in a few pieces, each with its own alpha (a gradient without any texture)
    function MM.fadeSeg(dl, x1, y1, x2, y2, thick, a0)
        local dx, dy = x2 - x1, y2 - y1
        local n = floor(sqrt(dx * dx + dy * dy) / (MM.R * 0.12)) + 1
        if n > 10 then n = 10 end
        local r, g, b = COLOR[1], COLOR[2], COLOR[3]
        local px, py, pa = x1, y1, MM.routeAlpha(x1, y1)
        for k = 1, n do
            local f = k / n
            local qx, qy = x1 + dx * f, y1 + dy * f
            local qa = MM.routeAlpha(qx, qy)
            local am = (pa + qa) * 0.5
            if am > 0.01 then dl:AddLine(sv(V1, px, py), sv(V2, qx, qy), colA(r, g, b, a0 * am), thick) end
            px, py, pa = qx, qy, qa
        end
        return pa
    end

    function MM.fadeSegC(dl, x1, y1, x2, y2, thick, a0, r, g, b)
        local dx, dy = x2 - x1, y2 - y1
        local n = floor(sqrt(dx * dx + dy * dy) / (MM.R * 0.12)) + 1
        if n > 10 then n = 10 end
        local px, py, pa = x1, y1, MM.routeAlpha(x1, y1)
        for k = 1, n do
            local f = k / n
            local qx, qy = x1 + dx * f, y1 + dy * f
            local qa = MM.routeAlpha(qx, qy)
            local am = (pa + qa) * 0.5
            if am > 0.01 then dl:AddLine(sv(V1, px, py), sv(V2, qx, qy), colA(r, g, b, a0 * am), thick) end
            px, py, pa = qx, qy, qa
        end
    end

    local function mmRoute(dl)
        local route = G.route
        if not route or G.cur > #route then return end
        local thick = max(2, ROUTE_THICKNESS * lineBuf[0] * MM.zoom * MM.scale)
        local col = col32(COLOR[1], COLOR[2], COLOR[3], COLOR[4])
        if MM.d3 then mm3Route(dl, route, col) return end
        local cx, cy, R = MM.cx, MM.cy, MM.R
        local px, py = cx, cy                                -- the line starts under the player arrow
        local fade = HUD.rfade[0]
        MM.pfx, MM.pfy = cx, cy
        if not fade then                                     -- fading off: don't draw the short hook from the arrow to the road
            local n0 = route[G.cur]
            local qx, qy = mmPoint(n0.x, n0.y)
            if (qx - cx) ^ 2 + (qy - cy) ^ 2 < (R * 0.25) ^ 2 then px, py = qx, qy end
        end
        for i = G.cur, min(#route, G.cur + 150) do          -- nodes further away are never on the radar anyway
            local nd = route[i]
            local nx, ny = mmPoint(nd.x, nd.y)
            local hx, hy = R - (MM.rin or 0), R - (MM.rin or 0)
            if MM.rect then hx, hy = MM.cw - (MM.rin or 0), MM.ch - (MM.rin or 0) end
            local off = (px < cx - hx and nx < cx - hx) or (px > cx + hx and nx > cx + hx)
                     or (py < cy - hy and ny < cy - hy) or (py > cy + hy and ny > cy + hy)
            if not off then
                local x1, y1, x2, y2
                if MM.rect then x1, y1, x2, y2 = MM.clipSegRect(px, py, nx, ny, cx, cy, MM.cw - (MM.rin or 0), MM.ch - (MM.rin or 0))
                else x1, y1, x2, y2 = GPS.clipSegmentCircle(px, py, nx, ny, cx, cy, R - (MM.rin or 0)) end
                if x1 and fade then
                    local lr, lg, lb = COLOR[1] + (255 - COLOR[1]) * 0.6, COLOR[2] + (255 - COLOR[2]) * 0.6, COLOR[3] + (255 - COLOR[3]) * 0.6
                    MM.fadeSeg(dl, x1, y1, x2, y2, thick * 2.6, COLOR[4] * 0.12)
                    MM.fadeSeg(dl, x1, y1, x2, y2, thick * 1.8, COLOR[4] * 0.24)
                    local ea = MM.fadeSeg(dl, x1, y1, x2, y2, thick, COLOR[4])
                    MM.fadeSegC(dl, x1, y1, x2, y2, thick * 0.38, COLOR[4] * 0.85, lr, lg, lb)
                    if ea > 0.05 and abs(x2 - nx) < 0.01 and abs(y2 - ny) < 0.01 then       -- round joint, only where the line is solid
                        dl:AddCircleFilled(sv(V2, x2, y2), thick / 2, colA(COLOR[1], COLOR[2], COLOR[3], COLOR[4] * ea), 8)
                    end
                elseif x1 then
                    dl:AddLine(sv(V1, x1, y1), sv(V2, x2, y2), col, thick)
                    if abs(x1 - px) < 0.01 and abs(y1 - py) < 0.01 then dl:AddCircleFilled(sv(V1, x1, y1), thick / 2, col, 8) end
                    if abs(x2 - nx) < 0.01 and abs(y2 - ny) < 0.01 then dl:AddCircleFilled(sv(V2, x2, y2), thick / 2, col, 8) end
                end
            end
            px, py = nx, ny
        end
    end

    -- GTA 6 style flat 2D radar polish: soft drop shadow under the map + thin light rim on top of it
    function MM.flatShadow(dl, cx, cy, R, isRect, rw, rh, rr, scale)
        if isRect and T.rfx then return end        -- no background shadow / effect behind the rectangle
        for i = 7, 1, -1 do
            local e = i * 2.2 * scale
            local a = 11 * (8 - i) / 7
            if isRect then
                rrect(dl, cx - rw - e, cy - rh - e + 3 * scale, rw * 2 + e * 2, rh * 2 + e * 2, rr + e, colA(0, 0, 0, a))
            else
                dl:AddCircleFilled(sv(V1, cx, cy + 3 * scale), R + e, colA(0, 0, 0, a), 48)
            end
        end
    end
    function MM.flatRim(dl, cx, cy, R, isRect, rw, rh, rr, scale)
        if isRect and T.rfx then return end        -- rect_effect.png already has its own border: nothing extra on top
        local th = max(1.5, 2 * scale)
        if isRect then
            -- thin white keyline just inside the frame (GTA VI): same rounded rect as the map, so it always fits
            dl:AddRect(sv(V1, cx - rw + th / 2, cy - rh + th / 2), sv(V2, cx + rw - th / 2, cy + rh - th / 2), colA(255, 255, 255, 200), max(1, rr - th / 2), 15, th)
            dl:AddRect(sv(V1, cx - rw - th, cy - rh - th), sv(V2, cx + rw + th, cy + rh + th), colA(0, 0, 0, 70), rr + th, 15, max(1, scale))
        else
            dl:AddCircle(sv(V1, cx, cy), R - th / 2, colA(255, 255, 255, 85), 64, th)
            dl:AddCircle(sv(V1, cx, cy), R + th / 2, colA(0, 0, 0, 70), 64, max(1, scale))
        end
    end

    local function mmEditWindow(dl, cx, cy, R, sw, sh)
        if HUD.rect[0] then
            local rw_, rh_, rr_, bt_ = MM.rectGeom(R, R / (MINIMAP_SIZE / 2))
            dl:AddRect(sv(V1, cx - rw_ - bt_ - 3, cy - rh_ - bt_ - 3), sv(V2, cx + rw_ + bt_ + 3, cy + rh_ + bt_ + 3), col32(255, 220, 0, 255), rr_ + bt_ + 3, 15, 2)
        else
            dl:AddCircle(sv(V1, cx, cy), R + 4, col32(255, 220, 0, 255), 64, 2)
        end
        imgui.SetNextWindowPos(P(sw / 2, sh / 2), imgui.Cond.FirstUseEver, P(0.5, 0.5))
        M.themePush()
        imgui.Begin('GPS Radar settings', nil, imgui.WindowFlags.AlwaysAutoResize)
        imgui.Text('Drag the radar with the mouse.')
        imgui.Text('Scroll over it to resize.')
        imgui.Separator()
        imgui.SliderFloat('Size', sizeMul, 0.5, 2.5, '%.2f')
        imgui.SliderFloat('Blip size', blipMul, 0.5, 3.0, '%.2f')
        imgui.SliderFloat('Blip show distance (m, 0 = always)', HUD.blipRange, 0, 300, '%.0f')
        imgui.Checkbox('Stick off-map blips to the border', HUD.blipEdge)
        imgui.Checkbox('Cleaner blips (fade far ones, hide overlapping)', HUD.blipClean)
        imgui.SliderFloat('Zoom', zoomBuf, ZOOM_MIN, ZOOM_MAX, '%.2f')
        imgui.SliderFloat('X', posX, 0.0, 1.0, '%.3f')
        imgui.SliderFloat('Y', posY, 0.0, 1.0, '%.3f')
        imgui.Checkbox('Rounded rectangle minimap (GTA V style)', HUD.rect)
        if HUD.rect[0] then
            imgui.SliderFloat('Rectangle width', HUD.rectW, 0.7, 1.6, '%.2fx')
            imgui.Checkbox('Rotate with camera', rotateBuf)
            imgui.Checkbox('3D view (tilt)', view3dBuf)
            if view3dBuf[0] then
                imgui.SliderFloat('3D tilt', tiltBuf, 0.0, 70.0, '%.0f deg')
                imgui.SliderFloat('3D perspective', HUD.persp, 0.0, 3.0, '%.2f')
                imgui.SliderFloat('3D view distance', HUD.vtop, 0.8, 3.0, '%.2f')
                imgui.SliderFloat('3D player position', HUD.ppos, -0.15, 0.2, '%.2f')
                imgui.SliderFloat('Dynamic tilt (driving)', HUD.dynTilt, 0.0, 20.0, '+%.0f deg')
                imgui.SliderInt('3D map detail', HUD.q3, 6, 20)
                imgui.TextDisabled('3D view always rotates with the camera')
            end
        else
            imgui.Checkbox('Rotate with camera', rotateBuf)
            imgui.Checkbox('3D view (GTA V style)', view3dBuf)
            if view3dBuf[0] then
                imgui.SliderFloat('3D tilt', tiltBuf, 0.0, 70.0, '%.0f deg')
                imgui.SliderFloat('3D perspective', HUD.persp, 0.0, 3.0, '%.2f')
                imgui.SliderFloat('3D view distance', HUD.vtop, 0.8, 3.0, '%.2f')
                imgui.SliderFloat('3D player position', HUD.ppos, -0.15, 0.2, '%.2f')
                imgui.SliderFloat('Dynamic tilt (driving)', HUD.dynTilt, 0.0, 20.0, '+%.0f deg')
                imgui.SliderInt('3D map detail', HUD.q3, 6, 20)
                imgui.TextDisabled('3D view always rotates with the camera')
            end
        end
        imgui.Separator()
        if HUD.rect[0] and not HUD.fade[0] then
            imgui.SliderFloat('Edge softness (corners)', HUD.edgeSoft, 0.0, 8.0, '%.1f px')
            imgui.TextDisabled('smooths the jagged rounded corners; 0 = hard edge')
        end
        imgui.Checkbox('Soft fading edges (no frame)', HUD.fade)
        if HUD.fade[0] then
            imgui.SliderFloat('Fade width', HUD.fadeW, 0.10, 0.50, '%.2f')
            imgui.SliderFloat('Edge darkening', HUD.fadeDark, 0.0, 1.0, '%.2f')
            imgui.SliderFloat('Dark base layer', HUD.fadeBase, 0.0, 1.0, '%.2f')
            imgui.SliderFloat('Far-side shade (3D)', HUD.fog, 0.0, 1.0, '%.2f')
        end
        imgui.Separator()
        imgui.Text('GTA VI radar systems')
        imgui.Checkbox('Gradual dusk / dawn', HUD.fxDusk)
        imgui.Checkbox('Wanted tint (red / blue chase flash)', HUD.fxWanted)
        imgui.Checkbox('Sprint rings around the marker', HUD.fxRings)
        imgui.Checkbox('Height zoom (jump / parachute / jetpack)', HUD.fxHeight)
        imgui.Checkbox('Turn tile + destination tile use the GPS line colour', HUD.gtaTile)
        imgui.Separator()
        imgui.SliderFloat('GPS line size', lineBuf, 0.3, 3.0, '%.2fx')
        imgui.Checkbox('Fading GPS line', HUD.rfade)
        imgui.Checkbox('Turn-by-turn banner', HUD.navUI)
        imgui.Checkbox('Distance pill (remaining)', HUD.chip)
        imgui.Checkbox('Metric units (km / m)', HUD.metric)
        imgui.Text('GPS line color')
        imgui.ColorEdit3('##gpslinecolor', colorBuf)
        for i = 1, 3 do COLOR[i] = clamp(floor(colorBuf[i - 1] * 255 + 0.5), 0, 255) end
        for i, pr in ipairs(COLOR_PRESETS) do
            if i > 1 then imgui.SameLine() end
            imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(pr[2] / 255, pr[3] / 255, pr[4] / 255, 1))
            if imgui.Button('    ##gcol' .. i) then
                for k = 1, 3 do COLOR[k] = pr[k + 1]; colorBuf[k - 1] = pr[k + 1] / 255 end
            end
            imgui.PopStyleColor()
        end
        imgui.Separator()
        imgui.Checkbox('Speed limit sign', SIGN.show)
        imgui.Checkbox('Blink when speeding', SIGN.blink)
        imgui.SliderFloat('Sign size', SIGN.mul, 0.5, 2.0, '%.2f')
        imgui.SliderFloat('Sign X', SIGN.ox, -400, 400, '%.0f px')
        imgui.SliderFloat('Sign Y', SIGN.oy, -400, 400, '%.0f px')
        imgui.TextDisabled('...or drag the sign with the mouse')
        if imgui.Button('Reset sign position') then SIGN.ox[0], SIGN.oy[0] = 0, 0 end
        imgui.Separator()
        imgui.Checkbox('Destination HUD', HUD.show)
        imgui.Checkbox('Follow destination in the world', HUD.follow)
        imgui.Checkbox('Teardrop pin marker (off = square tile)', HUD.pinStyle)
        imgui.SliderFloat('HUD X', HUD.x, 0.0, 1.0, '%.3f')
        imgui.SliderFloat('HUD Y', HUD.y, 0.0, 1.0, '%.3f')
        imgui.SliderFloat('HUD size', HUD.mul, 0.5, 2.5, '%.2f')
        imgui.Checkbox('Same color as the GPS line', HUD.sameCol)
        if not HUD.sameCol[0] then
            imgui.Text('Destination HUD color')
            imgui.ColorEdit3('##hudcolor', HUD.colBuf)
            for i = 1, 3 do HUD.col[i] = clamp(floor(HUD.colBuf[i - 1] * 255 + 0.5), 0, 255) end
            for i, pr in ipairs(COLOR_PRESETS) do
                if i > 1 then imgui.SameLine() end
                imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(pr[2] / 255, pr[3] / 255, pr[4] / 255, 1))
                if imgui.Button('    ##hcol' .. i) then
                    for k = 1, 3 do HUD.col[k] = pr[k + 1]; HUD.colBuf[k - 1] = pr[k + 1] / 255 end
                end
                imgui.PopStyleColor()
            end
        end
        imgui.Separator()
        if imgui.Button('Save & close') then
            local ok = saveLayout()
            editMode, dragging = false, false
            say(ok and 'Layout saved.' or 'Could not save the file.')
        end
        imgui.SameLine()
        if imgui.Button('Reset') then resetLayout() end
        imgui.End()
        M.themePop()
    end

    -- triangle-fan fallback for the round map (used while "rotate with camera" is on)
    local function mmFan(dl, cx, cy, R, px, py, halfWorld, sa, ca)
        local white = MM.tcol or 0xFFFFFFFF
        sv(FP_C, cx, cy); sv(FU_C, (px + 3000) / 6000, (3000 - py) / 6000)
        local pa, pb, ua, ub = FP_A, FP_B, FU_A, FU_B
        local c = CIRC[0]
        local lx, ly = c[1] * halfWorld, c[2] * halfWorld
        sv(pa, cx + c[1] * R, cy - c[2] * R)
        sv(ua, (px + lx * ca + ly * sa + 3000) / 6000, (3000 - (py - lx * sa + ly * ca)) / 6000)
        for i = 0, SEG - 1 do
            c = CIRC[i + 1]
            lx, ly = c[1] * halfWorld, c[2] * halfWorld
            sv(pb, cx + c[1] * R, cy - c[2] * R)
            sv(ub, (px + lx * ca + ly * sa + 3000) / 6000, (3000 - (py - lx * sa + ly * ca)) / 6000)
            dl:AddImageQuad(T.map, FP_C, pa, pb, pb, FU_C, ua, ub, ub, white)
            pa, pb, ua, ub = pb, pa, ub, ua
        end
    end

    local function mmLayout(sw, sh)
        local sc = min(sw / 1920, sh / 1080) * sizeMul[0]
        return posX[0] * sw, posY[0] * sh, MINIMAP_SIZE / 2 * sc, sc
    end

    local roundOk = nil   -- nil = untested, true = AddImageRounded works (one draw call for the round map), false = use the triangle fan

    -- ================================================================================================
    -- GTA VI radar systems, ported from the GTA V "GTA VI Inspired HUD" minimap settings
    -- (DuskDawn, WantedTint / ChaseFlash / WantedFade, StaminaRings, HeightCamera)
    -- ================================================================================================
    -- (kept in a table, not as locals: this part of the file is close to Lua's limit of 200 local variables)
    MM.FXC = { ringLife = 1.15, ringEvery = 0.5, sprintSpeed = 5.2, told = 4.0 }   -- seconds a ring lives / between rings, m/s that counts as sprinting, solid-blue seconds after the stars appear

    function MM.moodUpdate(now)
        local F = MM.fx
        if not F then
            F = { t = now, wk = 0, mrb = 1, hm = 1, hT = 1, rings = {}, nextRing = 0, wl = 0, wSince = 0, shootAt = 0, shoot = false, sprint = false, spAt = 0 }
            MM.fx = F
        end
        local dt = now - F.t
        if dt < 0 then dt = 0 elseif dt > 0.1 then dt = 0.1 end
        F.t, F.dt = now, dt
        local tr, tg, tb = 1, 1, 1

        -- dusk / dawn without a night map: darken and cool the day map (with radar_night.png the two maps blend instead)
        if HUD.fxDusk[0] and not T.mapNight then
            local d = T.nightMix or 0
            tr, tg, tb = 1 - 0.50 * d, 1 - 0.44 * d, 1 - 0.22 * d
        end

        -- wanted tint: blue for the first seconds, then red and blue while chased, red while you shoot; fades in and out
        local wl = G.wantedLvl or 0
        if HUD.fxWanted[0] then
            if now - (F.wAt or 0) > 0.5 then
                F.wAt = now
                for _, fn in ipairs(T.WANTED_FNS) do
                    local f = rawget(_G, fn)
                    if f then
                        local ok, v = pcall(f, PLAYER_HANDLE)
                        if ok and type(v) == 'number' then G.wantedLvl = v; wl = v break end
                    end
                end
                local okS, shooting = pcall(isCharShooting, PLAYER_PED)
                F.shoot = okS and shooting == true
            end
            if wl > 0 and F.wl <= 0 then F.wSince = now end
            F.wl = wl
            local target = wl > 0 and 1 or 0
            F.wk = F.wk + (target - F.wk) * math.min(1, dt * 3.5)
            if F.wk > 0.01 then
                local goal
                if F.shoot then goal = 0                                         -- 0 = red
                elseif now - F.wSince < MM.FXC.told then goal = 1               -- 1 = blue
                else goal = 0.5 + 0.5 * math.sin(now * 2 * math.pi / 1.4) end    -- red and blue while they chase you
                F.mrb = F.mrb + (goal - F.mrb) * math.min(1, dt * 9)
                local m, s = F.mrb, 0.72 * F.wk
                local cr = (255 * (1 - m) + 70 * m) / 255
                local cg = (70 * (1 - m) + 110 * m) / 255
                local cb = (70 * (1 - m) + 255 * m) / 255
                tr, tg, tb = tr * (1 + (cr - 1) * s), tg * (1 + (cg - 1) * s), tb * (1 + (cb - 1) * s)
            end
        else
            F.wk, F.wl = 0, wl
        end

        MM.tr, MM.tg, MM.tb = tr, tg, tb
        if tr < 0.999 or tg < 0.999 or tb < 0.999 then
            MM.tcol = col32(floor(tr * 255 + 0.5), floor(tg * 255 + 0.5), floor(tb * 255 + 0.5), 255)
        else
            MM.tcol = nil
        end

        -- sprinting on foot (stamina rings): ground speed above MM.FXC.sprintSpeed, not in a vehicle
        if HUD.fxRings[0] then
            if now - F.spAt > 0.1 then
                F.spAt = now
                local okC, inCar = pcall(isCharInAnyCar, PLAYER_PED)
                local okV, spd = pcall(getCharSpeed, PLAYER_PED)
                F.sprint = okC and not inCar and okV and type(spd) == 'number' and spd >= MM.FXC.sprintSpeed
            end
            if F.sprint and now >= F.nextRing then
                F.nextRing = now + MM.FXC.ringEvery
                local r = F.rings
                r[#r + 1] = now
            end
        else
            F.sprint = false
        end
    end

    -- the pull-back factor (1 = normal): grows while the ground is far below you on foot (jump, parachute, jetpack); vehicles keep their own zoom
    function MM.heightMul(now, px, py, pz)
        local F = MM.fx
        if not F then return 1 end
        if HUD.fxHeight[0] then
            if now - (F.hAt or 0) > 0.2 then
                F.hAt = now
                local tgt = 1
                local okC, inCar = pcall(isCharInAnyCar, PLAYER_PED)
                if okC and not inCar then
                    local okG, a1, a2 = pcall(getGroundZFor3dCoord, px, py, pz)
                    local gz = type(a2) == 'number' and a2 or a1
                    if okG and type(gz) == 'number' and gz == gz then
                        local h = pz - gz
                        if h > 3 and h < 500 then tgt = 1 + math.min(1, (h - 3) / 60) * 0.55 end
                    end
                end
                F.hT = tgt
            end
            F.hm = F.hm + ((F.hT or 1) - F.hm) * math.min(1, (F.dt or 0.016) * 2.5)
        else
            F.hm, F.hT = 1, 1
        end
        return F.hm
    end

    -- rings spread out of the marker on the ground (projected like every other map point, so they follow the 3D tilt)
    function MM.drawRings(dl)
        local F = MM.fx
        if not F or #F.rings == 0 or not HUD.fxRings[0] then return end
        local now = MM.fx.t
        local rings, keep = F.rings, 0
        local hwu = MM.hw / 1.7                           -- world units from the centre to the edge of the map
        for i = 1, #rings do
            local t = (now - rings[i]) / MM.FXC.ringLife
            if t < 1 then
                keep = keep + 1
                rings[keep] = rings[i]
                local rad = hwu * (0.02 + 0.11 * t)
                local al = floor(255 * 0.55 * (1 - t) ^ 1.4 + 0.5)
                if al > 2 then
                    local col = col32(255, 255, 255, al)
                    local th = max(1.5, 2.2 * MM.scale)
                    local x0, y0
                    for j = 0, 24 do
                        local ang = j / 24 * 6.283185307179586
                        local x, y = mmPoint(MM.px + cos(ang) * rad, MM.py + sin(ang) * rad)
                        if x == x and y == y then
                            if x0 then dl:AddLine(sv(V1, x0, y0), sv(V2, x, y), col, th) end
                            x0, y0 = x, y
                        else
                            x0 = nil
                        end
                    end
                end
            end
        end
        for i = keep + 1, #rings do rings[i] = nil end
    end

    -- GTA VI HUD settings-menu look (the mod's [Colors]: SettingsOn mint, SettingsText, charcoal panels); pushes 10 colours, M.themePop() pops them
    function M.themePush()
        local C = imgui.Col
        local function v(r, g, b, a) return imgui.ImVec4(r / 255, g / 255, b / 255, a or 1) end
        imgui.PushStyleColor(C.Text, v(242, 242, 244))
        imgui.PushStyleColor(C.WindowBg, v(29, 31, 42, 0.97))
        imgui.PushStyleColor(C.TitleBg, v(29, 31, 42))
        imgui.PushStyleColor(C.TitleBgActive, v(37, 38, 40))
        imgui.PushStyleColor(C.FrameBg, v(46, 48, 60))
        imgui.PushStyleColor(C.FrameBgHovered, v(62, 64, 78))
        imgui.PushStyleColor(C.CheckMark, v(120, 228, 190))
        imgui.PushStyleColor(C.SliderGrab, v(120, 228, 190))
        imgui.PushStyleColor(C.SliderGrabActive, v(168, 240, 214))
        imgui.PushStyleColor(C.Separator, v(208, 208, 212, 0.25))
    end
    function M.themePop() imgui.PopStyleColor(10) end

    local function drawMinimap(dl, sw, sh)
        T.pickMap()
        MM.moodUpdate(os.clock())
        local cx, cy, R, scale = mmLayout(sw, sh)

        -- edit mode: drag to move, scroll to resize
        if editMode then
            local io = imgui.GetIO()
            local mp = io.MousePos
            local inside = (mp.x - cx) ^ 2 + (mp.y - cy) ^ 2 <= R * R
            if HUD.rect[0] then
                local rw_, rh_ = MM.rectGeom(R, scale)
                inside = abs(mp.x - cx) <= rw_ and abs(mp.y - cy) <= rh_
            end
            if imgui.IsMouseClicked(0) and inside and not SIGN.hover and not io.WantCaptureMouse then
                dragging = true
                dragOffX, dragOffY = cx - mp.x, cy - mp.y
            end
            if dragging then
                if imgui.IsMouseDown(0) then
                    posX[0] = clamp((mp.x + dragOffX) / sw, 0, 1)
                    posY[0] = clamp((mp.y + dragOffY) / sh, 0, 1)
                else
                    dragging = false
                end
            end
            if inside and io.MouseWheel ~= 0 and not io.WantCaptureMouse then
                sizeMul[0] = clamp(sizeMul[0] + io.MouseWheel * 0.05, 0.5, 2.5)
            end
            cx, cy, R, scale = mmLayout(sw, sh)
        end

        -- zoom (Num+ / Num-)
        if not sampIsChatInputActive() then
            if isKeyDown(0x6B) then zoomBuf[0] = min(zoomBuf[0] + 0.01, ZOOM_MAX)
            elseif isKeyDown(0x6D) then zoomBuf[0] = max(zoomBuf[0] - 0.01, ZOOM_MIN) end
        end
        local zoom = zoomBuf[0]

        local halfWorld = (MINIMAP_SIZE / 2) / zoom * (6000 / MAP_TEX_PX)  -- world units from center to edge
        local k = R / halfWorld                                             -- screen px per world unit

        local px, py, pz = getCharCoordinates(PLAYER_PED)
        if px ~= px or py ~= py then return end       -- NaN position (loading screen / teleport): skip this frame
        do                                            -- GTA VI height camera: the map pulls back while you are high above the ground
            local hm = MM.heightMul(os.clock(), px, py, pz)
            if hm > 1.001 then halfWorld = halfWorld * hm; k = R / halfWorld end
        end
        local a = 0                                  -- north-up by default, exactly like the original
        local isRect = HUD.rect[0]
        local use3d = view3dBuf[0]
        local rotated = rotateBuf[0] or view3dBuf[0]
        if rotated then
            local camX, camY = getActiveCameraCoordinates()
            local atX, atY   = getActiveCameraPointAt()
            a = atan2(atX - camX, atY - camY)        -- camera heading, clockwise from north
        end
        local sa, ca = sin(a), cos(a)
        MM.cx, MM.cy, MM.R, MM.k, MM.scale, MM.zoom, MM.px, MM.py, MM.sa, MM.ca = cx, cy, R, k, scale, zoom, px, py, sa, ca
        local fade = HUD.fade[0] and T.map ~= nil
        local edgeK = fade and min(0.9, 1 - HUD.fadeW[0] * 0.55) or 0.9     -- blips / route stay inside the solid part
        MM.maxR, MM.maxR2 = R * edgeK, (R * edgeK) ^ 2
        MM.bh = BLIP_BASE * scale * blipMul[0] / 2
        MM.d3, MM.hw = use3d, halfWorld * 1.7
        local rw, rh, rr, bt = 0, 0, 0, 0
        MM.rect = isRect
        if isRect then
            rw, rh, rr, bt = MM.rectGeom(R, scale)
            MM.frw, MM.frh, MM.frr = rw, rh, rr              -- the real frame (the N badge sits on it)
            MM.rw, MM.rh = rw * edgeK, rh * (edgeK - 0.04)   -- blips stay inside this
            if fade then MM.cw, MM.ch = rw * (edgeK + 0.06), rh * (edgeK + 0.06)
            else MM.cw, MM.ch = rw - 1, rh - 1 end           -- route / zones are clipped to the frame
        MM.rin = fade and 0 or max(5, 7 * scale)             -- the GPS line stops this far inside the frame (it used to run over the border)
        end
        local rd_ = MM.RAD                                   -- reused every frame (no table garbage); read by the zone HUD (/boxcenter)
        if not rd_ then rd_ = {}; MM.RAD = rd_ end
        rd_.cx, rd_.cy, rd_.R, rd_.top, rd_.at = cx, cy, isRect and rh or R, cy - (isRect and (rh + bt) or R), os.clock()
        -- publish the bottom-centre of the minimap for hunger.lua ("Under the minimap"); only rewritten when it moves
        do
            local bx, by = cx, cy + (isRect and (rh + bt) or R)
            local P = MM.PUB
            if not P then P = { x = -1, y = -1, t = 0 }; MM.PUB = P end
            local nowp = os.clock()
            if abs(P.x - bx) > 0.5 or abs(P.y - by) > 0.5 or nowp - P.t > 5 then
                P.x, P.y, P.t = bx, by, nowp
                pcall(function()
                    local f = io.open(getWorkingDirectory() .. '\\config\\gps_radar_pos.txt', 'w')
                    if f then f:write(string.format('%.1f %.1f', bx, by)); f:close() end
                end)
            end
        end
        SHARED.radar = rd_
        if isRect then
            -- map outline = the frame, pulled in ~1.6px (concentric, same corner centres) so its un-smoothed edge hides UNDER the frame's own
            -- anti-aliased border line: no jagged arc, no gap, and nothing sticks out past the frame
            local d = 1.6 * scale
            MM.rectPoly(cx, cy, rw - d, rh - d, max(1, rr - d))
        end
        if MM.d3 then mm3Setup(R, isRect and rh / R or nil) end

        if not fade and not MM.d3 then MM.flatShadow(dl, cx, cy, R, isRect, rw, rh, rr, scale) end
        if fade then
            -- no frame, no dark disc: the map dissolves into the game world
            if isRect then MM.fadeMap(dl, MM.RECT.poly, 2, HUD.fadeW[0], not MM.d3, 1.05)
            else MM.fadeMap(dl, MM.circPoly(cx, cy, R), 1, HUD.fadeW[0], not MM.d3, 1.2) end
        elseif isRect then
            -- dark rounded frame + the map inside it (flat, or tilted when 3D view is on)
            -- (no dark backing: the map is see-through; rect_effect.png is only the thin border now)   -- dark backing frame: it showed as a jagged black outline around rect_effect.png
            if T.map then
                if MM.d3 then MM.map3Rect(dl)
                else MM.map2Rect(dl) end
            end
        elseif MM.d3 then
            mm3Map(dl)
        else
        -- dark disc under the map (the original's minimap_circle.png)
        if T.mask then
            dl:AddImage(T.mask, sv(V1, cx - R, cy - R), sv(V2, cx + R, cy + R))
        else
            dl:AddCircleFilled(sv(V1, cx, cy), R, col32(36, 36, 36, 255), SEG)
        end

        -- the map as a real circle
        if T.map then
            local white = MM.tcol or 0xFFFFFFFF
            local drawn = false
            if not rotated and roundOk ~= false then
                -- north-up: ONE rounded image instead of a 48-quad triangle fan
                local u0, u1 = (px - halfWorld + 3000) / 6000, (px + halfWorld + 3000) / 6000
                local v0, v1 = (3000 - py - halfWorld) / 6000, (3000 - py + halfWorld) / 6000
                sv(V1, cx - R, cy - R); sv(V2, cx + R, cy + R); sv(U1, u0, v0); sv(U2, u1, v1)
                if roundOk then
                    dl:AddImageRounded(T.map, V1, V2, U1, U2, white, R)
                    drawn = true
                else
                    roundOk = pcall(function() dl:AddImageRounded(T.map, V1, V2, U1, U2, white, R) end)
                    drawn = roundOk
                end
            end
            if not drawn then mmFan(dl, cx, cy, R, px, py, halfWorld, sa, ca) end   -- rotated with the camera (or no AddImageRounded)
        end
        end

        -- gang zones ("radar areas"), then the GPS line, then blips (same order as the original)
        if GPS then
            mmZones(dl)
            mmRoute(dl)
        end

        if blipsDirty then rebuildBlips() end
        MM.epn, MM.eqn, MM.bn = 0, 0, 0
        local rg2 = HUD.blipRange[0] ^ 2                       -- far blips are hidden: they only show once you are close
        local clean = HUD.blipClean[0]
        local BLs = clean and MM.blipOrder(BL, px, py) or BL   -- cleaner blips: nearest first
        MM.dc = clean
        for i = 1, #BLs do
            local b = BLs[i]
            local ddx, ddy = b.x - px, b.y - py
            local dd = ddx * ddx + ddy * ddy
            if rg2 <= 0 or dd <= rg2 then
            if clean and rg2 > 0 then                              -- the last 35% of the show-distance fades out instead of popping away
                local r = sqrt(dd / rg2)
                MM.ba = r > 0.65 and (255 - (r - 0.65) / 0.35 * 165) or nil
            end
            local bx, by, bh = mmBlip(dl, b.x, b.y, b.tex, HUD.blipEdge[0])
            if bx and b.z and T.bAbove and T.bBelow then          -- up / down chevron for blips on another floor
                local dz = b.z - pz
                if dz > T.zDiff or dz < -T.zDiff then
                    local hh = floor(bh * 0.55 + 0.5)
                    local cyy = (dz > 0) and (by - bh - hh * 0.4) or (by + bh + hh * 0.4)
                    dl:AddImage(T.pick((dz > 0) and T.bAbove or T.bBelow, hh * 2), sv(V1, bx - hh, cyy - hh), sv(V2, bx + hh, cyy + hh))
                end
            end
            end
        end
        MM.ba, MM.dc = nil, false
        local d = currentDest()
        local dtex = (d and d == G.cpDest and T.bMission) or blipTex[41]       -- server checkpoint = white mission circle
        if d and dtex then mmBlip(dl, d.x, d.y, dtex, true) end
        local cp = G.cpDest                                                        -- server checkpoint (e.g. "find a player") stays visible even while your own pin is the route
        if cp and cp ~= d then mmBlip(dl, cp.x, cp.y, T.bMission or blipTex[41], true) end

        -- dark ring / vignette (circle_effect.png)
        if isRect and not fade then
            if T.rfx then MM.rectFx(dl, cx, cy, rw, rh) else MM.rectBorder(dl, cx, cy, rw, rh, rr, scale) end
            MM.edgeAA(dl, scale)
        end
        MM.flushEdge(dl)
        if T.effect and not isRect and not fade then
            local e = 1 * scale
            dl:AddImage(T.effect, sv(V1, cx - R - e, cy - R - e), sv(V2, cx + R + e, cy + R + e))
        end

        if not fade and not MM.d3 then MM.flatRim(dl, cx, cy, R, isRect, rw, rh, rr, scale) end
        if (rotated or isRect) and T.bNorth then MM.northBlip(dl, T.bNorth) end   -- N sits on the frame border, above the vignette / rim

        MM.drawRings(dl)                                                            -- sprint rings (GTA VI), under the arrow

        -- player arrow (radar_centre.png, points up at heading 0)
        if T.arrow then
            local s = ARROW_BASE * scale
            local rel = (360 - getCharHeading(PLAYER_PED)) - a * 57.29577951308232   -- clockwise degrees, camera-relative
            local pa = T.pick(T.playerArrow(), s)
            if MM.d3 then mm3Arrow(dl, pa, s, rel) else rotImage(dl, pa, cx, cy, s, s, rel, 0xFFFFFFFF) end
        end

        MM.ins = HUD.fade[0] and (isRect and rh or R) * HUD.fadeW[0] * 0.45 or 0     -- how far the visible map is inside its frame
        SIGN.ins = MM.ins
        SIGN.frr = rr                                   -- frame corner radius, read by SIGN.draw (MM is declared after it)
        -- guarded: an error in the sign / banner / pill is logged once instead of unloading the whole script
        local okS, eS
        if isRect then okS, eS = pcall(SIGN.draw, dl, cx, cy, R, scale, cx + rw + bt, cy - rh - bt)   -- no closure allocated per frame
        else okS, eS = pcall(SIGN.draw, dl, cx, cy, R, scale) end
        if not okS and MM.errS ~= tostring(eS) then MM.errS = tostring(eS); print('[gps_zone_hud] SIGN.draw error: ' .. MM.errS); say('gps_zone_hud sign error: ' .. MM.errS) end
        if not editMode then
            local okN, eN = pcall(MM.navDraw, dl, cx, cy, R, scale, isRect, rw, rh)
            if not okN and MM.errN ~= tostring(eN) then MM.errN = tostring(eN); print('[gps_zone_hud] navDraw error: ' .. MM.errN); say('gps_zone_hud banner/pill error: ' .. MM.errN) end
        end

        if editMode then mmEditWindow(dl, cx, cy, R, sw, sh) end
    end

    -- ======================================================================================
    --  DESTINATION HUD  (blue pin icon + destination name + distance, right side of the screen)
    -- ======================================================================================
    -- bold text, NO outline. Uses the bold font when one was found, otherwise fakes bold by drawing twice 0.6px apart
    function HUD.bold(dl, pt, s_, x, y, w, h, col)
        local bf = F.B[pt]
        if bf then
            imgui.PushFont(bf)
            local lh = imgui.GetTextLineHeight()
            dl:AddText(sv(V1, x, y + (h - lh) / 2), col, s_)
            imgui.PopFont()
        else
            drawText(dl, pt, s_, x, y, w, h, col, 'left')
            drawText(dl, pt, s_, x + 0.6, y, w, h, col, 'left')
        end
    end

    -- world position of the destination -> screen position.
    -- Behind you / off-screen: the marker sticks to the LEFT or RIGHT edge of the screen (whichever way is shorter to turn).
    HUD.EDGE_Y = 0.55   -- height of the edge marker when the destination is behind you (fraction of screen height)
    function HUD.screenPos(d, sw, sh, mx, my)
        local cx, cy = getActiveCameraCoordinates()
        local lx, ly = getActiveCameraPointAt()
        local fx, fy = lx - cx, ly - cy                       -- camera forward (flat)
        local tx, ty = d.x - cx, d.y - cy                     -- camera -> destination (flat)
        local dot   = fx * tx + fy * ty                       -- > 0: destination is in front of the camera
        local cross = fx * ty - fy * tx                       -- > 0: destination is on the LEFT
        local leftSide = cross > 0

        -- behind the camera: never trust the projection (it comes out mirrored), pin to the side edge
        if dot <= 0 then
            return leftSide and mx or (sw - mx), clamp(sh * HUD.EDGE_Y, my, sh - my), true
        end

        local px, py, pz = getCharCoordinates(PLAYER_PED)
        local nowc = os.clock()
        if HUD.gzD ~= d or nowc - (HUD.gzAt or 0) > 0.5 then      -- ground height of the destination: twice a second is plenty
            HUD.gzD, HUD.gzAt = d, nowc
            local g = getGroundZFor3dCoord(d.x, d.y, pz + 100)
            if not g or g == 0 or g < -50 then g = nil end
            HUD.gz = g
        end
        local gz = HUD.gz or (pz - 1)
        local ok, sx, sy = convert3DCoordsToScreenEx(d.x, d.y, gz + ((T.wp and HUD.pinStyle[0]) and 0.1 or 2.5))   -- waypoint pin: tip ON the ground
        if not (ok and sx and sy) then
            return leftSide and mx or (sw - mx), clamp(sh * HUD.EDGE_Y, my, sh - my), true
        end
        local inside = sx >= mx and sx <= sw - mx and sy >= my and sy <= sh - my
        return clamp(sx, mx, sw - mx), clamp(sy, my, sh - my), not inside
    end

    HUD.PIN_TEAL = { 0, 206, 209 }   -- = the teal of the compass waypoint pin (HUD table: no new local, 200-locals limit)
    local function drawDestHud(dl, sw, sh, dt)
        local d = currentDest()
        local want = (HUD.show[0] and (S.mini or editMode) and (d or editMode)) and 1 or 0
        local step = dt / 0.15
        if HUD.a < want then HUD.a = min(want, HUD.a + step)
        elseif HUD.a > want then HUD.a = max(want, HUD.a - step) end
        if HUD.a <= 0.01 then return end

        -- remember the last values so the fade-out still shows the right text after the destination is cleared
        if d then
            local px, py = getCharCoordinates(PLAYER_PED)
            local dx, dy = d.x - px, d.y - py
            HUD.title = G.userDest and TXT.destName or TXT.checkpoint
            local dist = floor(sqrt(dx * dx + dy * dy) + 0.5)
            if dist ~= HUD.dist then HUD.dist, HUD.distStr = dist, dist .. 'm' end
        elseif editMode and HUD.title == '' then
            HUD.title, HUD.dist, HUD.distStr = TXT.destName, 1105, '1105m'
        end
        local title, distStr = HUD.title, HUD.distStr
        if title == '' then return end

        local A = HUD.a * 255
        local sc = min(sw / 1920, sh / 1080) * HUD.mul[0]
        local icon, gap = 44 * sc, 12 * sc
        local function boldW(pt, str)
            local bf = F.B[pt]
            if not bf then return textW(pt, str) + 1 end
            imgui.PushFont(bf); local w = imgui.CalcTextSize(str).x; imgui.PopFont()
            return w
        end
        local tW, dW = boldW(12, title), boldW(10, distStr)
        local pin = HUD.pinStyle[0]
        local pr = icon * 0.34                                   -- pin head radius
        local total = (pin and (icon / 2 + pr) or icon) + gap + max(tW, dW)
        local x = clamp(HUD.x[0] * sw, 4, max(4, sw - total - 4))
        local y = clamp(HUD.y[0] * sh, 4, max(4, sh - icon - 4))
        if HUD.follow[0] and d then
            local sx, sy = HUD.screenPos(d, sw, sh, icon / 2 + 8, icon / 2 + 8)
            -- icon centred on the real location; near the screen edge it is kept fully visible
            x = clamp(sx - icon / 2, 4, max(4, sw - total - 4))
            y = clamp(sy - icon / 2, 4, max(4, sh - icon - 4))
        end
        local c = HUD.sameCol[0] and COLOR or HUD.col
        local ink = nil
        if HUD.gtaTile[0] then
            c = COLOR                                                                    -- destination tile follows the GPS line colour too
            if (0.299 * c[1] + 0.587 * c[2] + 0.114 * c[3]) > 150 then ink = colA(18, 20, 22, A) end
        end

        if pin and T.wp then
            -- custom waypoint icon (radar_waypoint.png): the TIP of the pin sits exactly on the real location
            local S, wtex = icon * 1.15, T.wp                                -- icon size on screen
            local bestd = 1e9
            for _, w in ipairs(T.wps) do                                     -- nearest pre-filtered size, drawn 1:1 on whole pixels
                if math.abs(w.n - S) < bestd then bestd, S, wtex = math.abs(w.n - S), w.n, w.tex end
            end
            local tipX, tipY = floor(x + icon / 2 + 0.5), floor(y + icon / 2 + 0.5)
            local ix, iy = tipX - S / 2, tipY - S                            -- png is square, pin tip = bottom centre
            local hy = tipY - S * 0.62                                       -- centre of the pin head (text is centred on it)
            dl:AddCircleFilled(sv(V1, tipX, tipY), S * 0.12, colA(0, 0, 0, A / 255 * 70), 20)   -- small ground shadow
            dl:AddImage(wtex, sv(V1, ix, iy), sv(V2, ix + S, iy + S), UV0, UV1, colA(255, 255, 255, A))
            local tx = tipX + S * 0.375 + gap
            local lh = 20 * sc
            HUD.bold(dl, 12, title,   tx, hy - 9 * sc - lh / 2, tW + 4, lh, colA(255, 255, 255, A))
            HUD.bold(dl, 10, distStr, tx, hy + 9 * sc - lh / 2, dW + 4, lh, colA(225, 232, 232, A))
            return
        end
        if pin then
            -- teardrop map pin: round head + tip, hole in the middle, soft glow and a small ground shadow under the tip
            local hx, hy = x + icon / 2, y + icon / 2 - pr * 1.95            -- the TIP sits exactly on the real location
            local L = pr * 1.95                                              -- head centre -> tip
            local th = math.acos(pr / L)
            local tx1, ty1 = hx - pr * sin(th), hy + pr * cos(th)
            local tx2, ty2 = hx + pr * sin(th), hy + pr * cos(th)
            local pc = c                       -- default: the same teal as the compass pin / minimap waypoint
            local ink2 = ink or colA(pc[1], pc[2], pc[3], A)
            local body = colA(pc[1], pc[2], pc[3], A)
            dl:AddCircleFilled(sv(V1, hx, hy + L), pr * 0.55, colA(0, 0, 0, A / 255 * 70), 20)          -- ground shadow
            for i = 3, 1, -1 do
                dl:AddCircleFilled(sv(V1, hx, hy), pr + i * 3 * sc, colA(pc[1], pc[2], pc[3], A / 255 * 22), 28)
            end
            dl:AddTriangleFilled(sv(V1, tx1, ty1), sv(V2, tx2, ty2), sv(V3, hx, hy + L), body)
            dl:AddCircleFilled(sv(V1, hx, hy), pr, body, 32)
            dl:AddCircleFilled(sv(V1, hx, hy), pr * 0.42, ink and ink2 or colA(255, 255, 255, A), 20)    -- hole: dark on the mint pin, white on a coloured one
            if not ink then dl:AddCircleFilled(sv(V1, hx, hy), pr * 0.2, colA(pc[1], pc[2], pc[3], A), 16) end
            local tx = hx + pr + gap + 5 * sc
            local lh = 20 * sc                                               -- two text rows, 18 px apart (was ~13 px: the distance touched the name)
            HUD.bold(dl, 12, title,   tx, hy - 9 * sc - lh / 2, tW + 4, lh, colA(255, 255, 255, A))
            HUD.bold(dl, 10, distStr, tx, hy + 9 * sc - lh / 2, dW + 4, lh, colA(225, 232, 232, A))
            return
        end

        -- soft glow + rounded square
        for i = 3, 1, -1 do
            local e = i * 3 * sc
            rrect(dl, x - e, y - e, icon + e * 2, icon + e * 2, 10 * sc + e, colA(c[1], c[2], c[3], A / 255 * 20))
        end
        rrect(dl, x, y, icon, icon, 10 * sc, colA(c[1], c[2], c[3], A))
        if T.pin then
            local ps = icon * 0.5
            dl:AddImage(T.pin, sv(V1, x + (icon - ps) / 2, y + (icon - ps) / 2), sv(V2, x + (icon + ps) / 2, y + (icon + ps) / 2),
                UV0, UV1, ink or colA(255, 255, 255, A))
        else
            dl:AddCircleFilled(sv(V1, x + icon / 2, y + icon / 2), icon * 0.2, ink or colA(255, 255, 255, A), 24)
            dl:AddCircleFilled(sv(V1, x + icon / 2, y + icon / 2), icon * 0.08, colA(c[1], c[2], c[3], A), 16)   -- (with the mint tile the dot is mint on the dark disc)
        end

        -- name (white) and distance (dim), bold, no outline
        local tx = x + icon + gap
        local ty, th = y + 2 * sc, icon * 0.5
        local dy2, dh = y + icon * 0.5, icon * 0.45
        HUD.bold(dl, 12, title,   tx, ty,  tW + 4, th, colA(255, 255, 255, A))
        HUD.bold(dl, 10, distStr, tx, dy2, dW + 4, dh, colA(235, 235, 235, A))
    end

    -- ======================================================================================
    --  BIG MAP
    -- ======================================================================================
    local BT = {}   -- per-frame big-map transform

    local function bmPoint(wx, wy)
        return BT.sw / 2 + (wx - bm.camX) * BT.ppu, BT.sh / 2 - (wy - bm.camY) * BT.ppu
    end

    local function playerNick()
        local ok, id = sampGetPlayerIdByCharHandle(PLAYER_PED)
        if ok then
            local n = sampGetPlayerNickname(id)
            if n and n ~= '' then return n end
        end
        return 'Player'
    end

    local function blipName(icon) return BLIP_NAMES[icon] or ('Blip ' .. icon) end

    -- the list on the right (panelConfig.findAllBlips): entry 1 = you, then every blip name with all its positions
    local function buildGroups()
        local groups, byName = {}, {}
        groups[1] = { name = playerNick(), isPlayer = true, items = { { x = 0, y = 0 } } }
        local rest = {}
        local function add(name, icon, x, y)
            local g = byName[name]
            if not g then
                g = { name = name, icon = icon, items = {} }
                byName[name] = g
                rest[#rest + 1] = g
            end
            g.items[#g.items + 1] = { x = x, y = y }
        end
        for _, b in pairs(mapIcons) do
            if not NOT_ALLOWED[b.icon] then add(blipName(b.icon), b.icon, b.x, b.y) end
        end
        for _, b in ipairs(CUSTOM_BLIPS) do
            if not NOT_ALLOWED[b[3]] then add(b[4] or blipName(b[3]), b[3], b[1], b[2]) end
        end
        local d = currentDest()
        if d then add(TXT.destName, 41, d.x, d.y) end
        table.sort(rest, function(a, b) return a.name < b.name end)
        for _, g in ipairs(rest) do
            table.sort(g.items, function(a, b) if a.x ~= b.x then return a.x < b.x end return a.y < b.y end)
            groups[#groups + 1] = g
        end
        return groups
    end

    -- ---- GTA VI style categories (left sidebar). 1 = Navigation shows everything ----
    local GUI = {}   -- one table instead of many locals (Lua allows only 200 locals in this chunk)
    GUI.CATS = {
        { name = 'NAVIGATION' }, { name = 'MONEY' }, { name = 'SHOPPING' }, { name = 'VEHICLES' },
        { name = 'WEAPONS' }, { name = 'CLOTHING' }, { name = 'FOOD & DRINK' },
    }
    GUI.CAT_ICONS = {
        [2] = { [52] = 1, [25] = 1, [44] = 1, [31] = 1, [32] = 1 },
        [3] = { [39] = 1, [63] = 1, [54] = 1, [36] = 1 },
        [4] = { [27] = 1, [55] = 1, [11] = 1, [9] = 1, [51] = 1, [5] = 1, [57] = 1, [33] = 1, [56] = 1 },
        [5] = { [6] = 1, [18] = 1 },
        [6] = { [45] = 1, [7] = 1 },
        [7] = { [10] = 1, [14] = 1, [17] = 1, [29] = 1, [48] = 1, [49] = 1, [50] = 1 },
    }
    function GUI.groupDist(g)                                  -- metres from you to the nearest item of the group
        if g.isPlayer then return 0 end
        local best = 1e9
        for _, it in ipairs(g.items) do
            local d = sqrt((it.x - bm.px) ^ 2 + (it.y - bm.py) ^ 2)
            if d < best then best = d end
        end
        return best
    end
    function GUI.fmtMi(m) return ('%.2f mi'):format(m / 1609.34) end

    local function focusSelection()
        local g = bm.groups[bm.sel]
        if not g then return end
        if g.isPlayer then
            bm.free = false
            return
        end
        local it = g.items[bm.inst]
        if it then
            bm.free = true
            bm.tx, bm.ty = it.x, it.y
        end
    end

    local function openBigmap()
        if bm.open or editMode then return end
        if HIDE_IN_INTERIORS and getActiveInterior() ~= 0 then return end
        local px, py, pz = getCharCoordinates(PLAYER_PED)
        bm.px, bm.py, bm.pz = px, py, pz
        bm.camX, bm.camY = px, py
        bm.free, bm.mdown, bm.moved = false, false, false
        bm.allGroups = buildGroups()
        bm.groups, bm.cat, bm.sel, bm.inst, bm.scroll = bm.allGroups, nil, 1, 1, 0
        bm.zoomCur = bm.zoom
        bm.open = true
        setBigmapFlag(true)
        if HIDE_CHAT_IN_MAP then
            bm.chatMode = sampGetChatDisplayMode()
            sampSetChatDisplayMode(0)
        end
    end

    local function closeBigmap()
        if not bm.open then return end
        bm.open, bm.mdown = false, false
        setBigmapFlag(false)
        if bm.chatMode then
            sampSetChatDisplayMode(bm.chatMode)
            bm.chatMode = nil
        end
    end

    local function bmZoom(delta)
        bm.zoom = clamp(floor((bm.zoom + delta) * 10 + 0.5) / 10, BIGMAP_ZOOM_MIN, BIGMAP_ZOOM_MAX)
    end

    local function bmSelect(dSel, dInst)
        local n = #bm.groups
        if dSel ~= 0 then
            local ns = clamp(bm.sel + dSel, 1, n)
            if ns == bm.sel then return end
            bm.sel, bm.inst = ns, 1
            if bm.sel <= bm.scroll then bm.scroll = bm.sel - 1
            elseif bm.sel > bm.scroll + LIST_ROWS then bm.scroll = bm.sel - LIST_ROWS end
        else
            local g = bm.groups[bm.sel]
            if not g then return end
            local ni = clamp(bm.inst + dInst, 1, #g.items)
            if ni == bm.inst then return end
            bm.inst = ni
        end
        focusSelection()
    end

    local function bmZoneText(x, y, z)
        local now = os.clock()
        if now - bm.zoneAt > 0.25 then
            bm.zoneAt = now
            local ok, key = pcall(getNameOfZone, x, y, z)
            local zone = ''
            if ok and key then
                local ok2, txt = pcall(getGxtText, key)
                zone = (ok2 and txt and txt ~= '') and txt or key
            end
            local city = GPS and GPS.cityName(x, y) or nil
            bm.zoneText = (city or TXT.unknownCity) .. ' - ' .. zone
        end
        return bm.zoneText
    end

    GUI.PIN_STYLE = false          -- false = rounded-tile blips centred on the spot (icons_hd tile pack); true = teardrop pins with the tip on the spot
    function GUI.isDisc(tex)                              -- round icons (player, north, mission) stay centred; everything else is a pin
        return tex == T.arrow or tex == blipTex[2] or tex == blipTex[4] or tex == T.bNorth or tex == T.bMission or tex == T.bPlayer or tex == T.bWanted
    end
    local function bmBlip(dl, wx, wy, tex, size, col, pinSize)
        local x, y = bmPoint(wx, wy)
        if x < -size - 60 or x > BT.sw + size + 60 or y < -size - 60 or y > BT.sh + size + 60 then return end
        if pinSize and not GUI.isDisc(tex) and (GUI.PIN_STYLE or tex == blipTex[41]) then     -- pins (and the waypoint pin) stand on the spot
            local P_ = pinSize
            x, y = floor(x + 0.5), floor(y + 0.5)
            dl:AddImage(T.pick(tex, P_), sv(V1, x - P_ / 2, y - P_ * 0.961), sv(V2, x + P_ / 2, y + P_ * 0.039), UV0, UV1, col)
            return
        end
        if pinSize and not GUI.isDisc(tex) then size = pinSize * 0.72 end   -- tile blips: centred on the spot
        x, y = floor(x + 0.5), floor(y + 0.5)
        local h = T.snapH(size / 2)                           -- whole pixels, 1:1 with the icon file: no shimmer
        dl:AddImage(T.pick(tex, h * 2), sv(V1, x - h, y - h), sv(V2, x + h, y + h), UV0, UV1, col)
    end

    local function bmDrawMap(dl, sw, sh, A)
        if not T.map then return end
        local ppu = BT.ppu
        local l, r = sw / 2 + (-3000 - bm.camX) * ppu, sw / 2 + (3000 - bm.camX) * ppu
        local t, b = sh / 2 - (3000 - bm.camY) * ppu, sh / 2 - (-3000 - bm.camY) * ppu
        local x0, y0, x1, y1 = max(l, 0), max(t, 0), min(r, sw), min(b, sh)
        if x1 <= x0 or y1 <= y0 then return end
        local w, h = r - l, b - t
        dl:AddImage(T.map, sv(V1, x0, y0), sv(V2, x1, y1), sv(U1, (x0 - l) / w, (y0 - t) / h), sv(U2, (x1 - l) / w, (y1 - t) / h), colA(255, 255, 255, A))
    end

    local function bmDrawRoute(dl, A)
        local route = G.route
        if not route or G.cur > #route then return end
        local thick = max(2, ROUTE_THICKNESS * lineBuf[0] * bm.zoomCur * BT.zs)
        local col = colA(COLOR[1], COLOR[2], COLOR[3], A / 100 * 255)
        local sw, sh = BT.sw, BT.sh
        local px, py = bmPoint(bm.px, bm.py)
        for i = G.cur, #route do
            local nd = route[i]
            local nx, ny = bmPoint(nd.x, nd.y)
            local off = (px < 0 and nx < 0) or (px > sw and nx > sw) or (py < 0 and ny < 0) or (py > sh and ny > sh)
            if not off then
                dl:AddLine(sv(V1, px, py), sv(V2, nx, ny), col, thick)
                dl:AddCircleFilled(sv(V2, nx, ny), thick / 2, col, 6)
            end
            px, py = nx, ny
        end
    end

    -- ======================================================================================
    --  GTA VI style menu: left icon sidebar, list panel, hover label, key hints, city title
    -- ======================================================================================
    GUI.PANEL_W, GUI.SIDE_X, GUI.SIDE_Y, GUI.SIDE_STEP = 544, 30, 123, 56

    function GUI.setCat(c)
        if c == bm.cat then c = nil end
        bm.cat = c
        if not c then
            bm.groups = bm.allGroups
        elseif c == 1 then
            bm.groups = bm.allGroups
        else
            local list, set = {}, GUI.CAT_ICONS[c]
            for _, g in ipairs(bm.allGroups) do
                if not g.isPlayer and g.icon and set[g.icon] then list[#list + 1] = g end
            end
            bm.groups = list
        end
        bm.sel, bm.inst, bm.scroll = 1, 1, 0
        if c then
            table.sort(bm.groups, function(x, y)
                if x.isPlayer ~= y.isPlayer then return x.isPlayer == true end
                return GUI.groupDist(x) < GUI.groupDist(y)
            end)
            focusSelection()
        else
            bm.free = false
        end
    end

    function GUI.drawSidebar(dl, sw, sh, A)
        local ui = UI
        local a1 = A / 255
        if bm.cat then
            -- list panel (dark navy, hard right edge like the reference)
            dl:AddRectFilled(sv(V1, 0, 0), sv(V2, GUI.PANEL_W * ui, sh), colA(13, 27, 44, 244 * a1))
        else
            rrect(dl, 18 * ui, 117 * ui, 74 * ui, 393 * ui, 3 * ui, colA(8, 8, 10, 225 * a1))
        end
        for i = 1, #GUI.CATS do
            local x, y = GUI.SIDE_X * ui, (GUI.SIDE_Y + (i - 1) * GUI.SIDE_STEP) * ui
            local on = (bm.cat == i)
            if on then rrect(dl, x, y, 50 * ui, 48 * ui, 3 * ui, colA(255, 255, 255, A)) end
            local tex = T.cat and T.cat[i]
            if tex then
                local g = 28 * ui
                dl:AddImage(tex, sv(V1, x + 25 * ui - g / 2, y + 24 * ui - g / 2), sv(V2, x + 25 * ui + g / 2, y + 24 * ui + g / 2), UV0, UV1,
                    on and colA(14, 24, 38, A) or colA(255, 255, 255, A))
            end
        end
    end

    function GUI.drawPanel(dl, sw, sh, A)
        if not bm.cat then return end
        local ui = UI
        local a1 = A / 255
        drawText(dl, 'c40', GUI.CATS[bm.cat].name, 32 * ui, 30 * ui, 480 * ui, 62 * ui, colA(255, 255, 255, A), 'left')
        local n = #bm.groups
        local x0, w = 101 * ui, 411 * ui
        if n == 0 then
            drawText(dl, 'c18', 'NOTHING HERE YET', x0, 112 * ui, w, 56 * ui, colA(255, 255, 255, A / 100 * 45), 'left')
            return
        end
        local line = 0
        for i = bm.scroll + 1, min(n, bm.scroll + LIST_ROWS) do
            line = line + 1
            local g = bm.groups[i]
            local y = (110 + (line - 1) * 64) * ui
            local selected = (i == bm.sel)
            local dist = GUI.fmtMi(selected and not g.isPlayer and g.items[bm.inst] and
                sqrt((g.items[bm.inst].x - bm.px) ^ 2 + (g.items[bm.inst].y - bm.py) ^ 2) or GUI.groupDist(g))
            local cnt = (selected and #g.items > 1) and ('<' .. bm.inst .. '/' .. #g.items .. '>  ') or ''
            if selected then
                rrect(dl, x0, y, w, 62 * ui, 3 * ui, colA(255, 255, 255, A))
            else
                dl:AddLine(sv(V1, x0 + 8 * ui, y + 63 * ui), sv(V2, x0 + w - 8 * ui, y + 63 * ui), colA(255, 255, 255, 22 * a1), 1)
            end
            local icon = g.isPlayer and T.arrow or iconTex(g.icon)
            if icon then
                local isz = 34 * ui
                dl:AddImage(T.pick(icon, isz), sv(V1, x0 + 14 * ui, y + 31 * ui - isz / 2), sv(V2, x0 + 14 * ui + isz, y + 31 * ui + isz / 2), UV0, UV1, colA(255, 255, 255, A))
            end
            local tc = selected and colA(14, 24, 38, A) or colA(255, 255, 255, A)
            drawText(dl, 'c21', g.name, x0 + 60 * ui, y, w - 220 * ui, 62 * ui, tc, 'left')
            drawText(dl, 'c18', cnt .. dist, x0, y, w - 20 * ui, 62 * ui, tc, 'right')
        end
    end

    -- label next to the selected pin: dark bar, white top edge, icon + NAME, distance under the pin
    function GUI.drawSelected(dl, sw, sh, A, pinSize)
        if not bm.cat then return end
        local g = bm.groups[bm.sel]
        if not g or g.isPlayer then return end
        local it = g.items[bm.inst]
        if not it then return end
        local ui = UI
        local px, py = bmPoint(it.x, it.y)
        if px < -50 or px > sw + 50 or py < -50 or py > sh + 50 then return end
        local isPin = GUI.PIN_STYLE or g.icon == 41
        local hy = isPin and (py - pinSize * 0.578) or py     -- centre of the blip (pins: the head; tiles: the tile)
        local ring = isPin and pinSize * 0.46 or pinSize * 0.5
        dl:AddCircle(sv(V1, px, hy), ring, colA(255, 255, 255, A * 0.9), 40, max(1.5, 2 * ui))
        local name = g.name:upper()
        local tw = textW('c40', name)
        local bw, bh = tw + (74 + 24) * ui, 74 * ui
        local bx, by = px + ring + 8 * ui, hy - bh / 2
        dl:AddRectFilled(sv(V1, bx, by), sv(V2, bx + bw, by + bh), colA(14, 26, 42, 245 * A / 255))
        dl:AddRectFilled(sv(V1, bx, by), sv(V2, bx + bw, by + 2 * ui), colA(255, 255, 255, A))
        local icon = iconTex(g.icon)
        if icon then
            rrect(dl, bx + 16 * ui, by + 17 * ui, 40 * ui, 40 * ui, 3 * ui, colA(255, 255, 255, A))
            local isz = 34 * ui
            dl:AddImage(T.pick(icon, isz), sv(V1, bx + 36 * ui - isz / 2, by + 37 * ui - isz / 2), sv(V2, bx + 36 * ui + isz / 2, by + 37 * ui + isz / 2), UV0, UV1, colA(255, 255, 255, A))
        end
        drawText(dl, 'c40', name, bx + 74 * ui, by, tw + 8 * ui, bh, colA(255, 255, 255, A), 'left')
        local d = GUI.fmtMi(sqrt((it.x - bm.px) ^ 2 + (it.y - bm.py) ^ 2))
        drawText(dl, 'c15', d, px - 50 * ui, (isPin and py or py + pinSize * 0.5) + 4 * ui, 100 * ui, 22 * ui, colA(255, 255, 255, A), 'center')
    end

    function GUI.drawTitle(dl, sw, sh, A)
        local ui = UI
        local cx, cy = bm.camX, bm.camY
        local city = GPS and GPS.cityName and GPS.cityName(cx, cy) or nil
        city = (city or TXT.unknownCity):upper()
        local tw = textW('c40', city)
        local x = sw - tw - 28 * ui
        drawText(dl, 'c40', city, x, 6 * ui, tw + 4 * ui, 62 * ui, colA(255, 255, 255, A), 'left')
    end

    function GUI.drawControls(dl, sw, sh, A)
        local ui = UI
        local rows = {
            { 'RECENTER', 'R' }, { 'ZOOM', 'PG UP / DN' }, { 'SET DESTINATION', 'ENTER' }, { 'CLOSE MENU', 'ESC' },
        }
        local right = sw - 38 * ui
        for i = 1, #rows do
            local label, key = rows[i][1], rows[i][2]
            local cy = sh - (156 - (i - 1) * 45) * ui
            local kw = max(26 * ui, textW('c15', key) + 16 * ui)
            local kx = right - kw
            rrect(dl, kx, cy - 13 * ui, kw, 26 * ui, 4 * ui, colA(255, 255, 255, A))
            drawText(dl, 'c15', key, kx, cy - 13 * ui, kw, 26 * ui, colA(14, 24, 38, A), 'center')
            local lw = textW('c21', label)
            drawText(dl, 'c21', label, kx - 14 * ui - lw, cy - 16 * ui, lw + 4 * ui, 32 * ui, colA(255, 255, 255, A), 'left')
        end
    end

    local function bmInput(dl)
        local io = imgui.GetIO()
        local mp = io.MousePos
        local ui = UI
        local overUI = false
        do
            local sx0, sx1 = 18 * ui, (bm.cat and GUI.PANEL_W or 92) * ui
            if mp.x >= sx0 and mp.x <= sx1 and (bm.cat or (mp.y >= 117 * ui and mp.y <= 510 * ui)) then overUI = true end
            if imgui.IsMouseClicked(0) and overUI then
                for i = 1, #GUI.CATS do
                    local y = (GUI.SIDE_Y + (i - 1) * GUI.SIDE_STEP) * ui
                    if mp.x >= GUI.SIDE_X * ui and mp.x <= (GUI.SIDE_X + 50) * ui and mp.y >= y and mp.y <= y + 48 * ui then GUI.setCat(i) return end
                end
                if bm.cat and mp.x >= 101 * ui and mp.x <= 512 * ui then
                    local line = floor((mp.y - 110 * ui) / (64 * ui)) + 1
                    local i = bm.scroll + line
                    if line >= 1 and line <= LIST_ROWS and bm.groups[i] then bm.sel, bm.inst = i, 1; focusSelection() end
                end
                return
            end
        end
        if imgui.IsMouseClicked(0) and not overUI then
            bm.mdown, bm.moved = true, false
            bm.downX, bm.downY, bm.lastX, bm.lastY = mp.x, mp.y, mp.x, mp.y
        end
        if bm.mdown then
            if imgui.IsMouseDown(0) then
                if not bm.moved and (abs(mp.x - bm.downX) >= 4 or abs(mp.y - bm.downY) >= 4) then bm.moved = true end
                if bm.moved then
                    if not bm.free then
                        bm.free = true
                        bm.tx, bm.ty = bm.camX, bm.camY
                    end
                    bm.tx = bm.tx - (mp.x - bm.lastX) / BT.ppu
                    bm.ty = bm.ty + (mp.y - bm.lastY) / BT.ppu
                    bm.tx, bm.ty = clamp(bm.tx, -3000, 3000), clamp(bm.ty, -3000, 3000)   -- can't drag past the world's edge
                    bm.camX, bm.camY = bm.tx, bm.ty              -- dragging is direct (no easing)
                end
                bm.lastX, bm.lastY = mp.x, mp.y
            else
                bm.mdown = false
            end
        end
        if imgui.IsMouseDoubleClicked(0) and not overUI then
            toggleDestination(bm.camX + (mp.x - BT.sw / 2) / BT.ppu, bm.camY - (mp.y - BT.sh / 2) / BT.ppu)
        end
        if io.MouseWheel ~= 0 then bmZoom(io.MouseWheel > 0 and 0.1 or -0.1) end
    end

    local function drawBigmap(dl, sw, sh, dt)
        local target = bm.open and 255 or 0
        local step = dt * 255 / 0.12
        if bm.alpha < target then bm.alpha = min(target, bm.alpha + step)
        elseif bm.alpha > target then bm.alpha = max(target, bm.alpha - step) end
        local A = bm.alpha
        if A < 1 then return end
        T.pickMap()

        local zs = sh / 1080
        local f = 1 - exp(-dt * 5)
        local px, py, pz = getCharCoordinates(PLAYER_PED)
        bm.px, bm.py, bm.pz = bm.px + (px - bm.px) * f, bm.py + (py - bm.py) * f, pz
        bm.zoomCur = bm.zoomCur + (bm.zoom - bm.zoomCur) * f
        BT.sw, BT.sh, BT.zs = sw, sh, zs
        BT.cat = bm.cat
        BT.ppu = bm.zoomCur * zs / (6000 / MAP_TEX_PX)       -- screen px per world unit

        if bm.open then bmInput(dl) end
        local tx, ty = bm.px, bm.py
        if bm.free then tx, ty = bm.tx, bm.ty end
        bm.camX, bm.camY = bm.camX + (tx - bm.camX) * f, bm.camY + (ty - bm.camY) * f

        -- background, map, vignette
        dl:AddRectFilled(sv(V1, 0, 0), sv(V2, sw, sh), colA(T.sea[1], T.sea[2], T.sea[3], A))      -- open sea around the world (same colour as the map's water)
        bmDrawMap(dl, sw, sh, A)
        do                                                                           -- soften the map's four edges into the sea so it never looks like a box
            local l, r = sw / 2 + (-3000 - bm.camX) * BT.ppu, sw / 2 + (3000 - bm.camX) * BT.ppu
            local t, b = sh / 2 - (3000 - bm.camY) * BT.ppu, sh / 2 - (-3000 - bm.camY) * BT.ppu
            local fw = 64 * zs
            local c1, c0 = colA(T.sea[1], T.sea[2], T.sea[3], A), colA(T.sea[1], T.sea[2], T.sea[3], 0)
            if l > -fw and l < sw then dl:AddRectFilledMultiColor(sv(V1, l, t), sv(V2, l + fw, b), c1, c0, c0, c1) end
            if r < sw + fw and r > 0 then dl:AddRectFilledMultiColor(sv(V1, r - fw, t), sv(V2, r, b), c0, c1, c1, c0) end
            if t > -fw and t < sh then dl:AddRectFilledMultiColor(sv(V1, l, t), sv(V2, r, t + fw), c1, c1, c0, c0) end
            if b < sh + fw and b > 0 then dl:AddRectFilledMultiColor(sv(V1, l, b - fw), sv(V2, r, b), c0, c0, c1, c1) end
        end
        if T.bigfx then dl:AddImage(T.bigfx, sv(V1, 0, 0), sv(V2, sw, sh), UV0, UV1, colA(255, 255, 255, A * T.fxA)) end

        if A > 200 then
            -- gang zones
            for _, z in pairs(zones) do
                local x1, y1 = bmPoint(z.x1, z.y2)
                local x2, y2 = bmPoint(z.x2, z.y1)
                if x2 >= 0 and x1 <= sw and y2 >= 0 and y1 <= sh then
                    dl:AddRectFilled(sv(V1, x1, y1), sv(V2, x2, y2), zoneColor(z, 1))
                end
            end
            -- GPS route
            if GPS then bmDrawRoute(dl, A) end
            -- blips
            local size = (15 / (4 - bm.zoomCur) + 3) * 2.25 * zs
            local pinSize = zs * (14 + 8 * bm.zoomCur)      -- blips stay small on the full map and grow a little as you zoom in
            local white = colA(255, 255, 255, A)
            if blipsDirty then rebuildBlips() end
            for i = 1, #BL do
                local b = BL[i]
                bmBlip(dl, b.x, b.y, b.tex, size, white, pinSize)
            end
            local d = currentDest()
            local dtex = (d and d == G.cpDest and T.bMission) or blipTex[41]
            if d and dtex then bmBlip(dl, d.x, d.y, dtex, size, white, pinSize) end
            local cp = G.cpDest
            if cp and cp ~= d then bmBlip(dl, cp.x, cp.y, T.bMission or blipTex[41], size, white, pinSize) end
            -- you (blinking arrow, rotated with your heading)
            if T.arrow then
                local x, y = bmPoint(bm.px, bm.py)
                local t = (os.clock() % 1.8) / 1.8                                  -- pulsing ring around you (GTA VI)
                dl:AddCircle(sv(V1, x, y), size * 0.5 * (1 + 0.9 * t), colA(255, 255, 255, A * (1 - t) * 0.9), 36, max(1.5, 2 * zs))
                local ps = size * 0.85
                rotImage(dl, T.pick(T.playerArrow(), ps), x, y, ps, ps, 360 - getCharHeading(PLAYER_PED), colA(255, 255, 255, A))
            end
            GUI.drawSelected(dl, sw, sh, A, pinSize)
        end

        if T.cross then
            local c = CROSS_SIZE * zs
            dl:AddImage(T.cross, sv(V1, sw / 2 - c / 2, sh / 2 - c / 2), sv(V2, sw / 2 + c / 2, sh / 2 + c / 2), UV0, UV1, colA(255, 255, 255, A))
        end

        GUI.drawTitle(dl, sw, sh, A)
        GUI.drawSidebar(dl, sw, sh, A)
        GUI.drawPanel(dl, sw, sh, A)
        GUI.drawControls(dl, sw, sh, A)
    end

    -- ======================================================================================
    --  frame
    -- ======================================================================================
    imgui.OnFrame(
        function()
            SHARED.radarEnabled = enabled[0]
            local base = enabled[0] and not isGamePaused() and isSampAvailable() and sampGetGamestate() == 3
            local mini = base and not bm.open
            if mini and HIDE_IN_INTERIORS and not editMode and getActiveInterior() ~= 0 then mini = false end
            if mini and SHOW_ONLY_IN_VEHICLE and not editMode and not isCharInAnyCar(PLAYER_PED) then mini = false end
            S.mini = mini
            radarActive = mini or (base and bm.open)
            return base and (mini or bm.open or bm.alpha > 0 or editMode)
        end,
        function(self)
            local locked = editMode or bm.open
            self.HideCursor = not locked
            self.LockPlayer = locked
            local dl = imgui.GetBackgroundDrawList()
            local sw, sh = getScreenResolution()
            local now = os.clock()
            local dt = min(0.1, now - (S.last or now))
            S.last = now

            if S.mini then drawMinimap(dl, sw, sh) end
            drawDestHud(dl, sw, sh, dt)
            if bm.open or bm.alpha > 0 then drawBigmap(dl, sw, sh, dt) end
        end
    )

    -- ======================================================================================
    --  main
    -- ======================================================================================
    local function handleKeys()
        if sampIsChatInputActive() or sampIsDialogActive() then return end
        if isKeyJustPressed(BIGMAP_KEY) then
            if bm.open then closeBigmap() elseif enabled[0] then openBigmap() end
            return
        end
        if not bm.open then return end
        if isKeyJustPressed(0x21) then bmZoom(0.1) end                     -- Page Up
        if isKeyJustPressed(0x22) then bmZoom(-0.1) end                    -- Page Down
        if isKeyJustPressed(0x20) then bm.free = false end                 -- Space: back to your position
        if isKeyJustPressed(0x52) then bm.free = false end                 -- R: recenter on you
        if isKeyJustPressed(0x1B) then                                     -- Esc: close the list, then the map
            if bm.cat then GUI.setCat(bm.cat) else closeBigmap() end
            return
        end
        if isKeyJustPressed(0x26) then if bm.cat then bmSelect(-1, 0) else GUI.setCat(1) end end   -- Up   (opens the list first)
        if isKeyJustPressed(0x28) then if bm.cat then bmSelect(1, 0) else GUI.setCat(1) end end    -- Down
        if isKeyJustPressed(0x25) then bmSelect(0, -1) end                 -- Left
        if isKeyJustPressed(0x27) then bmSelect(0, 1) end                  -- Right
        if isKeyJustPressed(0x0D) then toggleDestination(bm.camX, bm.camY) end   -- Enter: crosshair position
    end

    function M.gps.init()
        setBigmapFlag(false)      -- clear a stale flag left by a crashed session
        local function toggleEdit()
            if bm.open then closeBigmap() end
            editMode = not editMode
            dragging = false
            enabled[0] = true
        end

        sampRegisterChatCommand('gpsradar', function(arg)
            if arg == 'clear' then                      -- forget every remembered server icon (they come back as the server re-sends them)
                mapIcons, G.iconKey, blipsDirty = {}, {}, true
                say('Remembered server icons cleared.')
            elseif arg == 'debug' then
                local n = 0
                for _ in pairs(mapIcons) do n = n + 1 end
                local nz = 0
                for _ in pairs(zones) do nz = nz + 1 end
                say(('%s | enabled=%s active=%s gamestate=%s'):format(VERSION, tostring(enabled[0]), tostring(radarActive), tostring(sampGetGamestate())))
                say(('inCar=%s paused=%s interior=%s'):format(tostring(isCharInAnyCar(PLAYER_PED)), tostring(isGamePaused()), tostring(getActiveInterior())))
                say(('map=%s mask=%s effect=%s arrow=%s mapIcons=%d zones=%d res=%dx%d'):format(tostring(T.map ~= nil), tostring(T.mask ~= nil),
                    tostring(T.effect ~= nil), tostring(T.arrow ~= nil), n, nz, getScreenResolution()))
                local ic, tot = 0, 0
                for _ in pairs(blipTex) do ic = ic + 1 end
                for _ in pairs(SPRITE) do tot = tot + 1 end
                say(('icons loaded=%d/%d  drawable blips=%d  roundedMap=%s'):format(ic, tot, #BL, tostring(roundOk)))
                say(('big map: fonts=%s blur=%s fx=%s cross=%s open=%s'):format(tostring(F[12] ~= nil), tostring(T.blur ~= nil),
                    tostring(T.bigfx ~= nil), tostring(T.cross ~= nil), tostring(bm.open)))
                say(('gps: nodes=%s state=%s userDest=%s checkpoint=%s planning=%s route=%s (%d/%d)'):format(tostring(G.nodes), G.state,
                    tostring(G.userDest ~= nil), tostring(G.cpDest ~= nil), tostring(G.plan ~= nil), tostring(G.route ~= nil),
                    G.cur, G.route and #G.route or 0))
                return
            end
            if arg == 'edit' then toggleEdit() return end
            enabled[0] = not enabled[0]
            if not enabled[0] then closeBigmap() end
            say(enabled[0] and 'ON' or 'OFF')
        end)
        sampRegisterChatCommand('gpsradaredit', toggleEdit)
        sampRegisterChatCommand('gpsedge', function(arg)     -- smooth outline on the rounded minimap edge
            local E, v = MM.EDGE, tonumber(arg)
            if arg == 'off' or v == 0 then E.on = false
            elseif v then E.on, E.a = true, clamp(floor(v), 1, 255)
            else E.on = not E.on end
            say('Minimap edge line ' .. (E.on and ('ON, opacity ' .. E.a) or 'OFF'))
        end)
        sampRegisterChatCommand('speedsign', function()
            SIGN.show[0] = not SIGN.show[0]
            pcall(saveLayout)
            say('Speed limit sign ' .. (SIGN.show[0] and 'ON' or 'OFF'))
        end)
        sampRegisterChatCommand('zonedebug', function()      -- prints every gang zone's raw color value
            local n = 0
            for id, z in pairs(zones) do
                n = n + 1
                if n <= 12 then say(('zone %s raw color = 0x%08X'):format(tostring(id), z.color % 4294967296)) end
            end
            say(('%d gang zones in total.'):format(n))
        end)
        sampRegisterChatCommand('gpsclear', function()
            G.userDest, G.key, G.route, G.plan = nil, nil, nil, nil
            say('Destination cleared.')
        end)
        sampRegisterChatCommand('gpsmap', function()
            if bm.open then closeBigmap() elseif enabled[0] then openBigmap() end
        end)

        -- ===== HUD MENU: page for moonloader\lib\hudmenu.lua  (open with /hudmenu) =====
        local okHM, errHM = pcall(function()
            local hm = require 'hudmenu'
            -- options that were plain constants get saved by the menu itself
            local st = hm.store('gps', { onlyCar = SHOW_ONLY_IN_VEHICLE, onFoot = ROUTE_ON_FOOT, hideChat = HIDE_CHAT_IN_MAP })
            SHOW_ONLY_IN_VEHICLE, ROUTE_ON_FOOT, HIDE_CHAT_IN_MAP = st.data.onlyCar and true or false, st.data.onFoot and true or false, st.data.hideChat and true or false
            local saving = false
            local function saveSoon()
                if saving then return end
                saving = true
                lua_thread.create(function() wait(400); saving = false; pcall(saveLayout) end)
            end
            local function bool(buf) return function() return buf[0] and true or false end end
            local function setbool(buf) return function(v) buf[0] = v; saveSoon() end end
            local function setnum(buf) return function(v) buf[0] = v; saveSoon() end end
            local function getnum(buf) return function() return buf[0] end end

            hm.register{
                id = 'gps', title = 'GPS & minimap', icon = 0xF279, order = 10,
                sub = 'The minimap, the big map and the route guidance.',
                options = {
                    { type = 'toggle', key = 'enabled', label = 'Minimap', desc = 'The whole radar + GPS script.', icon = 0xF279,
                      get = bool(enabled), set = function(v) enabled[0] = v; if not v then closeBigmap() end end },
                    { type = 'choice', key = 'onlyCar', label = 'Show the map', desc = 'Always, or only while driving.', choices = { 'Always', 'In a car' }, icon = 0xF1B9,
                      get = function() return SHOW_ONLY_IN_VEHICLE and 2 or 1 end,
                      set = function(i) SHOW_ONLY_IN_VEHICLE = (i == 2); st.data.onlyCar = SHOW_ONLY_IN_VEHICLE; st.save() end },
                    { type = 'choice', key = 'view', label = 'Map view', desc = 'Flat north-up, rotating, or the tilted 3D look.', choices = { 'Flat', 'Rotate', '3D' }, icon = 0xF14E,
                      get = function() return view3dBuf[0] and 3 or (rotateBuf[0] and 2 or 1) end,
                      set = function(i) view3dBuf[0] = (i == 3); rotateBuf[0] = (i == 2); saveSoon() end },
                    { type = 'slider', key = 'tilt', label = '3D tilt', min = 0, max = 70, fmt = '%.0f deg', icon = 0xF338,
                      when = function() return view3dBuf[0] end, get = getnum(tiltBuf), set = setnum(tiltBuf) },
                    { type = 'slider', key = 'persp', label = '3D perspective', min = 0, max = 3.0, fmt = '%.2f', icon = 0xF338,
                      when = function() return view3dBuf[0] end, get = getnum(HUD.persp), set = setnum(HUD.persp) },
                    { type = 'slider', key = 'vtop', label = '3D view distance', desc = 'How far ahead the radar sees.', min = 0.8, max = 3.0, fmt = '%.2f', icon = 0xF338,
                      when = function() return view3dBuf[0] end, get = getnum(HUD.vtop), set = setnum(HUD.vtop) },
                    { type = 'slider', key = 'ppos', label = '3D player position', desc = 'Move the player arrow up / down on the radar.', min = -0.15, max = 0.2, fmt = '%.2f', icon = 0xF338,
                      when = function() return view3dBuf[0] end, get = getnum(HUD.ppos), set = setnum(HUD.ppos) },
                    { type = 'slider', key = 'dyntilt', label = 'Dynamic tilt (driving)', desc = 'Extra tilt while driving fast; eases in and out. 0 = fixed tilt.', min = 0, max = 20, fmt = '+%.0f deg', icon = 0xF338,
                      when = function() return view3dBuf[0] end, get = getnum(HUD.dynTilt), set = setnum(HUD.dynTilt) },
                    { type = 'slider', key = 'q3', label = '3D map detail', desc = 'More bands = truer perspective on the far side (a little more CPU).', min = 6, max = 20, fmt = '%.0f', icon = 0xF338,
                      when = function() return view3dBuf[0] end, get = getnum(HUD.q3), set = setnum(HUD.q3) },
                    { type = 'choice', key = 'shape', label = 'Minimap shape', choices = { 'Circle', 'Rounded' }, icon = 0xF111,
                      get = function() return HUD.rect[0] and 2 or 1 end,
                      set = function(i) HUD.rect[0] = (i == 2); saveSoon() end },
                    { type = 'section', label = 'Size' },
                    { type = 'slider', key = 'size', label = 'Minimap size', min = 0.5, max = 2.5, fmt = '%.2fx', icon = 0xF065,
                      get = getnum(sizeMul), set = setnum(sizeMul) },
                    { type = 'slider', key = 'blip', label = 'Icon size', min = 0.5, max = 3.0, fmt = '%.2fx', icon = 0xF3C5,
                      get = getnum(blipMul), set = setnum(blipMul) },
                    { type = 'slider', key = 'bliprange', label = 'Blip show distance', desc = 'Icons only appear on the radar when you are this close (0 = always).', min = 0, max = 300, fmt = '%.0f m', icon = 0xF3C5,
                      get = getnum(HUD.blipRange), set = setnum(HUD.blipRange) },
                    { type = 'toggle', key = 'blipedge', label = 'Blips on the border', desc = 'Blips that are off the map stick to its border; off = hidden until on the map.', icon = 0xF3C5,
                      get = bool(HUD.blipEdge), set = setbool(HUD.blipEdge) },
                    { type = 'toggle', key = 'blipclean', label = 'Cleaner blips', desc = 'Far blips fade out smoothly; a blip that would sit on top of a nearer one is hidden.', icon = 0xF3C5,
                      get = bool(HUD.blipClean), set = setbool(HUD.blipClean) },
                    { type = 'slider', key = 'zoom', label = 'Zoom', min = ZOOM_MIN, max = ZOOM_MAX, fmt = '%.2f', icon = 0xF00E,
                      get = getnum(zoomBuf), set = setnum(zoomBuf) },
                    { type = 'toggle', key = 'fade', label = 'Edge fade', desc = 'Soft vignette around the map.', icon = 0xF042,
                      get = bool(HUD.fade), set = setbool(HUD.fade) },
                    { type = 'section', label = 'Route' },
                    { type = 'color', key = 'routeColor', label = 'Route colour', icon = 0xF53F,
                      get = function() return { COLOR[1] / 255, COLOR[2] / 255, COLOR[3] / 255 } end,
                      set = function(c)
                          for i = 1, 3 do COLOR[i] = math.floor(c[i] * 255 + 0.5); colorBuf[i - 1] = c[i] end
                          saveSoon()
                      end },
                    { type = 'slider', key = 'line', label = 'Route line width', min = 0.5, max = 2.5, fmt = '%.2fx', icon = 0xF4D7,
                      get = getnum(lineBuf), set = setnum(lineBuf) },
                    { type = 'toggle', key = 'onFoot', label = 'Route on foot', desc = 'Draw the route while walking too.', icon = 0xF554,
                      get = function() return ROUTE_ON_FOOT end,
                      set = function(v) ROUTE_ON_FOOT = v; st.data.onFoot = v; st.save() end },
                    { type = 'toggle', key = 'navUI', label = 'Turn banner', desc = 'Next-turn banner and arrows.', icon = 0xF124,
                      get = bool(HUD.navUI), set = setbool(HUD.navUI) },
                    { type = 'toggle', key = 'chip', label = 'Distance chip', icon = 0xF3C5,
                      get = bool(HUD.chip), set = setbool(HUD.chip) },
                    { type = 'choice', key = 'units', label = 'Distance units', choices = { 'Miles', 'Kilometres' }, icon = 0xF545,
                      get = function() return HUD.metric[0] and 2 or 1 end,
                      set = function(i) HUD.metric[0] = (i == 2); saveSoon() end },
                    { type = 'toggle', key = 'destHud', label = 'Destination card', icon = 0xF3C5,
                      get = bool(HUD.show), set = setbool(HUD.show) },
                    { type = 'toggle', key = 'pinstyle', label = 'Teardrop pin marker', desc = 'New pin marker; off = the old square tile.', icon = 0xF3C5,
                      get = bool(HUD.pinStyle), set = setbool(HUD.pinStyle) },
                    { type = 'toggle', key = 'sign', label = 'Speed limit sign', icon = 0xF071,
                      get = bool(SIGN.show), set = setbool(SIGN.show) },
                    { type = 'section', label = 'Big map' },
                    { type = 'toggle', key = 'hideChat', label = 'Hide chat on the big map', icon = 0xF4AD,
                      get = function() return HIDE_CHAT_IN_MAP end,
                      set = function(v) HIDE_CHAT_IN_MAP = v; st.data.hideChat = v; st.save() end },
                    { type = 'section', label = 'Tools' },
                    { type = 'button', key = 'edit', label = 'Move & resize minimap', desc = 'Close this menu, then drag the map.', btn = 'Toggle', icon = 0xF0B2,
                      set = function() toggleEdit() end },
                },
                onReset = function()
                    resetLayout()
                    SHOW_ONLY_IN_VEHICLE, ROUTE_ON_FOOT, HIDE_CHAT_IN_MAP = false, true, true
                    st.data.onlyCar, st.data.onFoot, st.data.hideChat = false, true, true
                    st.save()
                    saveSoon()
                end,
            }
        end)
        if not okHM then print('[hudmenu] page failed: ' .. tostring(errHM)) end

        say(VERSION .. ' loaded. alt button or /gpsmap = big map, /gpsradar = toggle, /gpsradaredit = move/resize, /gpsradar debug = status')
        if not doesFileExist(ICON_DIR .. 'radar_centre.png') then
            sampAddChatMessage('{FFFFFF} Missing icons: moonloader\\resource\\gps_radar\\icons\\radar_*.png', -1)
        end
        if not doesFileExist(RES .. 'radar.png') then
            sampAddChatMessage('{FFFFFF} Missing moonloader\\resource\\gps_radar\\radar.png', -1)
        end

        -- GPS core + vehicle nodes (loaded in slices so the game never freezes)
        local ok, core = pcall(dofile, RES .. 'gps_core.lua')
        if ok and type(core) == 'table' then
            GPS = core
            SHARED.gpsCore = core
            local db, info = GPS.loadNodesAuto(RES, function() wait(0) end)
            if db then
                G.db, G.nodes = db, info
                G.main = GPS.buildComponents(db)
                G.state = 'ready'
            else
                G.state = 'error'
                sampAddChatMessage('{FFFFFF} Could not load the road nodes (resource\\gps_radar\\nodes.dat): ' .. tostring(info), -1)
            end
        else
            G.state = 'error'
            sampAddChatMessage('{FFFFFF} Could not load resource\\gps_radar\\gps_core.lua: ' .. tostring(core), -1)
        end

    end

    function M.gps.tick()
        if sampGetGamestate() ~= 3 and (next(mapIcons) or next(zones) or G.cpDest or G.userDest) then
            mapIcons, G.iconKey, zones, G.cpDest, G.userDest = {}, {}, {}, nil, nil   -- clear leftovers after disconnect
            G.key, G.route, G.plan, G.cur, G.offSince, G.baseOff = nil, nil, nil, 1, nil, 0
            blipsDirty = true
            closeBigmap()
        end
        if bm.open and (isGamePaused() or not enabled[0] or (HIDE_IN_INTERIORS and getActiveInterior() ~= 0)) then
            closeBigmap()
        end
        handleKeys()
        updateGps()
        -- bridge for compass.lua: publish the current destination (your pin or the server checkpoint) to a tiny file
        do
            local d = currentDest()
            local key = d and (string.format('%.1f %.1f', d.x, d.y)) or ''
            if key ~= G.bridgeKey then
                G.bridgeKey = key
                local f = io.open(RES .. 'dest.txt', 'w')
                if f then f:write(key); f:close() end
            end
        end
        -- SA-MP keeps re-showing the GTA radar, so re-hide it every frame while ours is drawn
        if HIDE_DEFAULT_RADAR and radarActive then
            displayRadar(false)
            S.hidden = true
        elseif S.hidden then
            displayRadar(true)
            S.hidden = false
        end

    end

    function M.gps.terminate()
        pcall(function() local f = io.open(RES .. 'dest.txt', 'w'); if f then f:write(''); f:close() end end)
        setBigmapFlag(false)
        displayRadar(true)
        if bm.chatMode then pcall(sampSetChatDisplayMode, bm.chatMode) end
    end
end

-- =====================================================================================
--  PART 2 : ZONE HUD  (street / district / clock)
-- =====================================================================================
do
    local imgui   = require "mimgui"
    local inicfg  = require "inicfg"
    local memory  = require "memory"

    local floor, max, min, sin = math.floor, math.max, math.min, math.sin

    ---------------------------------------------------
    -- CONFIG & STORAGE
    ---------------------------------------------------
    local iniFile = "box_hud.ini"
    local defaultConfig = {
        main = { posX = -1, posY = -1, size = 1.0, autoCenter = 0, showClock = 1, hudOn = 1, banner = 1 },
        bg   = { enabled = 1, image = "", opacity = 0.60 },
        glow = { enabled = 1, intensity = 1.0, useCustom = 0, r = 0.20, g = 0.80, b = 1.00 },
    }
    local configData = inicfg.load(defaultConfig, iniFile)
    if not configData then
        inicfg.save(defaultConfig, iniFile)
        configData = defaultConfig
    end

    -- fill any missing key (older ini files)
    for section, values in pairs(defaultConfig) do
        configData[section] = configData[section] or {}
        for k, v in pairs(values) do
            if configData[section][k] == nil then configData[section][k] = v end
        end
    end

    local okZones, zones = pcall(require, "lib.tactical_zones")
    if not okZones or type(zones) ~= "table" then zones = {} end

    -- District categorization mapping
    local districtMapping = {
        ["Los Santos"] = "Los Santos", ["San Fierro"] = "San Fierro", ["Las Venturas"] = "Las Venturas",
        ["Bone County"] = "Bone County", ["Tierra Robada"] = "Tierra Robada", ["Red County"] = "Red County",
        ["Flint County"] = "Flint County", ["Whetstone"] = "Whetstone",

        ["Ganton"] = "Los Santos", ["Idlewood"] = "Los Santos", ["Vinewood"] = "Los Santos",
        ["East Los Santos"] = "Los Santos", ["Santa Maria Beach"] = "Los Santos",

        ["Garcia"] = "San Fierro", ["Hashbury"] = "San Fierro", ["Queens"] = "San Fierro",
        ["King's"] = "San Fierro", ["Doherty"] = "San Fierro",

        ["The Strip"] = "Las Venturas", ["Redsands East"] = "Las Venturas", ["Redsands West"] = "Las Venturas",
        ["Come-A-Lot"] = "Las Venturas", ["Prickle Pine"] = "Las Venturas", ["Roca Escalante"] = "Las Venturas",
        ["Whitewood Estates"] = "Las Venturas", ["Las Venturas Airport"] = "Las Venturas", ["Spinybed"] = "Las Venturas",
        ["Pilgrim"] = "Las Venturas", ["Linden Station"] = "Las Venturas", ["Julius Thruway North"] = "Las Venturas",
        ["Julius Thruway East"] = "Las Venturas", ["Julius Thruway South"] = "Las Venturas", ["Julius Thruway West"] = "Las Venturas",
        ["Blackfield"] = "Las Venturas", ["Greenglass College"] = "Las Venturas", ["Starfish Casino"] = "Las Venturas",
        ["The Visage"] = "Las Venturas", ["Old Venturas Strip"] = "Las Venturas",

        ["Blueberry"] = "Red County", ["Palomino Creek"] = "Red County", ["Montgomery"] = "Red County",

        ["Flint Intersection"] = "Flint County", ["Flint Range"] = "Flint County",

        ["Mount Chiliad"] = "Whetstone", ["Angel Pine"] = "Whetstone",

        ["El Quebrados"] = "Tierra Robada", ["Bayside"] = "Tierra Robada",

        ["Area 69"] = "Bone County", ["Fort Carson"] = "Bone County", ["Verdant Meadows"] = "Bone County",
        ["Las Brujas"] = "Bone County", ["Las Payasadas"] = "Bone County", ["Las Barrancas"] = "Bone County",
    }

    ---------------------------------------------------
    -- HELPERS
    ---------------------------------------------------
    local function clamp(v, lo, hi) return max(lo, min(hi, v)) end
    local function IsTrue(v) return v == true or v == 1 or v == "1" or v == "true" end

    local function FileExists(path)
        local f = io.open(path, "rb")
        if f then f:close() return true end
        return false
    end

    -- packed ABGR colour without allocating an ImVec4 (the old ColorConvertFloat4ToU32 call created garbage every draw)
    local function rgba(r, g, b, a)
        return floor(clamp(r, 0, 1) * 255 + 0.5)
             + floor(clamp(g, 0, 1) * 255 + 0.5) * 256
             + floor(clamp(b, 0, 1) * 255 + 0.5) * 65536
             + floor(clamp(a, 0, 1) * 255 + 0.5) * 16777216
    end
    local function U32(c, a) return rgba(c[1], c[2], c[3], a or c[4]) end

    -- ring of reusable ImVec2 (ImGui takes them by value, so reuse is safe)
    local VR, VRN, vri = {}, 24, 0
    for i = 1, VRN do VR[i] = imgui.ImVec2(0, 0) end
    local function V2(x, y)
        vri = vri % VRN + 1
        local v = VR[vri]
        v.x, v.y = x, y
        return v
    end
    local function V4(r, g, b, a) return imgui.ImVec4(r, g, b, a or 1.0) end

    -- delayed ini saving: dragging / mouse wheel no longer write the file on every tick
    local saveAt = nil
    local function scheduleSave() saveAt = os.clock() + 1.0 end
    local function saveNow()
        saveAt = nil
        inicfg.save(configData, iniFile)
    end

    ---------------------------------------------------
    -- STATE
    ---------------------------------------------------
    local state = {
        enabled  = not (configData.main.hudOn == 0 or configData.main.hudOn == '0' or configData.main.hudOn == false or configData.main.hudOn == 'false'),        -- master on/off for the whole zone box
        editMode = false,
        posX = tonumber(configData.main.posX) or -1,
        posY = tonumber(configData.main.posY) or -1,
        size = clamp(tonumber(configData.main.size) or 1.0, 0.5, 2.5),
        autoCenter = (tonumber(configData.main.autoCenter) or 0) == 1,
        showClock = (tonumber(configData.main.showClock) or 1) == 1,     -- clock + weather icon on the right of the box
        banner = (tonumber(configData.main.banner) or 1) == 1,           -- district name banner when you enter a new area
    }

    -- cached glow settings (refreshed whenever the settings window changes something)
    local glow = { enabled = true, intensity = 1.0, useCustom = false, color = { 0.2, 0.8, 1.0, 0.35 } }
    local function refreshGlow()
        local g = configData.glow
        glow.enabled   = IsTrue(g.enabled)
        glow.intensity = tonumber(g.intensity) or 1.0
        glow.useCustom = IsTrue(g.useCustom)
        glow.color[1]  = tonumber(g.r) or 0.20
        glow.color[2]  = tonumber(g.g) or 0.80
        glow.color[3]  = tonumber(g.b) or 1.00
    end
    refreshGlow()

    local streetName, districtName = "Unknown", "San Andreas"
    local ZB = { text = nil, t0 = 0, seen = false, DUR = 4.4, buf = imgui.new.bool(state.banner) }   -- zone name banner state
    local headingDeg, altitudeFt = 0, 0
    local cardinalIdx = 0
    local viewDirty = true    -- text measurements need rebuilding

    local ICON_SUN       = "\xef\x86\x85" -- 0xF185 sun
    local ICON_MOON      = "\xef\x86\x86" -- 0xF186 moon
    local ICON_CLOUD_SUN = "\xef\x9b\x84" -- 0xF6C4 cloud-sun

    -- RGBA palette
    local palette = {
        -- GTA VI HUD palette (from the GTA V mod's GTA6Hud.ini [Colors]); the old values are kept in the comments
        bg         = {0.145, 0.149, 0.157, 0.90},   -- LocationBg 37,38,40        (was 0.06, 0.06, 0.08, 0.82)
        border     = {1.00, 1.00, 1.00, 0.10},      --                            (was 0.12)
        highlight  = {1.00, 1.00, 1.00, 0.07},      --                            (was 0.09)
        shadow     = {0.00, 0.00, 0.00, 0.25},
        text       = {0.933, 0.933, 0.941, 1.00},   -- LocationText 238,238,240   (was white, 0.96)
        subText    = {0.604, 0.604, 0.627, 0.95},   -- SettingsDim 154,154,160    (was 0.68, 0.72, 0.80, 0.88)
        compassBg  = {0.925, 0.925, 0.933, 0.97},   -- KeyCapBg 236,236,238       (was white, 0.95)
        compassTxt = {0.094, 0.098, 0.110, 1.00},   -- KeyCapText 24,25,28        (was 0.06, 0.06, 0.08)
        sunColor   = {0.918, 0.769, 0.243, 1.00},   -- StaminaFlash 234,196,62    (was 1.00, 0.80, 0.20)
        moonColor  = {0.682, 0.600, 0.910, 1.00},   -- SpecialFill 174,153,232    (was 0.55, 0.75, 1.00)
        cloudyColor= {0.886, 0.722, 0.290, 1.00},   -- VehGaugeMid 226,184,74     (was 1.00, 0.88, 0.50)
        editBorder = {0.20, 0.80, 1.00, 0.90}
    }
    -- colours that never animate are packed once
    local PC = {}
    for _, k in ipairs({ "bg", "border", "highlight", "text", "subText", "compassBg", "compassTxt" }) do
        PC[k] = U32(palette[k])
    end

    local layout = {
        height = 56.0, badge = 38.0, badgeRounding = 10.0, pad = 12.0, gap = 12.0,
        rounding = 10.0, minWidth = 230.0, timeGap = 18.0,
        showBadge = true, showDate = false, timeLabel = "TIME", hour24 = true,
    }

    local boldFont, smallFont, timeFont, faFont = nil, nil, nil, nil
    local fontRatio = {}         -- font -> base size / baked pixel size
    local fa_glyph_ranges = imgui.new.ImWchar[3](0xF000, 0xF8FF, 0)

    local cardinalNames = { [0] = "N", "NE", "E", "SE", "S", "SW", "W", "NW" }

    ---------------------------------------------------
    -- GLOW DRAWING HELPERS
    ---------------------------------------------------
    local function DrawRectGlow(dl, x1, y1, x2, y2, color, rounding, layers, maxAlpha)
        if not glow.enabled or glow.intensity <= 0 then return end
        local intensity = glow.intensity
        layers = layers or 5
        maxAlpha = (maxAlpha or 0.12) * intensity
        for i = layers, 1, -1 do
            local expand = i * 2.0 * intensity
            local layerAlpha = (maxAlpha / layers) * (layers - i + 1)
            dl:AddRectFilled(V2(x1 - expand, y1 - expand), V2(x2 + expand, y2 + expand),
                U32(color, layerAlpha), rounding + expand)
        end
    end

    ---------------------------------------------------
    -- CUSTOM ICON TEXTURE MANAGER
    ---------------------------------------------------
    local iconTextures = { sun = nil, moon = nil, cloudy_sun = nil, loaded = false }
    local ICON_DIR = getWorkingDirectory() .. "\\resource\\hudicons\\"

    local function LoadCustomIcon(fileName)
        local path = ICON_DIR .. fileName
        if FileExists(path) then
            local ok, tex = pcall(imgui.CreateTextureFromFile, path)
            if ok and tex then return tex end
        end
        return nil
    end

    local function InitCustomIcons()
        if iconTextures.loaded then return end
        iconTextures.loaded = true
        pcall(createDirectory, ICON_DIR)
        iconTextures.sun        = LoadCustomIcon("sun.png")        or LoadCustomIcon("sun.jpg")
        iconTextures.moon       = LoadCustomIcon("moon.png")       or LoadCustomIcon("moon.jpg")
        iconTextures.cloudy_sun = LoadCustomIcon("cloudy_sun.png") or LoadCustomIcon("cloudy_sun.jpg")
    end

    ---------------------------------------------------
    -- SETTINGS UI & BACKGROUND PICKER
    ---------------------------------------------------
    local bgFx = {
        t0            = os.clock(),
        cache         = {},
        names         = { "(none)" },
        arr           = nil,
        sel           = imgui.new.int(0),
        open          = imgui.new.bool(false),
        enabled       = imgui.new.bool(true),
        opacity       = imgui.new.float(0.60),
        size          = imgui.new.float(1.0),
        glowEnabled   = imgui.new.bool(true),
        glowIntensity = imgui.new.float(1.0),
        glowCustom    = imgui.new.bool(false),
        glowColor     = imgui.new.float[3](0.20, 0.80, 1.00),
        showClock     = imgui.new.bool(true),
        dirty         = false,
    }
    local BG_DIR    = getWorkingDirectory() .. "\\resource\\chatbg\\"
    local BG_MARKER = BG_DIR .. ".zonebg_loading"

    function bgFx.syncSel()
        local cfgBg, cfgGlow = configData.bg, configData.glow
        bgFx.size[0]    = state.size
        bgFx.showClock[0] = state.showClock
        bgFx.enabled[0] = IsTrue(cfgBg.enabled)
        bgFx.opacity[0] = tonumber(cfgBg.opacity) or 0.60

        bgFx.glowEnabled[0]   = IsTrue(cfgGlow.enabled)
        bgFx.glowIntensity[0] = tonumber(cfgGlow.intensity) or 1.0
        bgFx.glowCustom[0]    = IsTrue(cfgGlow.useCustom)
        bgFx.glowColor[0] = tonumber(cfgGlow.r) or 0.20
        bgFx.glowColor[1] = tonumber(cfgGlow.g) or 0.80
        bgFx.glowColor[2] = tonumber(cfgGlow.b) or 1.00

        bgFx.sel[0] = 0
        local cur = tostring(cfgBg.image or "")
        for i, n in ipairs(bgFx.names) do
            if i > 1 and n == cur then bgFx.sel[0] = i - 1 end
        end
    end

    function bgFx.imgSize(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local d = f:read(24)
        if not d or #d < 24 then f:close() return nil end
        if d:sub(2, 4) == "PNG" then
            f:close()
            local b = { d:byte(17, 24) }
            return b[1] * 16777216 + b[2] * 65536 + b[3] * 256 + b[4], b[5] * 16777216 + b[6] * 65536 + b[7] * 256 + b[8]
        end
        if d:byte(1) == 0xFF and d:byte(2) == 0xD8 then
            f:seek("set", 2)
            while true do
                local m = f:read(4)
                if not m or #m < 4 then break end
                local b1, b2, l1, l2 = m:byte(1, 4)
                if b1 ~= 0xFF then break end
                if b2 >= 0xC0 and b2 <= 0xCF and b2 ~= 0xC4 and b2 ~= 0xC8 and b2 ~= 0xCC then
                    local sof = f:read(5)
                    f:close()
                    if sof and #sof == 5 then
                        local _, h1, h2, w1, w2 = sof:byte(1, 5)
                        return w1 * 256 + w2, h1 * 256 + h2
                    end
                    return nil
                end
                f:seek("cur", l1 * 256 + l2 - 2)
            end
        end
        f:close()
        return nil
    end

    -- UV rectangle for "cover" fitting, as plain numbers (u0, v0, u1, v1) - no vectors allocated
    function bgFx.cover(iw, ih, tw, th)
        if not iw or not ih or iw <= 0 or ih <= 0 or tw <= 0 or th <= 0 then return 0, 0, 1, 1 end
        local sc = max(tw / iw, th / ih)
        local u, v = tw / (iw * sc), th / (ih * sc)
        return (1 - u) / 2, (1 - v) / 2, (1 + u) / 2, (1 + v) / 2
    end

    function bgFx.get(name)
        if not name or name == "" then return nil end
        local c = bgFx.cache[name]
        if c ~= nil then return c or nil end
        if os.clock() - bgFx.t0 < 8 or not isSampAvailable() then return nil end
        c = false
        local path = BG_DIR .. name
        if FileExists(path) then
            local size = 0
            local f = io.open(path, "rb")
            if f then size = f:seek("end") or 0 f:close() end
            local iw, ih = bgFx.imgSize(path)
            local limit = name:lower():match("%.png$") and 6 * 1024 * 1024 or 2 * 1024 * 1024
            if size > limit or (iw and (iw > 2048 or ih > 2048)) then
                sampAddChatMessage("[Zone HUD] Background image too big: " .. name, 0xFFFF5555)
            else
                local mf = io.open(BG_MARKER, "w")
                if mf then mf:write(name) mf:close() end
                local ok, tex = pcall(imgui.CreateTextureFromFile, path)
                os.remove(BG_MARKER)
                if ok and tex then c = { tex = tex, w = iw, h = ih } end
            end
        end
        bgFx.cache[name] = c
        return c or nil
    end

    function bgFx.scan()
        pcall(createDirectory, getWorkingDirectory() .. "\\resource\\chatbg")
        if doesFileExist(BG_MARKER) then
            os.remove(BG_MARKER)
            configData.bg.image = ""
            saveNow()
        end
        local list = { "(none)" }
        for _, pat in ipairs({ "*.png", "*.jpg" }) do
            local search, file = findFirstFile(BG_DIR .. pat)
            while file do
                list[#list + 1] = file
                file = findNextFile(search)
            end
            if search then findClose(search) end
        end
        bgFx.names = list
        bgFx.arr = imgui.new["const char*"][#list](list)
        bgFx.syncSel()
    end

    -- background image state is read once per setting change, not once per frame
    local bgView = { enabled = false, name = "", opacity = 0.6 }
    local function refreshBg()
        local cfg = configData.bg
        bgView.enabled = IsTrue(cfg.enabled)
        bgView.name    = tostring(cfg.image or "")
        bgView.opacity = clamp(tonumber(cfg.opacity) or 0.6, 0, 1)
    end
    refreshBg()

    function bgFx.draw(dl, x, y, w, h, rounding)
        if not bgView.enabled or bgView.name == "" or bgView.opacity <= 0 then return end
        local bt = bgFx.get(bgView.name)
        if not bt then return end
        local u0, v0, u1, v1 = bgFx.cover(bt.w, bt.h, w, h)
        dl:AddImageRounded(bt.tex, V2(x, y), V2(x + w, y + h), V2(u0, v0), V2(u1, v1),
            rgba(1, 1, 1, bgView.opacity), rounding, 15)
    end

    -- the zone box background (glow + panel + custom /zonebg image + top highlight + border), reused by the GPS turn banner
    function M.box.drawBg(dl, x, y, w, h, rounding)
        local glowCol = glow.useCustom and glow.color or palette.shadow
        DrawRectGlow(dl, x, y, x + w, y + h, glowCol, rounding, 4, 0.30)
        dl:AddRectFilled(V2(x, y), V2(x + w, y + h), PC.bg, rounding)
        bgFx.draw(dl, x, y, w, h, rounding)
        dl:AddLine(V2(x + rounding, y + 1), V2(x + w - rounding, y + 1), PC.highlight, 1.0)
        dl:AddRect(V2(x, y), V2(x + w, y + h), PC.border, rounding, 15, 1.0)
    end

    imgui.OnInitialize(function()
        local io_ = imgui.GetIO()
        local dir = (os.getenv("windir") or "C:\\Windows") .. "\\Fonts\\"
        local function pick(list)
            for _, name in ipairs(list) do
                if FileExists(dir .. name) then return dir .. name end
            end
        end
        -- title = semibold, subtitle = regular (the "Turn right / 300 ft" look)
        local titlePath = pick({ "segoeuisb.ttf", "seguisb.ttf", "segoeuib.ttf", "arialbd.ttf", "tahomabd.ttf" })
        local subPath   = pick({ "segoeui.ttf", "arial.ttf", "tahoma.ttf" }) or titlePath
        if titlePath then
            local ranges = io_.Fonts:GetGlyphRangesCyrillic()
            local cfg = imgui.ImFontConfig()
            cfg.OversampleH, cfg.OversampleV, cfg.PixelSnapH = 2, 2, true
            -- bake each font at the EXACT pixel size it is drawn at (no texture resampling = no jaggies)
            local _, sh0 = getScreenResolution()
            local s0 = max(0.6, sh0 / 1080.0) * (state.size or 1)
            local function bake(path, base)
                local px = max(8, floor(base * s0 + 0.5))
                local f = io_.Fonts:AddFontFromFileTTF(path, px, cfg, ranges)
                fontRatio[f] = base / px          -- Scale = boxScale * base / px  (≈ 1 at the default size)
                f.Scale = s0 * base / px
                return f
            end
            boldFont  = bake(titlePath, 21)
            smallFont = bake(subPath, 16)
            timeFont  = bake(titlePath, 17.5)
        end

        local faPath = getWorkingDirectory() .. "\\resource\\fonts\\fa-solid-900.ttf"
        if FileExists(faPath) then
            faFont = io_.Fonts:AddFontFromFileTTF(faPath, 12.5, nil, fa_glyph_ranges)
        end
    end)

    ---------------------------------------------------
    -- ZONE LOOKUP
    ---------------------------------------------------
    local function GetFiveMZone(x, y, z)
        local matchedZone = "Unknown"
        for i = 1, #zones do
            local zone = zones[i]
            if x >= zone[2] and x <= zone[5] and y >= zone[3] and y <= zone[6] and z >= zone[4] and z <= zone[7] then
                matchedZone = zone[1]
                break
            end
        end
        return matchedZone, SHARED.cityAt(x, y) or districtMapping[matchedZone] or "San Andreas"
    end

    ---------------------------------------------------
    -- UI CONTROL PANEL (/zonebg)
    ---------------------------------------------------
    imgui.OnFrame(function() return bgFx.open[0] end, function(self)
        self.HideCursor = false
        self.LockPlayer = true
        local sw, sh = getScreenResolution()
        imgui.SetNextWindowPos(V2(sw / 2, sh / 2), imgui.Cond.FirstUseEver, V2(0.5, 0.5))
        M.themePush()
        if imgui.Begin("Zone HUD Settings##zonebg", bgFx.open, imgui.WindowFlags.AlwaysAutoResize) then
            local cfgBg, cfgGlow = configData.bg, configData.glow

            local enabledBool = imgui.new.bool(state.enabled)
            if imgui.Checkbox("Show Zone HUD", enabledBool) then
                state.enabled = enabledBool[0]
                configData.main.hudOn = state.enabled and 1 or 0
                bgFx.dirty = true
            end
            imgui.Separator()

            imgui.TextColored(V4(0.2, 0.8, 1.0, 1.0), "SIZE")
            imgui.PushItemWidth(250)
            if imgui.SliderFloat("HUD Size", bgFx.size, 0.5, 2.5, "%.2fx") then
                state.size = bgFx.size[0]
                configData.main.size = state.size
                bgFx.dirty = true
            end
            imgui.PopItemWidth()
            imgui.SameLine()
            if imgui.Button("Reset##size") then
                state.size = 1.0
                bgFx.size[0] = 1.0
                configData.main.size = 1.0
                bgFx.dirty = true
            end

            if imgui.Checkbox("Show clock & weather icon", bgFx.showClock) then
                state.showClock = bgFx.showClock[0]
                configData.main.showClock = state.showClock and 1 or 0
                bgFx.dirty = true
            end

            if imgui.Checkbox("Zone name banner (slides in when you enter a district)", ZB.buf) then
                state.banner = ZB.buf[0]
                configData.main.banner = state.banner and 1 or 0
                bgFx.dirty = true
            end

            imgui.Separator()

            imgui.TextColored(V4(0.2, 0.8, 1.0, 1.0), "GLOW SETTINGS")
            if imgui.Checkbox("Enable Glow Effects", bgFx.glowEnabled) then
                cfgGlow.enabled = bgFx.glowEnabled[0] and 1 or 0
                bgFx.dirty = true
            end

            imgui.PushItemWidth(250)
            if imgui.SliderFloat("Glow Intensity", bgFx.glowIntensity, 0.0, 2.5, "%.2f") then
                cfgGlow.intensity = bgFx.glowIntensity[0]
                bgFx.dirty = true
            end

            if imgui.Checkbox("Use Custom Glow Color", bgFx.glowCustom) then
                cfgGlow.useCustom = bgFx.glowCustom[0] and 1 or 0
                bgFx.dirty = true
            end

            if bgFx.glowCustom[0] then
                if imgui.ColorEdit3("Glow Color##picker", bgFx.glowColor) then
                    cfgGlow.r = bgFx.glowColor[0]
                    cfgGlow.g = bgFx.glowColor[1]
                    cfgGlow.b = bgFx.glowColor[2]
                    bgFx.dirty = true
                end
            end
            imgui.PopItemWidth()

            imgui.Separator()

            imgui.TextColored(V4(0.2, 0.8, 1.0, 1.0), "BACKGROUND SETTINGS")
            if imgui.Checkbox("Show custom background", bgFx.enabled) then
                cfgBg.enabled = bgFx.enabled[0] and 1 or 0
                bgFx.dirty = true
            end

            imgui.Text("Image File (moonloader/resource/chatbg/):")
            if bgFx.arr then
                imgui.PushItemWidth(250)
                if imgui.Combo("##zonebg_img", bgFx.sel, bgFx.arr, #bgFx.names) then
                    cfgBg.image = (bgFx.sel[0] == 0) and "" or bgFx.names[bgFx.sel[0] + 1]
                    bgFx.dirty = true
                end
                imgui.PopItemWidth()
                imgui.SameLine()
                if imgui.Button("Refresh") then bgFx.scan() end
            end

            imgui.PushItemWidth(250)
            if imgui.SliderFloat("Image Opacity", bgFx.opacity, 0.0, 1.0, "%.2f") then
                cfgBg.opacity = bgFx.opacity[0]
                bgFx.dirty = true
            end
            imgui.PopItemWidth()

            imgui.Separator()

            if imgui.Button("Save & Close", V2(-1, 0)) then bgFx.open[0] = false end
        end
        imgui.End()
        M.themePop()

        if bgFx.dirty then
            bgFx.dirty = false
            refreshGlow()
            refreshBg()
            scheduleSave()
        end
    end)

    ---------------------------------------------------
    -- MAIN LOOP
    ---------------------------------------------------
    function M.box.init()
        bgFx.scan()

        sampRegisterChatCommand("zonebg", function()
            bgFx.open[0] = not bgFx.open[0]
        end)

        sampRegisterChatCommand("editbox", function()
            state.editMode = not state.editMode
            if not state.editMode then saveNow() end
            local status = state.editMode and "{00FF00}ENABLED{FFFFFF} (Click & Drag HUD)" or "{FF0000}DISABLED{FFFFFF} (Saved)"
            sampAddChatMessage("[Zone HUD] Edit mode " .. status, -1)
        end)

        sampRegisterChatCommand("zonehud", function()
            state.enabled = not state.enabled
            configData.main.hudOn = state.enabled and 1 or 0
            saveNow()
            sampAddChatMessage("[Zone HUD] " .. (state.enabled and "{00FF00}ON" or "{FF0000}OFF"), -1)
        end)

        sampRegisterChatCommand("boxsize", function(arg)
            local v = tonumber(arg)
            if not v then
                sampAddChatMessage(string.format("[Zone HUD] Size: %.2fx  |  Usage: /boxsize 0.5 - 2.5", state.size), -1)
                return
            end
            state.size = clamp(v, 0.5, 2.5)
            bgFx.size[0] = state.size
            configData.main.size = state.size
            saveNow()
            sampAddChatMessage(string.format("[Zone HUD] Size set to %.2fx", state.size), -1)
        end)

        local function toggleCenter()
            state.autoCenter = not state.autoCenter
            configData.main.autoCenter = state.autoCenter and 1 or 0
            saveNow()
            sampAddChatMessage("[Zone HUD] Auto center " .. (state.autoCenter and "{00FF00}ON{FFFFFF} (centred on the radar HUD, sits above it)" or "{FF0000}OFF{FFFFFF}"), -1)
        end
        sampRegisterChatCommand("boxcenter", toggleCenter)
        sampRegisterChatCommand("centerbox", toggleCenter)

        sampRegisterChatCommand("hudreset", function()
            state.size = 1.0
            bgFx.size[0] = 1.0
            configData.main.size = 1.0
            configData.main.posX, configData.main.posY = -1, -1
            state.posX, state.posY = -1, -1
            saveNow()
            sampAddChatMessage("[Zone HUD] Position and size reset to default.", -1)
        end)

        -- ===== HUD MENU: page for moonloader\lib\hudmenu.lua  (open with /hudmenu) =====
        local okHM, errHM = pcall(function()
            local hm = require 'hudmenu'
            local function applyAll() refreshGlow(); refreshBg(); scheduleSave() end
            local function g() return configData.glow end
            hm.register{
                id = 'zone', title = 'Zone HUD', icon = 0xF3C5, order = 15,
                sub = 'Street, district, compass, clock and weather box.',
                options = {
                    { type = 'toggle', key = 'enabled', label = 'Show Zone HUD', desc = 'Turn the whole street / district / clock box off or on.', icon = 0xF06E,
                      get = function() return state.enabled end,
                      set = function(v) state.enabled = v; configData.main.hudOn = v and 1 or 0; applyAll() end },
                    { type = 'slider', key = 'size', label = 'Size', min = 0.5, max = 2.5, fmt = '%.2fx', icon = 0xF065,
                      get = function() return state.size end,
                      set = function(v) state.size = v; bgFx.size[0] = v; configData.main.size = v; applyAll() end },
                    { type = 'toggle', key = 'clock', label = 'Clock & weather', desc = 'Time and weather icon on the right.', icon = 0xF017,
                      get = function() return state.showClock end,
                      set = function(v) state.showClock = v; bgFx.showClock[0] = v; configData.main.showClock = v and 1 or 0; applyAll() end },
                    { type = 'toggle', key = 'center', label = 'Center above the radar', desc = 'Sit centered right above the minimap.', icon = 0xF037,
                      get = function() return state.autoCenter end,
                      set = function(v) state.autoCenter = v; configData.main.autoCenter = v and 1 or 0; applyAll() end },
                    { type = 'toggle', key = 'zoneBanner', label = 'Zone name banner', desc = 'The district name slides in and fades out when you enter a new area.', icon = 0xF3C5,
                      get = function() return state.banner end,
                      set = function(v) state.banner = v; ZB.buf[0] = v; configData.main.banner = v and 1 or 0; applyAll() end },
                    { type = 'section', label = 'Glow' },
                    { type = 'toggle', key = 'glow', label = 'Glow effect', icon = 0xF0EB,
                      get = function() return IsTrue(g().enabled) end,
                      set = function(v) g().enabled = v and 1 or 0; bgFx.glowEnabled[0] = v; applyAll() end },
                    { type = 'slider', key = 'glowInt', label = 'Glow intensity', min = 0, max = 2.5, fmt = '%.2f', icon = 0xF185,
                      when = function() return IsTrue(g().enabled) end,
                      get = function() return tonumber(g().intensity) or 1.0 end,
                      set = function(v) g().intensity = v; bgFx.glowIntensity[0] = v; applyAll() end },
                    { type = 'toggle', key = 'glowCustom', label = 'Custom glow colour', icon = 0xF53F,
                      when = function() return IsTrue(g().enabled) end,
                      get = function() return IsTrue(g().useCustom) end,
                      set = function(v) g().useCustom = v and 1 or 0; bgFx.glowCustom[0] = v; applyAll() end },
                    { type = 'color', key = 'glowColor', label = 'Glow colour', icon = 0xF53F,
                      when = function() return IsTrue(g().enabled) and IsTrue(g().useCustom) end,
                      get = function() return { tonumber(g().r) or 0.2, tonumber(g().g) or 0.8, tonumber(g().b) or 1.0 } end,
                      set = function(c)
                          g().r, g().g, g().b = c[1], c[2], c[3]
                          bgFx.glowColor[0], bgFx.glowColor[1], bgFx.glowColor[2] = c[1], c[2], c[3]
                          applyAll()
                      end },
                    { type = 'section', label = 'Background' },
                    { type = 'toggle', key = 'bg', label = 'Custom background image', desc = 'Pick the image with /zonebg.', icon = 0xF03E,
                      get = function() return IsTrue(configData.bg.enabled) end,
                      set = function(v) configData.bg.enabled = v and 1 or 0; bgFx.enabled[0] = v; applyAll() end },
                    { type = 'slider', key = 'bgOpacity', label = 'Image opacity', min = 0, max = 1, fmt = '%.2f', icon = 0xF042,
                      when = function() return IsTrue(configData.bg.enabled) end,
                      get = function() return tonumber(configData.bg.opacity) or 0.6 end,
                      set = function(v) configData.bg.opacity = v; bgFx.opacity[0] = v; applyAll() end },
                    { type = 'section', label = 'Tools' },
                    { type = 'button', key = 'img', label = 'Choose background image', btn = 'Open', icon = 0xF03E,
                      set = function() bgFx.open[0] = true end },
                    { type = 'button', key = 'edit', label = 'Move the box', desc = 'Close this menu, then drag it.', btn = 'Toggle', icon = 0xF0B2,
                      set = function()
                          state.editMode = not state.editMode
                          if not state.editMode then saveNow() end
                          sampAddChatMessage('[Zone HUD] Edit mode ' .. (state.editMode and '{00FF00}ENABLED - close the menu and drag' or '{FF0000}DISABLED'), -1)
                      end },
                },
                onReset = function()
                    state.size = 1.0; bgFx.size[0] = 1.0; configData.main.size = 1.0
                    configData.main.posX, configData.main.posY = -1, -1
                    state.posX, state.posY = -1, -1
                    applyAll()
                end,
            }
        end)
        if not okHM then print('[hudmenu] page failed: ' .. tostring(errHM)) end


    end

    local lx, ly, lz = nil, nil, nil
    function M.box.tick()
        if saveAt and os.clock() >= saveAt then saveNow() end

        if not isPauseMenuActive() then
            local ok, x, y, z = pcall(getCharCoordinates, PLAYER_PED)
            if ok and x then
                -- GTA heading is counter-clockwise; convert to a real compass bearing (0 = N, 90 = E)
                local hd = (360 - floor(getCharHeading(PLAYER_PED))) % 360
                local ci = floor((hd + 22.5) / 45) % 8
                if ci ~= cardinalIdx then cardinalIdx = ci; headingDeg = hd; viewDirty = true end

                -- only redo the zone search when the player actually moved
                if not lx or (x - lx) ^ 2 + (y - ly) ^ 2 > 2.25 or math.abs(z - lz) > 1.0 then
                    lx, ly, lz = x, y, z
                    local newStreet, newDistrict = GetFiveMZone(x, y, z)
                    local newAlt = floor(z * 3.28084)
                    local newPostal = M.box.nearestPostal(x, y)
                    if newPostal ~= state.postal then state.postal = newPostal; viewDirty = true end
                    if newStreet ~= streetName or newDistrict ~= districtName or newAlt ~= altitudeFt then
                        if newDistrict ~= districtName and ZB.seen and state.banner and newDistrict and newDistrict ~= ''
                           and newDistrict ~= 'Unknown' and newDistrict ~= 'San Andreas' and os.clock() - ZB.t0 > 3 then
                            ZB.text, ZB.t0 = string.upper(tostring(newDistrict)), os.clock()      -- new area: start the banner
                        end
                        ZB.seen = true                                                              -- (the very first read after loading is not an 'entering')
                        streetName, districtName, altitudeFt = newStreet, newDistrict, newAlt
                        viewDirty = true
                    end
                end
            end
        end

    end

    -- nearest postal code: optional file moonloader/resource/gps_radar/postals.json  ([{"x":..,"y":..,"code":"147"}, ...] or {"postals":[...]})
    function M.box.loadPostals()
        M.box.postals = false
        local path = getWorkingDirectory() .. "\\resource\\gps_radar\\postals.json"
        if not doesFileExist(path) then return end
        local f = io.open(path, "r")
        if not f then return end
        local txt = f:read("*a")
        f:close()
        local ok, data = pcall(decodeJson, txt)
        if not ok or type(data) ~= "table" then return end
        if type(data.postals) == "table" then data = data.postals end
        local xs, ys, cs, n = {}, {}, {}, 0
        for _, p in ipairs(data) do
            local px, py = tonumber(p.x), tonumber(p.y)
            local code = p.code or p.postal or p.id
            if px and py and code ~= nil then
                n = n + 1
                xs[n], ys[n], cs[n] = px, py, tostring(code)
            end
        end
        if n > 0 then M.box.postals = { x = xs, y = ys, c = cs, n = n } end
    end

    function M.box.nearestPostal(x, y)
        if M.box.postals == nil then M.box.loadPostals() end
        local P = M.box.postals
        if not P then return nil end
        local best, bd = 1, 1e30
        local px, py = P.x, P.y
        for i = 1, P.n do
            local dx, dy = px[i] - x, py[i] - y
            local d = dx * dx + dy * dy
            if d < bd then bd, best = d, i end
        end
        return P.c[best]
    end

    M.box.ARROW = { { 0, -1 }, { 0.8, 0.9 }, { 0, 0.72 }, { -0.8, 0.9 } }
    M.box.ARROW_DEG = -35      -- fixed tilt of the arrow (0 = straight up, negative = toward the left); it never rotates

    function M.box.terminate()
        if saveAt then saveNow() end
    end

    ---------------------------------------------------
    -- RENDER
    ---------------------------------------------------
    -- cached measurements: text sizes are only recomputed when a string / size / resolution actually changes
    local V = {
        resY = 0, size = 0,
        streetStr = "", subtext = "", timeStr = "", timeLabel = "",
        streetW = 0, streetH = 0, subW = 0, subH = 0, markerW = 0,
        labelW = 0, labelH = 0, timeW = 0, timeH = 0,
        w = 0, h = 0, scale = 1,
    }

    local clock = { t = -1, min = -1, day = -1, isDay = true, isCloudy = false, weatherAt = 0 }

    local function measure(font, s)
        if font then imgui.PushFont(font) end
        local sz = imgui.CalcTextSize(s)
        local sx, sy = sz.x, sz.y
        if font then imgui.PopFont() end
        return sx, sy
    end

    local function updateClock()
        local t = os.time()
        if t == clock.t then return end
        clock.t = t
        local now = os.date("!*t", t + 28800)          -- Philippines time, UTC+8
        if now.min ~= clock.min or now.day ~= clock.day then
            clock.min, clock.day = now.min, now.day
            local hour12 = now.hour % 12
            if hour12 == 0 then hour12 = 12 end
            if layout.hour24 then V.timeStr = string.format("%02d:%02d", now.hour, now.min)
            else V.timeStr = string.format("%02d:%02d %s", hour12, now.min, now.hour >= 12 and "PM" or "AM") end
            V.timeLabel = layout.showDate and string.format("%02d.%02d.%04d", now.day, now.month, now.year) or layout.timeLabel
            clock.isDay = (now.hour >= 6 and now.hour < 18)
            viewDirty = true
        end
        -- weather memory read: once per second is plenty
        local ok, weather = pcall(memory.readint16, 0xC81320, false)
        weather = (ok and weather) or 0
        clock.isCloudy = (weather == 4 or weather == 7 or weather == 12 or weather == 15)
    end

    -- the zone box's own fonts / sizes / colors, so the GPS turn banner is drawn exactly like the box (read by MM.navDraw)
    local NAVM = {}
    function M.box.metrics()
        if not (V.scale and V.streetH and boldFont and smallFont) then return nil end
        local m, sc = NAVM, V.scale
        m.scale, m.h, m.rounding, m.pad, m.badge = sc, layout.height * sc, layout.rounding * sc, layout.pad * sc, layout.badge * sc
        m.streetH, m.subH, m.bold, m.small, m.text, m.sub = V.streetH, V.subH, boldFont, smallFont, PC.text, PC.subText
        return m
    end

    local function applyFontScale(scale)
        for _, f in ipairs({ boldFont or false, smallFont or false, timeFont or false, faFont or false }) do
            if f then f.Scale = scale * (fontRatio[f] or 1) end
        end
    end

    local function rebuildView(scale, resX, resY)
        viewDirty = false
        V.scale = scale
        V.streetStr = tostring(streetName)
        local dirName = cardinalNames[cardinalIdx] or "N"
        V.subtext = dirName .. "  \xc2\xb7  " .. (state.postal and ("Postal " .. state.postal) or tostring(districtName))

        V.streetW, V.streetH = measure(boldFont, V.streetStr)
        V.subW, V.subH       = measure(smallFont, V.subtext)
        V.markerW = 0
        V.labelW, V.labelH = measure(smallFont, V.timeLabel)
        V.timeW, V.timeH   = measure(timeFont, V.timeStr)

        local pad = layout.pad * scale
        local iconR = 14 * scale
        local clockW = state.showClock and (layout.timeGap * scale + iconR * 2 + 8 * scale + max(V.labelW, V.timeW) + pad) or pad
        local badgeW = layout.showBadge and (layout.badge * scale + layout.gap * scale) or 0
        local textW = max(V.streetW, V.markerW + V.subW)
        V.w = max(layout.minWidth * scale, pad + badgeW + textW + clockW)
        V.h = layout.height * scale
    end

    -- ===== zone name banner (GTA V style): "NOW ENTERING" + the district name slide in, hold, then fade out =====
    imgui.OnFrame(function()
        return ZB.text ~= nil and state.banner and isSampAvailable() and sampGetGamestate() == 3
            and not SHARED.bigmapOpen and not isPauseMenuActive() and getActiveInterior() == 0
    end, function(self)
        self.HideCursor = true
        local el = os.clock() - ZB.t0
        if el >= ZB.DUR then ZB.text = nil return end
        local io_ = imgui.GetIO()
        local resX, resY = io_.DisplaySize.x, io_.DisplaySize.y
        local scale = max(0.6, resY / 1080.0) * state.size
        local tOut = 0.9
        local pin = clamp(el / 0.55, 0, 1)
        local pout = clamp((el - (ZB.DUR - tOut)) / tOut, 0, 1)
        local ein = 1 - (1 - pin) ^ 3                                   -- slide-in: ease-out
        local alpha = ein * (1 - pout * pout)                           -- fade-out: ease-in
        local slide = (1 - ein) * -36 * scale + pout * pout * 14 * scale
        local r = SHARED.radar
        local cx, baseY
        if r and os.clock() - r.at < 0.5 then
            cx, baseY = r.cx, r.top - 10 * scale
            if state.enabled and state.autoCenter then baseY = baseY - (V.h or 0) - 8 * scale end   -- the zone box sits right above the radar
        else
            cx, baseY = resX * 0.15, resY * 0.62
        end
        local dl = imgui.GetBackgroundDrawList()
        local txt = ZB.text
        local f = boldFont
        local old = f and f.Scale
        if f then f.Scale = old * 1.7; imgui.PushFont(f) end
        local ts = imgui.CalcTextSize(txt)
        local tw, th = ts.x, ts.y
        local x0, y0 = floor(cx - tw / 2 + slide + 0.5), floor(baseY - th - 8 * scale + 0.5)
        dl:AddText(V2(x0 + 2 * scale, y0 + 2 * scale), U32({ 0, 0, 0 }, alpha * 0.55), txt)
        dl:AddText(V2(x0, y0), U32(palette.text, alpha), txt)
        if f then imgui.PopFont(); f.Scale = old end
        local lw = tw * (1 - (1 - clamp((el - 0.12) / 0.7, 0, 1)) ^ 3)    -- thin line grows under the name
        dl:AddRectFilled(V2(x0, y0 + th + 3 * scale), V2(x0 + lw, y0 + th + 3 * scale + max(2, 2 * scale)), U32(palette.text, alpha * 0.85), 1.0)
        if smallFont then
            imgui.PushFont(smallFont)
            local lbl = 'NOW ENTERING'
            local ls = imgui.CalcTextSize(lbl)
            dl:AddText(V2(x0, floor(y0 - ls.y - 2 * scale + 0.5)), U32(palette.text, alpha * 0.7), lbl)
            imgui.PopFont()
        end
    end)

    local connectedAt = nil   -- os.clock() when the game state first became "connected" (3)
    imgui.OnFrame(function()
        -- don't draw while connecting / loading: the radar isn't up yet, so the box would flash in the screen centre
        if not isSampAvailable() or sampGetGamestate() ~= 3 then connectedAt = nil return false end
        connectedAt = connectedAt or os.clock()
        if not state.editMode and os.clock() - connectedAt < 3.0 then return false end   -- short grace after connecting
        return SHARED.radarEnabled ~= false and not SHARED.bigmapOpen and not isPauseMenuActive()   -- keeps running with the box off: the GPS banner reuses its fonts / metrics
            and (state.editMode or getActiveInterior() == 0)   -- hidden inside interiors
    end, function(self)
        InitCustomIcons()

        self.HideCursor = not state.editMode
        self.LockPlayer = state.editMode

        local io_ = imgui.GetIO()
        local resX, resY = io_.DisplaySize.x, io_.DisplaySize.y
        local scale = max(0.6, resY / 1080.0) * state.size

        if V.resY ~= resY or V.size ~= state.size or V.clock ~= state.showClock then
            V.resY, V.size, V.clock = resY, state.size, state.showClock
            applyFontScale(scale)
            viewDirty = true
        end

        updateClock()
        if viewDirty then rebuildView(scale, resX, resY) end

        -- box toggled off: keep the metrics above fresh for the GPS banner, but draw nothing
        if not state.enabled and not state.editMode then return end

        local pad      = layout.pad * scale
        local badge    = layout.badge * scale
        local w, h     = V.w, V.h
        local rounding = layout.rounding * scale

        if state.posX == -1 or state.posY == -1 then
            state.posX = resX * 0.04
            state.posY = resY * 0.58
        end
        if state.autoCenter then                                           -- /boxcenter: centred on the radar, sitting right above it
            local r = SHARED.radar
            if r and os.clock() - r.at < 0.5 then
                state.posX = floor(r.cx - w / 2)
                state.posY = floor(r.top - h - 8 * scale)
            else
                state.posX = floor((resX - w) / 2)                         -- radar hidden: centre on the screen
            end
        end
        state.posX = clamp(state.posX, 5, max(5, resX - w - 5))
        state.posY = clamp(state.posY, 5, max(5, resY - h - 5))

        imgui.SetNextWindowPos(V2(state.posX, state.posY), imgui.Cond.Always)
        imgui.SetNextWindowSize(V2(w, h), imgui.Cond.Always)

        imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, V2(0, 0))
        imgui.PushStyleVarFloat(imgui.StyleVar.WindowBorderSize, 0.0)

        local flags = imgui.WindowFlags.NoDecoration + imgui.WindowFlags.NoBackground + imgui.WindowFlags.NoSavedSettings
        if not state.editMode then
            flags = flags + imgui.WindowFlags.NoInputs + imgui.WindowFlags.NoFocusOnAppearing
        end

        -- End() must always be called, even if Begin() returned false
        if imgui.Begin("FiveM_HUD_Zone", nil, flags) then
            local dl = imgui.GetWindowDrawList()
            dl:PushClipRectFullScreen()
            local x, y = state.posX, state.posY

            local cardGlowColor = glow.useCustom and glow.color or palette.shadow
            DrawRectGlow(dl, x, y, x + w, y + h, cardGlowColor, rounding, 6, 0.35)

            -- Background and borders
            dl:AddRectFilled(V2(x, y), V2(x + w, y + h), PC.bg, rounding)
            bgFx.draw(dl, x, y, w, h, rounding)
            dl:AddLine(V2(x + rounding, y + 1), V2(x + w - rounding, y + 1), PC.highlight, 1.0)
            dl:AddRect(V2(x, y), V2(x + w, y + h), PC.border, rounding, 15, 1.0)

            ---------------------------------------------------
            -- DIRECTION BADGE
            ---------------------------------------------------
            local tx = x + pad
            if layout.showBadge then
                local br = badge / 2
                local bcx, bcy = x + pad + br, y + h / 2
                dl:AddCircleFilled(V2(bcx, bcy), br, U32(palette.text, 0.07), 32)                    -- soft disc
                dl:AddCircle(V2(bcx, bcy), br - 0.5, U32(palette.text, 0.40), 32, 1.3 * scale)         -- thin ring
                -- navigation arrow pointing where the player is heading (compass bearing, up = north)
                local ang = math.rad(M.box.ARROW_DEG)           -- static arrow, fixed tilt, never rotates
                local sn, cs_ = math.sin(ang), math.cos(ang)
                local ar = br * 0.42
                local A = M.box.ARROW
                local P1, P2, P3, P4
                for i = 1, 4 do
                    local qx, qy = A[i][1], A[i][2]
                    local pt = V2(bcx + (qx * cs_ - qy * sn) * ar, bcy + (qx * sn + qy * cs_) * ar)
                    if i == 1 then P1 = pt elseif i == 2 then P2 = pt elseif i == 3 then P3 = pt else P4 = pt end
                end
                local acol = U32(palette.text, 1.0)
                dl:AddTriangleFilled(P1, P2, P3, acol)
                dl:AddTriangleFilled(P1, P3, P4, acol)
                -- soften the corners: thin outline in the same color + round caps on the three outer points
                local rt = 2.0 * scale
                dl:AddLine(P1, P2, acol, rt); dl:AddLine(P2, P3, acol, rt); dl:AddLine(P3, P4, acol, rt); dl:AddLine(P4, P1, acol, rt)
                dl:AddCircleFilled(P1, rt / 2, acol, 8); dl:AddCircleFilled(P2, rt / 2, acol, 8); dl:AddCircleFilled(P4, rt / 2, acol, 8)
                tx = bcx + br + layout.gap * scale
            end

            ---------------------------------------------------
            -- STREET & DISTRICT
            ---------------------------------------------------
            local lineGap = 3 * scale
            local top = y + (h - (V.streetH + V.subH + lineGap)) / 2
            local sy = top + V.streetH / 2
            local dy = top + V.streetH + lineGap + V.subH / 2

            if boldFont then imgui.PushFont(boldFont) end
            dl:AddText(V2(floor(tx + 0.5), floor(sy - V.streetH / 2 + 0.5)), PC.text, V.streetStr)
            if boldFont then imgui.PopFont() end

            if smallFont then imgui.PushFont(smallFont) end
            dl:AddText(V2(floor(tx + V.markerW + 0.5), floor(dy - V.subH / 2 + 0.5)), PC.subText, V.subtext)
            if smallFont then imgui.PopFont() end

            ---------------------------------------------------
            -- CLOCK & ANIMATED CELESTIAL ICON (SUN / MOON)
            ---------------------------------------------------
            if state.showClock then
                local iconR = 14 * scale
                local clockBlockW = max(V.labelW, V.timeW)
                local iconCx = x + w - pad - clockBlockW - 8 * scale - iconR
                local iconCy = y + h / 2

                local currTime = os.clock()
                local blinkAlpha = 0.55 + 0.45 * sin(currTime * 3.5)

                local isDay = clock.isDay
                local isCloudy = clock.isCloudy
                local iconCol = isDay and (isCloudy and palette.cloudyColor or palette.sunColor) or palette.moonColor

                local customTex, faGlyph
                if not isDay then
                    customTex, faGlyph = iconTextures.moon, ICON_MOON
                elseif isCloudy then
                    customTex, faGlyph = iconTextures.cloudy_sun or iconTextures.sun, ICON_CLOUD_SUN
                else
                    customTex, faGlyph = iconTextures.sun, ICON_SUN
                end

                local iconAlpha = 0.85 + (0.15 * blinkAlpha)
                if customTex then
                    local sz = iconR * 1.2
                    dl:AddImage(customTex, V2(iconCx - sz, iconCy - sz), V2(iconCx + sz, iconCy + sz),
                        V2(0, 0), V2(1, 1), U32(iconCol, iconAlpha))
                elseif faFont then
                    imgui.PushFont(faFont)
                    local gs = imgui.CalcTextSize(faGlyph)
                    dl:AddText(V2(iconCx - gs.x / 2, iconCy - gs.y / 2), U32(iconCol, iconAlpha), faGlyph)
                    imgui.PopFont()
                end

                -- Date & Time text
                local ctop = y + (h - (V.labelH + V.timeH + lineGap)) / 2
                local ly_ = ctop + V.labelH / 2
                local ty_ = ctop + V.labelH + lineGap + V.timeH / 2
                local clockRight = x + w - pad

                if smallFont then imgui.PushFont(smallFont) end
                dl:AddText(V2(clockRight - V.labelW, ly_ - V.labelH / 2), PC.subText, V.timeLabel)
                if smallFont then imgui.PopFont() end

                if timeFont then imgui.PushFont(timeFont) end
                dl:AddText(V2(clockRight - V.timeW, ty_ - V.timeH / 2), PC.text, V.timeStr)
                if timeFont then imgui.PopFont() end
            end

            ---------------------------------------------------
            -- EDIT MODE
            ---------------------------------------------------
            if state.editMode then
                imgui.SetCursorPos(V2(0, 0))
                imgui.InvisibleButton("##hud_drag_area", V2(w, h))
                if imgui.IsItemActive() and imgui.IsMouseDragging(0) then
                    local delta = imgui.GetMouseDragDelta(0)
                    if not state.autoCenter then
                        state.posX = state.posX + delta.x
                        state.posY = state.posY + delta.y
                    end
                    imgui.ResetMouseDragDelta(0)
                end
                if imgui.IsItemDeactivated() then
                    configData.main.posX, configData.main.posY = state.posX, state.posY
                    scheduleSave()
                end

                -- mouse wheel over the HUD = resize
                if imgui.IsWindowHovered() and io_.MouseWheel ~= 0 then
                    state.size = clamp(state.size + io_.MouseWheel * 0.05, 0.5, 2.5)
                    bgFx.size[0] = state.size
                    configData.main.size = state.size
                    scheduleSave()
                end

                -- bottom-right corner handle = drag to resize
                local hs_ = 16 * scale
                imgui.SetCursorPos(V2(w - hs_, h - hs_))
                imgui.InvisibleButton("##hud_resize_handle", V2(hs_, hs_))
                local handleActive = imgui.IsItemActive()
                if handleActive and imgui.IsMouseDragging(0) then
                    local delta = imgui.GetMouseDragDelta(0)
                    state.size = clamp(state.size * (w + delta.x) / w, 0.5, 2.5)
                    bgFx.size[0] = state.size
                    configData.main.size = state.size
                    imgui.ResetMouseDragDelta(0)
                end
                if imgui.IsItemDeactivated() then scheduleSave() end
                local hc = (handleActive or imgui.IsItemHovered()) and palette.editBorder or palette.subText
                dl:AddTriangleFilled(
                    V2(x + w - 3, y + h - hs_ * 0.7),
                    V2(x + w - 3, y + h - 3),
                    V2(x + w - hs_ * 0.7, y + h - 3),
                    U32(hc, 0.9)
                )

                local pulse = 0.55 + 0.45 * sin(os.clock() * 4)
                dl:AddRect(V2(x - 2, y - 2), V2(x + w + 2, y + h + 2), U32(palette.editBorder, pulse), rounding + 2, 15, 1.6)

                local hint = "DRAG TO MOVE | CORNER / WHEEL = RESIZE | /boxcenter = center on radar | /editbox to lock"
                local hw_, hh_ = measure(smallFont, hint)
                if smallFont then imgui.PushFont(smallFont) end
                dl:AddText(V2(x + w / 2 - hw_ / 2, y - hh_ - 6 * scale), U32(palette.editBorder), hint)
                if smallFont then imgui.PopFont() end
            end

            dl:PopClipRect()
        end
        imgui.End()

        imgui.PopStyleVar(2)
    end)
end

-- =====================================================================================
--  MAIN
-- =====================================================================================
function main()
    if not isSampLoaded() or not isSampfuncsLoaded() then return end
    while not isSampAvailable() do wait(100) end

    M.box.init()
    M.gps.init()          -- loads the road nodes in small slices (uses wait)

    local nextBox = 0
    while true do
        wait(0)
        M.gps.tick()
        local now = os.clock()
        if now >= nextBox then          -- zone HUD only needs ~10 updates per second
            nextBox = now + 0.1
            M.box.tick()
        end
    end
end

function onScriptTerminate(s, quit)
    if s == thisScript() then
        M.gps.terminate()
        M.box.terminate()
    end
end