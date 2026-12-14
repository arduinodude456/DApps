--[[--
Calendar for AppDock.
A local-first, E-Ink-friendly monthly calendar with persistent appointments.
No network access, synchronization, background jobs, or system-calendar access.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Device = require("device")
local _ = require("gettext")
local ok_keyboard, Keyboard = pcall(require, "appdock_keyboard")

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end

local STORE_DIR = DataStorage:getDataDir() .. "/appdock_calendar"
local STORE_FILE = STORE_DIR .. "/events.lua"
local MAX_EVENTS = 600
local MAX_TITLE_BYTES = 96
local MAX_NOTE_BYTES = 360
local WEEKDAYS = { _("Mon"), _("Tue"), _("Wed"), _("Thu"), _("Fri"), _("Sat"), _("Sun") }
local MONTHS = { _("January"), _("February"), _("March"), _("April"), _("May"), _("June"), _("July"), _("August"), _("September"), _("October"), _("November"), _("December") }

local function clamp(value, low, high) return math.max(low, math.min(high, value)) end
local function trim(value) return type(value) == "string" and value:gsub("^%s+", ""):gsub("%s+$", "") or "" end
-- Date arithmetic --------------------------------------------------------------
local Date = {}

function Date.isLeap(year) return year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0) end
function Date.daysInMonth(year, month)
    local normal = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if month == 2 and Date.isLeap(year) then return 29 end
    return normal[month]
end
function Date.valid(year, month, day)
    return type(year) == "number" and type(month) == "number" and type(day) == "number" and year >= 1 and month >= 1 and month <= 12 and day >= 1 and day <= Date.daysInMonth(year, month)
end
-- 0 = Sunday, 1 = Monday ... 6 = Saturday. Pure Gregorian arithmetic avoids
-- time-zone/DST changes when viewing distant months.
function Date.weekdaySunday(year, month, day)
    local offsets = { 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 }
    if month < 3 then year = year - 1 end
    return (year + math.floor(year / 4) - math.floor(year / 100) + math.floor(year / 400) + offsets[month] + day) % 7
end
function Date.weekdayMonday(year, month, day) return (Date.weekdaySunday(year, month, day) + 6) % 7 end
function Date.key(year, month, day) return string.format("%04d-%02d-%02d", year, month, day) end
function Date.parse(key)
    if type(key) ~= "string" then return nil end
    local y, m, d = key:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if Date.valid(y, m, d) then return y, m, d end
end
function Date.shiftMonth(year, month, delta)
    month = month + delta
    while month < 1 do month, year = month + 12, year - 1 end
    while month > 12 do month, year = month - 12, year + 1 end
    return year, month
end
function Date.today()
    local now = os.date("*t")
    return now.year, now.month, now.day
end
function Date.long(key)
    local y, m, d = Date.parse(key)
    return y and (d .. " " .. MONTHS[m] .. " " .. y) or key
end

-- Local store -----------------------------------------------------------------
local Store = {}

local function serialize(value, indent)
    indent = indent or ""
    local kind = type(value)
    if kind == "number" then return tostring(value) end
    if kind == "boolean" then return value and "true" or "false" end
    if kind == "string" then return string.format("%q", value) end
    if kind ~= "table" then return "nil" end
    local out, deeper = { "{" }, indent .. "  "
    for index, item in ipairs(value) do out[#out + 1] = "\n" .. deeper .. serialize(item, deeper) .. "," end
    local keys = {}
    for key in pairs(value) do if type(key) ~= "number" or key < 1 or key > #value or key % 1 ~= 0 then keys[#keys + 1] = key end end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, key in ipairs(keys) do
        local encoded = type(key) == "string" and (key:match("^[%a_][%w_]*$") and key or "[" .. string.format("%q", key) .. "]") or "[" .. tostring(key) .. "]"
        out[#out + 1] = "\n" .. deeper .. encoded .. " = " .. serialize(value[key], deeper) .. ","
    end
    if #out > 1 then out[#out + 1] = "\n" .. indent end
    out[#out + 1] = "}"
    return table.concat(out)
end

local function defaultStore() return { version = 1, events = {}, next_id = 1 } end

function Store.ensure()
    local attr = lfs.attributes(STORE_DIR)
    if attr and attr.mode == "directory" then return true end
    return lfs.mkdir(STORE_DIR)
end

local function validEvent(item)
    if type(item) ~= "table" or not Date.parse(item.date) then return nil end
    local title = trim(item.title):sub(1, MAX_TITLE_BYTES)
    if title == "" then return nil end
    return { id = math.max(1, math.floor(tonumber(item.id) or 1)), date = item.date, title = title, note = trim(item.note):sub(1, MAX_NOTE_BYTES), time = type(item.time) == "string" and item.time:match("^%d%d:%d%d$") or nil }
end

function Store.load()
    local data = defaultStore()
    local chunk = loadfile(STORE_FILE)
    if not chunk then return data end
    setfenv(chunk, {})
    local ok, loaded = pcall(chunk)
    if not ok or type(loaded) ~= "table" or loaded.version ~= 1 then return data end
    data.next_id = math.max(1, math.floor(tonumber(loaded.next_id) or 1))
    if type(loaded.events) == "table" then
        for _, event in ipairs(loaded.events) do
            local clean = validEvent(event)
            if clean and #data.events < MAX_EVENTS then data.events[#data.events + 1] = clean; data.next_id = math.max(data.next_id, clean.id + 1) end
        end
    end
    return data
end

function Store.save(data)
    if not Store.ensure() then return nil, _("Calendar could not create its storage folder.") end
    local temporary = STORE_FILE .. ".tmp"
    local file, err = io.open(temporary, "wb")
    if not file then return nil, err or _("Calendar could not save its events.") end
    local ok, write_err = file:write("return " .. serialize(data) .. "\n")
    file:close()
    if not ok then os.remove(temporary); return nil, write_err end
    local renamed, rename_err = os.rename(temporary, STORE_FILE)
    if not renamed then os.remove(temporary); return nil, rename_err end
    return true
end

-- App state -------------------------------------------------------------------
local function stateFor(instance)
    if instance.calendar then return instance.calendar end
    local year, month, day = Date.today()
    instance.calendar = { store = Store.load(), year = year, month = month, selected = Date.key(year, month, day), view = "month", notice = nil }
    return instance.calendar
end

local function eventsFor(state, key)
    local result = {}
    for _, event in ipairs(state.store.events) do if event.date == key then result[#result + 1] = event end end
    table.sort(result, function(a, b) return a.id < b.id end)
    return result
end

local function countFor(state, key)
    local count = 0
    for _, event in ipairs(state.store.events) do if event.date == key then count = count + 1 end end
    return count
end

local function save(state)
    local ok, err = Store.save(state.store)
    state.notice = ok and nil or (err or _("Calendar could not save its events."))
    return ok
end

local function selectDate(state, key)
    local year, month = Date.parse(key)
    if year then state.year, state.month, state.selected = year, month, key end
end

-- Dialoge ----------------------------------------------------------------
local function refresh(context) context.requestRebuild("ui") end

local function addEvent(instance, context)
    local state, dialog = stateFor(instance), nil
    dialog = InputDialog:new{ title = _("Add event for ") .. Date.long(state.selected), input = "", input_hint = _("Title, or: 14:30 Title"), buttons = { { { text = _("Cancel"), callback = function() UIManager:close(dialog) end }, { text = _("Add"), is_enter_default = true, callback = function()
        local title = trim(dialog:getInputText()):sub(1, MAX_TITLE_BYTES)
        local hour, minute, rest = title:match("^(%d%d?):(%d%d)%s+(.+)$")
        local time
        if hour and tonumber(hour) < 24 and tonumber(minute) < 60 then time, title = string.format("%02d:%s", tonumber(hour), minute), rest end
        if title == "" then UIManager:show(InfoMessage:new{ text = _("Please enter an event title.") }); return end
        if #state.store.events >= MAX_EVENTS then UIManager:show(InfoMessage:new{ text = _("Calendar has reached its local event limit.") }); return end
        state.store.events[#state.store.events + 1] = { id = state.store.next_id, date = state.selected, title = title, note = "", time = time }
        state.store.next_id = state.store.next_id + 1
        UIManager:close(dialog); save(state); refresh(context)
    end } } } }
    if ok_keyboard and type(Keyboard) == "table" and Keyboard.attach then pcall(Keyboard.attach, dialog) end
    UIManager:show(dialog); dialog:onShowKeyboard()
end

local function deleteEvent(state, context, event)
    UIManager:show(ConfirmBox:new{ text = _("Remove this event?\n\n") .. event.title, ok_text = _("Remove"), ok_callback = function()
        for index, item in ipairs(state.store.events) do if item.id == event.id then table.remove(state.store.events, index); break end end
        save(state); refresh(context)
    end })
end

-- InkUI-Leinwand ------------------------------------------------------------
local function rgb(r, g, b) return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
local PAPER, CARD, INK, SOFT, LINE = rgb(244,239,230), rgb(255,253,248), rgb(28,30,38), rgb(128,122,112), rgb(228,221,208)
local ACCENT, WHITE = rgb(232,84,58), rgb(255,255,255)
local TAGS = { ACCENT, rgb(43,108,196), rgb(34,139,94), rgb(196,140,20), rgb(130,82,190) }
local WEEKDAYS_LONG = { _("Monday"), _("Tuesday"), _("Wednesday"), _("Thursday"), _("Friday"), _("Saturday"), _("Sunday") }

local function rect(bb, x, y, w, h, c)
    if w <= 0 or h <= 0 then return end
    if bb.paintRectRGB32 then bb:paintRectRGB32(x, y, w, h, c) else bb:paintRect(x, y, w, h, c) end
end

local function round(bb, x, y, w, h, r, c)
    r = math.floor(math.min(r, w / 2, h / 2))
    rect(bb, x, y + r, w, h - 2 * r, c)
    for i = 0, r - 1 do
        local inset = r - math.floor(math.sqrt(r * r - (r - i - .5) ^ 2) + .5)
        rect(bb, x + inset, y + i, w - 2 * inset, 1, c)
        rect(bb, x + inset, y + h - 1 - i, w - 2 * inset, 1, c)
    end
end

-- size in Pixeln; align: nil links, "center", "right"
local function text(bb, str, x, y, size, color, bold, maxw, align)
    local points = math.max(6, math.floor(size * 100 / Device.screen:scaleBySize(100) + .5))
    local widget = TextWidget:new{ text = str, face = Font:getFace("cfont", points), bold = bold, max_width = maxw }
    local s = widget:getSize()
    if align == "center" then x = x - math.floor(s.w / 2) elseif align == "right" then x = x - s.w end
    local mask = Blitbuffer.new(s.w, s.h, Blitbuffer.TYPE_BB8)
    mask:fill(Blitbuffer.COLOR_WHITE)
    widget:paintTo(mask, 0, 0)
    mask:invertRect(0, 0, s.w, s.h)
    bb:colorblitFromRGB32(mask, x, y, 0, 0, s.w, s.h, color)
    mask:free(); widget:free()
    return s.w, s.h
end

local Canvas = InputContainer:extend{ width = 0, height = 0, state = nil, instance = nil, context = nil }

function Canvas:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    local function on(name) return { GestureRange:new{ ges = name, range = self.dimen, rate = 30 } } end
    self.ges_events = { InkTap = on("tap"), InkPan = on("pan"), InkRelease = on("pan_release"), InkSwipe = on("swipe") }
    local W, H = self.width, self.height
    local m = math.floor(math.min(W, H) * .025)
    if W > H then
        local left = math.floor(W * .64)
        self.month_box = { x = m, y = m, w = left - m, h = H - 2 * m }
        self.day_box = { x = left + m, y = m, w = W - left - 2 * m, h = H - 2 * m }
    else
        local top = math.floor(H * .58)
        self.month_box = { x = m, y = m, w = W - 2 * m, h = top - m }
        self.day_box = { x = m, y = top + m, w = W - 2 * m, h = H - top - 2 * m }
    end
    self.u = math.floor(math.min(self.month_box.w / 14, self.month_box.h / 12))
    local b, u = self.month_box, self.u
    self.grid = { x = b.x + math.floor(u * .3), y = b.y + math.floor(u * 2.9), w = b.w - math.floor(u * .6), h = b.h - math.floor(u * 3.1) }
end

function Canvas:hit(list, x, y, w, h, fn) list[#list + 1] = { x = x, y = y, w = w, h = h, fn = fn } end

-- Tage eines Monats (nur Raster); glide = {x, y} fuer die wandernde Auswahl
function Canvas:paintGrid(bb, ox, oy, year, month, hits, glide)
    local g, u, state = self.grid, self.u, self.state
    local first, days = Date.weekdayMonday(year, month, 1), Date.daysInMonth(year, month)
    local rows = math.ceil((first + days) / 7)
    local cw, ch = g.w / 7, g.h / rows
    local ty, tm, td = Date.today()
    local d = math.floor(math.min(cw, ch) * .46)
    local function center(day)
        local slot = first + day - 1
        return math.floor(ox + (slot % 7) * cw + cw / 2), math.floor(oy + math.floor(slot / 7) * ch + d * .65)
    end
    local sy, sm, sd = Date.parse(state.selected)
    if sy == year and sm == month then
        local cx, cy = center(sd)
        if glide then cx, cy = glide.x, glide.y end
        round(bb, cx - math.floor(d / 2), cy - math.floor(d / 2), d, d, d / 2, INK)
    end
    for day = 1, days do
        local cx, cy = center(day)
        local key = Date.key(year, month, day)
        local selected = key == state.selected and not glide
        local today = year == ty and month == tm and day == td
        if today and not selected then round(bb, cx - math.floor(d / 2), cy - math.floor(d / 2), d, d, d / 2, ACCENT) end
        local size = math.floor(d * .46)
        text(bb, tostring(day), cx, cy - math.floor(size * .7), size, (selected or today) and WHITE or INK, selected or today, nil, "center")
        local events = eventsFor(state, key)
        local py, pill = cy + math.floor(d * .6), math.floor(u * .42)
        for i, event in ipairs(events) do
            if py + pill > cy - d * .65 + ch or i > 2 then break end
            local color = TAGS[event.id % #TAGS + 1]
            round(bb, math.floor(cx - cw * .42), py, math.floor(cw * .84), pill, pill / 3, color)
            text(bb, event.title, cx, py, math.floor(pill * .68), WHITE, true, math.floor(cw * .76), "center")
            py = py + pill + 3
        end
        if hits then
            local col, row = (first + day - 1) % 7, math.floor((first + day - 1) / 7)
            self:hit(hits, math.floor(ox + col * cw), math.floor(oy + row * ch), math.floor(cw), math.floor(ch), function() self:select(key, cx, cy) end)
        end
    end
    self.center = center
end

-- slide 0..1: Karten der rechten Seite fliegen nacheinander ein
function Canvas:paintAll(bb, hits, slide, glide)
    slide = slide or 1
    local state, u = self.state, self.u
    local b = self.month_box
    rect(bb, 0, 0, self.width, self.height, PAPER)
    round(bb, b.x, b.y, b.w, b.h, u * .6, CARD)
    local tw = text(bb, MONTHS[state.month], b.x + math.floor(u * .6), b.y + math.floor(u * .25), math.floor(u * 1.05), INK, true)
    text(bb, tostring(state.year), b.x + math.floor(u * .9) + tw, b.y + math.floor(u * .62), math.floor(u * .65), ACCENT)
    local function button(label, x, w, fn)
        local h, y = math.floor(u * 1.05), b.y + math.floor(u * .45)
        round(bb, x, y, w, h, h / 2, PAPER)
        text(bb, label, x + math.floor(w / 2), y + math.floor(h * .18), math.floor(h * .48), INK, true, w, "center")
        if hits then self:hit(hits, x, y, w, h, fn) end
    end
    local right, bw = b.x + b.w - math.floor(u * .5), math.floor(u * 1.1)
    button("›", right - bw, bw, function() self:turn(1) end)
    button(_("Today"), right - bw - math.floor(u * 2.5), math.floor(u * 2.3), function()
        local y, m, d = Date.today(); selectDate(state, Date.key(y, m, d)); self:redraw(); self:animateDay()
    end)
    button("‹", right - 2 * bw - math.floor(u * 2.7), bw, function() self:turn(-1) end)
    local g = self.grid
    for i, name in ipairs(WEEKDAYS) do
        text(bb, name:upper(), math.floor(g.x + (i - .5) * g.w / 7), g.y - math.floor(u * .8), math.floor(u * .34), i > 5 and ACCENT or SOFT, true, nil, "center")
    end
    rect(bb, g.x, g.y - math.floor(u * .2), g.w, 2, LINE)
    self:paintGrid(bb, g.x, g.y, state.year, state.month, hits, glide)
    self:paintDay(bb, hits, slide)
end

function Canvas:paintDay(bb, hits, slide)
    local state, u, b = self.state, self.u, self.day_box
    local y, m, d = Date.parse(state.selected)
    local hero = math.floor(math.min(u * 3.8, b.h * .32))
    round(bb, b.x, b.y, b.w, b.h, u * .6, CARD)
    round(bb, b.x, b.y, b.w, hero, u * .6, INK)
    local pad = math.floor(u * .55)
    text(bb, tostring(d), b.x + pad, b.y, math.floor(hero * .55), WHITE, true)
    text(bb, WEEKDAYS_LONG[Date.weekdayMonday(y, m, d) + 1], b.x + pad, b.y + math.floor(hero * .66), math.floor(hero * .15), ACCENT, true, b.w - 2 * pad)
    text(bb, MONTHS[m] .. " " .. y, b.x + b.w - pad, b.y + math.floor(hero * .68), math.floor(hero * .12), LINE, false, b.w / 2, "right")
    local add_h = math.floor(u * 1.4)
    local add_y = b.y + b.h - add_h - pad
    local events = eventsFor(state, state.selected)
    table.sort(events, function(a, c) return (a.time or "") < (c.time or "") end)
    local cy, ch = b.y + hero + pad, math.floor(u * 1.7)
    if #events == 0 then
        local mid = math.floor((cy + add_y) / 2)
        text(bb, _("A free day"), b.x + math.floor(b.w / 2), mid - u, math.floor(u * .75), INK, true, b.w, "center")
        text(bb, _("Nothing planned yet."), b.x + math.floor(b.w / 2), mid + math.floor(u * .1), math.floor(u * .45), SOFT, false, b.w, "center")
    end
    for i, event in ipairs(events) do
        if cy + ch > add_y - u * .7 then
            text(bb, "+" .. (#events - i + 1) .. " " .. _("more"), b.x + pad, cy, math.floor(u * .4), SOFT, true)
            break
        end
        local p = math.max(0, math.min(1, slide * 1.6 - (i - 1) * .15))
        local x = b.x + pad + math.floor((1 - p) * (b.w - 2 * pad))
        local w = b.x + b.w - pad - x
        if w > u then
            round(bb, x, cy, w, ch, u * .35, PAPER)
            round(bb, x + math.floor(u * .25), cy + math.floor(u * .3), math.floor(u * .16), ch - math.floor(u * .6), u * .08, TAGS[event.id % #TAGS + 1])
            text(bb, event.title, x + math.floor(u * .7), cy + math.floor(u * .2), math.floor(u * .55), INK, true, math.max(1, w - u))
            text(bb, event.time or _("All day"), x + math.floor(u * .7), cy + math.floor(u * .95), math.floor(u * .38), SOFT, false, math.max(1, w - u))
            if hits then self:hit(hits, x, cy, w, ch, function() deleteEvent(state, self.context, event) end) end
        end
        cy = cy + ch + math.floor(u * .3)
    end
    round(bb, b.x + pad, add_y, b.w - 2 * pad, add_h, add_h / 2, ACCENT)
    text(bb, _("+  New event"), b.x + math.floor(b.w / 2), add_y + math.floor(add_h * .2), math.floor(add_h * .42), WHITE, true, b.w, "center")
    if hits then self:hit(hits, b.x + pad, add_y, b.w - 2 * pad, add_h, function() addEvent(self.instance, self.context) end) end
    if state.notice then text(bb, state.notice, b.x + pad, add_y - math.floor(u * .6), math.floor(u * .35), ACCENT, true, b.w - 2 * pad) end
end

-- Zeichnet in einen Puffer und zeigt ihn mit Dithering
function Canvas:redraw(mode, slide, glide, target)
    local screen = target or Device.screen.bb
    local buffer = Blitbuffer.new(self.width, self.height, screen:getType())
    self.hits = {}
    self:paintAll(buffer, self.hits, slide, glide)
    screen:blitFrom(buffer, self.dimen.x, self.dimen.y, 0, 0, self.width, self.height)
    buffer:free()
    if not target then UIManager:setDirty(nil, mode or "ui", self.dimen:copy(), true) end
end

function Canvas:animate(frames, draw, done)
    self.generation = (self.generation or 0) + 1
    local generation, i = self.generation, 0
    self.busy = true
    local function step()
        if generation ~= self.generation then return end
        i = i + 1
        local t = 1 - (1 - i / frames) ^ 3
        draw(t)
        if i < frames then UIManager:scheduleIn(.03, step)
        else self.busy = false; if done then done() end end
    end
    step()
end

function Canvas:animateDay(glide_from, glide_to)
    self:animate(6, function(t)
        local glide = glide_from and t < 1 and { x = math.floor(glide_from.x + (glide_to.x - glide_from.x) * t), y = math.floor(glide_from.y + (glide_to.y - glide_from.y) * t) }
        self:redraw(t == 1 and "ui" or "fast", t, glide or nil)
    end)
end

function Canvas:select(key, x, y)
    local _, _, old = Date.parse(self.state.selected)
    local sy, sm = Date.parse(self.state.selected)
    local from
    if sy == self.state.year and sm == self.state.month and self.center then
        local ox, oy = self.center(old)
        from = { x = ox, y = oy }
    end
    selectDate(self.state, key)
    self:animateDay(from, { x = x, y = y })
end

-- Live-Blaettern: Raster folgt dem Finger
function Canvas:prepare()
    if self.sheets then return end
    local g, state = self.grid, self.state
    self.sheets = {}
    for delta = -1, 1 do
        local year, month = Date.shiftMonth(state.year, state.month, delta)
        local sheet = Blitbuffer.new(g.w, g.h, Device.screen.bb:getType())
        rect(sheet, 0, 0, g.w, g.h, CARD)
        local saved = self.center
        self:paintGrid(sheet, 0, 0, year, month)
        self.center = saved
        self.sheets[delta] = sheet
    end
end

function Canvas:drag(offset, mode)
    local g, screen = self.grid, Device.screen.bb
    local x, y = self.dimen.x + g.x, self.dimen.y + g.y
    offset = math.floor(clamp(offset, -g.w, g.w))
    local side = offset < 0 and 1 or -1
    if offset >= 0 then
        screen:blitFrom(self.sheets[0], x + offset, y, 0, 0, g.w - offset, g.h)
        screen:blitFrom(self.sheets[side], x, y, g.w - offset, 0, offset, g.h)
    else
        screen:blitFrom(self.sheets[0], x, y, -offset, 0, g.w + offset, g.h)
        screen:blitFrom(self.sheets[side], x + g.w + offset, y, 0, 0, -offset, g.h)
    end
    self.offset = offset
    UIManager:setDirty(nil, mode or "fast", Geom:new{ x = x, y = y, w = g.w, h = g.h }, true)
end

function Canvas:freeSheets()
    for _, sheet in pairs(self.sheets or {}) do sheet:free() end
    self.sheets, self.offset = nil, nil
end

-- delta: 1 naechster, -1 voriger Monat, 0 zurueckschnappen
function Canvas:turn(delta)
    self:prepare()
    local from, to = self.offset or 0, -delta * self.grid.w
    self:animate(6, function(t) self:drag(from + (to - from) * t) end, function()
        self:freeSheets()
        if delta ~= 0 then self.state.year, self.state.month = Date.shiftMonth(self.state.year, self.state.month, delta) end
        self:redraw("ui")
    end)
end

function Canvas:onInkTap(_, ges)
    if self.busy then return true end
    local x, y = ges.pos.x - self.dimen.x, ges.pos.y - self.dimen.y
    for _, h in ipairs(self.hits or {}) do
        if x >= h.x and x < h.x + h.w and y >= h.y and y < h.y + h.h then h.fn(); return true end
    end
    return true
end

function Canvas:onInkPan(_, ges)
    if self.busy or not ges.relative or math.abs(ges.relative.x) < math.abs(ges.relative.y) then return false end
    self:prepare()
    self:drag(ges.relative.x)
    return true
end

function Canvas:onInkRelease()
    if not self.offset or self.busy then return false end
    local limit = self.grid.w * .25
    self:turn(self.offset < -limit and 1 or self.offset > limit and -1 or 0)
    return true
end

function Canvas:onInkSwipe(_, ges)
    if self.busy then return true end
    if ges.direction == "west" then self:turn(1) elseif ges.direction == "east" then self:turn(-1) else return self:onInkRelease() end
    return true
end

function Canvas:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local intro = not self.state.shown and bb == Device.screen.bb
    self:redraw(nil, intro and 0 or 1, nil, bb)
    if intro then
        self.state.shown = true
        UIManager:nextTick(function() self:animateDay() end)
    end
end

return {
    id = "calendar",
    version = "2.0.0",
    title = "Calendar",
    subtitle = "Local monthly planner",
    symbol = "C",
    logo = "calendar",
    buildPane = function(instance, context)
        local state = stateFor(instance)
        local pane = Canvas:new{ width = context.dimen.w, height = context.dimen.h, state = state, instance = instance, context = context }
        state.canvas = pane
        function pane:onDeactivate()
            self.generation = (self.generation or 0) + 1
            if state.canvas == self then state.shown, state.canvas = nil, nil end
            self:freeSheets()
            save(state)
        end
        return pane
    end,
}
