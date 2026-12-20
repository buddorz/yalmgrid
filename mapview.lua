--[[
    mapview.lua - resizable map window that shades the cells you have explored.

    The zone map image and its world alignment are read from the game itself by
    maploader.lua. If the map can't be found for a zone, cells are drawn on a
    blank canvas instead.
--]]

local imgui     = require('imgui');
local explore   = require('explore');
local maploader = require('maploader');

local mv = {};

local loader_ok  = false;
local status_msg = nil;     -- shown in the window when the map can't be used

------------------------------------------------------------------------------
-- Current map state
------------------------------------------------------------------------------

-- The map transform is linear: tex = (x * ax + bx, y * ay + by), in texture pixels.
local cur = {
    zone = 0, floor = 0,
    loaded_key = nil,       -- 'zone_floor' of the loaded map (or attempt)
    tex = nil, tex_ptr = nil,
    tex_w = 2048, tex_h = 2048,
    ax = 1, bx = 1024, ay = -1, by = 1024,  -- blank canvas: 1 px per yalm around 0,0
    has_map = false,
    need_fit = true,
};
mv.cur = cur;

local view = { zoom = 1, cx = 1024, cy = 1024 };   -- cx, cy: texture point at canvas centre

local function set_blank()
    cur.tex, cur.tex_ptr, cur.has_map = nil, nil, false;
    cur.tex_w, cur.tex_h = 2048, 2048;
    cur.ax, cur.bx, cur.ay, cur.by = 1, 1024, -1, 1024;
end

local function load_map(zone, floor)
    cur.loaded_key = zone .. '_' .. floor;
    cur.need_fit = true;
    if (not loader_ok) then set_blank(); return; end

    local ok, m, why = pcall(maploader.load, zone, floor);
    if (not ok or m == nil) then
        set_blank();
        cur.no_map_reason = ok and why or tostring(m);
        return;
    end

    cur.tex     = m.tex;    -- keep a reference so the texture isn't released
    cur.tex_ptr = m.ptr;
    cur.tex_w, cur.tex_h = m.width, m.height;
    cur.ax, cur.bx, cur.ay, cur.by = m.ax, m.bx, m.ay, m.by;
    cur.has_map = true;
    cur.no_map_reason = nil;
end

local function w2t(x, y)
    return x * cur.ax + cur.bx, y * cur.ay + cur.by;
end

------------------------------------------------------------------------------
-- Per-frame position/floor tracking
------------------------------------------------------------------------------

local last_floor_check = 0;
local zone_changed_at  = 0;

function mv.init()
    local ok, res = pcall(maploader.init);
    loader_ok = ok and res;
    if (not loader_ok) then
        status_msg = 'Zone maps unavailable (' .. tostring(ok and maploader.err or res) .. '); using a blank canvas.';
        return false, status_msg;
    end
    return true;
end

-- Returns zone, floor, x, y, z, heading for the player, or nil.
function mv.poll()
    local entity = GetPlayerEntity();
    if (entity == nil) then return nil; end
    local zone = AshitaCore:GetMemoryManager():GetParty():GetMemberZone(0);
    if (zone == nil or zone == 0) then return nil; end

    local pos = entity.Movement.LocalPosition;
    local x, y, z = pos.X, pos.Y, pos.Z;
    local now = os.clock();

    if (zone ~= cur.zone) then
        cur.zone, cur.floor = zone, 0;
        zone_changed_at  = now;
        last_floor_check = 0;
    end

    -- Floor lookups call into the game, so once a second is plenty.
    if (loader_ok and now - last_floor_check >= 1.0) then
        last_floor_check = now;
        local ok, f = pcall(maploader.get_floor, x, y, z);
        if (ok and f ~= nil and f >= 0) then cur.floor = f; end
    end

    if (cur.loaded_key ~= zone .. '_' .. cur.floor) then
        load_map(zone, cur.floor);
    end

    return zone, cur.floor, x, y, z, entity.Heading or 0, (now - zone_changed_at) > 3.0;
end

------------------------------------------------------------------------------
-- Window
------------------------------------------------------------------------------

local reset_armed_until = 0;
local view_changed_at   = nil;  -- when zoom/pan last changed; saved once it settles

local function u32(c) return imgui.GetColorU32(c); end

-- Copies the current view into settings. The file is written a moment later,
-- once scrolling or dragging stops, rather than on every wheel notch.
local function remember_view(s)
    s.map_zoom = view.zoom;
    s.map_cx, s.map_cy = view.cx, view.cy;
    s.map_view_key = cur.loaded_key or '';
    view_changed_at = os.clock();
end

