-- Board Games: Chess, Connect Four, Reversi, Checkers, Tic-Tac-Toe (AppDock DApp, color)
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local Screen = Device.screen

local function rgb(r, g, b) return Blitbuffer.ColorRGB32(r, g, b, 255) end
local C = {
    bg = rgb(255,255,255), ink = rgb(0,0,0), red = rgb(220,30,40), yellow = rgb(255,200,0),
    blue = rgb(25,80,200), green = rgb(20,140,70), light = rgb(245,222,179), dark = rgb(150,90,45),
    mark = rgb(0,200,220), white = rgb(255,255,255), black = rgb(30,30,30),
}

local function clone(s)
    local n = {}
    for k, v in pairs(s) do n[k] = v end
    n.b = {}
    for i = 1, s.w * s.h do n.b[i] = s.b[i] end
    return n
end
local function at(s, x, y)
    if x < 1 or y < 1 or x > s.w or y > s.h then return nil end
    return s.b[(y - 1) * s.w + x]
end
local function set(s, x, y, v) s.b[(y - 1) * s.w + x] = v end
local function board(w, h)
    local s = { w = w, h = h, turn = 1, b = {} }
    for i = 1, w * h do s.b[i] = 0 end
    return s
end

-- Line games (Connect Four / Tic-Tac-Toe)
local DIRS = { {1,0}, {0,1}, {1,1}, {1,-1} }
local function lines(s, len, fn)
    for y = 1, s.h do for x = 1, s.w do for _, d in ipairs(DIRS) do
        if at(s, x + d[1]*(len-1), y + d[2]*(len-1)) then
            local a, b = 0, 0
            for i = 0, len - 1 do
                local v = at(s, x + d[1]*i, y + d[2]*i)
                if v == 1 then a = a + 1 elseif v == 2 then b = b + 1 end
            end
            fn(a, b)
        end
    end end end
