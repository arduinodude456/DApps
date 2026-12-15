-- AppDock SDK 0.5.1: Python-DApps mit DockUI in einer Sandbox
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local VerticalSpan = require("ui/widget/verticalspan")
local DataStorage = require("datastorage")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InputDialog = require("ui/widget/inputdialog")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local json = require("json")

local EMBED = nil --@EMBED

local isAndroid, android = pcall(require, "android")
local MEM = isAndroid and (android.getExternalStoragePath() .. "/pydappmem") or "/mnt/onboard/pydappmem"
local APY = isAndroid and (android.dir .. "/pysdk")
local PYVER = "3.14.11"
local PYSHA = "7d4ee7897a964d7045a4f0938d19491583a5e747165d69ad25dfa038189e8ab4" -- aarch64
local JAIL = "/tmp/appdock_sdk_jail"
local HOME = DataStorage:getDataDir() .. "/appdock_sdk" -- fuer Python unsichtbar

local RUNNER = [==[
import sys, os, json, ctypes, socket, signal, resource
RO = getattr(os, "ST_RDONLY", 1)
if not (os.statvfs("/").f_flag & RO and os.statvfs("/py").f_flag & RO):
    sys.exit("Sandbox unsicher (nicht schreibgeschuetzt) - Abbruch")
libc = ctypes.CDLL(None, use_errno=True)
for cap in range(41):
    libc.prctl(24, cap, 0, 0, 0)
hdr = (ctypes.c_uint32 * 2)(0x20080522, 0)
if libc.capset(hdr, (ctypes.c_uint32 * 6)()) != 0:
    sys.exit("Rechte konnten nicht entzogen werden - Abbruch")
resource.setrlimit(resource.RLIMIT_CPU, (30, 30))
signal.alarm(60)
BLOCK = "qndwbriqomqqaqhkasbh.supabase.co"  # DChat: komplett gesperrt
try:
    IPS = {a[4][0] for a in socket.getaddrinfo(BLOCK, 443)}
except OSError:
    IPS = set()
for m in [m for m in sys.modules if "ctypes" in m]:
    del sys.modules[m]
del ctypes, libc
def guard(ev, a, BAD=("subprocess.", "os.system", "os.exec", "os.posix_spawn", "os.spawn", "os.fork", "os.kill", "ctypes."), block=BLOCK, ips=frozenset(IPS)):
    if ev.startswith(BAD) or (ev == "import" and "ctypes" in a[0]):
        raise PermissionError("AppDock SDK: nicht erlaubt: " + ev)
    if ev in ("socket.getaddrinfo", "socket.gethostbyname") and block in str(a[0]).lower():
        raise PermissionError("AppDock SDK: DChat-Server gesperrt")
    if ev in ("socket.connect", "socket.sendto") and isinstance(a[-1], tuple) and a[-1][0] in ips:
        raise PermissionError("AppDock SDK: DChat-Server gesperrt")
sys.addaudithook(guard)
os.chdir("/mnt/onboard/pydappmem")
sys.path[:0] = ["/run", "."]
import runpy
runpy.run_path(sys.argv[1], run_name="__main__")
]==]

local DOCKUI = [==[
import json, sys
class Label:
    def __init__(self, text): self.d = {"t": "label", "text": str(text)}
class Button:
    def __init__(self, text, on_tap):
        self.d, self.cb = {"t": "button", "text": str(text)}, on_tap
class Input:
    def __init__(self, label, key, value=""):
        self.d, self.key = {"t": "input", "text": str(label), "key": key, "value": str(value)}, key
def run(build, state=None):
    req = json.loads(sys.argv[2])
    st = req.get("state") or dict(state or {})
    ev = req.get("event")
    if ev:
        items = build(st)
        i = ev["index"]
        if i < len(items):
            w = items[i]
            if isinstance(w, Button): w.cb(st)
            elif isinstance(w, Input): st[w.key] = ev["value"]
    print("\n\x01" + json.dumps({"state": st, "items": [w.d for w in build(st)]}))
]==]

local TEMPLATE = [==[import dockui as ui

def plus(state):
    state["n"] += 1

def build(state):
    return [ui.Label("Hallo " + state.get("name", "Welt")),
            ui.Input("Name", "name", state.get("name", "")),
            ui.Label(f"Zaehler: {state['n']}"),
            ui.Button("+1", plus)]

ui.run(build, state={"n": 0})
]==]

