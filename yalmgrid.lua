addon.name    = 'yalmgrid';
addon.author  = 'budd';
addon.version = '1.0';
addon.desc    = 'Draws a world-space yalm grid on the ground around your character.';
addon.link    = 'https://github.com/buddorz/ffxi-ashita-yalmgrid';

require('common');
local chat     = require('chat');
local d3d      = require('d3d8');
local ffi      = require('ffi');
local imgui    = require('imgui');
local settings = require('settings');
local explore  = require('explore');
local mapview  = require('mapview');

local C       = ffi.C;
local d3d8dev = d3d.get_device();

-- Largest grid radius, in yalms. LandSandBoat renders entities out to 50 yalms
-- (ENTITY_RENDER_DISTANCE in src/map/zone_entities.cpp); 20 keeps the grid to
-- the area that matters most around you.
local MAX_RADIUS = 20;

--[[
    How it works:
    The grid is built in world units (1 yalm = 1 world unit, the same unit the
    server uses for distance checks). Each frame the game's view and projection
    matrices are read from the D3D8 device and every grid segment is projected
    to the screen. Camera distance, zoom and rotation are therefore handled by
    the game's own camera: zoom out and the cells shrink, rotate and the grid
    turns with the ground.
--]]

local default_settings = T{
    visible       = true,
    cell_size     = 10,     -- yalms per grid cell
    radius        = 20,     -- yalms from the player the grid reaches (max MAX_RADIUS)
    anchor_world  = true,   -- true: lines on fixed world multiples of cell_size; false: centred on you
    fade          = true,   -- fade lines toward the edge of the radius
    show_lines    = true,
    show_rings    = true,   -- range rings at every cell_size around you
    height_offset = 0.0,    -- raise (+) or lower (-) the grid, in yalms
    thickness     = 1.5,
    color_lines   = T{ 1.0, 1.0, 1.0, 0.35 },
    color_rings   = T{ 0.3, 0.8, 1.0, 0.60 },

    -- Explored map
    track          = true,  -- record the cells you walk through
    map_visible    = false,
    map_follow     = true,  -- keep the map centred on you
    map_grid       = true,
    map_alpha      = 1.0,   -- map image opacity
    map_zoom       = 0,     -- saved map zoom (0 = fit the map to the window)
    map_cx         = 0,     -- saved map centre, used when not following...
    map_cy         = 0,
    map_view_key   = '',    -- ...and only on the zone/floor it was saved on
    color_explored = T{ 0.2, 0.9, 0.4, 0.35 },
    color_map_grid = T{ 1.0, 1.0, 1.0, 0.15 },
    color_current  = T{ 1.0, 0.9, 0.2, 0.90 },
};

local s           = settings.load(default_settings);
local show_config = { false };

settings.register('settings', 'settings_update', function (e)
    if (e ~= nil) then
        s = e;
    end
    settings.save();
end);

-- Cell size as a whole number of yalms, shared by the world grid and the map,
-- so grid lines and explored cells always line up.
local function cell_size()
    return math.max(1, math.floor(s.cell_size + 0.5));
end

------------------------------------------------------------------------------
-- Projection
------------------------------------------------------------------------------

local vp = {};              -- view * projection, plain Lua numbers
local vpX, vpY, vpW, vpH = 0, 0, 0, 0;
local NEAR_W = 0.05;        -- clip anything closer to (or behind) the camera than this

