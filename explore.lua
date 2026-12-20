--[[
    explore.lua - records which grid squares you've been in, per character, zone and floor.

    Each explored square is saved with the cell size in use when you entered it,
    and is always drawn at that size. Changing the cell size only affects squares
    marked from then on; it never redraws or grows what's already recorded.

    A new square is only marked when you're standing somewhere no saved square
    (of any size) already covers, so changing size doesn't pile squares on top of
    ground you've already explored.

    Files: <Ashita>\config\addons\yalmgrid\<Name>_<ServerId>\squares\<zone>_<floor>.txt
    Each line is "size cx cy": the square's size in yalms and its grid position
    (it covers X from cx*size to (cx+1)*size, and the same for Y).

    Saving is buffered and append-only, to keep disk writes small and rare:
    new squares wait in memory and are appended in one batch every FLUSH_INTERVAL
    seconds or once FLUSH_COUNT are waiting, and straight away on a zone or floor
    change, character change, logout or unload. Files are only ever rewritten by
    a reset. A crash loses at most the unwritten batch.
--]]

local explore = {};

local FLUSH_INTERVAL = 60;  -- seconds
local FLUSH_COUNT    = 100; -- squares

explore.sets       = {};    -- ['zone_floor'] = { squares = { [size] = { [key] = true } }, count = n }
explore.pending    = {};    -- ['zone_floor'] = { "size cx cy", ... } not yet written
explore.pending_n  = 0;
explore.dir        = nil;   -- current character's folder
explore.last_flush = os.clock();
explore.last_sk    = nil;   -- zone/floor the player was last recorded in

local function key(x, y)
    return (x + 32768) * 65536 + (y + 32768);
end

function explore.unkey(k)
    local y = k % 65536;
    return (k - y) / 65536 - 32768, y - 32768;
end

local function add_square(set, size, cx, cy)
    local by_size = set.squares[size];
    if (by_size == nil) then
        by_size = {};
        set.squares[size] = by_size;
    end
    local k = key(cx, cy);
    if (by_size[k]) then return false; end
    by_size[k] = true;
    set.count = set.count + 1;
    return true;
end

-- True if any saved square, of any size, covers this position.
local function covered(set, x, y)
    for size, by_size in pairs(set.squares) do
        if (by_size[key(math.floor(x / size), math.floor(y / size))]) then
            return true;
        end
    end
    return false;
end

------------------------------------------------------------------------------
-- Files
------------------------------------------------------------------------------

local function character_dir()
    local party = AshitaCore:GetMemoryManager():GetParty();
    local name  = party:GetMemberName(0);
    local id    = party:GetMemberServerId(0);
    if (name == nil or name == '' or id == nil or id == 0) then
        return nil;
    end
    -- 'squares' rather than the old 'explored' folder, whose files use a different format.
    return string.format('%sconfig\\addons\\%s\\%s_%u\\squares\\',
        AshitaCore:GetInstallPath(), addon.name, name, id);
end

local function ensure_dir(dir)
    -- create_directory is not recursive, so build the path one folder at a time.
    local path = '';
    for part in dir:gmatch('[^\\]+') do
        path = path .. part .. '\\';
        if (#path > 3 and not ashita.fs.exists(path)) then
            ashita.fs.create_directory(path);
        end
    end
end

local function load_set(sk)
    local set = { squares = {}, count = 0 };
    local f = io.open(explore.dir .. sk .. '.txt', 'r');
    if (f ~= nil) then
        for line in f:lines() do
            local size, cx, cy = line:match('^(%d+)%s+(%-?%d+)%s+(%-?%d+)');
            if (size ~= nil and tonumber(size) > 0) then
                add_square(set, tonumber(size), tonumber(cx), tonumber(cy));
            end
        end
        f:close();
    end
    explore.sets[sk] = set;
    return set;
end

-- Appends every waiting square to its file, one write per zone/floor.
function explore.flush()
    explore.last_flush = os.clock();
    if (explore.pending_n == 0 or explore.dir == nil) then return; end

    ensure_dir(explore.dir);
    for sk, lines in pairs(explore.pending) do
        local f = io.open(explore.dir .. sk .. '.txt', 'a');
        if (f ~= nil) then
            f:write(table.concat(lines, '\n') .. '\n');
            f:close();
        end
    end
    explore.pending, explore.pending_n = {}, 0;
end

-- Kept for callers that save on unload.
explore.save_all = explore.flush;

-- Returns the set for a zone/floor, loading it from disk the first time.
function explore.get_set(zone, floor)
    if (explore.dir == nil) then return nil; end
    local sk = zone .. '_' .. floor;
    return explore.sets[sk] or load_set(sk), sk;
end

------------------------------------------------------------------------------
-- Public
------------------------------------------------------------------------------

-- Call every frame with the player's zone, floor, horizontal position and the
-- current cell size.
function explore.update(zone, floor, x, y, track, cell)
    local dir = character_dir();
    if (dir ~= explore.dir) then
        -- Character changed (or logged out): write what's waiting and start fresh.
        explore.flush();
        explore.sets, explore.last_sk = {}, nil;
        explore.dir = dir;
    end
    if (dir == nil or zone == nil or zone == 0) then return; end

    -- Zone or floor changed: write the batch now rather than waiting.
    local cur_sk = zone .. '_' .. floor;
    if (explore.last_sk ~= nil and explore.last_sk ~= cur_sk) then
        explore.flush();
    end
    explore.last_sk = cur_sk;

    if (track and cell ~= nil and cell > 0) then
        local set, sk = explore.get_set(zone, floor);
        if (not covered(set, x, y)) then
            local cx, cy = math.floor(x / cell), math.floor(y / cell);
            if (add_square(set, cell, cx, cy)) then
                local list = explore.pending[sk];
                if (list == nil) then list = {}; explore.pending[sk] = list; end
                list[#list + 1] = cell .. ' ' .. cx .. ' ' .. cy;
                explore.pending_n = explore.pending_n + 1;
            end
        end
    end

    if (explore.pending_n >= FLUSH_COUNT or
        (explore.pending_n > 0 and os.clock() - explore.last_flush >= FLUSH_INTERVAL)) then
        explore.flush();
    end
end

-- Returns the saved squares for a zone/floor, { [size] = { [key] = true } }, and how many.
function explore.squares(zone, floor)
    local set = explore.get_set(zone, floor);
    if (set == nil) then return nil, 0; end
    return set.squares, set.count;
end

-- Forgets everything recorded for one zone/floor, on disk too.
function explore.reset(zone, floor)
    local set, sk = explore.get_set(zone, floor);
    if (set == nil) then return; end
    if (explore.pending[sk] ~= nil) then
        explore.pending_n = explore.pending_n - #explore.pending[sk];
        explore.pending[sk] = nil;
    end
    explore.sets[sk] = { squares = {}, count = 0 };

    -- The one case that rewrites a file: truncate it to empty.
    ensure_dir(explore.dir);
    local f = io.open(explore.dir .. sk .. '.txt', 'w');
    if (f ~= nil) then f:close(); end
end

return explore;
