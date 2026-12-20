--[[
    maploader.lua - finds and loads the game's own zone map images.

    The client keeps a table of every zone map (zone, floor, scale, offsets and
    which DAT file holds the image). This module locates that table and the
    client's "which floor am I on" function in FFXiMain.dll, reads the map image
    out of its DAT file, and turns it into a Direct3D texture for ImGui.

    Memory signatures and DAT layout are community-documented FFXI client details
    (Ashita Discord / Windower ResourceExtractor).
--]]

local ffi = require('ffi');
local d3d = require('d3d8');
local C   = ffi.C;

ffi.cdef[[
    typedef int32_t (__thiscall* yalmgrid_floor_f)(void* self, float x, float height, float y);

    #pragma pack(push, 1)
    typedef struct {
        uint32_t size;
        int32_t  width;
        int32_t  height;
        uint16_t planes;
        uint16_t bits;
        uint32_t compression;
        uint32_t image_size;
        uint32_t res_x;
        uint32_t res_y;
        uint32_t colors_used;
        uint32_t colors_important;
        uint32_t format;
    } yalmgrid_img_header;
    #pragma pack(pop)
]];

local ml = {};

local SIG_MAP_TABLE  = '8A0D????????5333C05684C95774??8A5424188B7424148B7C2410B9';
local SIG_FLOOR_FUNC = '8B542408568D4424108BF18B4C2410508B44240C';
local SIG_FLOOR_THIS = '8B7424148B4424108B7C240C8B0D';

local ENTRY_SIZE  = 0x0E;
local MAX_ENTRIES = 3000;
local IMG_OFFSET  = 0x41;   -- image header position inside a map DAT

local FMT_BITMAP = 0x0000000A;
local FMT_DXT    = { [0x44585431] = 'D3DFMT_DXT1', [0x44585433] = 'D3DFMT_DXT3', [0x44585435] = 'D3DFMT_DXT5' };

local table_ptr  = 0;
local floor_fn   = nil;
local floor_self = 0;
local index      = nil;     -- index[zone][floor] = entry number
ml.err = nil;

------------------------------------------------------------------------------
-- Map table
------------------------------------------------------------------------------

local function s8(v)  return (v >= 0x80) and (v - 0x100) or v; end
local function s16(v) return (v >= 0x8000) and (v - 0x10000) or v; end

local function read_entry(i)
    local p = table_ptr + i * ENTRY_SIZE;
    return {
        zone     = ashita.memory.read_uint16(p + 0x00),
        floor    = ashita.memory.read_uint8(p + 0x02),
        flags    = ashita.memory.read_uint8(p + 0x04),
        scale    = s8(ashita.memory.read_uint8(p + 0x05)),
        dat      = ashita.memory.read_uint16(p + 0x08),
        offset_x = s16(ashita.memory.read_uint16(p + 0x0A)),
        offset_y = s16(ashita.memory.read_uint16(p + 0x0C)),
    };
end

function ml.init()
    local addr = ashita.memory.find('FFXiMain.dll', 0, SIG_MAP_TABLE, 0, 0);
    if (addr == 0) then ml.err = 'Map table not found in the client.'; return false; end
    table_ptr = ashita.memory.read_uint32(addr + 0x1C);
    if (table_ptr == 0) then ml.err = 'Map table pointer is empty.'; return false; end

    -- First entry wins for each zone/floor pair.
    index = {};
    for i = 0, MAX_ENTRIES do
        local e = read_entry(i);
        if (e.zone > 0 and e.zone < 1024) then
            index[e.zone] = index[e.zone] or {};
            if (index[e.zone][e.floor] == nil) then
                index[e.zone][e.floor] = i;
            end
        end
    end

    -- Floor detection is optional: without it every zone uses its lowest floor.
    local fn       = ashita.memory.find('FFXiMain.dll', 0, SIG_FLOOR_FUNC, 0, 0);
    local self_ref = ashita.memory.find('FFXiMain.dll', 0, SIG_FLOOR_THIS, 0x0E, 0);
    if (fn ~= 0 and self_ref ~= 0) then
        floor_fn, floor_self = ffi.cast('yalmgrid_floor_f', fn), self_ref;
    end
    return true;
end

-- Returns the floor the client says this position is on, or nil.
function ml.get_floor(x, y, height)
    if (floor_fn == nil) then return nil; end
    local p = ashita.memory.read_uint32(floor_self);
    if (p == 0) then return nil; end
    local obj = ashita.memory.read_uint32(p);
    if (obj == 0) then return nil; end
    return floor_fn(ffi.cast('void*', obj), x, height, y);
end

-- Returns the map entry for a zone/floor, falling back to the zone's lowest floor.
local function find_entry(zone, floor)
    local floors = index and index[zone];
    if (floors == nil) then return nil; end
    local i = floors[floor];
    if (i == nil) then
        for f, fi in pairs(floors) do
            if (i == nil or f < floor) then i, floor = fi, f; end
        end
    end
    return i and read_entry(i);
end

local function dat_id(e)
    local kind = bit.band(e.flags, 0x0F);
    if (kind == 0) then return e.dat + 5312; end
    if (kind == 1) then return e.dat + 53295; end
    if (kind == 2) then return e.dat + 54295; end
    return nil;
end

------------------------------------------------------------------------------
-- Image decoding
------------------------------------------------------------------------------