end
local function lineGame(title, w, h, len, gravity, colors)
    local G = { title = title, colors = colors, bg = gravity and C.blue or C.white, disc = gravity }
    function G.new() return board(w, h) end
    function G.moves(s)
        local m = {}
        if G.winner(s) then return m end
        for x = 1, w do
            if gravity then
                for y = h, 1, -1 do
                    if at(s, x, y) == 0 then m[#m+1] = { x = x, y = y }; break end
                end
            else
                for y = 1, h do if at(s, x, y) == 0 then m[#m+1] = { x = x, y = y } end end
            end
        end
        return m
    end
    function G.apply(s, m) set(s, m.x, m.y, s.turn); s.turn = 3 - s.turn end
    function G.winner(s)
        local win
        lines(s, len, function(a, b) if a == len then win = 1 elseif b == len then win = 2 end end)
        if win then return win end
        for i = 1, w * h do if s.b[i] == 0 then return nil end end
        return 0
    end
    function G.eval(s, p)
        local score = 0
        lines(s, len, function(a, b)
            if p == 2 then a, b = b, a end
            if b == 0 then score = score + a * a * a end
            if a == 0 then score = score - b * b * b end
        end)
        return score
    end
    return G
end

-- Reversi
local Rev = { title = "Reversi", colors = { C.black, C.white }, bg = C.green, disc = true, grid = true }
local function flips(s, x, y, p)
    local out = {}
    if at(s, x, y) ~= 0 then return out end
    for dx = -1, 1 do for dy = -1, 1 do
        if dx ~= 0 or dy ~= 0 then
            local run, i = {}, 1
            while at(s, x + dx*i, y + dy*i) == 3 - p do
                run[#run+1] = { x + dx*i, y + dy*i }; i = i + 1
            end
            if at(s, x + dx*i, y + dy*i) == p then
                for _, c in ipairs(run) do out[#out+1] = c end
            end
        end
    end end
    return out
end
function Rev.new()
    local s = board(8, 8)
    set(s,4,4,2); set(s,5,5,2); set(s,4,5,1); set(s,5,4,1)
    return s
end
function Rev.moves(s)
    local m = {}
    for y = 1, 8 do for x = 1, 8 do
        local f = flips(s, x, y, s.turn)
        if #f > 0 then m[#m+1] = { x = x, y = y, f = f } end
    end end
    return m
end
function Rev.apply(s, m)
    set(s, m.x, m.y, s.turn)
    for _, c in ipairs(m.f) do set(s, c[1], c[2], s.turn) end
    s.turn = 3 - s.turn
    if #Rev.moves(s) == 0 then s.turn = 3 - s.turn end
end
local function count(s, p)
    local n = 0
    for i = 1, s.w * s.h do if s.b[i] == p then n = n + 1 end end
    return n
end
function Rev.winner(s)
    if #Rev.moves(s) > 0 then return nil end
    local a, b = count(s, 1), count(s, 2)
    return a > b and 1 or b > a and 2 or 0
end
function Rev.eval(s, p)
    local v = count(s, p) - count(s, 3 - p)
    for _, c in ipairs({ {1,1}, {1,8}, {8,1}, {8,8} }) do
        local o = at(s, c[1], c[2])
        if o == p then v = v + 25 elseif o == 3 - p then v = v - 25 end
    end
    return v
end

-- Checkers (8x8, forced capture, king moves one square in any direction)
local Dame = { title = "Checkers", colors = { C.red, C.white }, checker = true, disc = true, select = true }
function Dame.new()
    local s = board(8, 8)
    for y = 1, 8 do for x = 1, 8 do
        if (x + y) % 2 == 1 then
            if y <= 3 then set(s, x, y, 2) elseif y >= 6 then set(s, x, y, 1) end
        end
    end end
    return s
end
function Dame.moves(s)
    local quiet, jumps = {}, {}
    for y = 1, 8 do for x = 1, 8 do
        local v = at(s, x, y)
        if v ~= 0 and (v - 1) % 2 + 1 == s.turn and (not s.chain or s.chain == (y-1)*8 + x) then
            local dys = v > 2 and { -1, 1 } or { s.turn == 1 and -1 or 1 }
            for _, dy in ipairs(dys) do for dx = -1, 1, 2 do
                local n = at(s, x+dx, y+dy)
                if n == 0 then
                    quiet[#quiet+1] = { fx = x, fy = y, x = x+dx, y = y+dy }
                elseif n and (n - 1) % 2 + 1 ~= s.turn and at(s, x+2*dx, y+2*dy) == 0 then
                    jumps[#jumps+1] = { fx = x, fy = y, x = x+2*dx, y = y+2*dy, jump = true }
                end
            end end
        end
    end end
    if #jumps > 0 then return jumps end
    return quiet
end
function Dame.apply(s, m)
    local v, crowned = at(s, m.fx, m.fy), false
    set(s, m.fx, m.fy, 0)
    if v <= 2 and m.y == (s.turn == 1 and 1 or 8) then v, crowned = v + 2, true end
    set(s, m.x, m.y, v)
    s.chain = nil
    if m.jump then
        set(s, (m.fx + m.x)/2, (m.fy + m.y)/2, 0)
        if not crowned then
            s.chain = (m.y-1)*8 + m.x
            local n = Dame.moves(s)
            if n[1] and n[1].jump then return end
            s.chain = nil
        end
    end
    s.turn = 3 - s.turn
end
function Dame.winner(s)
    if #Dame.moves(s) == 0 then return 3 - s.turn end
end
function Dame.eval(s, p)
    local v = 0
    for i = 1, 64 do
        local c = s.b[i]
        if c ~= 0 then
            local val = c > 2 and 5 or 2
            v = v + (((c-1) % 2 + 1 == p) and val or -val)
        end
    end
    return v
end

-- Chess (castling, en passant, always promotes to queen)
-- 1 pawn, 2 knight, 3 bishop, 4 rook, 5 queen, 6 king; black = +10
local Chess = { title = "Chess", colors = { C.white, C.black }, checker = true, select = true, chess = true }
local KN = { {1,2},{2,1},{-1,2},{-2,1},{1,-2},{2,-1},{-1,-2},{-2,-1} }
local DIA = { {1,1},{1,-1},{-1,1},{-1,-1} }
local ORT = { {1,0},{-1,0},{0,1},{0,-1} }
local ALL = { {1,1},{1,-1},{-1,1},{-1,-1},{1,0},{-1,0},{0,1},{0,-1} }
local function owner(v) return v > 10 and 2 or 1 end
function Chess.new()
    local s = board(8, 8)
    for x, t in ipairs({ 4,2,3,5,6,3,2,4 }) do
        set(s,x,1,t+10); set(s,x,2,11); set(s,x,7,1); set(s,x,8,t)
    end
    s.touched = {}
    return s
end
local function attacked(s, x, y, by)
    local o = by == 2 and 10 or 0
    local py = by == 1 and y + 1 or y - 1
    if at(s,x-1,py) == o+1 or at(s,x+1,py) == o+1 then return true end
    for _, d in ipairs(KN) do if at(s,x+d[1],y+d[2]) == o+2 then return true end end
    for i, d in ipairs(ALL) do
        local n = 1
        while at(s,x+d[1]*n,y+d[2]*n) == 0 do n = n + 1 end
        local v = at(s,x+d[1]*n,y+d[2]*n)
        if v and (v == o+5 or v == o+(i <= 4 and 3 or 4) or (n == 1 and v == o+6)) then return true end
    end
    return false
end
local function inCheck(s, p)
    local k = p == 2 and 16 or 6
    for i = 1, 64 do
        if s.b[i] == k then return attacked(s, (i-1)%8+1, math.floor((i-1)/8)+1, 3-p) end
    end
    return true
end
local function move(s, m)
    local v, i, j = at(s,m.fx,m.fy), (m.fy-1)*8+m.fx, (m.y-1)*8+m.x
    local t = v % 10
    if m.ep then set(s, m.x, m.fy, 0) end
    if m.castle then
        local from, to = m.x == 7 and 8 or 1, m.x == 7 and 6 or 4
        set(s, to, m.y, at(s, from, m.y)); set(s, from, m.y, 0)
    end
    if t == 1 and (m.y == 1 or m.y == 8) then v = v + 4 end
    set(s,m.fx,m.fy,0); set(s,m.x,m.y,v)
    local touched = {}
    for k in pairs(s.touched) do touched[k] = true end
    touched[i], touched[j] = true, true
    s.touched = touched
    s.ep = (t == 1 and math.abs(m.y - m.fy) == 2) and (m.y + m.fy)/2*8 - 8 + m.x or nil
end
function Chess.moves(s)
    local out, p = {}, s.turn
    local function add(fx, fy, x, y, extra)
        local m = { fx = fx, fy = fy, x = x, y = y, ep = extra == "ep", castle = extra == "c" }
        local n = clone(s); move(n, m)
        if not inCheck(n, p) then out[#out+1] = m end
    end
    local function free(v) return v and (v == 0 or owner(v) ~= p) end
    for y = 1, 8 do for x = 1, 8 do
        local v = at(s,x,y)
        if v ~= 0 and owner(v) == p then
            local t = v % 10
            if t == 1 then
                local d = p == 1 and -1 or 1
                if at(s,x,y+d) == 0 then
                    add(x,y,x,y+d)
                    if y == (p == 1 and 7 or 2) and at(s,x,y+2*d) == 0 then add(x,y,x,y+2*d) end
                end
                for dx = -1, 1, 2 do
                    local q = at(s,x+dx,y+d)
                    if q and q ~= 0 and owner(q) ~= p then add(x,y,x+dx,y+d)
                    elseif q == 0 and s.ep == (y+d-1)*8 + x+dx then add(x,y,x+dx,y+d,"ep") end
                end
            else
                local dirs = t == 2 and KN or t == 3 and DIA or t == 4 and ORT or ALL
                for _, d in ipairs(dirs) do
                    local n = 1
                    while free(at(s,x+d[1]*n,y+d[2]*n)) do
                        add(x,y,x+d[1]*n,y+d[2]*n)
                        if t == 2 or t == 6 or at(s,x+d[1]*n,y+d[2]*n) ~= 0 then break end
                        n = n + 1
                    end
                end
            end
            if t == 6 and x == 5 and y == (p == 1 and 8 or 1) and not s.touched[(y-1)*8+5]
                and not attacked(s,5,y,3-p) then
                local rook = p == 1 and 4 or 14
                if at(s,8,y) == rook and not s.touched[(y-1)*8+8] and at(s,6,y) == 0 and at(s,7,y) == 0
                    and not attacked(s,6,y,3-p) then add(x,y,7,y,"c") end
                if at(s,1,y) == rook and not s.touched[(y-1)*8+1] and at(s,2,y) == 0 and at(s,3,y) == 0
                    and at(s,4,y) == 0 and not attacked(s,4,y,3-p) then add(x,y,3,y,"c") end
            end
        end
    end end
    return out
end
function Chess.apply(s, m) move(s, m); s.turn = 3 - s.turn end
function Chess.winner(s)
    if #Chess.moves(s) == 0 then return inCheck(s, s.turn) and 3 - s.turn or 0 end
    local n = 0
    for i = 1, 64 do if s.b[i] ~= 0 then n = n + 1 end end
    if n == 2 then return 0 end
end
local VAL = { 100, 300, 310, 500, 900, 0 }
function Chess.eval(s, p)
    local sum = 0
    for i = 1, 64 do
        local v = s.b[i]
        if v ~= 0 then
            local x, y = (i-1)%8+1, math.floor((i-1)/8)+1
            local val = VAL[v%10]
            if v%10 ~= 6 then val = val + 14 - 2*(math.abs(x-4.5) + math.abs(y-4.5)) end
            sum = sum + (owner(v) == p and val or -val)
        end
    end
    return sum
end

local ART = {
    { "......","............","....####....","...######...","....####....",".....##.....","....####....","....####....","...######...","..########..","..########..","............" },
    { "............",".....#.#....","....#####...","...##.####..","..########..",".####.####..",".##..#####..","....#####...","...#####....","..########..","..########..","............" },
    { ".....##.....",".....##.....","....###.....","...###.##...","...##.###...","...######...","....####....",".....##.....","....####....","..########..",".##########.","............" },
    { "............","..##.##.##..","..##.##.##..","..########..","...######...","...######...","...######...","...######...","..########..",".##########.",".##########.","............" },
    { "............",".#...##...#.",".##..##..##.",".##.####.##.",".###.##.###.",".##########.","..########..","...######...","...######...","..########..",".##########.","............" },
    { ".....##.....","...######...",".....##.....",".###.##.###.","############","############",".##########.","..########..","...######...","..########..",".##########.","............" },
}

local GAMES = {
    Chess,
    lineGame("Connect Four", 7, 6, 4, true, { C.red, C.yellow }),
    Rev, Dame,
    lineGame("Tic-Tac-Toe", 3, 3, 3, false, { C.red, C.blue }),
}

-- Computer opponent: own move vs. best reply (2 plies)
local function search(G, s, p, depth)
    local w = G.winner(s)
    if w then return w == p and 100000 + depth or w == 0 and 0 or -100000 - depth end
    if depth == 0 then return G.eval(s, p) end
    local best
    local mine = s.turn == p
    for _, m in ipairs(G.moves(s)) do
        local n = clone(s); G.apply(n, m)
        local v = search(G, n, p, depth - 1)
        if not best or (mine and v > best) or (not mine and v < best) then best = v end
    end
    return best or G.eval(s, p)
end
local function aiMove(G, s)
    local best, pick = nil, {}
    for _, m in ipairs(G.moves(s)) do
        local n = clone(s); G.apply(n, m)
        local v = search(G, n, s.turn, 1)
        if not best or v > best then best, pick = v, { m }
        elseif v == best then pick[#pick+1] = m end
    end
    return pick[math.random(#pick)]
end

local View = InputContainer:extend{ w = 0, h = 0, st = nil, context = nil }

function View:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.w, h = self.h }
    self.hits = {}
    self.ges_events = { TapBoard = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end
function View:getSize() return Geom:new{ w = self.w, h = self.h } end

local function rect(bb, x, y, w, h, c)
    bb:paintRectRGB32(math.floor(x), math.floor(y), math.ceil(w), math.ceil(h), c)
end
local function circle(bb, cx, cy, r, c)
    cx, cy, r = math.floor(cx), math.floor(cy), math.floor(r)
    for dy = -r, r do
        local dx = math.floor(math.sqrt(r*r - dy*dy))
        rect(bb, cx - dx, cy + dy, 2*dx + 1, 1, c)
    end
end
local function mix(a, b, t) return math.floor(a + (b - a)*t) end
local function gradient(bb, x, y, w, h, a, b)
    for i = 0, h - 1, 4 do
        local t = i / h
        bb:paintRectRGB32(x, y+i, w, math.min(4, h-i), rgb(mix(a[1],b[1],t), mix(a[2],b[2],t), mix(a[3],b[3],t)))
    end
end
-- Hill ridge made of layered sine waves
local function ridge(bb, x, y, w, h, base, amp, freq, c)
    for i = 0, w - 1, 4 do
        local top = math.floor(h*(base + amp*math.sin(i/w*freq) + amp*0.4*math.sin(i/w*freq*2.7 + 1)))
        bb:paintRectRGB32(x+i, y+top, math.min(4, w-i), h-top, c)
    end
end
local BACKGROUNDS = {
    { "Sunset", function(bb, x, y, w, h)
        gradient(bb, x, y, w, h, {70,30,120}, {255,150,60})
        circle(bb, x+w*0.72, y+h*0.62, w*0.13, C.yellow)
        ridge(bb, x, y, w, h, 0.76, 0.06, 7, rgb(120,40,90))
        ridge(bb, x, y, w, h, 0.88, 0.04, 11, rgb(50,20,60))
    end },
    { "Mountains", function(bb, x, y, w, h)
        gradient(bb, x, y, w, h, {60,140,230}, {210,235,255})
        ridge(bb, x, y, w, h, 0.62, 0.12, 9, rgb(110,130,170))
        ridge(bb, x, y, w, h, 0.78, 0.07, 6, rgb(40,130,80))
        ridge(bb, x, y, w, h, 0.90, 0.04, 13, rgb(20,85,50))
    end },
    { "Night Sky", function(bb, x, y, w, h)
        gradient(bb, x, y, w, h, {5,8,35}, {50,40,110})
        for i = 1, 90 do
            circle(bb, x + 3 + (i*7919) % (w-6), y + 3 + (i*104729) % math.floor(h*0.8), 1 + i % 3 / 2, C.white)
        end
        circle(bb, x+w*0.8, y+h*0.14, w*0.07, rgb(245,240,200))
        ridge(bb, x, y, w, h, 0.88, 0.05, 8, rgb(10,10,30))
    end },
}

local function text(bb, str, cx, cy, size, fg)
    local t = TextWidget:new{ text = str, face = Font:getFace("cfont", size), bold = true, fgcolor = fg or C.ink }
    local d = t:getSize()
    t:paintTo(bb, math.floor(cx - d.w/2), math.floor(cy - d.h/2))
    if t.free then t:free() end
end

function View:button(bb, label, x, y, w, h, color, action)
    rect(bb, x, y, w, h, color)
    rect(bb, x+4, y+4, w-8, h-8, C.white)
    text(bb, label, x + w/2, y + h/2, 18)
    self.hits[#self.hits+1] = { x, y, w, h, action }
end

function View:paintTo(bb, x0, y0)
    self.dimen.x, self.dimen.y = x0, y0
    self.hits = {}
    local W, H, st = self.w, self.h, self.st
    BACKGROUNDS[st.bg or 1][2](bb, x0, y0, W, H)
    local bh = math.floor(math.min(Screen:scaleBySize(48), H / 9))
    if not st.game then
        rect(bb, x0 + W*0.2, y0 + bh*0.4, W*0.6, bh*1.2, C.white)
        text(bb, "Board Games", x0 + W/2, y0 + bh, 26)
        local colors = { C.black, C.blue, C.green, C.dark, C.red }
        for i, G in ipairs(GAMES) do
            self:button(bb, G.title, x0 + W*0.1, y0 + bh*(0.7 + i*1.15), W*0.8, bh, colors[i], function()
                st.game, st.s, st.sel = G, G.new(), nil
            end)
        end
        self:button(bb, st.ai and "Opponent: Computer" or "Opponent: Human",
            x0 + W*0.1, y0 + bh*7, W*0.8, bh*0.85, C.yellow, function() st.ai = not st.ai end)
        self:button(bb, "Background: " .. BACKGROUNDS[st.bg or 1][1], x0 + W*0.1, y0 + bh*7.95, W*0.8, bh*0.85,
            C.mark, function() st.bg = (st.bg or 1) % #BACKGROUNDS + 1 end)
        return
    end
    local G, s = st.game, st.s
    self:button(bb, "Menu", x0 + 8, y0 + 6, W/2 - 12, bh, C.blue, function() st.game = nil end)
    self:button(bb, "New", x0 + W/2 + 4, y0 + 6, W/2 - 12, bh, C.green, function() st.s, st.sel = G.new(), nil end)
    local win = G.winner(s)
    local status = win == 0 and "Draw!" or win and ("Player " .. win .. " wins!")
        or ("Player " .. s.turn .. "'s turn")
    if G == Rev then status = status .. "  (" .. count(s,1) .. ":" .. count(s,2) .. ")" end
    if G == Chess then
        status = win == 0 and "Draw!" or win and ("Checkmate! " .. (win == 1 and "White" or "Black") .. " wins")
            or (s.turn == 1 and "White" or "Black") .. " to move" .. (inCheck(s, s.turn) and " – Check!" or "")
    end
    rect(bb, x0 + 8, y0 + bh*1.2, W - 16, bh*0.8, C.white)
    circle(bb, x0 + bh/2 + 8, y0 + bh*1.6, bh*0.3, C.ink)
    circle(bb, x0 + bh/2 + 8, y0 + bh*1.6, bh*0.3 - 3, G.colors[win and win > 0 and win or s.turn])
    text(bb, status, x0 + W/2 + bh/3, y0 + bh*1.6, 18)

    local top = bh * 2.2
    local cell = math.floor(math.min((W - 16) / s.w, (H - top - 8) / s.h))
    local bx, by = x0 + math.floor((W - cell*s.w) / 2), y0 + math.floor(top)
    rect(bb, bx - 4, by - 4, cell*s.w + 8, cell*s.h + 8, C.ink)
    local targets = {}
    if not win then
        for _, m in ipairs(G.moves(s)) do
            if not G.select then
                if G == Rev then targets[(m.y-1)*s.w + m.x] = true end
            elseif st.sel == (m.fy-1)*s.w + m.fx then
                targets[(m.y-1)*s.w + m.x] = true
            end
        end
    end
    for y = 1, s.h do for x = 1, s.w do
        local px, py, i = bx + (x-1)*cell, by + (y-1)*cell, (y-1)*s.w + x
        local back = G.bg or C.white
        if G.checker then back = (x + y) % 2 == 1 and C.dark or C.light end
        if st.sel == i then back = C.mark end
        rect(bb, px, py, cell, cell, back)
        if G.grid or not (G.disc or G.chess) then rect(bb, px, py, cell, 2, C.ink); rect(bb, px, py, 2, cell, C.ink) end
        local v, cx, cy, r = s.b[i], px + cell/2, py + cell/2, cell*0.4
        if v ~= 0 and G.chess then
            local u = math.floor(cell / 12)
            local ox, oy = px + math.floor((cell - 12*u)/2), py + math.floor((cell - 12*u)/2)
            local white = owner(v) == 1
            for pass = 1, 2 do
                for row, line in ipairs(ART[v % 10]) do
                    for col in line:gmatch("()#") do
                        if pass == 1 then
                            rect(bb, ox+(col-1)*u-2, oy+(row-1)*u-2, u+4, u+4, white and C.black or C.white)
                        else
                            rect(bb, ox+(col-1)*u, oy+(row-1)*u, u, u, white and C.white or C.black)
                        end
                    end
                end
            end
        elseif v ~= 0 then
            circle(bb, cx, cy, r, C.ink)
            circle(bb, cx, cy, r - 3, G.colors[(v-1) % 2 + 1])
            if v > 2 then circle(bb, cx, cy, r*0.5, C.yellow) end
        elseif G.disc and G.bg == C.blue then
            circle(bb, cx, cy, r, C.white)
        end
        if targets[i] then circle(bb, cx, cy, cell*0.12, C.mark) end
    end end
    self.grid = { bx, by, cell }
end

function View:play(x, y)
    local st = self.st
    local G, s = st.game, st.s
    if G.winner(s) then return end
    local move
    for _, m in ipairs(G.moves(s)) do
        if G.select then
            if m.x == x and m.y == y and st.sel == (m.fy-1)*s.w + m.fx then move = m end
        elseif m.x == x and (m.y == y or G.disc and G.bg == C.blue) then move = m end
    end
    if not move then
        if G.select then
            local v = at(s, x, y)
            local p = G.chess and owner(v) or (v-1) % 2 + 1
            st.sel = (v ~= 0 and p == s.turn) and (y-1)*s.w + x or nil
        end
        return
    end
    G.apply(s, move)
    st.sel = s.chain
    if st.ai then
        while s.turn == 2 and not G.winner(s) do G.apply(s, aiMove(G, s)) end
        st.sel = s.chain
    end
end

function View:onTapBoard(_, ges)
    local px, py = ges.pos.x, ges.pos.y
    for _, h in ipairs(self.hits) do
        if px >= h[1] and px < h[1]+h[3] and py >= h[2] and py < h[2]+h[4] then
            h[5](); self.context.requestRebuild("ui"); return true
        end
    end
    if self.st.game and self.grid then
        local x = math.floor((px - self.grid[1]) / self.grid[3]) + 1
        local y = math.floor((py - self.grid[2]) / self.grid[3]) + 1
        if at(self.st.s, x, y) then
            self:play(x, y); self.context.requestRebuild("ui")
        end
    end
    return true
end

return {
    id = "brettspiele",
    title = "Board Games",
    subtitle = "Chess, Connect Four, Reversi, Checkers, Tic-Tac-Toe",
    symbol = "B",
    logo = "app_store",
    version = "1.2.0",
    buildPane = function(instance, context)
        instance.brettspiele = instance.brettspiele or { ai = true }
        return View:new{ w = context.dimen.w, h = context.dimen.h, st = instance.brettspiele, context = context }
    end,
}
