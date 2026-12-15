--[[
conky-grapes, fixed layout

Everything (rings and text) is drawn here with cairo at fixed positions on a
canvas of BASE_W x BASE_H, scaled as a whole by settings.scale. Nothing moves
when a value, the network or the number of disks changes.

Hardware is detected at runtime: CPU threads (and Intel P/E core groups),
temperature sensor by name, default route interface (wifi, ethernet or none),
mounted filesystems and battery. No need to regenerate anything.

Based on Ring Meters by londonali1010 (2009), La-Manoue (2016) and the
conky-grapes automation by popi (2017). GPLv3.
]]

require 'cairo'
-- conky >= 1.11 ships the xlib part of the cairo bindings as its own module
pcall(require, 'cairo_xlib')

local dir = debug.getinfo(1, 'S').source:match('^@(.*/)') or './'

BASE_W, BASE_H = 600, 700

-- Defaults, overridden by settings.lua (written by create_config.py or by hand)
settings = {
    scale = 1,
    rings = 0x92B662,     -- ring colour
    title = 0x92B662,     -- section titles
    text = 0xefefef,      -- text
    ring_bg = 0x3b3b3b,
    ring_bg_alpha = 1,    -- factor for the ring background transparency
    warn = 0xff7200,
    crit = 0xff000d,
    font_title = 'Michroma',
    font_text = 'Play',
    net_max_kib = 12500,  -- 100 Mbit/s = full ring
    public_ip = true,     -- asks checkip.dyndns.org once per hour
    updates = true,       -- apt simulation once per hour (cgucheck)
    temp_sensors = {'coretemp', 'k10temp', 'zenpower', 'cpu_thermal', 'thinkpad', 'acpitz'},
    temp_warn = 70, temp_crit = 85,
    disk_warn = 93, disk_crit = 98,
    battery_warn = 30, battery_crit = 10,
    -- test = { threads = 16, groups = {8, 8}, net = 'wifi'|'ethernet'|'none', battery = 65 }
}
do
    local f = loadfile(os.getenv('GRAPES_SETTINGS') or (dir .. 'settings.lua'))
    if f then
        local ok, user = pcall(f)
        if ok and type(user) == 'table' then
            for k, v in pairs(user) do settings[k] = v end
        end
    end
end
local S = settings

---------------------------------------------------------------- helpers ----

local function trim(s) return (s or ''):match('^%s*(.-)%s*$') end
local function num(s) return tonumber(trim(s)) or 0 end
local function parse(s) return conky_parse(s) or '' end

local function read_line(path)
    local f = io.open(path)
    if not f then return nil end
    local l = f:read('*l')
    f:close()
    return l
end

local function exists(path)
    local f = io.open(path)
    if f then f:close() return true end
    return false
end