function mv.draw(s, cell, px, py, heading)
    local open = { true };
    imgui.SetNextWindowSize({ 460, 480 }, ImGuiCond_FirstUseEver);
    if (imgui.Begin('yalmgrid map', open, bit.bor(ImGuiWindowFlags_NoScrollbar, ImGuiWindowFlags_NoScrollWithMouse))) then
        local squares, count = explore.squares(cur.zone, cur.floor);

        -- Toolbar
        local follow = { s.map_follow };
        if (imgui.Checkbox('Follow', follow)) then s.map_follow = follow[1]; mv.changed = true; end
        imgui.SameLine();
        local track = { s.track };
        if (imgui.Checkbox('Record', track)) then s.track = track[1]; mv.changed = true; end
        imgui.SameLine();
        if (imgui.Button('Fit')) then
            cur.need_fit, cur.force_fit = true, true;
            s.map_follow = false;
            mv.changed = true;
        end
        imgui.SameLine();
        local now = os.clock();
        if (now < reset_armed_until) then
            if (imgui.Button('Confirm reset')) then
                explore.reset(cur.zone, cur.floor);
                reset_armed_until = 0;
            end
        elseif (imgui.Button('Reset floor')) then
            reset_armed_until = now + 3;
        end
        imgui.Text(string.format('Zone %d  floor %d  |  %d squares explored  |  marking at %d yalms%s',
            cur.zone, cur.floor, count or 0, cell, cur.has_map and '' or '  (no map)'));
        if (status_msg ~= nil) then
            imgui.TextDisabled(status_msg);
        elseif (cur.no_map_reason ~= nil) then
            imgui.TextDisabled('No map image: ' .. cur.no_map_reason);
        end

        -- Canvas
        local ox, oy = imgui.GetCursorScreenPos();
        local aw, ah = imgui.GetContentRegionAvail();
        if (aw > 20 and ah > 20) then
            imgui.InvisibleButton('##yalmgrid_canvas', { aw, ah });
            local hovered = imgui.IsItemHovered();
            local active  = imgui.IsItemActive();
            local io      = imgui.GetIO();

            -- A new map was loaded, or Fit was pressed. Use the saved zoom unless
            -- there isn't one or Fit asked for a fresh fit.
            if (cur.need_fit) then
                local saved = (s.map_zoom or 0) > 0;
                if (cur.force_fit or not saved) then
                    if (cur.has_map) then
                        view.zoom = math.min(aw / cur.tex_w, ah / cur.tex_h);
                        view.cx, view.cy = cur.tex_w / 2, cur.tex_h / 2;
                    else
                        view.zoom = 2;
                    end
                    remember_view(s);
                else
                    view.zoom = s.map_zoom;
                    if (s.map_view_key == cur.loaded_key) then
                        view.cx, view.cy = s.map_cx, s.map_cy;  -- same map: restore where you were
                    else
                        view.cx, view.cy = cur.tex_w / 2, cur.tex_h / 2;
                    end
                end
                cur.need_fit, cur.force_fit = false, false;
            end

            -- Drag with the left mouse button to pan.
            local mx, my = imgui.GetMousePos();
            if (active and view.drag_x ~= nil) then
                local ddx, ddy = mx - view.drag_x, my - view.drag_y;
                if (ddx ~= 0 or ddy ~= 0) then
                    view.cx = view.cx - ddx / view.zoom;
                    view.cy = view.cy - ddy / view.zoom;
                    if (s.map_follow) then s.map_follow = false; mv.changed = true; end
                    remember_view(s);
                end
            end
            if (active) then
                view.drag_x, view.drag_y = mx, my;
            else
                view.drag_x, view.drag_y = nil, nil;
            end

            -- Mouse wheel zooms around the cursor.
            if (hovered and io.MouseWheel ~= 0) then
                local tx = view.cx + (mx - (ox + aw / 2)) / view.zoom;
                local ty = view.cy + (my - (oy + ah / 2)) / view.zoom;
                view.zoom = math.max(0.05, math.min(view.zoom * (1.15 ^ io.MouseWheel), 20));
                view.cx = tx - (mx - (ox + aw / 2)) / view.zoom;
                view.cy = ty - (my - (oy + ah / 2)) / view.zoom;
                remember_view(s);
            end

            local ptx, pty = w2t(px, py);
            if (s.map_follow) then view.cx, view.cy = ptx, pty; end

            local z, ccx, ccy = view.zoom, ox + aw / 2, oy + ah / 2;
            local function to_screen(tx, ty)
                return ccx + (tx - view.cx) * z, ccy + (ty - view.cy) * z;
            end

            -- Everything below is clipped to the canvas, so a panned or zoomed map
            -- can't spill over the toolbar above it.
            local dl = imgui.GetWindowDrawList();
            dl:PushClipRect({ ox, oy }, { ox + aw, oy + ah }, true);
            dl:AddRectFilled({ ox, oy }, { ox + aw, oy + ah }, u32({ 0.08, 0.08, 0.10, 1.0 }));

            if (cur.tex_ptr ~= nil) then
                local x1, y1 = to_screen(0, 0);
                local x2, y2 = to_screen(cur.tex_w, cur.tex_h);
                dl:AddImage(cur.tex_ptr, { x1, y1 }, { x2, y2 }, { 0, 0 }, { 1, 1 }, u32({ 1, 1, 1, s.map_alpha }));
            end

            -- Explored squares, each drawn at the size it was recorded with.
            if (squares ~= nil) then
                -- Map opacity fades the recorded progress along with the map image.
                local ce = s.color_explored;
                local col = u32({ ce[1], ce[2], ce[3], ce[4] * s.map_alpha });
                for size, by_size in pairs(squares) do
                    for k in pairs(by_size) do
                        local cx, cy = explore.unkey(k);
                        local sx1, sy1 = to_screen(w2t(cx * size, cy * size));
                        local sx2, sy2 = to_screen(w2t((cx + 1) * size, (cy + 1) * size));
                        if (sx1 > sx2) then sx1, sx2 = sx2, sx1; end
                        if (sy1 > sy2) then sy1, sy2 = sy2, sy1; end
                        if (sx2 >= ox and sx1 <= ox + aw and sy2 >= oy and sy1 <= oy + ah) then
                            dl:AddRectFilled({ sx1, sy1 }, { sx2, sy2 }, col);
                        end
                    end
                end
            end

            -- Grid lines on the visible area (skipped when zoomed too far out to read).
            if (s.map_grid) then
                local wx1 = ((view.cx - aw / 2 / z) - cur.bx) / cur.ax;
                local wx2 = ((view.cx + aw / 2 / z) - cur.bx) / cur.ax;
                local wy1 = ((view.cy - ah / 2 / z) - cur.by) / cur.ay;
                local wy2 = ((view.cy + ah / 2 / z) - cur.by) / cur.ay;
                if (wx1 > wx2) then wx1, wx2 = wx2, wx1; end
                if (wy1 > wy2) then wy1, wy2 = wy2, wy1; end
                if ((wx2 - wx1) / cell < 150 and (wy2 - wy1) / cell < 150) then
                    local col = u32(s.color_map_grid);
                    for gx = math.ceil(wx1 / cell) * cell, wx2, cell do
                        local sx = to_screen(w2t(gx, 0));
                        dl:AddLine({ sx, oy }, { sx, oy + ah }, col, 1);
                    end
                    for gy = math.ceil(wy1 / cell) * cell, wy2, cell do
                        local _, sy = to_screen(w2t(0, gy));
                        dl:AddLine({ ox, sy }, { ox + aw, sy }, col, 1);
                    end
                end
            end

            -- Outline of the cell you're standing in.
            local ccx0, ccy0 = math.floor(px / cell) * cell, math.floor(py / cell) * cell;
            local qx1, qy1 = to_screen(w2t(ccx0, ccy0));
            local qx2, qy2 = to_screen(w2t(ccx0 + cell, ccy0 + cell));
            dl:AddRect({ math.min(qx1, qx2), math.min(qy1, qy2) }, { math.max(qx1, qx2), math.max(qy1, qy2) },
                u32(s.color_current), 0, 0, 1.5);

            -- Player arrow. On the map (X right, Y up), heading h points along (cos h, sin h) on screen.
            local sx, sy = to_screen(ptx, pty);
            local dx, dy = math.cos(heading), math.sin(heading);
            local size = 9;
            dl:AddTriangleFilled(
                { sx + dx * size, sy + dy * size },
                { sx - dx * size * 0.6 - dy * size * 0.6, sy - dy * size * 0.6 + dx * size * 0.6 },
                { sx - dx * size * 0.6 + dy * size * 0.6, sy - dy * size * 0.6 - dx * size * 0.6 },
                u32({ 1.0, 0.25, 0.25, 1.0 }));

            dl:PopClipRect();
        end
    end
    imgui.End();

    -- Write the saved view once it has been still for a second.
    if (view_changed_at ~= nil and os.clock() - view_changed_at > 1.0) then
        view_changed_at = nil;
        mv.changed = true;
    end

    if (not open[1]) then
        s.map_visible = false;
        mv.changed = true;
    end
end

return mv;