local SYSTEM = [[Du bist der Assistent im AppDock SDK (Kobo, E-Ink). Antworte auf Deutsch, Code vollstaendig in einem ```python Block.
Echtes Python 3.12, nur Standardbibliothek, kein pip. UI nur mit 'import dockui as ui':
ui.Label(text); ui.Button(text, callback(state)); ui.Input(label, key, value) schreibt state[key]; ui.run(build, state={...}); build(state) gibt eine Liste dieser Widgets zurueck.
Das Skript startet bei jedem Ereignis neu: alles Bleibende in state (JSON-faehig). build ohne Nebenwirkungen. Kein Canvas, keine Bilder, keine Overlays, keine Timer.
Erlaubt: Internet (urllib), Dateien nur im Arbeitsordner pydappmem (relative Pfade verwenden). Verboten: subprocess, fork, ctypes, DChat-Server, .adds, appdock.koplugin. Max. 30 s CPU.]]

local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function read(p)
    local f = io.open(p, "rb"); if not f then return end
    local s = f:read("*a"); f:close(); return s
end
local function write(p, s)
    local f = assert(io.open(p, "wb")); f:write(s); f:close()
end

-- Android: CPython wird per FFI in den (abgezweigten) KOReader-Prozess geladen
local GUARD = [==[
import sys, os, json, socket, signal, traceback, runpy, ssl, sqlite3, urllib.request
with open(os.path.join(RUN, "cfg.json")) as f: C = json.load(f)
out = open(os.path.join(RUN, "out.txt"), "w")
sys.stdout = sys.stderr = out
os.makedirs(C["mem"], exist_ok=True)
os.chdir(C["mem"])
sys.argv = ["script.py", C["req"]]
sys.path[:0] = [RUN, C["mem"]]
BLOCK = "qndwbriqomqqaqhkasbh.supabase.co"
try: IPS = {a[4][0] for a in socket.getaddrinfo(BLOCK, 443)}
except OSError: IPS = set()
W = (os.path.realpath(C["mem"]),)
R = W + tuple(os.path.realpath(p) for p in (C["home"], "/system", "/apex", "/dev/urandom"))
BADMOD = ("ctypes", "_ctypes", "_posixsubprocess", "_interpreters")
for m in [m for m in sys.modules if m.startswith(BADMOD)]: del sys.modules[m]
def guard(ev, a, W=W, R=R, ips=frozenset(IPS), block=BLOCK, bad=BADMOD, real=os.path.realpath, dec=os.fsdecode, P=os.PathLike,
          wf=os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND):
    def need(p, roots):
        if isinstance(p, (str, bytes, P)):
            q = real(dec(p))
            if not any(q == r or q.startswith(r + "/") for r in roots):
                raise PermissionError("AppDock SDK: Zugriff gesperrt: " + q)
    if ev.startswith(("subprocess.", "os.system", "os.exec", "os.posix_spawn", "os.spawn", "os.fork", "os.kill", "ctypes.")) or (ev == "import" and a[0].startswith(bad)):
        raise PermissionError("AppDock SDK: nicht erlaubt: " + ev)
    if ev == "open": need(a[0], W if (a[2] or 0) & wf else R)
    elif ev in ("os.listdir", "os.scandir", "os.chdir"): need(a[0], R)
    elif ev.startswith(("os.", "shutil.")) or ev == "sqlite3.connect":
        for x in a: need(x, W)
    elif ev in ("socket.getaddrinfo", "socket.gethostbyname") and block in str(a[0]).lower():
        raise PermissionError("AppDock SDK: DChat-Server gesperrt")
    elif ev in ("socket.connect", "socket.sendto") and isinstance(a[-1], tuple) and a[-1][0] in ips:
        raise PermissionError("AppDock SDK: DChat-Server gesperrt")
signal.alarm(60)
sys.addaudithook(guard)
try: runpy.run_path(os.path.join(RUN, "script.py"), run_name="__main__")
except BaseException: traceback.print_exc()
out.flush()
]==]

local function androidExec(script, req)
    local ffi = require("ffi")
    pcall(ffi.cdef, "int setenv(const char *, const char *, int);")
    pcall(ffi.cdef, "void Py_InitializeEx(int); int PyRun_SimpleString(const char *);")
    local run = APY .. "/run"
    os.execute("mkdir -p " .. q(run))
    write(run .. "/script.py", script)
    write(run .. "/dockui.py", DOCKUI)
    write(run .. "/guard.py", GUARD)
    write(run .. "/cfg.json", json.encode({ mem = MEM, home = APY, req = req }))
    os.remove(run .. "/out.txt")
    local pre = APY .. "/prefix"
    ffi.C.setenv("PYTHONHOME", pre, 1)
    ffi.C.setenv("PYTHONDONTWRITEBYTECODE", "1", 1)
    ffi.C.setenv("SSL_CERT_FILE", APY .. "/cacert.pem", 1)
    for _, l in ipairs({ "crypto_python", "ssl_python", "sqlite3_python" }) do
        pcall(ffi.load, pre .. "/lib/lib" .. l .. ".so", true)
    end
    local ok, lib = pcall(ffi.load, pre .. "/lib/libpython3.14.so", true)
    if not ok then return "Python laden fehlgeschlagen: " .. tostring(lib) end
    lib.Py_InitializeEx(0)
    lib.PyRun_SimpleString(string.format("RUN = %q\nexec(open(RUN + '/guard.py').read())", run))
    return (read(run .. "/out.txt") or "Keine Ausgabe von Python"):sub(-20000)
end

local function androidInstall()
    if require("ffi").arch ~= "arm64" then return "Nur fuer 64-Bit-ARM (aarch64) vorbereitet." end
    os.execute("mkdir -p " .. q(HOME) .. " " .. q(APY))
    local file = HOME .. "/python.tar.gz"
    local https, ltn12 = require("ssl.https"), require("ltn12")
    local _, status = https.request{ sink = ltn12.sink.file(io.open(file, "wb")),
        url = "https://www.python.org/ftp/python/" .. PYVER .. "/python-" .. PYVER .. "-aarch64-linux-android.tar.gz" }
    if status ~= 200 then return "Download fehlgeschlagen: " .. tostring(status) end
    local p = io.popen("sha256sum " .. q(file))
    local sum = p:read("*a"); p:close()
    if sum:match("^%x+") ~= PYSHA then os.remove(file); return "Pruefsumme falsch oder sha256sum fehlt - abgebrochen." end
    if os.execute("tar -xzf " .. q(file) .. " -C " .. q(APY)) ~= 0 then return "Entpacken fehlgeschlagen." end
    os.remove(file)
    local certs, dir = {}, "/system/etc/security/cacerts"
    for name in require("libs/libkoreader-lfs").dir(dir) do
        if name:sub(1, 1) ~= "." then certs[#certs + 1] = read(dir .. "/" .. name) end
    end
    write(APY .. "/cacert.pem", table.concat(certs, "\n"))
    write(APY .. "/ready", PYVER)
    return "Python " .. PYVER .. " ist installiert."
end

local function runtime()
    if isAndroid then return read(APY .. "/ready") and APY end
    local d = DataStorage:getDataDir()
    for _, r in ipairs({ d .. "/appdock/tools", d .. "/tools", "/mnt/onboard/.adds/appdock/tools",
        "/mnt/onboard/.adds/docklauncher/tools", "/mnt/onboard/.adds/koreader/tools" }) do
        r = r .. "/python-runtime"
        if read(r .. "/usr/bin/python3.12") then return r end
    end
end

-- Kobo-BusyBox hat kein "chroot": den Systemaufruf direkt per FFI nutzen (im Unterprozess)
local function chrootRun(jail, argv, env)
    local ffi = require("ffi")
    pcall(ffi.cdef, [[
        int pipe(int fds[2]); int fork(void); int dup2(int, int); int close(int);
        int chroot(const char *); int chdir(const char *);
        int execve(const char *, char *const argv[], char *const envp[]);
        void _exit(int); long read(int, void *, size_t); int waitpid(int, int *, int);
    ]])
    local function cstrs(t)
        local keep, a = {}, ffi.new("char*[?]", #t + 1)
        for i, v in ipairs(t) do keep[i] = ffi.new("char[?]", #v + 1, v); a[i - 1] = keep[i] end
        a[#t] = nil
        return a, keep
    end
    local fds = ffi.new("int[2]")
    if ffi.C.pipe(fds) ~= 0 then return "pipe fehlgeschlagen" end
    local a, ka = cstrs(argv)
    local e, ke = cstrs(env)
    local pid = ffi.C.fork()
    if pid < 0 then return "fork fehlgeschlagen" end
    if pid == 0 then
        ffi.C.dup2(fds[1], 1); ffi.C.dup2(fds[1], 2)
        ffi.C.close(fds[0]); ffi.C.close(fds[1])
        if ffi.C.chroot(jail) ~= 0 or ffi.C.chdir("/") ~= 0 then ffi.C._exit(126) end
        ffi.C.execve(argv[1], a, e)
        ffi.C._exit(127)
    end
    ffi.C.close(fds[1])
    local buf, out, total = ffi.new("char[4096]"), {}, 0
    while true do
        local n = tonumber(ffi.C.read(fds[0], buf, 4096))
        if n <= 0 then break end
        if total < 20000 then out[#out + 1] = ffi.string(buf, n); total = total + n end
    end
    ffi.C.close(fds[0])
    ffi.C.waitpid(pid, nil, 0)
    return table.concat(out):sub(1, 20000)
end

-- baut die Sandbox und startet ein Skript; laeuft im Unterprozess
local function execute(py, script, req)
    if isAndroid then return androidExec(script, req) end
    os.execute("mkdir -p " .. q(HOME) .. " " .. MEM .. " " .. JAIL)
    write(HOME .. "/runner.py", RUNNER)
    write(HOME .. "/dockui.py", DOCKUI)
    write(HOME .. "/script.py", script)
    write(HOME .. "/run.sh", table.concat({
        "set -e", "J=" .. JAIL,
        "grep -q \" $J \" /proc/mounts || mount -t tmpfs sdkjail $J",
        "mount -o remount,rw $J",
        "mkdir -p $J/py $J/run $J/etc $J/dev $J" .. MEM,
        "for n in null urandom; do [ -e $J/dev/$n ] || touch $J/dev/$n; grep -q \" $J/dev/$n \" /proc/mounts || mount -o bind /dev/$n $J/dev/$n; done",
        "grep -q \" $J/py \" /proc/mounts || mount -o bind " .. q(py) .. " $J/py",
        "mount -o remount,bind,ro $J/py",
        "grep -q \" $J" .. MEM .. " \" /proc/mounts || mount -o bind " .. MEM .. " $J" .. MEM,
        "cp " .. q(HOME .. "/runner.py") .. " " .. q(HOME .. "/dockui.py") .. " " .. q(HOME .. "/script.py") .. " $J/run/",
        "cp /etc/resolv.conf /etc/hosts $J/etc/ 2>/dev/null || true",
        "mount -o remount,ro $J",
    }, "\n"))
    local p = io.popen("sh " .. q(HOME .. "/run.sh") .. " 2>&1")
    local setup = p:read(20000) or ""; p:close()
    if setup ~= "" then return setup end -- Fehler beim Aufbau des Jails
    return chrootRun(JAIL, {
        "/py/lib/ld-musl-armhf.so.1", "/py/usr/bin/python3.12", "/run/runner.py", "/run/script.py", req,
    }, {
        "PYTHONHOME=/py/usr", "PYTHONDONTWRITEBYTECODE=1", "SSL_CERT_FILE=/py/etc/ssl/cert.pem",
        "LD_LIBRARY_PATH=/py/lib:/py/usr/lib",
    })
end

local function background(msg, job, done)
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local ok, res = Trapper:dismissableRunInSubprocess(job, msg)
        Trapper:clear()
        if ok then done(res) end
    end)
end

local function prompt(title, value, multi, cb)
    local d
    d = InputDialog:new{ title = title, input = value or "", allow_newline = multi, fullscreen = multi,
        condensed = multi, buttons = {{
            { text = "Abbrechen", id = "close", callback = function() UIManager:close(d) end },
            { text = "OK", callback = function()
                local v = d:getInputText(); UIManager:close(d); cb(v)
            end },
        }} }
    UIManager:show(d); d:onShowKeyboard()
end

local function ask(st, question, code)
    local key = read(HOME .. "/ai_key") or ""
    local messages = { { role = "system", content = SYSTEM } }
    for i = math.max(1, #st.chat - 6), #st.chat - 1 do
        messages[#messages + 1] = { role = st.chat[i].me and "user" or "assistant", content = st.chat[i].text }
    end
    messages[#messages + 1] = { role = "user", content = question .. "\n\nAktueller Code:\n" .. code .. "\nLetzte Ausgabe:\n" .. (st.out or "") }
    local body = json.encode({ model = "openai", messages = messages })
    local https, ltn12 = require("ssl.https"), require("ltn12")
    local chunks = {}
    local headers = { ["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body) }
    if key ~= "" then headers.Authorization = "Bearer " .. key end
    local _, status = https.request{ method = "POST", headers = headers,
        url = key ~= "" and "https://gen.pollinations.ai/v1/chat/completions" or "https://text.pollinations.ai/openai",
        source = ltn12.source.string(body), sink = ltn12.sink.table(chunks) }
    local ok, data = pcall(json.decode, table.concat(chunks))
    if status == 200 and ok and data.choices then return data.choices[1].message.content end
    return "KI-Fehler: HTTP " .. tostring(status)
end

local function rgb(r, g, b) return Blitbuffer.ColorRGB32(r, g, b, 0xFF) end
local C = { bar = rgb(30, 41, 59), white = rgb(255, 255, 255), black = rgb(15, 15, 20),
    soft = rgb(226, 232, 240), blue = rgb(29, 78, 216), green = rgb(21, 128, 61),
    purple = rgb(126, 34, 206), red = rgb(185, 28, 28), orange = rgb(194, 90, 0), gray = rgb(100, 116, 139) }

local function fill(bb, x, y, w, h, color, r)
    local rect = bb.paintRectRGB32 or bb.paintRect
    r = math.min(r or 0, math.floor(h / 2), math.floor(w / 2))
    rect(bb, x, y + r, w, h - 2 * r, color)
    for i = 0, r - 1 do
        local d = r - math.floor(math.sqrt(r * r - (r - i - 0.5) ^ 2) + 0.5)
        rect(bb, x + d, y + i, w - 2 * d, 1, color)
        rect(bb, x + d, y + h - 1 - i, w - 2 * d, 1, color)
    end
end

-- farbige, antippbare Flaeche mit Kindwidget
local Tile = InputContainer:extend{}
function Tile:init()
    self.dimen = Geom:new{ w = self.w, h = self.h }
    if self.callback then
        self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    end
end
function Tile:getSize() return Geom:new{ w = self.w, h = self.h } end
function Tile:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    if self.color then fill(bb, x, y, self.w, self.h, self.color, self.radius or math.floor(self.h / 4)) end
    local size = self[1]:getSize()
    local dx = self.left or math.max(0, math.floor((self.w - size.w) / 2))
    self[1]:paintTo(bb, x + dx, y + math.floor((self.h - size.h) / 2))
end
function Tile:onTap() self.callback(); return true end

local function text(str, size, color, width, mono)
    return TextWidget:new{ text = str, face = Font:getFace(mono and "infont" or "cfont", size),
        fgcolor = color, max_width = width, bold = not mono }
end

--@EDITOR
local Editor = (function()
local usplit, editorScreen
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local RenderText = require("ui/rendertext")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local MAX_FILE = 256 * 1024
local function readFile(path, limit)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read(limit or "*a")
    f:close()
    return data
end
local function writeAtomic(path, data)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return false, err end
    f:write(data)
    f:close()
    local ok, rename_err = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        return false, rename_err
    end
    return true
end
local function rebuild(st)
    if st.ctx and st.ctx.requestRebuild then
        pcall(st.ctx.requestRebuild, "ui")
    end
end
local function info(text, timeout)
    local InfoMessage = require("ui/widget/infomessage")
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 4 })
end
local function prompt(title, text, ok_text, callback)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = text or "",
        input_type = "text",
        buttons = {{
            { text = "Cancel", id = "close", callback = function() UIManager:close(dialog) end },
            { text = ok_text or "OK", is_enter_default = true, callback = function()
                local value = dialog:getInputText()
                UIManager:close(dialog)
                callback(value)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end
local function choose(title, entries)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local rows = {}
    for index, entry in ipairs(entries) do
        rows[#rows + 1] = {{
            text = entry.text,
            callback = function()
                UIManager:close(dialog)
                entry.callback()
            end,
        }}
    end
    dialog = ButtonDialog:new{ title = title, buttons = rows }
    UIManager:show(dialog)
end
local function monoFace(size)
    local ok, face = pcall(Font.getFace, Font, "DroidSansMono.ttf", size)
    if ok and face then return face end
    return Font:getFace("infont", size)
end
local Tap = InputContainer:extend{ callback = nil }

function Tap:init()
    self.ges_events = {
        TapSelect = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        },
    }
end

function Tap:onTapSelect()
    if self.callback then self.callback() end
    return true
end

-- Farbschema: echte Farben auf Farb-Displays, Graustufen-Fallback auf E-Ink s/w
local T, COLOR_UI, UIRGB
do
COLOR_UI = false
local forced = pcall(require, "android")
pcall(function()
    COLOR_UI = (Device.hasColorScreen and Device:hasColorScreen())
        or (Device.screen.isColorScreen and Device.screen:isColorScreen())
        or Device.screen:isColorEnabled() or false
end)
COLOR_UI = COLOR_UI or forced
local function rgb(hex, fallback)
    if COLOR_UI then
        local r, g, b = hex:match("^#(%x%x)(%x%x)(%x%x)$")
        if r and Blitbuffer.ColorRGB32 then
            local ok, value = pcall(Blitbuffer.ColorRGB32, tonumber(r, 16), tonumber(g, 16), tonumber(b, 16), 0xFF)
            if ok and value then return value end
        end
        if Blitbuffer.colorFromString then
            local ok, value = pcall(Blitbuffer.colorFromString, hex)
            if ok and value then return value end
        end
    end
    return fallback
end
UIRGB = rgb
local G_SOFT =Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE
local G_EDGE = Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_DARK_GRAY
local G_FAINT = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_GRAY_E
T = {
    bg = rgb("#F4FAFA", Blitbuffer.COLOR_WHITE),
    navy = rgb("#0B2B3A", Blitbuffer.COLOR_BLACK),
    teal = rgb("#00979C", Blitbuffer.COLOR_BLACK),
    tealDark = rgb("#006D71", Blitbuffer.COLOR_BLACK),
    soft = rgb("#DDEEEF", G_SOFT),
    edge = rgb("#7FB4B8", G_EDGE),
    faint = rgb("#C4DADB", G_FAINT),
    sub = rgb("#9BE3E6", Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE),
    muted = rgb("#4B666D", Blitbuffer.COLOR_DARK_GRAY),
    ok = rgb("#14833A", Blitbuffer.COLOR_BLACK),
    err = rgb("#C62828", Blitbuffer.COLOR_BLACK),
    warn = rgb("#C26A00", Blitbuffer.COLOR_BLACK),
    card = rgb("#FFFFFF", Blitbuffer.COLOR_WHITE),
    cardSel = rgb("#D3F0F1", G_SOFT),
    ink = rgb("#10242C", Blitbuffer.COLOR_BLACK),
}
end
local SOFT, EDGE, FAINT = T.soft, T.edge, T.faint

local function makeButton(px, label, w, h, callback, opts)
    opts = opts or {}
    local disabled = opts.disabled
    local dark = (opts.active or opts.primary) and not disabled
    local border = opts.flat and 0 or px(1)
    local fg = T.ink
    if dark then fg = Blitbuffer.COLOR_WHITE elseif disabled then fg = EDGE end
    local inner_w, inner_h = math.max(1, w - 2 * border), math.max(1, h - 2 * border)
    local text = TextWidget:new{
        text = label,
        face = Font:getFace("cfont", opts.size or px(14)),
        fgcolor = fg,
        bold = (opts.bold ~= nil) and opts.bold or (not opts.left),
        max_width = inner_w - px(14),
    }
    local content
    if opts.left then
        content = LeftContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            HorizontalGroup:new{ HorizontalSpan:new{ width = px(12) }, text },
        }
    else
        content = CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = inner_h }, text }
    end
    local bg = Blitbuffer.COLOR_WHITE
    if dark then bg = T.teal elseif not disabled then bg = opts.flat and FAINT or SOFT end
    local frame = FrameContainer:new{
        width = w, height = h, padding = 0, margin = 0,
        bordersize = border, radius = px(opts.radius or 10),
        color = dark and T.tealDark or (disabled and FAINT or EDGE),
        background = bg,
        content,
    }
    return Tap:new{
        dimen = Geom:new{ w = w, h = h },
        callback = (not disabled) and callback or nil,
        frame,
    }
end

local function buttonRow(px, W, margin, gap, h, specs)
    local total = W - 2 * margin - gap * (#specs - 1)
    local sum = 0
    for index, spec in ipairs(specs) do sum = sum + (spec.weight or 1) end
    local group = HorizontalGroup:new{ align = "center" }
    group[#group + 1] = HorizontalSpan:new{ width = margin }
    local used = 0
    for index, spec in ipairs(specs) do
        local w = (index == #specs) and (total - used) or math.floor(total * (spec.weight or 1) / sum)
        used = used + w
        group[#group + 1] = makeButton(px, spec.label, w, h, spec.cb, spec)
        if index < #specs then group[#group + 1] = HorizontalSpan:new{ width = gap } end
    end
    return group
end

local function textLine(px, W, margin, text, size, bold)
    return HorizontalGroup:new{
        HorizontalSpan:new{ width = margin },
        TextWidget:new{
            text = text,
            face = Font:getFace("cfont", size or px(13)),
            fgcolor = Blitbuffer.COLOR_BLACK,
            bold = bold or false,
            max_width = W - 2 * margin,
        },
    }
end

local function headerBar(px, W, title, sub)
    local h = px(46)
    local tw = TextWidget:new{
        text = title, face = Font:getFace("cfont", px(19)), bold = true,
        fgcolor = Blitbuffer.COLOR_WHITE, max_width = math.floor(W * 0.55),
    }
    local tw_w = tw:getSize().w
    local row = HorizontalGroup:new{
        align = "center",
        HorizontalSpan:new{ width = px(14) },
        tw,
        HorizontalSpan:new{ width = px(12) },
        TextWidget:new{
            text = sub, face = Font:getFace("cfont", px(12)),
            fgcolor = T.sub,
            max_width = math.max(px(40), W - tw_w - px(40)),
        },
    }
    return FrameContainer:new{
        width = W, height = h, padding = 0, margin = 0, bordersize = 0,
        background = T.navy,
        LeftContainer:new{ dimen = Geom:new{ w = W, h = h }, row },
    }
end

local function sectionLabel(px, W, margin, text)
    return HorizontalGroup:new{
        HorizontalSpan:new{ width = margin + px(4) },
        TextWidget:new{
            text = text, face = Font:getFace("cfont", px(11)), bold = true,
            fgcolor = T.teal, max_width = W - 2 * margin,
        },
    }
end

local function monoFace(size)
    local ok, face = pcall(Font.getFace, Font, "DroidSansMono.ttf", size)
    if ok and face then return face end
    return Font:getFace("infont", size)
end

local function logView(px, W, margin, h, text, offset, empty_hint)
    local size = px(11)
    local inner_w = W - 2 * margin - px(8)
    local cols = math.max(12, math.floor(inner_w / (size * 0.62)))
    local lines = wrapLines((text ~= "" and text) or empty_hint, cols)
    local nlines = math.max(1, math.floor((h - px(8)) / (size * 1.5)))
    local last = math.max(1, #lines - offset)
    local first = math.max(1, last - nlines + 1)
    local slice = {}
    for index = first, last do slice[#slice + 1] = lines[index] end
    local box = TextBoxWidget:new{
        text = table.concat(slice, "\n"),
        face = monoFace(size),
        width = inner_w,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }
    local frame = FrameContainer:new{
        width = W - 2 * margin, height = h,
        padding = px(3), margin = 0, bordersize = px(1),
        color = T.edge, radius = px(8),
        background = Blitbuffer.COLOR_WHITE,
        box,
    }
    return HorizontalGroup:new{ HorizontalSpan:new{ width = margin }, frame }, #lines, nlines
end

---------------------------------------------------------------------------
-- Code-Editor: eigenes Textfeld (Widget) + eigene Tastatur, kein InputDialog
---------------------------------------------------------------------------
local UCHAR = "[%z\1-\127\194-\244][\128-\191]*"
local LIGHT = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE

local function ulen(s)
    if not s:find("[\128-\255]") then return #s end
    return select(2, s:gsub("[^\128-\191]", ""))
end

-- Anzahl Bytes der ersten n Zeichen
local function boff(s, n)
    if n <= 0 then return 0 end
    if not s:find("[\128-\255]") then return math.min(n, #s) end
    local pos, count, len = 1, 0, #s
    while pos <= len and count < n do
        pos = pos + 1
        while pos <= len do
            local b = s:byte(pos)
            if b >= 128 and b < 192 then pos = pos + 1 else break end
        end
        count = count + 1
    end
    return pos - 1
end

function usplit(s, n)
    local b = boff(s, n)
    return s:sub(1, b), s:sub(b + 1)
end

local function toset(list)
    local t = {}
    for index, value in ipairs(list) do t[value] = true end
    return t
end

local KEYWORDS = toset{ "if", "else", "for", "while", "do", "switch", "case", "default", "break",
    "continue", "return", "goto", "struct", "class", "enum", "union", "typedef", "namespace", "using",
    "template", "typename", "public", "private", "protected", "virtual", "override", "new", "delete",
    "try", "catch", "throw", "static", "const", "constexpr", "volatile", "extern", "inline", "sizeof",
    "operator", "this", "auto", "explicit", "friend", "mutable", "final" }
local TYPES = toset{ "void", "int", "long", "short", "char", "float", "double", "bool", "boolean",
    "byte", "word", "unsigned", "signed", "size_t", "String", "uint8_t", "uint16_t", "uint32_t",
    "uint64_t", "int8_t", "int16_t", "int32_t", "int64_t", "IPAddress", "WiFiClient",
    "TaskHandle_t", "QueueHandle_t", "SemaphoreHandle_t", "esp_err_t" }
local CONSTS = toset{ "true", "false", "nullptr", "NULL", "HIGH", "LOW", "INPUT", "OUTPUT",
    "INPUT_PULLUP", "INPUT_PULLDOWN", "LED_BUILTIN", "PI", "LSBFIRST", "MSBFIRST", "RISING",
    "FALLING", "CHANGE", "DEC", "HEX", "BIN", "OCT" }
local BUILTINS = toset{ "setup", "loop", "pinMode", "digitalWrite", "digitalRead", "analogRead",
    "analogWrite", "delay", "delayMicroseconds", "millis", "micros", "Serial", "Serial1", "Serial2",
    "Wire", "SPI", "WiFi", "attachInterrupt", "detachInterrupt", "map", "constrain", "min", "max",
    "abs", "random", "randomSeed", "tone", "noTone", "pulseIn", "shiftOut", "shiftIn", "ledcAttach",
    "ledcWrite", "ledcSetup", "ledcAttachPin", "xTaskCreate", "xTaskCreatePinnedToCore", "vTaskDelay",
    "printf", "snprintf", "strlen", "memcpy", "memset", "ESP", "Preferences", "analogReadResolution",
    "touchRead", "dacWrite", "configTime", "getLocalTime" }

local KW, BI = {}, {}
for w in ("and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield"):gmatch("%a+") do KW[w] = true end
for w in ("print len range str int float list dict set open enumerate zip sum min max abs isinstance super self ui state"):gmatch("%a+") do BI[w] = true end
local function scan(line, open)
    local segs, i = {}, 1
    local function push(t, c) segs[#segs + 1] = { t, c }; i = i + #t end
    while i <= #line do
        local rest = line:sub(i)
        local triple = rest:sub(1, 3)
        if open then
            local _, e = rest:find(open, 1, true)
            push(e and rest:sub(1, e) or rest, "string"); if e then open = false end
        elseif triple == '"""' or triple == "\39\39\39" then
            open = triple; push(triple, "string")
        elseif rest:sub(1, 1) == "#" then push(rest, "comment")
        elseif rest:match("^[\"']") then
            local q1, j = rest:sub(1, 1), 2
            while j <= #rest and rest:sub(j, j) ~= q1 do j = j + (rest:sub(j, j) == "\\" and 2 or 1) end
            push(rest:sub(1, j), "string")
        elseif rest:match("^[%a_]") then
            local w = rest:match("^[%w_]+")
            push(w, (w == "True" or w == "False" or w == "None") and "const" or KW[w] and "kw" or BI[w] and "builtin" or "plain")
        elseif rest:match("^%d") then push(rest:match("^[%w%.]+"), "num")
        elseif rest:match("^@") then push(rest:match("^@[%w_%.]*"), "pre")
        else push(rest:match("^[^%w_\"'#@]+") or rest:sub(1, 1), "plain") end
    end
    return segs, open
end
local function tokenize(line, inc) return (scan(line, inc)) end
local function nextState(line, inc) local _, o = scan(line, inc); return o end

local function stateAt(ed, li)
    local bc, valid = ed.bc, ed.bcvalid
    if valid < 1 then
        bc[1] = false
        valid = 1
    end
    while valid < li do
        bc[valid + 1] = nextState(ed.lines[valid], bc[valid])
        valid = valid + 1
    end
    ed.bcvalid = valid
    return bc[li]
end

local function cachedTokens(ed, line, inc)
    local key = (inc and "\1" or "\2") .. line
    local hit = ed.tcache[key]
    if hit then return hit end
    if ed.tcache_n > 400 then
        ed.tcache, ed.tcache_n = {}, 0
    end
    local segs = tokenize(line, inc)
    ed.tcache[key] = segs
    ed.tcache_n = ed.tcache_n + 1
    return segs
end

local function palette()
    -- gleiche Farberzeugung wie das UI-Theme (ColorRGB32), nicht colorFromString
    local function c(hex, fallback)
        return UIRGB(hex, fallback)
    end
    local black, gray = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_DARK_GRAY
    return {
        plain = { black, false },
        kw = { c("#0033B3", black), true },
        type = { c("#00707A", black), true },
        const = { c("#9A4A00", black), true },
        builtin = { c("#7A2E9E", black), false },
        num = { c("#B05A00", black), false },
        string = { c("#18701C", black), false },
        comment = { c("#7A7A7A", gray), false },
        pre = { c("#9C2A6A", black), true },
        gutter = { gray, false },
    }
end

---------------------------------------------------------------------------
-- Editor-Modell
---------------------------------------------------------------------------
local function edNew(G, path, name)
    local data = readFile(path, MAX_FILE + 1) or ""
    if #data > MAX_FILE then
        info("File too large (max. 256 KiB).")
        return nil
    end
    data = (data:gsub("\r\n", "\n"):gsub("\r", "\n"))
    local had_tabs = data:find("\t", 1, true) ~= nil
    data = (data:gsub("\t", "    "))
    local lines = {}
    for line in (data .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
    if #lines > 1 and lines[#lines] == "" then lines[#lines] = nil end
    if #lines == 0 then lines[1] = "" end
    return {
        path = path, name = name, lines = lines,
        cx = 0, cy = 1, top = 1, left = 0, rows = 10, cols = 40,
        dirty = had_tabs, undo = {}, redo = {}, shift = false, sym = false,
        kb = G.H >= G.px(560), fs_step = 0,
        bc = {}, bcvalid = 0, tcache = {}, tcache_n = 0,
        pan_acc = 0, pan_accx = 0,
    }
end

local function touch(ed, line)
    ed.bcvalid = math.min(ed.bcvalid, line)
end

local function edSnap(ed, kind)
    ed.dirty = true
    if (kind == "type" or kind == "del") and ed.last_kind == kind then return end
    local copy = {}
    for index, line in ipairs(ed.lines) do copy[index] = line end
    ed.undo[#ed.undo + 1] = { lines = copy, cx = ed.cx, cy = ed.cy }
    if #ed.undo > 60 then table.remove(ed.undo, 1) end
    ed.redo = {}
    ed.last_kind = kind
end

local function ensureVisible(ed)
    ed.cy = math.max(1, math.min(#ed.lines, ed.cy))
    ed.cx = math.max(0, math.min(ulen(ed.lines[ed.cy]), ed.cx))
    if ed.cy < ed.top then
        ed.top = ed.cy
    elseif ed.cy >= ed.top + ed.rows then
        ed.top = ed.cy - ed.rows + 1
    end
    if ed.cx < ed.left then
        ed.left = ed.cx
    elseif ed.cx >= ed.left + ed.cols - 1 then
        ed.left = ed.cx - ed.cols + 2
    end
    ed.top = math.max(1, ed.top)
    ed.left = math.max(0, ed.left)
end

local function typeText(ed, text)
    local line = ed.lines[ed.cy]
    local a, b = usplit(line, ed.cx)
    if false and a:match("^%s*$") and #a >= 2 then
        a = a:sub(1, #a - 2)
        ed.cx = ed.cx - 2
    end
    ed.lines[ed.cy] = a .. text .. b
    ed.cx = ed.cx + ulen(text)
    touch(ed, ed.cy)
end

local function doEnter(ed)
    local line = ed.lines[ed.cy]
    local a, b = usplit(line, ed.cx)
    local indent = a:match("^%s*")
    local extra = a:match(":%s*$") and "    " or ""
    touch(ed, ed.cy)
    if false then
        ed.lines[ed.cy] = a
        table.insert(ed.lines, ed.cy + 1, indent .. extra)
        table.insert(ed.lines, ed.cy + 2, indent .. (b:gsub("^%s+", "")))
        ed.cy = ed.cy + 1
        ed.cx = ulen(indent .. extra)
    else
        ed.lines[ed.cy] = a
        table.insert(ed.lines, ed.cy + 1, indent .. extra .. (b:gsub("^%s+", "")))
        ed.cy = ed.cy + 1
        ed.cx = ulen(indent .. extra)
    end
end

local function doBackspace(ed)
    local line = ed.lines[ed.cy]
    if ed.cx > 0 then
        local a, b = usplit(line, ed.cx)
        if a:match("^%s+$") and ulen(a) >= 2 and ulen(a) % 2 == 0 then
            a = a:sub(1, #a - 2)
            ed.cx = ed.cx - 2
        else
            local p = #a
            while p > 1 and a:byte(p) >= 128 and a:byte(p) < 192 do p = p - 1 end
            a = a:sub(1, p - 1)
            ed.cx = ed.cx - 1
        end
        ed.lines[ed.cy] = a .. b
        touch(ed, ed.cy)
    elseif ed.cy > 1 then
        local prev = ed.lines[ed.cy - 1]
        ed.cx = ulen(prev)
        ed.lines[ed.cy - 1] = prev .. line
        table.remove(ed.lines, ed.cy)
        ed.cy = ed.cy - 1
        touch(ed, ed.cy)
    end
end

local function doDelete(ed)
    local line = ed.lines[ed.cy]
    if ed.cx < ulen(line) then
        local a, b = usplit(line, ed.cx)
        local first = b:match("^" .. UCHAR)
        ed.lines[ed.cy] = a .. b:sub(#first + 1)
        touch(ed, ed.cy)
    elseif ed.cy < #ed.lines then
        ed.lines[ed.cy] = line .. ed.lines[ed.cy + 1]
        table.remove(ed.lines, ed.cy + 1)
        touch(ed, ed.cy)
    end
end

local function edMove(ed, what)
    local total = #ed.lines
    if what == "left" then
        if ed.cx > 0 then ed.cx = ed.cx - 1
        elseif ed.cy > 1 then ed.cy = ed.cy - 1 ed.cx = ulen(ed.lines[ed.cy]) end
        ed.want = nil
    elseif what == "right" then
        if ed.cx < ulen(ed.lines[ed.cy]) then ed.cx = ed.cx + 1
        elseif ed.cy < total then ed.cy = ed.cy + 1 ed.cx = 0 end
        ed.want = nil
    elseif what == "up" or what == "down" or what == "pgup" or what == "pgdn" then
        ed.want = ed.want or ed.cx
        local step = (what == "up" and -1) or (what == "down" and 1)
            or (what == "pgup" and -(ed.rows - 1)) or (ed.rows - 1)
        ed.cy = math.max(1, math.min(total, ed.cy + step))
        if what == "pgup" or what == "pgdn" then
            ed.top = math.max(1, math.min(math.max(1, total - ed.rows + 1), ed.top + step))
        end
        ed.cx = math.min(ed.want, ulen(ed.lines[ed.cy]))
    elseif what == "home" then
        local indent = #ed.lines[ed.cy]:match("^%s*")
        ed.cx = (ed.cx ~= indent) and indent or 0
        ed.want = nil
    elseif what == "end" then
        ed.cx = ulen(ed.lines[ed.cy])
        ed.want = nil
    end
    ed.last_kind = nil
end

local function edUndo(ed)
    local s = table.remove(ed.undo)
    if not s then return end
    ed.redo[#ed.redo + 1] = { lines = ed.lines, cx = ed.cx, cy = ed.cy }
    ed.lines, ed.cx, ed.cy = s.lines, s.cx, s.cy
    ed.bcvalid, ed.last_kind, ed.dirty = 0, nil, true
end

local function edRedo(ed)
    local s = table.remove(ed.redo)
    if not s then return end
    ed.undo[#ed.undo + 1] = { lines = ed.lines, cx = ed.cx, cy = ed.cy }
    ed.lines, ed.cx, ed.cy = s.lines, s.cx, s.cy
    ed.bcvalid, ed.last_kind, ed.dirty = 0, nil, true
end

local function edSave(st)
    local ed = st.ed
    local text = table.concat(ed.lines, "\n") .. "\n"
    if #text > MAX_FILE then
        info("File too large (max. 256 KiB).")
        return false
    end
    local ok, err = writeAtomic(ed.path, text)
    if not ok then
        info("Saving failed: " .. tostring(err))
        return false
    end
    ed.dirty = false
    st.status = ed.name .. " saved"
    return true
end

local function edFind(st, query, from_next)
    local ed = st.ed
    local total = #ed.lines
    for offset = 0, total do
        local li = ((ed.cy - 1 + offset) % total) + 1
        local line = ed.lines[li]
        local start = 1
        if offset == 0 then
            start = boff(line, ed.cx + (from_next and 1 or 0)) + 1
        end
        local s = (start <= #line + 1) and line:find(query, start, true) or nil
        if s then
            ed.cy = li
            ed.cx = ulen(line:sub(1, s - 1))
            ed.want, ed.last_kind = nil, nil
            ed.top = math.max(1, li - math.floor(ed.rows / 2))
            ensureVisible(ed)
            return true
        end
    end
    info("Not found: " .. query)
    return false
end

local function edToggleComment(ed)
    local line = ed.lines[ed.cy]
    local indent, rest = line:match("^(%s*)(.*)$")
    if rest:sub(1, 1) == "#" then
        local stripped = rest:gsub("^#%s?", "", 1)
        ed.cx = math.max(0, ed.cx - (ulen(rest) - ulen(stripped)))
        ed.lines[ed.cy] = indent .. stripped
    else
        ed.lines[ed.cy] = indent .. "# " .. rest
        ed.cx = ed.cx + 2
    end
    touch(ed, ed.cy)
end

local function edIndent(ed, delta)
    local line = ed.lines[ed.cy]
    if delta > 0 then
        ed.lines[ed.cy] = "    " .. line
        ed.cx = ed.cx + 4
    else
        local lead = #line:match("^ *")
        local remove = math.min(4, lead)
        ed.lines[ed.cy] = line:sub(remove + 1)
        ed.cx = math.max(0, ed.cx - remove)
    end
    touch(ed, ed.cy)
end

local function afterOp(st)
    ensureVisible(st.ed)
    rebuild(st)
end

local function edMetrics(G, ed, w, h)
    local size = G.px(15 + (ed.fs_step or 0))
    local face = monoFace(size)
    local lh, asc, cw = size + G.px(4), size, math.max(4, size * 0.6)
    pcall(function()
        local fh, fa = face.ftsize:getHeightAndAscender()
        lh, asc = math.ceil(fh) + G.px(2), math.ceil(fa) + 1
    end)
    pcall(function()
        local m = RenderText:sizeUtf8Text(0, 4000, face, "MMMMMMMMMM", false, false)
        if m and m.x and m.x > 0 then cw = math.max(4, m.x / 10) end
    end)
    local digits = math.max(3, #tostring(#ed.lines))
    local M = {
        face = face, lh = lh, asc = asc, cw = cw,
        gutter = math.floor((digits + 1) * cw + G.px(4)),
        sb_w = G.px(10),
    }
    ed.rows = math.max(1, math.floor((h - 2) / lh))
    ed.cols = math.max(8, math.floor((w - M.gutter - M.sb_w) / cw))
    return M
end

---------------------------------------------------------------------------
-- CodeView: das eigentliche Textfeld
---------------------------------------------------------------------------
local CodeView = InputContainer:extend{}

function CodeView:init()
    self.ges_events = {
        EditTap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        EditPan = { GestureRange:new{ ges = "pan", range = function() return self.dimen end } },
        EditPanRelease = { GestureRange:new{ ges = "pan_release", range = function() return self.dimen end } },
    }
end

function CodeView:getSize()
    return self.dimen
end

function CodeView:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local ok, err = pcall(self.paintInner, self, bb, x, y)
    if not ok then self.paint_error = err end
end

function CodeView:paintInner(bb, x, y)
    local ed, M, pal = self.ed, self.M, self.pal
    local w, h = self.dimen.w, self.dimen.h
    local gx = x + M.gutter
    local function put(px_, baseline, text, entry)
        if bb.colorblitFromRGB32 and not Blitbuffer.isColor8(entry[1]) then
                    local gx_ = px_
                    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                        local b1, code_ = ch:byte(1), ch:byte(1)
                        if b1 >= 192 then
                            code_ = b1 % (b1 >= 240 and 8 or b1 >= 224 and 16 or 32)
                            for k = 2, #ch do code_ = code_ * 64 + ch:byte(k) % 64 end
                        end
                        local g = RenderText:getGlyph(M.face, code_, entry[2])
                        bb:colorblitFromRGB32(g.bb, gx_ + g.l, baseline - g.t, 0, 0, g.bb:getWidth(), g.bb:getHeight(), entry[1])
                        gx_ = gx_ + g.ax
                    end
                else
                    RenderText:renderUtf8Text(bb, px_, baseline, M.face, text, false, entry[2], entry[1])
                end
    end
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    bb:paintRect(x + 1, y + 1, M.gutter - 1, h - 2, LIGHT)
    bb:paintRect(x, y, w, 1, Blitbuffer.COLOR_DARK_GRAY)
    bb:paintRect(x, y + h - 1, w, 1, Blitbuffer.COLOR_DARK_GRAY)
    bb:paintRect(x, y, 1, h, Blitbuffer.COLOR_DARK_GRAY)
    bb:paintRect(x + w - 1, y, 1, h, Blitbuffer.COLOR_DARK_GRAY)
    bb:paintRect(gx - 1, y + 1, 1, h - 2, Blitbuffer.COLOR_DARK_GRAY)

    local total = #ed.lines
    for r = 0, ed.rows - 1 do
        local li = ed.top + r
        if li > total then break end
        local ly = y + 1 + r * M.lh
        local baseline = ly + M.asc
        if li == ed.cy then
            bb:paintRect(gx, ly, w - M.gutter - M.sb_w, M.lh, LIGHT)
        end
        local num = tostring(li)
        put(gx - self.px(4) - math.floor(#num * M.cw), baseline, num, pal.gutter)
        local line = ed.lines[li]
        if line ~= "" then
            local segs = cachedTokens(ed, line, stateAt(ed, li))
            local col = 0
            for index, seg in ipairs(segs) do
                local text, cls = seg[1], seg[2]
                local n = ulen(text)
                local sc = col - ed.left
                if sc + n > 0 and sc < ed.cols and not text:match("^%s+$") then
                    local entry = pal[cls] or pal.plain
                    if sc >= 0 and sc + n <= ed.cols and not text:find("[\128-\255]") then
                        put(gx + math.floor(sc * M.cw) + self.px(2), baseline, text, entry)
                    else
                        local k = 0
                        for ch in text:gmatch(UCHAR) do
                            local cc = sc + k
                            if cc >= 0 and cc < ed.cols and ch ~= " " then
                                put(gx + math.floor(cc * M.cw) + self.px(2), baseline, ch, entry)
                            end
                            k = k + 1
                        end
                    end
                end
                col = col + n
                if col - ed.left >= ed.cols then break end
            end
        end
    end

    -- Cursor
    if ed.cy >= ed.top and ed.cy < ed.top + ed.rows then
        local cc = ed.cx - ed.left
        if cc >= 0 and cc <= ed.cols then
            bb:paintRect(gx + math.floor(cc * M.cw) + self.px(2),
                y + 1 + (ed.cy - ed.top) * M.lh, self.px(2), M.lh, Blitbuffer.COLOR_BLACK)
        end
    end

    -- Scrollbar
    if total > ed.rows then
        local tx = x + w - M.sb_w
        bb:paintRect(tx, y + 1, M.sb_w - 1, h - 2, LIGHT)
        local thumb = math.max(self.px(16), math.floor((h - 2) * ed.rows / total))
        local range = (h - 2) - thumb
        local ty = y + 1 + math.floor(range * (ed.top - 1) / math.max(1, total - ed.rows))
        bb:paintRect(tx + 1, ty, M.sb_w - 3, thumb, Blitbuffer.COLOR_DARK_GRAY)
    end
end

function CodeView:onEditTap(arg, ges)
    local ed, M = self.ed, self.M
    local lx, ly = ges.pos.x - self.dimen.x, ges.pos.y - self.dimen.y
    local total = #ed.lines
    if lx >= self.dimen.w - M.sb_w * 2 and total > ed.rows then
        local ratio = math.max(0, math.min(1, ly / self.dimen.h))
        local maxtop = total - ed.rows + 1
        ed.top = math.max(1, math.min(maxtop, math.floor(ratio * maxtop) + 1))
    else
        local row = math.floor((ly - 1) / M.lh)
        local li = math.max(1, math.min(total, ed.top + row))
        local col = math.floor((lx - M.gutter) / M.cw + 0.5) + ed.left
        ed.cy = li
        ed.cx = math.max(0, math.min(ulen(ed.lines[li]), col))
        ed.want, ed.last_kind = nil, nil
    end
    self.rebuild()
    return true
end

function CodeView:onEditPan(arg, ges)
    local ed, M = self.ed, self.M
    local pos = ges.pos
    local dy, dx = 0, 0
    if ed.pan_y then
        dy, dx = pos.y - ed.pan_y, pos.x - ed.pan_x
    end
    ed.pan_y, ed.pan_x = pos.y, pos.x
    local total = #ed.lines
    local changed = false
    if math.abs(dx) > 2 * math.abs(dy) then
        ed.pan_accx = ed.pan_accx + dx
        local dc = (ed.pan_accx >= 0) and math.floor(ed.pan_accx / M.cw) or -math.floor(-ed.pan_accx / M.cw)
        if dc ~= 0 then
            ed.pan_accx = ed.pan_accx - dc * M.cw
            local newleft = math.max(0, math.min(300, ed.left - dc))
            changed = newleft ~= ed.left
            ed.left = newleft
        end
    else
        ed.pan_acc = ed.pan_acc + dy
        local dl = (ed.pan_acc >= 0) and math.floor(ed.pan_acc / M.lh) or -math.floor(-ed.pan_acc / M.lh)
        if dl ~= 0 then
            ed.pan_acc = ed.pan_acc - dl * M.lh
            local newtop = math.max(1, math.min(math.max(1, total - ed.rows + 1), ed.top - dl))
            changed = newtop ~= ed.top
            ed.top = newtop
        end
    end
    if changed then self.rebuild() end
    return true
end

function CodeView:onEditPanRelease()
    local ed = self.ed
    ed.pan_y, ed.pan_x, ed.pan_acc, ed.pan_accx = nil, nil, 0, 0
    return true
end

---------------------------------------------------------------------------
-- Eigene Tastatur
---------------------------------------------------------------------------
local KB_LETTERS = {
    { "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" },
    { "q", "w", "e", "r", "t", "y", "u", "i", "o", "p" },
    { "a", "s", "d", "f", "g", "h", "j", "k", "l" },
}
local KB_SYMS = {
    { "{", "}", "(", ")", "[", "]", "<", ">", ";", ":" },
    { "\"", "'", "#", "=", "+", "-", "*", "/", "%", "&" },
    { "|", "!", "?", "_", "\\", "@", "^", "~", "$", "`" },
}

local function keyboardRows(G, st, kh)
    local ed = st.ed
    local px = G.px
    local rows = VerticalGroup:new{}
    local function addRow(specs)
        for index, spec in ipairs(specs) do spec.size = spec.size or px(16) end
        rows[#rows + 1] = buttonRow(px, G.W, G.m, px(3), kh, specs)
        rows[#rows + 1] = VerticalSpan:new{ width = px(3) }
    end
    local function charKey(ch)
        local shown = (not ed.sym and ed.shift) and ch:upper() or ch
        return { label = shown, cb = function()
            edSnap(ed, "type")
            typeText(ed, shown)
            ed.shift, ed.want = false, nil
            afterOp(st)
        end }
    end
    local function textKey(label, text, weight)
        return { label = label, weight = weight, cb = function()
            edSnap(ed, "type")
            typeText(ed, text)
            ed.want = nil
            afterOp(st)
        end }
    end
    local function nav(label, what, weight)
        return { label = label, weight = weight, size = px(12), cb = function()
            edMove(ed, what)
            afterOp(st)
        end }
    end
    addRow({ nav("<", "left"), nav(">", "right"), nav("^", "up"), nav("v", "down"),
        nav("Home", "home", 1.4), nav("End", "end", 1.4), nav("PgUp", "pgup", 1.4),
        nav("PgDn", "pgdn", 1.4),
        { label = "Del", weight = 1.2, size = px(12), cb = function()
            edSnap(ed, "del")
            doDelete(ed)
            afterOp(st)
        end } })
    local source = ed.sym and KB_SYMS or KB_LETTERS
    for index, row in ipairs(source) do
        local specs = {}
        for pos, ch in ipairs(row) do specs[#specs + 1] = charKey(ch) end
        addRow(specs)
    end
    local bksp = { label = "<x", weight = 1.6, cb = function()
        edSnap(ed, "del")
        doBackspace(ed)
        ed.want = nil
        afterOp(st)
    end }
    if ed.sym then
        addRow({ charKey("\195\164"), charKey("\195\182"), charKey("\195\188"), charKey("\195\159"),
            textKey("Tab", "    ", 1.4), textKey(",", ","), textKey(".", "."), bksp })
    else
        local specs = { { label = "Aa", weight = 1.6, active = ed.shift, cb = function()
            ed.shift = not ed.shift
            rebuild(st)
        end } }
        for pos, ch in ipairs({ "z", "x", "c", "v", "b", "n", "m" }) do specs[#specs + 1] = charKey(ch) end
        specs[#specs + 1] = bksp
        addRow(specs)
    end
    addRow({
        { label = ed.sym and "ABC" or "?#{", weight = 1.6, size = px(13), cb = function()
            ed.sym = not ed.sym
            rebuild(st)
        end },
        textKey(",", ","),
        textKey("", " ", 4),
        textKey(".", "."),
        { label = "Enter", weight = 1.8, size = px(13), cb = function()
            edSnap(ed, "enter")
            doEnter(ed)
            ed.want = nil
            afterOp(st)
        end },
    })
    return rows
end

---------------------------------------------------------------------------
-- Editor-Bildschirm
---------------------------------------------------------------------------
local function edClose(st)
    local ed = st.ed
    local function closeNow()
        st.ed = nil
        st.on_close()
    end
    if not ed.dirty then closeNow() return end
    choose("Unsaved changes", {
        { text = "Save and close", callback = function()
            if edSave(st) then closeNow() end
        end },
        { text = "Discard", callback = closeNow },
        { text = "Cancel", callback = function() end },
    })
end

local function edMenu(st)
    local ed = st.ed
    local entries = {
        { text = "Find ...", callback = function()
            prompt("Search", ed.find or "", "Search", function(value)
                if value and value ~= "" then
                    ed.find = value
                    edFind(st, value, false)
                    rebuild(st)
                end
            end)
        end },
    }
    if ed.find then
        entries[#entries + 1] = { text = "Find next: " .. ed.find:sub(1, 24), callback = function()
            edFind(st, ed.find, true)
            rebuild(st)
        end }
    end
    local function op(label, kind, fn)
        entries[#entries + 1] = { text = label, callback = function()
            edSnap(ed, kind)
            fn()
            ed.want = nil
            afterOp(st)
        end }
    end
    entries[#entries + 1] = { text = "Go to line ...", callback = function()
        prompt("Line number (1-" .. #ed.lines .. ")", "", "Go", function(value)
            local n = tonumber(value)
            if n then
                ed.cy, ed.cx, ed.want = math.floor(n), 0, nil
                ensureVisible(ed)
                ed.top = math.max(1, ed.cy - math.floor(ed.rows / 2))
                rebuild(st)
            end
        end)
    end }
    op("Toggle line comment", "misc", function() edToggleComment(ed) end)
    op("Indent line", "misc", function() edIndent(ed, 1) end)
    op("Outdent line", "misc", function() edIndent(ed, -1) end)
    entries[#entries + 1] = { text = "Copy line", callback = function()
        ed.clip = ed.lines[ed.cy]
    end }
    op("Cut line", "misc", function()
        ed.clip = ed.lines[ed.cy]
        if #ed.lines > 1 then table.remove(ed.lines, ed.cy) else ed.lines[1] = "" end
        ed.cy = math.min(ed.cy, #ed.lines)
        ed.cx = 0
        touch(ed, ed.cy)
    end)
    if ed.clip then
        op("Paste line", "misc", function()
            table.insert(ed.lines, ed.cy + 1, ed.clip)
            ed.cy, ed.cx = ed.cy + 1, 0
            touch(ed, ed.cy - 1)
        end)
    end
    entries[#entries + 1] = { text = "Larger font", callback = function()
        ed.fs_step = math.min(10, (ed.fs_step or 0) + 1)
        rebuild(st)
    end }
    entries[#entries + 1] = { text = "Smaller font", callback = function()
        ed.fs_step = math.max(-4, (ed.fs_step or 0) - 1)
        rebuild(st)
    end }
    choose("Editor menu", entries)
end

function editorScreen(G, st)
    local ed = st.ed
    local px, W, H = G.px, G.W, G.H
    local group = VerticalGroup:new{ align = "left" }
    local small = (H < px(620))
    local tb_h = small and px(34) or px(38)
    local kh = small and px(34) or px(42)
    local sep = px(3)
    group[#group + 1] = VerticalSpan:new{ width = sep }
    group[#group + 1] = buttonRow(px, W, G.m, px(3), tb_h, {
        { label = "Save", size = px(12), active = ed.dirty, cb = function()
            edSave(st)
            rebuild(st)
        end },
        { label = "Undo", size = px(12), disabled = #ed.undo == 0, cb = function()
            edUndo(ed)
            afterOp(st)
        end },
        { label = "Redo", size = px(12), disabled = #ed.redo == 0, cb = function()
            edRedo(ed)
            afterOp(st)
        end },
        { label = "Menu", size = px(12), cb = function() edMenu(st) end },
        { label = "Start", size = px(12), cb = function() if edSave(st) then st.on_run() end end },
        { label = "Keys", size = px(12), active = ed.kb, cb = function()
            ed.kb = not ed.kb
            rebuild(st)
        end },
        { label = "X", size = px(12), weight = 0.7, cb = function() edClose(st) end },
    })
    group[#group + 1] = VerticalSpan:new{ width = sep }
    group[#group + 1] = textLine(px, W, G.m,
        string.format("%s/%s%s   L %d  C %d  (%d lines)", st.sketch or "?", ed.name,
            ed.dirty and " *" or "", ed.cy, ed.cx + 1, #ed.lines), px(11))
    group[#group + 1] = VerticalSpan:new{ width = sep }

    local used = sep + tb_h + sep + px(18) + sep
    local kb_h = 6 * (kh + sep)
    local show_kb = ed.kb and (H - used - kb_h - sep >= px(110))
    local view_h = H - used - sep - (show_kb and kb_h or 0)
    view_h = math.max(px(60), view_h)

    local view_w = W - 2 * G.m
    local M = edMetrics(G, ed, view_w, view_h)
    local view = CodeView:new{
        dimen = Geom:new{ w = view_w, h = view_h },
        ed = ed, M = M, pal = palette(), px = px,
        rebuild = function() rebuild(st) end,
    }
    group[#group + 1] = HorizontalGroup:new{ HorizontalSpan:new{ width = G.m }, view }
    group[#group + 1] = VerticalSpan:new{ width = sep }
    if show_kb then
        group[#group + 1] = keyboardRows(G, st, kh)
    end
    return group
end

return { new = edNew, screen = editorScreen }
end)()

local KEYS = { "q w e r t z u i o p ü", "a s d f g h j k l ö ä", "y x c v b n m , . ?" }

local function chatScreen(st, context, code, save, redraw, back)
    local w, h, px = context.dimen.w, context.dimen.h, context.px
    local m, size = px(8), 16
    st.chat, st.draft = st.chat or {}, st.draft or ""
    local root = VerticalGroup:new{ align = "left" }
    local used = 0
    local function add(widget) table.insert(root, widget); used = used + widget:getSize().h end
    local function gap(n) add(VerticalSpan:new{ width = n }) end
    local function key(str, width, color, cb, height)
        return Tile:new{ w = width, h = height or px(34), color = color, radius = px(8), callback = cb,
            text(str, 17, color == C.soft and C.black or C.white, width) }
    end
    local function row(list)
        local g = HorizontalGroup:new{ HorizontalSpan:new{ width = m } }
        for _, item in ipairs(list) do table.insert(g, item); table.insert(g, HorizontalSpan:new{ width = px(4) }) end
        add(g); gap(px(4))
    end
    local function send(q)
        if q == "" or st.busy then return end
        table.insert(st.chat, { me = true, text = q })
        st.draft, st.kb, st.skip = "", false, 0
        local src = code()
        background("KI antwortet ...", function() return ask(st, q, src) end, function(a)
            table.insert(st.chat, { text = a }); redraw()
        end)
    end

    add(Tile:new{ w = w, h = px(48), color = C.bar, radius = 0, text("KI-Assistent", 20, C.white, w) })
    gap(m)
    row({ key("‹ Zurück", px(100), C.soft, back), key("Neuer Chat", px(110), C.soft, function() st.chat, st.skip = {}, 0; redraw() end),
        key("▲", px(46), C.soft, function() st.skip = (st.skip or 0) + 4; redraw() end),
        key("▼", px(46), C.soft, function() st.skip = math.max(0, (st.skip or 0) - 4); redraw() end) })

    -- Eingabe und Tastatur zuerst bauen, damit der Verlauf den Rest bekommt
    local bottom = VerticalGroup:new{ align = "left" }
    local top_root, top_used = root, used
    root, used = bottom, 0
    local shown = st.draft == "" and "Frag etwas zu deiner App ..." or st.draft:sub(-90) .. "|"
    row({ Tile:new{ w = w - 2 * m - px(94), h = px(44), color = C.soft, left = px(14),
            callback = function() st.kb = not st.kb; redraw() end, text(shown, 17, C.black, w - px(130)) },
        key("Senden", px(90), C.blue, function() send(st.draft) end, px(44)) })
    if st.kb then
        for r, line in ipairs(KEYS) do
            local keys, n = {}, 0
            for _ in line:gmatch("%S+") do n = n + 1 end
            for c in line:gmatch("%S+") do
                keys[#keys + 1] = key(c, math.floor((w - 2 * m) / n) - px(4), C.soft, function() st.draft = st.draft .. c; redraw() end)
            end
            row(keys)
        end
        local unit = math.floor((w - 2 * m) / 4) - px(4)
        row({ key("Leertaste", unit * 2, C.soft, function() st.draft = st.draft .. " "; redraw() end),
            key("Löschen", unit, C.gray, function() st.draft = st.draft:gsub("[%z\1-\127\194-\244][\128-\191]*$", ""); redraw() end),
            key("Zu", unit, C.gray, function() st.kb = false; redraw() end) })
    end
    local bottom_h = used
    root, used = top_root, top_used

    -- Verlauf in Zeilen zerlegen
    local items = {}
    local cols = math.max(20, math.floor(w * 0.8 / (px(size) * 0.55)))
    for _, msg in ipairs(st.chat) do
        local in_code = false
        for line in (msg.text .. "\n"):gmatch("(.-)\n") do
            if line:match("^```") then in_code = not in_code
            else
                repeat
                    local cut_at = #line
                    if #line > cols then
                        cut_at = line:sub(1, cols):match(".*() ") or cols
                        while (line:byte(cut_at + 1) or 0) >= 128 and (line:byte(cut_at + 1) or 0) < 192 do cut_at = cut_at + 1 end
                    end
                    items[#items + 1] = { line:sub(1, cut_at), msg.me, in_code }
                    line = line:sub(cut_at + 1)
                until line == ""
            end
        end
        local new = not msg.me and msg.text:match("```[%w]*\n(.-)```")
        if new then items[#items + 1] = { apply = new } end
        items[#items + 1] = { space = true }
    end
    local room = h - used - bottom_h - px(8)
    local lh = px(26)
    local fit = math.max(1, math.floor(room / lh))
    st.skip = math.max(0, math.min(st.skip or 0, #items - fit))
    local first = math.max(1, #items - st.skip - fit + 1)
    local bw = math.floor(w * 0.82)
    local start = used
    for i = first, #items - st.skip do
        local it = items[i]
        if it.space then add(VerticalSpan:new{ width = lh })
        elseif it.apply then
            add(HorizontalGroup:new{ HorizontalSpan:new{ width = m }, key("✓ Code übernehmen", px(180), C.green, function() save(it.apply) end, lh) })
        else
            local color = it[3] and C.bar or it[2] and C.blue or C.soft
            add(HorizontalGroup:new{ HorizontalSpan:new{ width = it[2] and w - bw - m or m },
                Tile:new{ w = bw, h = lh, color = color, radius = 0, left = px(12),
                    text(it[1], size, (it[2] or it[3]) and C.white or C.black, bw - px(16), true) } })
        end
    end
    if #st.chat == 0 then
        for _, q in ipairs({ "Erstelle eine Notiz-App", "Erkläre DockUI", "Finde Fehler in meinem Code" }) do
            row({ key(q, w - 2 * m, C.soft, function() send(q) end, px(44)) })
        end
    end
    gap(math.max(0, h - used - bottom_h))
    table.insert(root, bottom)
    return root
end

local function buildPane(instance, context)
    local st = instance.sdk or { view = EMBED and "app" or "home", name = "meine_app", page = 1 }
    instance.sdk = st
    local w, h, m = context.dimen.w, context.dimen.h, context.px(10)
    local inner = w - 2 * m
    local function redraw() context.requestRebuild("ui") end
    local function path() return MEM .. "/projects/" .. st.name .. ".py" end
    local function code() return EMBED and EMBED.code or read(path()) or TEMPLATE end

    local function step(event)
        local py = runtime()
        if not py then
            st.out, st.items = isAndroid and "Python fehlt: im SDK 'Python installieren' antippen." or "Python fehlt: AppDock YouTube > Tools oeffnen und installieren.", {}
            st.view = "app"; return redraw()
        end
        local req = json.encode({ state = st.state, event = event })
        local src = code()
        background("Python laeuft ...", function() return execute(py, src, req) end, function(out)
            local text, data = out:match("^(.-)\n?\1(.*)$")
            local ok, res = pcall(json.decode, data or "")
            if ok and type(res) == "table" then
                st.state, st.items, st.out = res.state, res.items, text
            else
                st.items, st.out = {}, out
            end
            st.view = "app"; redraw()
        end)
    end

    if st.view == "code" then
        local G = { W = w, H = h, px = context.px, m = context.px(6), gap = context.px(6), bh = context.px(40) }
        local es = st.es
        es.ctx = context
        es.on_close = function() es.ed = nil; st.view, st.page = "home", 1; redraw() end
        es.on_run = function() st.view, st.state = "app", nil; step() end
        local screen = WidgetContainer:new{ dimen = Geom:new{ w = w, h = h } }
        screen[1] = FrameContainer:new{ width = w, height = h, bordersize = 0, padding = 0,
            background = Blitbuffer.COLOR_WHITE, Editor.screen(G, es) }
        return screen
    end

    if st.view == "ai" then
        local screen = WidgetContainer:new{ dimen = Geom:new{ w = w, h = h } }
        screen[1] = FrameContainer:new{ width = w, height = h, bordersize = 0, padding = 0, background = Blitbuffer.COLOR_WHITE,
            chatScreen(st, context, code, function(src)
                os.execute("mkdir -p " .. MEM .. "/projects")
                write(path() .. ".bak", code()); write(path(), src)
                st.view, st.note = "home", "Code übernommen (alter Stand: .bak)"; redraw()
            end, redraw, function() st.view, st.page = "home", 1; redraw() end) }
        return screen
    end

    local rows = {}
    local function add(widget, gap) rows[#rows + 1] = { widget, gap or m } end
    local function label(str)
        add(TextBoxWidget:new{ text = str, width = inner, face = Font:getFace("cfont", 18) })
    end
    local function tile(str, color, width, cb)
        return Tile:new{ w = width, h = context.px(46), color = color, callback = cb,
            text(str, 18, color == C.soft and C.black or C.white, width - m) }
    end
    local function button(str, cb, color) add(tile(str, color or C.blue, inner, cb)) end
    local function pair(a, ac, acb, b, bc, bcb)
        local half = math.floor((inner - m) / 2)
        add(HorizontalGroup:new{ tile(a, ac, half, acb), HorizontalSpan:new{ width = m }, tile(b, bc, half, bcb) })
    end
    local function lines()
        local t = {}
        for l in (code() .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
        if t[#t] == "" then t[#t] = nil end
        return t
    end
    local function save(t)
        os.execute("mkdir -p " .. MEM .. "/projects")
        write(path(), table.concat(t, "\n") .. "\n"); redraw()
    end
    local function home() st.view, st.page = "home", 1; redraw() end

    if st.view == "app" then
        for i, it in ipairs(st.items or {}) do
            if it.t == "label" then label(it.text)
            elseif it.t == "button" then button(it.text, function() step({ index = i - 1 }) end)
            else button(it.text .. ": " .. it.value, function()
                prompt(it.text, it.value, false, function(v) step({ index = i - 1, value = v }) end)
            end) end
        end
        if st.out and st.out:match("%S") then label(st.out:sub(-600)) end
        if not EMBED then button("< Zurueck zum SDK", home, C.soft) end
    else
        local half = math.floor((inner - m) / 2)
        local function card(title, sub, color, cb)
            return Tile:new{ w = half, h = context.px(96), color = color, radius = context.px(18), callback = cb, left = context.px(18),
                VerticalGroup:new{ align = "left", text(title, 22, C.white, half - context.px(30)),
                    VerticalSpan:new{ width = context.px(6) }, text(sub, 14, C.soft, half - context.px(30)) } }
        end
        local function cards(x, y) add(HorizontalGroup:new{ x, HorizontalSpan:new{ width = m }, y }) end
        add(Tile:new{ w = inner, h = context.px(100), color = C.bar, radius = context.px(20), left = context.px(22),
            callback = function()
                prompt("Projektname", st.name, false, function(v)
                    v = v:gsub("[^%w_%-]", ""):sub(1, 32)
                    if v ~= "" then st.name, st.state, st.note, st.chat = v, nil, nil, {}; redraw() end
                end)
            end,
            VerticalGroup:new{ align = "left", text("AppDock SDK", 26, C.white, inner - m),
                text("Projekt: " .. st.name .. "   (tippen zum Wechseln)", 15, C.soft, inner - m) } })
        cards(card("Code", "Editor mit Syntaxfarben", C.blue, function()
            os.execute("mkdir -p " .. MEM .. "/projects")
            if not read(path()) then write(path(), TEMPLATE) end
            local es = { sketch = "projects", ctx = context }
            es.ed = Editor.new({ H = h, px = context.px }, path(), st.name .. ".py")
            if es.ed then st.es, st.view = es, "code"; redraw() end
        end),
            card("Starten", "App ausführen", C.green, function() st.state = nil; step() end))
        cards(card("KI-Assistent", "Chat über deine App", C.purple, function() st.view = "ai"; redraw() end),
            card("Installieren", "In AppDock einbinden", C.orange, function()
            local mark = "local EMBED = nil --@EMBED"
            local self_src = read(debug.getinfo(buildPane, "S").source:sub(2))
            local at = self_src and self_src:find(mark, 1, true)
            if not at then st.note = "Installation fehlgeschlagen: Quelle nicht lesbar"; return redraw() end
            local id, source = "py_" .. st.name:lower(), "appdock_sdk:" .. st.name:lower()
            local record = (((context.appdock or {}).settings or {}).store or {}).installed
            record = record and record[id]
            if record and record.source_path ~= source then st.note = "ID " .. id .. " ist schon belegt"; return redraw() end
            local dir = DataStorage:getDataDir() .. "/appdock_dapps"
            os.execute("mkdir -p " .. q(dir))
            local target = dir .. "/" .. id .. ".lua"
            local embed = string.format("local EMBED = { id = %q, title = %q, code = %q }", id, st.name, code())
            write(target, self_src:sub(1, at - 1) .. embed .. self_src:sub(at + #mark))
            local ok, err = context.manager:loadStoreDApp(target, source, false, id, record ~= nil, target)
            st.note = ok and (st.name .. " ist installiert.") or ("Fehler: " .. tostring(err))
            redraw()
        end))
        if isAndroid and not runtime() then
            button("Python installieren (ca. 22 MB)", function()
                background("Python wird installiert ...", androidInstall, function(msg) st.note = msg; redraw() end)
            end, C.red)
        end
        button("KI-Schluessel (optional)", function()
            prompt("Pollinations API-Key", "", false, function(v)
                os.execute("mkdir -p " .. q(HOME)); write(HOME .. "/ai_key", v)
            end)
        end, C.soft)
        if st.note then label(st.note) end
    end
    if EMBED and not st.items then button("App starten", function() step() end) end

    -- Seiten: nichts darf ueber das Pane hinausragen
    local pages, used, limit = { {} }, 0, h - 2 * m - context.px(50)
    for _, row in ipairs(rows) do
        local rh = row[1]:getSize().h + row[2]
        if used + rh > limit and used > 0 then pages[#pages + 1], used = {}, 0 end
        table.insert(pages[#pages], row[1])
        table.insert(pages[#pages], VerticalSpan:new{ width = row[2] })
        used = used + rh
    end
    st.page = math.min(st.page, #pages)
    local group = VerticalGroup:new{ align = "left" }
    for _, row in ipairs(pages[st.page]) do table.insert(group, row) end
    if #pages > 1 then
        table.insert(group, Button:new{ text = "Seite " .. st.page .. "/" .. #pages .. " >", width = inner,
            callback = function() st.page = st.page % #pages + 1; redraw() end })
    end
    local pane = WidgetContainer:new{ dimen = Geom:new{ w = w, h = h } }
    pane[1] = FrameContainer:new{ width = w, height = h, bordersize = 0, padding = m,
        background = Blitbuffer.COLOR_WHITE, group }
    return pane
end

return {
    id = EMBED and EMBED.id or "appdock_sdk",
    version = "0.5.1",
    title = EMBED and EMBED.title or "AppDock SDK",
    subtitle = EMBED and "Python-DApp" or "DApps in Python entwickeln",
    symbol = "Py",
    logo = "help",
    buildPane = buildPane,
}