local function update_matrices()
    local r1, view = d3d8dev:GetTransform(C.D3DTS_VIEW);
    local r2, proj = d3d8dev:GetTransform(C.D3DTS_PROJECTION);
    local r3, port = d3d8dev:GetViewport();
    if (r1 ~= C.S_OK or r2 ~= C.S_OK or r3 ~= C.S_OK or view == nil or proj == nil or port == nil) then
        return nil;
    end

    local a, b = view, proj;
    vp._11 = a._11 * b._11 + a._12 * b._21 + a._13 * b._31 + a._14 * b._41;
    vp._12 = a._11 * b._12 + a._12 * b._22 + a._13 * b._32 + a._14 * b._42;
    vp._14 = a._11 * b._14 + a._12 * b._24 + a._13 * b._34 + a._14 * b._44;
    vp._21 = a._21 * b._11 + a._22 * b._21 + a._23 * b._31 + a._24 * b._41;
    vp._22 = a._21 * b._12 + a._22 * b._22 + a._23 * b._32 + a._24 * b._42;
    vp._24 = a._21 * b._14 + a._22 * b._24 + a._23 * b._34 + a._24 * b._44;
    vp._31 = a._31 * b._11 + a._32 * b._21 + a._33 * b._31 + a._34 * b._41;
    vp._32 = a._31 * b._12 + a._32 * b._22 + a._33 * b._32 + a._34 * b._42;
    vp._34 = a._31 * b._14 + a._32 * b._24 + a._33 * b._34 + a._34 * b._44;
    vp._41 = a._41 * b._11 + a._42 * b._21 + a._43 * b._31 + a._44 * b._41;
    vp._42 = a._41 * b._12 + a._42 * b._22 + a._43 * b._32 + a._44 * b._42;
    vp._44 = a._41 * b._14 + a._42 * b._24 + a._43 * b._34 + a._44 * b._44;

    vpX, vpY, vpW, vpH = port.X, port.Y, port.Width, port.Height;

    -- Camera world position (inverse of the view matrix's rigid transform).
    local cx = -(a._41 * a._11 + a._42 * a._12 + a._43 * a._13);
    local cy = -(a._41 * a._21 + a._42 * a._22 + a._43 * a._23);
    local cz = -(a._41 * a._31 + a._42 * a._32 + a._43 * a._33);
    return cx, cy, cz;
end

-- Projects a world-space segment and draws it, clipping at the camera so that
-- points behind it do not flip across the screen.
local function draw_segment(dl, ax, ay, az, bx, by, bz, col, thick)
    local x1 = vp._11 * ax + vp._21 * ay + vp._31 * az + vp._41;
    local y1 = vp._12 * ax + vp._22 * ay + vp._32 * az + vp._42;
    local w1 = vp._14 * ax + vp._24 * ay + vp._34 * az + vp._44;
    local x2 = vp._11 * bx + vp._21 * by + vp._31 * bz + vp._41;
    local y2 = vp._12 * bx + vp._22 * by + vp._32 * bz + vp._42;
    local w2 = vp._14 * bx + vp._24 * by + vp._34 * bz + vp._44;

    if (w1 < NEAR_W and w2 < NEAR_W) then return; end
    if (w1 < NEAR_W) then
        local t = (NEAR_W - w1) / (w2 - w1);
        x1, y1, w1 = x1 + (x2 - x1) * t, y1 + (y2 - y1) * t, NEAR_W;
    elseif (w2 < NEAR_W) then
        local t = (NEAR_W - w2) / (w1 - w2);
        x2, y2, w2 = x2 + (x1 - x2) * t, y2 + (y1 - y2) * t, NEAR_W;
    end

    -- Both ends off the same side of the screen: nothing to draw.
    if ((x1 > w1 and x2 > w2) or (x1 < -w1 and x2 < -w2) or
        (y1 > w1 and y2 > w2) or (y1 < -w1 and y2 < -w2)) then
        return;
    end

    dl:AddLine(
        { vpX + (x1 / w1 + 1) * 0.5 * vpW, vpY + (1 - y1 / w1) * 0.5 * vpH },
        { vpX + (x2 / w2 + 1) * 0.5 * vpW, vpY + (1 - y2 / w2) * 0.5 * vpH },
        col, thick);
end

------------------------------------------------------------------------------
-- Player position
------------------------------------------------------------------------------

-- Returns the player's render position in D3D world axes (x, up, z).
local function get_player_pos()
    local mm    = AshitaCore:GetMemoryManager();
    local index = mm:GetParty():GetMemberTargetIndex(0);
    if (index == nil or index == 0) then return nil; end

    local entity = mm:GetEntity();
    local actor  = entity:GetActorPointer(index);
    if (actor ~= nil and actor ~= 0) then
        -- Same offsets the targetlines addon uses: x, height (feet), z.
        return ashita.memory.read_float(actor + 0x678),
               ashita.memory.read_float(actor + 0x67C),
               ashita.memory.read_float(actor + 0x680);
    end
    return nil;
end

------------------------------------------------------------------------------
-- Drawing
------------------------------------------------------------------------------

local function faded(color, d, radius)
    local a = color[4];
    if (s.fade) then
        local start = radius * 0.6;
        if (d > start) then
            a = a * math.max(0, 1 - (d - start) / (radius - start));
        end
    end
    return imgui.GetColorU32({ color[1], color[2], color[3], a });
end

-- Draws the lines x = c (or z = c when swap) clipped to the circle of `radius`.
local function draw_grid_line(dl, c, px, py, pz, radius, seg, swap)
    local off = swap and (c - pz) or (c - px);
    local half = radius * radius - off * off;
    if (half <= 0) then return; end
    half = math.sqrt(half);

    local centre = swap and px or pz;
    local n      = math.max(1, math.ceil((2 * half) / seg));
    local step   = (2 * half) / n;
    local thick  = s.thickness;

    for i = 0, n - 1 do
        local t0 = centre - half + i * step;
        local t1 = t0 + step;
        local tm = (t0 + t1) * 0.5 - centre;
        local col = faded(s.color_lines, math.sqrt(off * off + tm * tm), radius);
        if (swap) then
            draw_segment(dl, t0, py, c, t1, py, c, col, thick);
        else
            draw_segment(dl, c, py, t0, c, py, t1, col, thick);
        end
    end
end

local function draw_rings(dl, px, py, pz, radius)
    local cell = cell_size();
    local col  = imgui.GetColorU32(s.color_rings);
    local k = 1;
    while (k * cell <= radius + 0.001) do
        local r = k * cell;
        local n = math.max(32, math.floor(r * 2));
        local lx, lz = px + r, pz;
        for i = 1, n do
            local ang = (i / n) * math.pi * 2;
            local nx, nz = px + math.cos(ang) * r, pz + math.sin(ang) * r;
            draw_segment(dl, lx, py, lz, nx, py, nz, col, s.thickness + 0.5);
            lx, lz = nx, nz;
        end
        k = k + 1;
    end
end

local function draw_world_grid()
    local px, py, pz = get_player_pos();
    if (px == nil) then return; end

    if (update_matrices() == nil or vpW <= 0 or vpH <= 0) then return; end

    local radius = math.min(s.radius, MAX_RADIUS);
    if (radius <= 0) then return; end

    -- FFXI's world "up" is -y, so a positive offset lifts the grid.
    py = py - s.height_offset;

    local dl   = imgui.GetBackgroundDrawList();
    local cell = cell_size();
    local seg  = math.max(1, radius / 30);   -- segment length, for smooth fading

    if (s.show_lines) then
        local ox, oz = 0, 0;
        if (not s.anchor_world) then
            ox, oz = px % cell, pz % cell;   -- shift lines so one passes through you
        end
        local x0 = math.ceil((px - radius - ox) / cell) * cell + ox;
        local z0 = math.ceil((pz - radius - oz) / cell) * cell + oz;
        local x = x0;
        while (x <= px + radius) do
            draw_grid_line(dl, x, px, py, pz, radius, seg, false);
            x = x + cell;
        end
        local z = z0;
        while (z <= pz + radius) do
            draw_grid_line(dl, z, px, py, pz, radius, seg, true);
            z = z + cell;
        end
    end

    if (s.show_rings) then
        draw_rings(dl, px, py, pz, radius);
    end
end

------------------------------------------------------------------------------
-- Config window
------------------------------------------------------------------------------

local function checkbox(label, key)
    local v = { s[key] };
    if (imgui.Checkbox(label, v)) then s[key] = v[1]; settings.save(); end
end

local function slider_float(label, key, lo, hi, fmt)
    local v = { s[key] };
    if (imgui.SliderFloat(label, v, lo, hi, fmt or '%.1f')) then s[key] = v[1]; settings.save(); end
end

local function color(label, key)
    local c = s[key];
    local v = { c[1], c[2], c[3], c[4] };
    if (imgui.ColorEdit4(label, v)) then s[key] = T{ v[1], v[2], v[3], v[4] }; settings.save(); end
end

local function render_config()
    if (not show_config[1]) then return; end
    if (imgui.Begin('yalmgrid', show_config, ImGuiWindowFlags_AlwaysAutoResize)) then
        checkbox('Enabled', 'visible');
        imgui.Separator();
        slider_float('Cell size (yalms)', 'cell_size', 1, 50, '%.0f');
        slider_float('Radius (yalms)', 'radius', 5, MAX_RADIUS, '%.0f');
        imgui.Separator();
        checkbox('Snap lines to world (off = centred on you)', 'anchor_world');
        checkbox('Grid lines', 'show_lines');
        checkbox('Range rings', 'show_rings');
        checkbox('Fade toward edge', 'fade');
        slider_float('Height offset', 'height_offset', -5, 5);
        slider_float('Thickness', 'thickness', 0.5, 5);
        color('Line color', 'color_lines');
        color('Ring color', 'color_rings');

        imgui.Separator();
        imgui.Text('Explored map');
        checkbox('Show map window', 'map_visible');
        checkbox('Record explored cells', 'track');
        checkbox('Grid on map', 'map_grid');
        slider_float('Map opacity (image + explored)', 'map_alpha', 0, 1, '%.2f');
        color('Explored color', 'color_explored');
        color('Map grid color', 'color_map_grid');
        color('Current cell color', 'color_current');
    end
    imgui.End();
end

------------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------------

ashita.events.register('load', 'yalmgrid_load_cb', function ()
    local ok, err = mapview.init();
    if (not ok) then
        print(chat.header(addon.name):append(chat.warning(err)));
    end
end);

ashita.events.register('unload', 'yalmgrid_unload_cb', function ()
    explore.save_all();
    settings.save();    -- catches a zoom/pan change made in the last second
end);

ashita.events.register('d3d_present', 'yalmgrid_present_cb', function ()
    render_config();

    -- Explored-cell tracking runs whether or not the map window is open.
    local zone, floor, x, y, _, heading, settled = mapview.poll();
    if (zone ~= nil) then
        -- 'settled' skips the first seconds after zoning, while the position may still be stale.
        explore.update(zone, floor, x, y, s.track and settled, cell_size());
        if (s.map_visible) then
            mapview.draw(s, cell_size(), x, y, heading);
        end
    else
        -- No player (logged out, character select): still lets explore notice the
        -- character going away and write any waiting samples.
        explore.update(nil, nil, 0, 0, false);
    end
    if (mapview.changed) then
        mapview.changed = false;
        settings.save();
    end

    if (s.visible) then
        draw_world_grid();
    end
end);

local function msg(text)
    print(chat.header(addon.name):append(chat.message(text)));
end

ashita.events.register('command', 'yalmgrid_command_cb', function (e)
    local args = e.command:args();
    if (#args == 0 or (args[1]:lower() ~= '/yalmgrid' and args[1]:lower() ~= '/ygrid')) then
        return;
    end
    e.blocked = true;

    local sub = args[2] and args[2]:lower() or nil;
    local num = tonumber(args[3]);

    if (sub == nil) then
        s.visible = not s.visible;
        msg('Grid ' .. (s.visible and 'shown.' or 'hidden.'));
    elseif (sub == 'config') then
        show_config[1] = not show_config[1];
        return;
    elseif (sub == 'size' and num and num > 0) then
        s.cell_size = num;
        msg(string.format('Cell size set to %g yalms.', num));
    elseif (sub == 'radius' and num and num > 0) then
        s.radius = math.min(num, MAX_RADIUS);
        msg(string.format('Radius set to %g yalms.', num));
    elseif (sub == 'anchor' and (args[3] == 'world' or args[3] == 'player')) then
        s.anchor_world = (args[3] == 'world');
        msg('Grid anchored to ' .. args[3] .. '.');
    elseif (sub == 'rings') then
        s.show_rings = not s.show_rings;
        msg('Range rings ' .. (s.show_rings and 'on.' or 'off.'));
    elseif (sub == 'map') then
        s.map_visible = not s.map_visible;
    elseif (sub == 'track') then
        s.track = not s.track;
        msg('Recording explored cells ' .. (s.track and 'on.' or 'off.'));
    else
        msg('/yalmgrid                - toggle the grid');
        msg('/yalmgrid config         - open the settings window');
        msg('/yalmgrid size <yalms>   - cell size (default 10)');
        msg('/yalmgrid radius <yalms> - grid radius (default 20, max 20)');
        msg('/yalmgrid anchor world|player');
        msg('/yalmgrid rings          - toggle range rings');
        msg('/yalmgrid map            - toggle the explored map window');
        msg('/yalmgrid track          - toggle recording explored cells');
        return;
    end
    settings.save();
end);