local function rgba(c, a)
    return ((c // 0x10000) % 0x100) / 255, ((c // 0x100) % 0x100) / 255, (c % 0x100) / 255, a
end

-- Arc in degrees, 0 = top, clockwise. frac 0..1 of the arc is filled.
local function ring(cr, x, y, r, th, a0, a1, frac, colour, bg_alpha)
    local s = math.rad(a0) - math.pi / 2
    local e = math.rad(a1) - math.pi / 2
    cairo_set_line_width(cr, th)
    cairo_new_path(cr)
    cairo_arc(cr, x, y, r, s, e)
    cairo_set_source_rgba(cr, rgba(S.ring_bg, (bg_alpha or 0.7) * S.ring_bg_alpha))
    cairo_stroke(cr)
    frac = math.max(0, math.min(1, frac or 0))
    if frac > 0 then
        cairo_new_path(cr)
        cairo_arc(cr, x, y, r, s, s + frac * (e - s))
        cairo_set_source_rgba(cr, rgba(colour or S.rings, 0.85))
        cairo_stroke(cr)
    end
end

local function level_colour(v, warn, crit, falling)
    if falling then
        if v <= crit then return S.crit elseif v <= warn then return S.warn end
    else
        if v >= crit then return S.crit elseif v >= warn then return S.warn end
    end
    return S.rings
end

local ext
-- align: 'l', 'r' or 'c' relative to x; y is the baseline
local function text(cr, x, y, s, size, colour, align, font, bold)
    s = tostring(s or '')
    cairo_select_font_face(cr, font or S.font_text, CAIRO_FONT_SLANT_NORMAL,
        bold and CAIRO_FONT_WEIGHT_BOLD or CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, size)
    if align == 'r' or align == 'c' then
        if not ext then ext = cairo_text_extents_t:create() end
        cairo_text_extents(cr, s, ext)
        x = x - (align == 'r' and ext.x_advance or ext.x_advance / 2)
    end
    cairo_move_to(cr, x, y)
    cairo_set_source_rgba(cr, rgba(colour or S.text, 1))
    cairo_show_text(cr, s)
end

local function title(cr, x, y, s, align)
    text(cr, x, y, s, 13, S.title, align, S.font_title)
end

-- Fit a string into width w (font size 11), cutting with '…'
local function fit(cr, s, w)
    s = trim(s)
    if not ext then ext = cairo_text_extents_t:create() end
    cairo_select_font_face(cr, S.font_text, CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 11)
    cairo_text_extents(cr, s, ext)
    while ext.x_advance > w and #s > 1 do
        s = s:sub(1, -2)
        cairo_text_extents(cr, s .. '…', ext)
        if ext.x_advance <= w then return s .. '…' end
    end
    return s
end

-- name ........ value, in a row from x1 to x2
local function row(cr, x1, x2, y, name, value, value_w)
    value_w = value_w or 60
    text(cr, x1, y, fit(cr, name, x2 - x1 - value_w - 6), 11)
    text(cr, x2, y, value, 11, S.text, 'r')
end

------------------------------------------------------- hardware detect ----

local hw = { next = 0 }

local function parse_cpulist(s)
    local n = 0
    for part in (s or ''):gmatch('[^,]+') do
        local a, b = part:match('(%d+)%-(%d+)')
        if a then n = n + (tonumber(b) - tonumber(a) + 1)
        elseif part:match('%d') then n = n + 1 end
    end
    return n
end

local function find_temp()
    for _, want in ipairs(S.temp_sensors) do
        for n = 0, 31 do
            local d = '/sys/class/hwmon/hwmon' .. n
            if read_line(d .. '/name') == want and exists(d .. '/temp1_input') then
                return d .. '/temp1_input'
            end
        end
    end
    return false
end

local function default_iface()
    local f = io.open('/proc/net/route')
    if not f then return nil end
    local best, metric
    for line in f:lines() do
        local iface, dest, _, _, _, _, m = line:match('^(%S+)%s+(%x+)%s+(%x+)%s+(%x+)%s+(%d+)%s+(%d+)%s+(%d+)')
        if iface and dest == '00000000' and (not metric or tonumber(m) < metric) then
            best, metric = iface, tonumber(m)
        end
    end
    f:close()
    return best
end

local function filesystems()
    local list = {}
    local f = io.open('/proc/mounts')
    if not f then return list end
    for line in f:lines() do
        local dev, mnt, fs = line:match('^(%S+)%s+(%S+)%s+(%S+)')
        if dev and dev:match('^/dev/') and not fs:match('^fuse') and fs ~= 'squashfs'
            and not mnt:match('^/snap/') and not mnt:match('^/boot/efi') then
            local seen = false
            for _, m in ipairs(list) do if m.dev == dev then seen = true end end
            if not seen then list[#list + 1] = { dev = dev, mnt = mnt:gsub('\\040', ' ') } end
        end
    end
    f:close()
    table.sort(list, function(a, b) return #a.mnt < #b.mnt or (#a.mnt == #b.mnt and a.mnt < b.mnt) end)
    while #list > 3 do table.remove(list) end
    return list
end

local function battery()
    for i = 0, 2 do
        if exists('/sys/class/power_supply/BAT' .. i .. '/capacity') then return 'BAT' .. i end
    end
    return nil
end

local function detect(now)
    if now < hw.next then return end
    hw.next = now + 10
    local t = S.test or {}
    -- threads and core groups (Intel hybrid: cpu_core = P, cpu_atom = E)
    local threads = t.threads
    if not threads then
        threads = 0
        local f = io.open('/proc/stat')
        if f then
            for line in f:lines() do if line:match('^cpu%d') then threads = threads + 1 end end
            f:close()
        end
    end
    hw.threads = math.max(1, threads)
    if t.groups then
        hw.groups = t.groups
    else
        local p = parse_cpulist(read_line('/sys/devices/cpu_core/cpus'))
        local e = parse_cpulist(read_line('/sys/devices/cpu_atom/cpus'))
        hw.groups = (p > 0 and e > 0 and p + e == hw.threads) and { p, e } or { hw.threads }
    end
    if hw.temp == nil or hw.temp == false and now % 60 < 10 then hw.temp = find_temp() end
    -- network
    if t.net then
        hw.iface = t.net ~= 'none' and (t.net == 'wifi' and 'wlan0' or 'eth0') or nil
        hw.wifi = t.net == 'wifi'
    else
        hw.iface = default_iface()
        hw.wifi = hw.iface and exists('/sys/class/net/' .. hw.iface .. '/wireless') or false
    end
    hw.fs = filesystems()
    hw.bat = t.battery and 'TEST' or battery()
end

------------------------------------------------- slow values in background ----

local runtime = os.getenv('XDG_RUNTIME_DIR') or '/tmp'
local slow = {}

-- Runs cmd in the background every `every` seconds, its output is read later
local function background(name, cmd, every, now)
    local s = slow[name]
    if not s then
        s = { next = 0, file = runtime .. '/conky-grapes-' .. name }
        slow[name] = s
    end
    if now >= s.next then
        s.next = now + every
        os.execute('(' .. cmd .. ') > ' .. s.file .. '.tmp 2>/dev/null && mv ' .. s.file .. '.tmp ' .. s.file .. ' &')
    end
    local f = io.open(s.file)
    if not f then return nil end
    local v = f:read('*a')
    f:close()
    return trim(v)
end

------------------------------------------------------------- sections ----

local function cpu_temp()
    if S.test and S.test.temp then return S.test.temp end
    if not hw.temp then return nil end
    local v = tonumber(read_line(hw.temp))
    if not v then hw.temp = nil return nil end
    return math.floor(v / 1000 + 0.5)
end

local function draw_cpu(cr)
    local cx, cy = 200, 175
    local total = num(parse('${cpu cpu0}'))
    local temp = cpu_temp()

    -- temperature: thin outer ring
    ring(cr, cx, cy, 104, 3, 0, 240, temp and temp / 110 or 0,
        temp and level_colour(temp, S.temp_warn, S.temp_crit) or S.rings, 0.5)

    -- one segment per thread on an arc, groups separated by a gap
    local a0, a1, gap_group, gap = 0, 240, 6, 1.2
    local n = hw.threads
    local groups = hw.groups
    local span = a1 - a0 - gap_group * (#groups - 1) - gap * (n - #groups)
    local seg = span / n
    local r_in, r_out = 82, 96
    local a, i = a0, 0
    for g, count in ipairs(groups) do
        for _ = 1, count do
            i = i + 1
            local load
            if S.test and S.test.threads then
                load = ((i * 37 + os.time() * 7) % 100)
            else
                load = num(parse('${cpu cpu' .. i .. '}'))
            end
            local s = math.rad(a) - math.pi / 2
            local e = math.rad(a + seg) - math.pi / 2
            -- background of the segment
            cairo_set_line_width(cr, r_out - r_in)
            cairo_new_path(cr)
            cairo_arc(cr, cx, cy, (r_in + r_out) / 2, s, e)
            cairo_set_source_rgba(cr, rgba(S.ring_bg, 0.7 * S.ring_bg_alpha))
            cairo_stroke(cr)
            -- load grows outwards from the inner edge
            local h = (r_out - r_in) * math.min(1, load / 100)
            if h > 0.5 then
                cairo_set_line_width(cr, h)
                cairo_new_path(cr)
                cairo_arc(cr, cx, cy, r_in + h / 2, s, e)
                cairo_set_source_rgba(cr, rgba(S.rings, 0.9))
                cairo_stroke(cr)
            end
            a = a + seg + gap
        end
        a = a - gap + gap_group
    end

    -- total load
    ring(cr, cx, cy, 66, 16, 0, 240, total / 100, S.rings, 0.8)

    -- text in the open sector
    local x2 = cx - 8
    text(cr, x2, cy - 92, string.format('%s GHz', trim(parse('${freq_g}'))), 11, S.text, 'r')
    text(cr, x2, cy - 76, temp and (temp .. ' °C') or '– °C', 11, S.text, 'r')
    text(cr, x2, cy - 60, string.format('%d %%', total), 11, S.text, 'r')
    local label = #groups == 2
        and string.format('%d threads  %dP+%dE', n, groups[1], groups[2])
        or string.format('%d threads', n)
    text(cr, x2, cy - 44, label, 10, S.text, 'r')
    for k = 1, 3 do
        row(cr, 30, x2, cy - 16 + k * 15, parse('${top name ' .. k .. '}'),
            trim(parse('${top cpu ' .. k .. '}')) .. '%', 44)
    end
    title(cr, 40, cy + 70, 'CPU')
end

local function draw_io(cr)
    local cx, cy = 365, 80
    for k = 1, 3 do
        ring(cr, cx, cy, 50 - (k - 1) * 13, 11 - k, 180, 420,
            num(parse('${top_io io_perc ' .. k .. '}')) / 100, S.rings, 0.8 - (k - 1) * 0.2)
    end
    local x1, x2 = 425, 590
    title(cr, x1, 48, 'IO')
    row(cr, x1, x2, 70, 'read', trim(parse('${diskio_read}')))
    row(cr, x1, x2, 85, 'write', trim(parse('${diskio_write}')))
    for k = 1, 3 do
        row(cr, x1, x2, 90 + k * 15, parse('${top_io name ' .. k .. '}'),
            trim(parse('${top_io io_perc ' .. k .. '}')) .. '%', 44)
    end
end

local function draw_memory(cr)
    local cx, cy = 360, 250
    ring(cr, cx, cy, 46, 14, 0, 240, num(parse('${memperc}')) / 100, S.rings, 0.8)
    ring(cr, cx, cy, 31, 10, 0, 240, num(parse('${swapperc}')) / 100, S.rings, 0.6)
    local x1, x2 = 425, 590
    title(cr, x1, 205, 'MEMORY')
    for k = 1, 3 do
        row(cr, x1, x2, 212 + k * 15, parse('${top_mem name ' .. k .. '}'),
            trim(parse('${top_mem mem ' .. k .. '}')) .. '%', 44)
    end
    row(cr, x1, x2, 279, 'RAM', trim(parse('${mem}')) .. ' / ' .. trim(parse('${memmax}')), 110)
    row(cr, x1, x2, 294, 'SWAP', trim(parse('${swap}')) .. ' / ' .. trim(parse('${swapmax}')), 110)
end

local function draw_filesystems(cr)
    local cx, cy = 200, 400
    title(cr, 30, 352, 'FILESYSTEM')
    for k = 1, 3 do
        local fs = hw.fs[k]
        local r, th = 44 - (k - 1) * 12, 11 - k
        if fs then
            local used = num(parse('${fs_used_perc ' .. fs.mnt .. '}'))
            ring(cr, cx, cy, r, th, 0, 240, used / 100,
                level_colour(used, S.disk_warn, S.disk_crit), 0.8 - (k - 1) * 0.2)
            row(cr, 30, cx - 52, 360 + k * 15, fs.mnt,
                trim(parse('${fs_used ' .. fs.mnt .. '}')) .. ' / ' .. trim(parse('${fs_size ' .. fs.mnt .. '}')), 100)
        else
            ring(cr, cx, cy, r, th, 0, 240, 0, S.rings, 0.25)
        end
    end
end

local function draw_network(cr, now)
    local cx, cy = 360, 480
    local iface = hw.iface
    local down, up = 0, 0
    if iface then
        down = num(parse('${downspeedf ' .. iface .. '}'))
        up = num(parse('${upspeedf ' .. iface .. '}'))
    end
    ring(cr, cx, cy, 36, 13, 180, 420, down / S.net_max_kib, S.rings, 0.8)
    ring(cr, cx, cy, 22, 10, 180, 420, up / S.net_max_kib, S.rings, 0.6)
    title(cr, 425, 430, 'NETWORK')
    local x1, x2 = 425, 590
    -- the same four rows in every case, only the content changes
    if not iface then
        row(cr, x1, x2, 452, 'offline', '')
        row(cr, x1, x2, 467, 'Down', '–')
        row(cr, x1, x2, 482, 'Up', '–')
        row(cr, x1, x2, 497, 'Local IP', '–', 100)
    else
        local kind = hw.wifi and ('WiFi ' .. trim(parse('${wireless_essid ' .. iface .. '}'))) or 'Ethernet'
        row(cr, x1, x2, 452, kind, iface, 80)
        row(cr, x1, x2, 467, 'Down', trim(parse('${downspeed ' .. iface .. '}')) .. '  ' .. trim(parse('${totaldown ' .. iface .. '}')), 120)
        row(cr, x1, x2, 482, 'Up', trim(parse('${upspeed ' .. iface .. '}')) .. '  ' .. trim(parse('${totalup ' .. iface .. '}')), 120)
        row(cr, x1, x2, 497, 'Local IP', trim(parse('${addr ' .. iface .. '}')), 100)
    end
    if S.public_ip then
        local ip = iface and background('ip',
            "wget -q -T 10 -O - http://checkip.dyndns.org | sed -e 's/[^0-9.]//g'", 3600, now)
        row(cr, x1, x2, 512, 'Public IP', (ip and ip ~= '') and ip or '–', 100)
    end
end

local function draw_battery(cr)
    local cx, cy = 300, 600
    local bat = hw.bat
    if not bat then return end
    local pct, status, time
    if bat == 'TEST' then
        pct, status, time = S.test.battery, 'discharging', '3h 12m'
    else
        pct = num(parse('${battery_percent ' .. bat .. '}'))
        status = trim(parse('${battery_status ' .. bat .. '}'))
        time = trim(parse('${battery_time ' .. bat .. '}'))
    end
    ring(cr, cx, cy, 20, 11, 180, 420, pct / 100,
        level_colour(pct, S.battery_warn, S.battery_crit, true), 0.8)
    title(cr, 335, 590, 'BATTERY')
    text(cr, 335, 608, string.format('%d %%  %s', pct, status), 11)
    text(cr, 335, 623, time, 11)
end

local function draw_clock(cr)
    text(cr, 230, 575, os.date('%a %x'), 13, S.title, 'r', S.font_title)
    text(cr, 230, 612, os.date('%H:%M'), 30, S.text, 'r', S.font_title)
end

local function draw_system(cr, now)
    local os_name = hw.os_name
    if not os_name then
        local f = io.open('/etc/os-release')
        if f then
            for line in f:lines() do
                local v = line:match('^PRETTY_NAME="?([^"]*)"?')
                if v then os_name = v end
            end
            f:close()
        end
        hw.os_name = os_name or 'Linux'
        os_name = hw.os_name
    end
    text(cr, BASE_W / 2, 665, os_name .. '  ' .. trim(parse('${machine}')), 14, S.title, 'c', S.font_title, true)
    if S.updates then
        local n = background('updates',
            "apt-get dist-upgrade -s --quiet=2 2>/dev/null | grep -c '^Inst'", 3600, now)
        n = tonumber(n)
        if n and n > 0 then
            text(cr, BASE_W / 2, 683, n .. ' updates pending', 11, S.text, 'c')
        end
    end
end

----------------------------------------------------------------- main ----

function conky_main()
    if conky_window == nil then return end
    local updates = tonumber(parse('${updates}')) or 0
    local now = os.time()
    detect(now)
    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable,
        conky_window.visual, conky_window.width, conky_window.height)
    local cr = cairo_create(cs)
    cairo_scale(cr, S.scale, S.scale)
    -- cpu values are not valid during the first updates
    if updates > 3 then
        draw_cpu(cr)
        draw_io(cr)
        draw_memory(cr)
        draw_filesystems(cr)
        draw_network(cr, now)
        draw_battery(cr)
    end
    draw_clock(cr)
    draw_system(cr, now)
    cairo_destroy(cr)
    cairo_surface_destroy(cs)
end