local function new_texture(w, h, fmt)
    local dev = d3d.get_device();
    local hr, tex = dev:CreateTexture(w, h, 1, 0, fmt, C.D3DPOOL_MANAGED);
    if (hr ~= C.S_OK or tex == nil) then return nil; end
    local hr2, rect = tex:LockRect(0, nil, 0);
    if (hr2 ~= C.S_OK or rect == nil or rect.pBits == nil) then
        tex:Release();
        return nil;
    end
    return tex, ffi.cast('uint8_t*', rect.pBits), rect.Pitch;
end

local function finish(tex)
    tex:UnlockRect(0);
    return d3d.gc_safe_release(ffi.cast('IDirect3DBaseTexture8*', tex));
end

-- Block-compressed image: copy the blocks row by row.
local function load_dxt(src, size, h, fmt_name)
    local w, ht = h.width, h.height;
    local block = (fmt_name == 'D3DFMT_DXT1') and 8 or 16;
    local row   = math.max(1, w / 4) * block;
    local rows  = math.max(1, ht / 4);
    local start = IMG_OFFSET + ffi.sizeof('yalmgrid_img_header') + 8;
    if (start + row * rows > size) then return nil; end

    local tex, dst, pitch = new_texture(w, ht, C[fmt_name]);
    if (tex == nil) then return nil; end
    for r = 0, rows - 1 do
        ffi.copy(dst + r * pitch, src + start + r * row, row);
    end
    return finish(tex), w, ht;
end

-- Uncompressed image, stored bottom-up: 8-bit paletted, 24-bit or 32-bit.
local function load_bitmap(src, size, h)
    local w, ht, bits = h.width, h.height, h.bits;
    local p = IMG_OFFSET + ffi.sizeof('yalmgrid_img_header');

    local palette = nil;
    if (bits == 8) then
        palette = src + p;
        p = p + 256 * 4;
    elseif (bits ~= 24 and bits ~= 32) then
        return nil;
    end
    local bpp = bits / 8;
    if (p + w * ht * bpp > size) then return nil; end

    local tex, dst, pitch = new_texture(w, ht, C.D3DFMT_A8R8G8B8);
    if (tex == nil) then return nil; end

    for y = 0, ht - 1 do
        local out = dst + (ht - 1 - y) * pitch;
        local inp = src + p + y * w * bpp;
        for x = 0, w - 1 do
            local c, o = nil, out + x * 4;
            if (palette ~= nil) then
                c = palette + inp[x] * 4;
                o[0], o[1], o[2] = c[0], c[1], c[2];
                o[3] = (c[3] > 0) and 255 or 0;
            else
                c = inp + x * bpp;
                o[0], o[1], o[2] = c[0], c[1], c[2];
                o[3] = (bpp == 4 and c[3] == 0) and 0 or 255;
            end
        end
    end
    return finish(tex), w, ht;
end

------------------------------------------------------------------------------
-- Public: load the map for a zone/floor
------------------------------------------------------------------------------

--[[
    Returns a table, or nil and a reason:
      tex          texture (keep a reference while drawing it)
      ptr          texture pointer for ImGui
      width/height texture size in pixels
      ax, bx, ay, by  world -> texture pixels: tx = x*ax + bx, ty = y*ay + by
--]]
function ml.load(zone, floor)
    if (index == nil) then return nil, ml.err or 'not initialised'; end
    local e = find_entry(zone, floor);
    if (e == nil) then return nil, 'no map for this zone'; end
    if (e.scale == 0) then return nil, 'map has no scale'; end

    local id = dat_id(e);
    if (id == nil) then return nil, 'unknown map DAT type'; end
    local path = AshitaCore:GetResourceManager():GetFilePath(id);
    if (path == nil or path == '') then return nil, 'map DAT not found'; end

    local f = io.open(path, 'rb');
    if (f == nil) then return nil, 'could not open map DAT'; end
    local data = f:read('*a');
    f:close();
    if (data == nil or #data < IMG_OFFSET + ffi.sizeof('yalmgrid_img_header')) then
        return nil, 'map DAT too small';
    end

    local src = ffi.cast('const uint8_t*', data);
    local h   = ffi.cast('const yalmgrid_img_header*', src + IMG_OFFSET)[0];
    if (h.width <= 0 or h.height <= 0 or h.width > 4096 or h.height > 4096) then
        return nil, 'bad map image size';
    end

    local tex, w, ht;
    if (FMT_DXT[h.format] ~= nil) then
        tex, w, ht = load_dxt(src, #data, h, FMT_DXT[h.format]);
    elseif (h.format == FMT_BITMAP) then
        tex, w, ht = load_bitmap(src, #data, h);
    end
    data = nil;
    if (tex == nil) then return nil, 'could not decode map image'; end

    --[[
        Map space is 512 units across: map = world * |scale| / 5 (Y flipped), then
        the map's own offset is removed and the result scaled to the texture size.
    --]]
    local k   = math.abs(e.scale) / 5;
    local pix = w / 512;
    return {
        tex = tex, ptr = tonumber(ffi.cast('uint32_t', tex)),
        width = w, height = ht,
        ax = k * pix,  bx = -e.offset_x * pix,
        ay = -k * pix, by = -e.offset_y * pix,
    };
end

return ml;
