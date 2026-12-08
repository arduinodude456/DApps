-- AppDuino IDE 1.5.0 -- Arduino/ESP32 IDE fuer AppDock (KOReader, Kobo)
--
-- Sketches + mehrere Dateien, Libraries (GitHub: arduinodude456/appduino-libs),
-- Kompilieren (arduino-cli), Upload und Serial Monitor komplett per Wi-Fi (OTA).
-- Jeder Build enthaelt automatisch den OTA-Teil (ArduinoOTA + Serial ueber TCP).
-- Einmalig muss ein Start-Sketch per USB vom Computer aufgespielt werden
-- (wird nach /mnt/onboard/AppDroid-OTA exportiert).
--
-- Alles Schwere laeuft ueber die offizielle arduino-cli (ARM-Build) als Hintergrundprozess;
-- die DApp ist nur Oberflaeche, Dateiverwaltung und Prozess-Steuerung.
-- Nutzereingaben werden NIE als Lua ausgefuehrt; Shell-Argumente sind immer gequotet.
-- 1.3.0: neues Design, Library Manager (Suchen/Installieren/Entfernen), KI-Chat (Pollinations).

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

---------------------------------------------------------------------------
-- Konfiguration
---------------------------------------------------------------------------
local LIBS_REPO = "arduinodude456/appduino-libs"
local LIBS_BRANCH = "main"
local ESP_INDEX_URL = "https://espressif.github.io/arduino-esp32/package_esp32_index.json"
local FALLBACK_CLI_VERSION = "1.2.0"
-- ESP32-Core fest auf 2.0.17: Core 3.2.1 und >= 3.3 liefern esptool 5.x mit, das glibc >= 2.34
-- braucht ("GLIBC_2.34 not found" auf dem Kobo). Core 2.0.17 nutzt esptool 4.5.1.
-- Hinweis: 2.0.x kennt nur ESP32, S2, S3 und C3 (kein C5/C6).
local CORE_VERSION = "2.0.17"
local MAX_FILE = 256 * 1024

-- Board-Tabelle (reine Daten, jederzeit erweiterbar). Pruefen mit:
--   arduino-cli board listall esp32
local BOARDS = {
    -- Partition 'min_spiffs' (1.9 MB App mit OTA) damit Wi-Fi + OTA + eigener Code passen.
    { name = "ESP32 WROOM (Dev Module)", fqbn = "esp32:esp32:esp32:PartitionScheme=min_spiffs" },
    { name = "ESP32-32E Display 4.0\" (4 MB)", fqbn = "esp32:esp32:esp32:PartitionScheme=min_spiffs" },
    { name = "ESP32 WROVER", fqbn = "esp32:esp32:esp32wrover:PartitionScheme=min_spiffs" },
    { name = "ESP32-S2", fqbn = "esp32:esp32:esp32s2" },
    { name = "ESP32-S3", fqbn = "esp32:esp32:esp32s3" },
    { name = "ESP32-C3", fqbn = "esp32:esp32:esp32c3" },
    { name = "ESP32-C5", fqbn = "esp32:esp32:esp32c5" },
    { name = "ESP32-C6", fqbn = "esp32:esp32:esp32c6" },
    { name = "CYD 2.8\" (ESP32-2432S028)", fqbn = "esp32:esp32:esp32:PartitionScheme=min_spiffs" },
    { name = "CYD 4\" (ESP32-4848S040, S3)",
      fqbn = "esp32:esp32:esp32s3:FlashSize=16M,PSRAM=opi,PartitionScheme=app3M_fat9M_16MB" },
    { name = "Custom FQBN ...", custom = true },
}

---------------------------------------------------------------------------
-- Pfade
---------------------------------------------------------------------------
-- Absoluter Pfad noetig (getDataDir() liefert unter KOReader oft ein relatives "."),
-- sonst passen Pfade in /proc/mounts, losetup & Co. nicht zusammen.
local DATA_DIR = DataStorage:getDataDir()
if DATA_DIR:sub(1, 1) ~= "/" then
    local cwd = lfs.currentdir() or ""
    if DATA_DIR == "." or DATA_DIR == "./" then
        DATA_DIR = cwd
    else
        DATA_DIR = cwd .. "/" .. DATA_DIR:gsub("^%./", "")
    end
end
local ROOT = DATA_DIR .. "/appduino"
local BIN_DIR = ROOT .. "/bin"
local CLI = BIN_DIR .. "/arduino-cli"
local A15 = ROOT .. "/arduino15"
local USERDIR = ROOT .. "/user"
local DLDIR = ROOT .. "/downloads"
local SKETCHES = ROOT .. "/sketches"
local BUILD = ROOT .. "/build"
local TMP = ROOT .. "/tmp"
local JOB_SH = ROOT .. "/job.sh"
local JOB_LOG = ROOT .. "/job.log"
local JOB_DONE = ROOT .. "/job.done"
local MON_LOG = ROOT .. "/monitor.log"
local MON_PID = ROOT .. "/monitor.pid"
local SETTINGS = ROOT .. "/settings.txt"
local STAGE = ROOT .. "/stage"
local EXPORT_DIR = "/mnt/onboard/AppDroid-OTA"
local OTA_PORT, SERIAL_PORT, BEACON_PORT = 3232, 2323, 4210

local NAME_PAT = "^[A-Za-z_][A-Za-z0-9_]*$"
local CODE_EXT = { ino = true, h = true, hpp = true, c = true, cpp = true, cc = true,
                   cxx = true, tpp = true, ipp = true, s = true }

---------------------------------------------------------------------------
-- Helfer: Shell, Dateien
---------------------------------------------------------------------------
local function shq(value)
    return "'" .. (tostring(value):gsub("'", "'\\''")) .. "'"
end

local function mode(path)
    return lfs.attributes(path, "mode")
end

local function mkdirp(path)
    os.execute("mkdir -p " .. shq(path))
end

local function readFile(path, limit)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read(limit or "*a")
    f:close()
    return data
end

local function tailFile(path, bytes)
    local f = io.open(path, "rb")
    if not f then return "" end
    local size = f:seek("end") or 0
    f:seek("set", math.max(0, size - bytes))
    local data = f:read("*a") or ""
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

local function ensureDirs()
    for index, dir in ipairs({ BIN_DIR, A15, USERDIR .. "/libraries", DLDIR, SKETCHES, BUILD, TMP, STAGE }) do
        if mode(dir) ~= "directory" then mkdirp(dir) end
    end
    -- Der ESP32-Core ruft "bash -c ..." auf. Der Kobo hat nur BusyBox-sh: kleine Weiterleitung anlegen,
    -- aber nur, wenn es keine echte bash gibt.
    local shim = BIN_DIR .. "/bash"
    if mode(shim) ~= "file" then
        local r = os.execute("command -v bash >/dev/null 2>&1")
        if not (r == 0 or r == true) then
            writeAtomic(shim, "#!/bin/sh\nexec /bin/sh \"$@\"\n")
            os.execute("chmod 755 " .. shq(shim))
        end
    end
end

-- ext4-Image fuer arduino15: /mnt/onboard ist FAT32 und kennt keine Links
-- (die ESP32-Toolchains brauchen welche). Das Image wird per Loop-Mount auf A15 eingehaengt.
local MNT = { img = ROOT .. "/arduino15.img", size_mb = 4090 }

-- Shell-Funktionen. Erkennung "eingehaengt" ueber eine Markerdatei IM Image
-- (unabhaengig von Pfad-Schreibweisen in /proc/mounts). Loop-Devices werden
-- selbst gewaehlt, weil der Busybox-Automatismus hier fehlschlaegt.
function MNT.funcs()
    return table.concat({
        "APP_IMG=" .. shq(MNT.img),
        "APP_DIR=" .. shq(A15),
        "mnt_cleanup() {",
        "  for k in 1 2 3 4 5 6 7 8; do umount \"$APP_DIR\" 2>/dev/null || break; done",
        "  for l in $(losetup -a 2>/dev/null | grep -F \"$APP_IMG\" | cut -d: -f1); do",
        "    losetup -d \"$l\" 2>/dev/null",
        "  done",
        "}",
        "mnt_try() {",
        "  [ -f \"$APP_IMG\" ] || return 1",
        "  mkdir -p \"$APP_DIR\"",
        "  i=0",
        "  while [ \"$i\" -le 15 ]; do",
        "    d=/dev/loop$i",
        "    [ -b \"$d\" ] || mknod \"$d\" b 7 \"$i\" 2>/dev/null",
        "    if [ -b \"$d\" ] && ! losetup \"$d\" >/dev/null 2>&1; then",
        "      if losetup \"$d\" \"$APP_IMG\"; then",
        "        if mount -t ext4 \"$d\" \"$APP_DIR\" || mount -t ext2 \"$d\" \"$APP_DIR\" || mount \"$d\" \"$APP_DIR\"; then",
        "          touch \"$APP_DIR/.appduino-img\"",
        "          return 0",
        "        fi",
        "        losetup -d \"$d\" 2>/dev/null",
        "      fi",
        "      return 1",
        "    fi",
        "    i=$((i+1))",
        "  done",
        "  return 1",
        "}",
        "",
    }, "\n")
end

function MNT.snippet(verbose)
    local body = MNT.funcs() .. "[ -f \"$APP_DIR/.appduino-img\" ] || mnt_try\n"
    if verbose then return body end
    return "{\n" .. body .. "} >/dev/null 2>&1\n"
end

function MNT.ensure()
    if mode(MNT.img) == "file" then os.execute(MNT.snippet() .. " >/dev/null 2>&1") end
end

local function cleanLog(text)
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\t", "    ")
    text = text:gsub("[%z\1-\8\11\12\14-\31\127]", "")
    text = text:gsub("[\128-\255]", "?")
    return text
end

local function wrapLines(text, cols)
    local out = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
        if #line <= cols then
            out[#out + 1] = line
        else
            local pos = 1
            while pos <= #line do
                out[#out + 1] = line:sub(pos, pos + cols - 1)
                pos = pos + cols
            end
        end
    end
    return out
end

---------------------------------------------------------------------------
-- Zustand + Einstellungen
---------------------------------------------------------------------------
local function saveSettings(st)
    ensureDirs()
    local board = BOARDS[st.board] or BOARDS[1]
    writeAtomic(SETTINGS, table.concat({
        "board=" .. board.name,
        "custom=" .. (st.custom_fqbn or ""),
        "ssid=" .. st.ssid,
        "wpass=" .. st.wpass,
        "otapass=" .. st.otapass,
        "devname=" .. st.devname,
        "devip=" .. st.devip,
        "ota_ready=" .. (st.ota_ready and "1" or "0"),
        "sketch=" .. (st.sketch or ""),
        "aimodel=" .. (st.ai_model or "openai"),
        "aikey=" .. (st.ai_key or ""),
        "wizard=" .. (st.setup_done and "1" or "0"),
    }, "\n") .. "\n")
end

local function loadSettings(st)
    local data = readFile(SETTINGS, 4096)
    if not data then return end
    for key, value in data:gmatch("([%a_]+)=([^\n]*)") do
        if key == "board" then
            for index, board in ipairs(BOARDS) do
                if board.name == value then st.board = index end
            end
        elseif key == "custom" and value ~= "" then
            st.custom_fqbn = value
        elseif key == "ssid" and #value <= 32 and value:match("^[ -~]*$") then
            st.ssid = value
        elseif key == "wpass" and #value <= 63 and value:match("^[ -~]*$") then
            st.wpass = value
        elseif key == "otapass" and #value <= 63 and value:match("^[ -~]*$") then
            st.otapass = value
        elseif key == "devname" and #value <= 30 and value:match("^[%w%-]+$") then
            st.devname = value
        elseif key == "devip" and (value == "" or value:match("^%d+%.%d+%.%d+%.%d+$")) then
            st.devip = value
        elseif key == "ota_ready" then
            st.ota_ready = (value == "1")
        elseif key == "sketch" and value:match(NAME_PAT) then
            st.sketch = value
        elseif key == "aimodel" and #value <= 40 and value:match("^[%w%._%-]+$") then
            st.ai_model = value
        elseif key == "wizard" then
            st.setup_done = (value == "1")
            st.wiz_checked = true
        elseif key == "aikey" and #value <= 120 and value:match("^[%w_%.%-]*$") then
            st.ai_key = value
        end
    end
end

local function stateFor(instance)
    if not instance.appduino then
        instance.appduino = {
            tab = "code", sketch = nil, page = 1,
            board = 1, custom_fqbn = nil, ssid = "", wpass = "", otapass = "", devname = "appduino",
            devip = "", ota_ready = false, intro_shown = false, net_text = "", net_off = 0, sock = nil, next_conn = 0,
            status = "Ready", log_text = "", log_off = 0,
            job = nil, ed = nil, ed_open = false, mon = false, mon_text = "", mon_off = 0, polling = false,
            setup_done = false, wiz = nil, wiz_checked = false, wiz_picked = false, lib_mode = "installed", lib_results = nil, lib_query = "", lib_log = false,
            ai_msgs = {}, ai_model = "openai", ai_key = "", ai_ctx = true, ai_off = 0, ai_busy = false,
        }
        MNT.ensure()
        loadSettings(instance.appduino)
        if instance.appduino.sketch
            and mode(SKETCHES .. "/" .. instance.appduino.sketch) ~= "directory" then
            instance.appduino.sketch = nil
        end
    end
    return instance.appduino
end

local chipOf, installCore, statusLine, wizardPane, aiTab, libsTab, ulen, usplit, editorScreen, editFile, edAutoSave

local function currentFqbn(st)
    local board = BOARDS[st.board] or BOARDS[1]
    if board.custom then return st.custom_fqbn end
    return board.fqbn
end

local function validFqbn(value)
    return type(value) == "string" and value:match("^[%w_%.%-]+:[%w_%.%-]+:[%w_%.:=,%-]+$") ~= nil
end

local function rebuild(st)
    if st.ctx and st.ctx.requestRebuild then
        pcall(st.ctx.requestRebuild, "ui")
    end
end

---------------------------------------------------------------------------
-- Dialoge
---------------------------------------------------------------------------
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

local function confirm(text, ok_text, callback)
    local ConfirmBox = require("ui/widget/confirmbox")
    local dialog
    dialog = ConfirmBox:new{
        text = text,
        ok_text = ok_text or "OK",
        ok_callback = function()
            UIManager:close(dialog)
            callback()
        end,
    }
    UIManager:show(dialog)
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

---------------------------------------------------------------------------
-- Prozess-Steuerung (arduino-cli im Hintergrund)
---------------------------------------------------------------------------
-- python3 fuer den ESP32-Core: die Runtime von AppDocks YouTube mitbenutzen.
local function pythonSnippet()
    local dirs = {
        DATA_DIR .. "/appdock/tools",
        DATA_DIR .. "/tools",
        "/mnt/onboard/.adds/appdock/tools",
        "/mnt/onboard/.adds/docklauncher/tools",
        "/mnt/onboard/.adds/koreader/tools",
    }
    local q = {}
    for i, d in ipairs(dirs) do q[i] = shq(d .. "/python-runtime") end
    return table.concat({
        "mkdir -p " .. shq(BIN_DIR),
        "rm -f " .. shq(BIN_DIR .. "/python3"),
        "for r in " .. table.concat(q, " ") .. "; do",
        "  if [ -x \"$r/lib/ld-musl-armhf.so.1\" ] && [ -f \"$r/usr/bin/python3.12\" ]; then",
        "    printf '%s\\n' '#!/bin/sh' \"r='$r'\" 'export PYTHONHOME=\"$r/usr\" PYTHONNOUSERSITE=1' 'export SSL_CERT_FILE=\"${SSL_CERT_FILE:-$r/etc/ssl/cert.pem}\"' 'export LD_LIBRARY_PATH=\"$r/lib:$r/usr/lib:$r/usr/lib/python3.12/lib-dynload\"' 'exec \"$r/lib/ld-musl-armhf.so.1\" \"$r/usr/bin/python3.12\" \"$@\"' > " .. shq(BIN_DIR .. "/python3"),
        "  elif [ -f \"$r/bin/python3.13\" ]; then",
        "    printf '%s\\n' '#!/bin/sh' \"exec '$r/bin/python3.13' \\\"\\$@\\\"\" > " .. shq(BIN_DIR .. "/python3"),
        "  else continue; fi",
        "  chmod 755 " .. shq(BIN_DIR .. "/python3") .. "; break",
        "done",
        "command -v python3 >/dev/null 2>&1 || echo 'python3 missing: open AppDock YouTube > Tools and install the tools first.'",
        "w=" .. shq(ROOT .. "/pyserial-3.5-py2.py3-none-any.whl"),
        "if command -v python3 >/dev/null 2>&1 && [ ! -s \"$w\" ]; then",
        "  echo 'Downloading pyserial (once) ...'",
        "  python3 -c " .. shq([==[import hashlib,sys,urllib.request as u;d=u.urlopen(sys.argv[1],timeout=60).read();assert hashlib.sha256(d).hexdigest()==sys.argv[2];open(sys.argv[3],"wb").write(d)]==]) .. " " .. shq("https://files.pythonhosted.org/packages/07/bc/587a445451b253b285629263eb51c2d8e9bcea4fc97826266d186f96f558/pyserial-3.5-py2.py3-none-any.whl") .. " c4451db6ba391ca6ca299fb3ec7bae67a5c55dde170964c7a14ceefec02f2cf0 \"$w\" || echo 'pyserial download failed (check Wi-Fi).'",
        "fi",
        "export PYTHONPATH=\"$w\"",
        -- Neuere libstdc++ fuer den ESP32-Compiler (CXXABI_1.3.9 fehlt auf dem Kobo).
        "l=" .. shq(ROOT .. "/lib"),
        "if [ ! -s \"$l/libstdc++.so.6\" ]; then",
        "  echo 'Downloading newer libstdc++ (once) ...'",
        "  mkdir -p \"$l\" && python3 -c " .. shq([==[
import hashlib, io, sys, tarfile, urllib.request
d = urllib.request.urlopen(sys.argv[1], timeout=90).read()
assert hashlib.sha256(d).hexdigest() == sys.argv[2], "checksum mismatch"
i = 8
while i < len(d):
    name, size = d[i:i+16].decode().strip().rstrip("/"), int(d[i+48:i+58])
    if name.startswith("data.tar"):
        t = tarfile.open(fileobj=io.BytesIO(d[i+60:i+60+size]))
        for m in t:
            if m.isfile() and "/libstdc++.so.6." in m.name and not m.name.endswith(".py"):
                data = t.extractfile(m).read()
                open(sys.argv[3] + ".part", "wb").write(data)
    i += 60 + size + size % 2
import os
os.replace(sys.argv[3] + ".part", sys.argv[3])
]==]) .. " http://archive.debian.org/debian/pool/main/g/gcc-6/libstdc++6_6.3.0-18+deb9u1_armhf.deb 1d92ff5a7e33ee75052c9bac4755ee912e8caedbd69c002bd8f10cd4667941e4 \"$l/libstdc++.so.6\" || echo 'libstdc++ download failed (check Wi-Fi).'",
        "fi",
        "[ -s \"$l/libstdc++.so.6\" ] && export LD_LIBRARY_PATH=\"$l${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\"",
    }, "\n")
end

local function envExports()
    local parts = {
        "export PATH=" .. shq(BIN_DIR) .. ":$PATH",
        "export HOME=" .. shq(ROOT),
        "export TMPDIR=" .. shq(TMP),
        "export ARDUINO_DIRECTORIES_DATA=" .. shq(A15),
        "export ARDUINO_DIRECTORIES_USER=" .. shq(USERDIR),
        "export ARDUINO_DIRECTORIES_DOWNLOADS=" .. shq(DLDIR),
        "export ARDUINO_BOARD_MANAGER_ADDITIONAL_URLS=" .. shq(ESP_INDEX_URL),
        "export ARDUINO_LIBRARY_ENABLE_UNSAFE_INSTALL=true",
        "export ARDUINO_UPDATER_ENABLE_NOTIFICATION=false",
    }
    local ca = DataStorage:getDataDir() .. "/data/ca-bundle.crt"
    if mode(ca) == "file" then
        parts[#parts + 1] = "export SSL_CERT_FILE=" .. shq(ca)
    end
    parts[#parts + 1] = MNT.snippet()
    parts[#parts + 1] = pythonSnippet()
    return table.concat(parts, "\n")
end

---------------------------------------------------------------------------
-- Serial ueber Wi-Fi (TCP zum ESP32, Port 2323)
---------------------------------------------------------------------------
local function monAppend(text)
    local f = io.open(MON_LOG, "ab")
    if f then
        f:write(text)
        f:close()
    end
end

local function sockClose(st)
    if st.sock then
        pcall(function() st.sock:close() end)
        st.sock = nil
    end
end

local function sockConnect(st, timeout)
    local okreq, socket = pcall(require, "socket")
    if not okreq then return false, "LuaSocket missing" end
    local conn = socket.tcp()
    conn:settimeout(timeout or 3)
    local res, err = conn:connect(st.devip, SERIAL_PORT)
    if not res then
        pcall(function() conn:close() end)
        return false, tostring(err)
    end
    conn:settimeout(0)
    st.sock = conn
    return true
end

local function pumpSocket(st)
    if not st.sock then
        if st.devip ~= "" and os.time() >= (st.next_conn or 0) then
            st.next_conn = os.time() + 5
            if sockConnect(st, 1) then monAppend("[connected]\n") end
        end
        return
    end
    for _ = 1, 8 do
        local data, err, partial = st.sock:receive(2048)
        local got = data or partial
        if got and #got > 0 then monAppend(got) end
        if err == "closed" then
            monAppend("\n[disconnected, reconnecting ...]\n")
            sockClose(st)
            st.next_conn = os.time() + 3
            return
        end
        if not got or #got == 0 then break end
    end
end

local poll

local function schedulePoll(st, delay)
    if st.polling then return end
    st.polling = true
    UIManager:scheduleIn(delay or 2, function() poll(st) end)
end

poll = function(st)
    st.polling = false
    local changed = false
    local log_tab = (st.tab == "code" or st.tab == "build" or st.tab == "libs" or st.tab == "setup")
    if st.job then
        local text = cleanLog(tailFile(JOB_LOG, 24 * 1024))
        if text ~= st.log_text then
            st.log_text = text
            changed = changed or log_tab
        end
        local done = readFile(JOB_DONE, 32)
        local code = done and tonumber(done:match("%d+"))
        if code then
            local job = st.job
            st.status = job.title .. (code == 0 and ": OK" or (": error (" .. code .. ")"))
            st.job = nil
            changed = true
            if code == 0 and job.after then
                local after = job.after
                UIManager:scheduleIn(0.3, function() pcall(after) end)
            end
            if st.ctx and st.ctx.notify then
                pcall(st.ctx.notify, {
                    title = "AppDuino IDE",
                    message = st.status,
                })
            end
        end
    end
    if st.mon then
        pumpSocket(st)
        local text = cleanLog(tailFile(MON_LOG, 12 * 1024))
        if text ~= st.mon_text then
            st.mon_text = text
            changed = changed or st.tab == "serial"
        end
        local size = lfs.attributes(MON_LOG, "size") or 0
        if size > 256 * 1024 then
            os.execute(": > " .. shq(MON_LOG))
        end
    end
    if changed then rebuild(st) end
    if st.job or st.mon then
        schedulePoll(st, st.mon and not st.job and 1.5 or 3)
    end
end

local function startJob(st, title, command, needs_cli, after)
    if st.job then
        info("A job is already running: " .. st.job.title)
        return
    end
    ensureDirs()
    if needs_cli and mode(CLI) ~= "file" then
        info("arduino-cli is missing. Please install it first in the 'Setup' tab.")
        return
    end
    writeAtomic(JOB_SH, "#!/bin/sh\n" .. envExports() .. "\n" .. command .. "\n")
    os.remove(JOB_DONE)
    writeAtomic(JOB_LOG, "")
    os.execute(string.format("( sh %s > %s 2>&1; echo $? > %s ) >/dev/null 2>&1 &",
        shq(JOB_SH), shq(JOB_LOG), shq(JOB_DONE)))
    st.job = { title = title, started = os.time(), after = after }
    st.log_text = ""
    st.log_off = 0
    st.status = title .. " ..."
    schedulePoll(st, 2)
    rebuild(st)
end

local function cancelJob(st)
    if not st.job then return end
    os.execute("pkill -f arduino-cli >/dev/null 2>&1; killall arduino-cli esptool esptool.py >/dev/null 2>&1; true")
    st.status = "Cancelling ..."
    rebuild(st)
end

---------------------------------------------------------------------------
-- Serial Monitor (stty + cat, keine zusaetzlichen Tools noetig)
---------------------------------------------------------------------------
local function monStop(st)
    sockClose(st)
    st.mon = false
end

local function monStart(st)
    if st.devip == "" then
        info("No device selected yet.\nTab 'Wi-Fi' -> 'Find device'.", 6)
        return
    end
    sockClose(st)
    ensureDirs()
    writeAtomic(MON_LOG, "")
    local ok, err = sockConnect(st, 3)
    st.mon = true
    st.mon_text = ""
    st.mon_off = 0
    if ok then
        monAppend("[connected to " .. st.devip .. "]\n")
    else
        monAppend("[waiting for " .. st.devip .. ":" .. SERIAL_PORT .. " ... " .. tostring(err) .. "]\n")
        st.next_conn = os.time() + 5
    end
    schedulePoll(st, 1.5)
    rebuild(st)
end

local function monSend(st, text)
    if not (st.mon and st.sock) then
        info("Monitor is not connected.")
        return
    end
    st.sock:settimeout(2)
    st.sock:send(text .. "\n")
    st.sock:settimeout(0)
end

---------------------------------------------------------------------------
-- Downloads (HTTPS ueber LuaSec, im abbrechbaren Unterprozess)
---------------------------------------------------------------------------
local function httpsGet(url, sink)
    local https = require("ssl.https")
    local socketutil = require("socketutil")
    socketutil:set_timeout(15, 900)
    local result, code = https.request{
        url = url,
        sink = sink,
        headers = { ["User-Agent"] = "AppDuino-IDE" },
    }
    socketutil:reset_timeout()
    return result, code
end

local function fetchToFile(url, dest)
    local ltn12 = require("ltn12")
    local f = io.open(dest, "wb")
    if not f then return false, "Cannot write " .. dest end
    local result, code = httpsGet(url, ltn12.sink.file(f))
    if not result or code ~= 200 then
        os.remove(dest)
        return false, "HTTP " .. tostring(code)
    end
    local size = lfs.attributes(dest, "size") or 0
    if size < 1024 then
        os.remove(dest)
        return false, "Download too small"
    end
    return true
end

local function latestCliVersion()
    local ltn12 = require("ltn12")
    local chunks = {}
    local result, code = httpsGet("https://api.github.com/repos/arduino/arduino-cli/releases/latest",
        ltn12.sink.table(chunks))
    if result and code == 200 then
        local version = table.concat(chunks):match('"tag_name"%s*:%s*"v([%d%.]+)"')
        if version then return version end
    end
    return FALLBACK_CLI_VERSION
end

local function installCli(st, after)
    if st.job then info("Please wait, a job is running.") return end
    ensureDirs()
    local Trapper = require("ui/trapper")
    local ffi = require("ffi")
    local arch = ffi.abi("64bit") and "ARM64" or "ARMv7"
    Trapper:wrap(function()
        local archive = TMP .. "/arduino-cli.tar.gz"
        local completed, ok, err, version = Trapper:dismissableRunInSubprocess(function()
            local v = latestCliVersion()
            local url = string.format(
                "https://github.com/arduino/arduino-cli/releases/download/v%s/arduino-cli_%s_Linux_%s.tar.gz",
                v, v, arch)
            local good, e = fetchToFile(url, archive)
            return good, e, v
        end, "arduino-cli (" .. arch .. ") is downloading ...\nTap to cancel.")
        if not completed then
            Trapper:clear()
            st.status = "Download cancelled"
            rebuild(st)
            return
        end
        if not ok then
            Trapper:clear()
            st.status = "Download failed: " .. tostring(err)
            rebuild(st)
            info(st.status, 8)
            return
        end
        os.execute(string.format("tar xzf %s -C %s arduino-cli && chmod 755 %s && rm -f %s",
            shq(archive), shq(BIN_DIR), shq(CLI), shq(archive)))
        Trapper:clear()
        if mode(CLI) == "file" then
            st.status = "arduino-cli " .. tostring(version) .. " installed"
        else
            st.status = "Extraction failed (tar?)"
        end
        rebuild(st)
        if mode(CLI) == "file" then
            if after then UIManager:scheduleIn(0.3, function() pcall(after) end) end
        else
            info(st.status, 5)
        end
    end)
end

local function syncLibs(st)
    if st.job then info("Please wait, a job is running.") return end
    ensureDirs()
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local archive = TMP .. "/appduino-libs.tar.gz"
        local url = string.format("https://codeload.github.com/%s/tar.gz/refs/heads/%s",
            LIBS_REPO, LIBS_BRANCH)
        local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
            return fetchToFile(url, archive)
        end, "Downloading libraries (" .. LIBS_REPO .. ") ...")
        Trapper:clear()
        if not completed then
            st.status = "Library sync cancelled"
            rebuild(st)
            return
        end
        if not ok then
            st.status = "Library sync failed: " .. tostring(err)
            rebuild(st)
            info(st.status, 8)
            return
        end
        local unpack_dir = TMP .. "/libs_unpack"
        local script = table.concat({
            "rm -rf " .. shq(unpack_dir),
            "mkdir -p " .. shq(unpack_dir) .. " " .. shq(USERDIR .. "/libraries"),
            "tar xzf " .. shq(archive) .. " -C " .. shq(unpack_dir),
            "n=0",
            "for p in $(find " .. shq(unpack_dir) .. " -name library.properties | tr ' ' '#'); do",
            "  p=$(echo \"$p\" | tr '#' ' ')",
            "  d=$(dirname \"$p\"); b=$(basename \"$d\")",
            "  rm -rf " .. shq(USERDIR .. "/libraries") .. "/\"$b\"",
            "  cp -r \"$d\" " .. shq(USERDIR .. "/libraries") .. "/\"$b\" && n=$((n+1))",
            "done",
            "rm -rf " .. shq(unpack_dir) .. " " .. shq(archive),
            "echo $n",
        }, "\n")
        writeAtomic(TMP .. "/libsync.sh", script)
        local pipe = io.popen("sh " .. shq(TMP .. "/libsync.sh") .. " 2>&1")
        local out = pipe and pipe:read("*a") or ""
        if pipe then pipe:close() end
        local count = tonumber(out:match("(%d+)%s*$")) or 0
        st.status = count .. " libraries synced"
        if count == 0 then
            st.status = "No library.properties found in repo"
        end
        rebuild(st)
        info(st.status, 5)
    end)
end

---------------------------------------------------------------------------
-- Sketches und Dateien
---------------------------------------------------------------------------
local SKETCH_TEMPLATE = [[
void setup() {
  Serial.begin(115200);
  delay(500);
  Serial.println("Hello from AppDuino IDE!");
}

void loop() {
  Serial.println("tick");
  delay(1000);
}
]]

local function listSketches()
    local out = {}
    if mode(SKETCHES) == "directory" then
        for name in lfs.dir(SKETCHES) do
            if name:match(NAME_PAT)
                and mode(SKETCHES .. "/" .. name .. "/" .. name .. ".ino") == "file" then
                out[#out + 1] = name
            end
        end
    end
    table.sort(out, function(a, b) return a:lower() < b:lower() end)
    return out
end

local function listFiles(sketch)
    local out = {}
    local dir = SKETCHES .. "/" .. sketch
    if mode(dir) == "directory" then
        for name in lfs.dir(dir) do
            local ext = name:match("%.([%w]+)$")
            if name:match("^[%w_%-%.]+$") and ext and CODE_EXT[ext:lower()]
                and mode(dir .. "/" .. name) == "file" then
                out[#out + 1] = name
            end
        end
    end
    local main = sketch .. ".ino"
    table.sort(out, function(a, b)
        if a == main then return true end
        if b == main then return false end
        return a:lower() < b:lower()
    end)
    return out
end

local function createSketch(st, name)
    if type(name) ~= "string" or #name > 40 or not name:match(NAME_PAT) then
        info("Invalid name. Allowed: letters, digits, _ (must not start with a digit).", 6)
        return
    end
    local dir = SKETCHES .. "/" .. name
    if mode(dir) then info("Sketch already exists.") return end
    ensureDirs()
    mkdirp(dir)
    local ok, err = writeAtomic(dir .. "/" .. name .. ".ino", SKETCH_TEMPLATE)
    if not ok then info("Error: " .. tostring(err)) return end
    st.sketch = name
    st.page = 1
    st.tab = "code"
    saveSettings(st)
    editFile(st, name .. ".ino")
end

local function createFile(st, name)
    if not st.sketch then return end
    if type(name) ~= "string" or #name > 60 or not name:match("^[%w_%-%.]+$") or name:find("%.%.") then
        info("Invalid file name.")
        return
    end
    if not name:match("%.[%w]+$") then name = name .. ".h" end
    local ext = name:match("%.([%w]+)$"):lower()
    if not CODE_EXT[ext] then info("Extension not allowed: ." .. ext) return end
    local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
    if mode(path) then info("File already exists.") return end
    local body = ""
    if ext == "h" or ext == "hpp" then
        body = "#pragma once\n\n"
    elseif ext == "cpp" or ext == "cc" or ext == "c" then
        body = "// " .. name .. "\n\n"
    end
    local ok, err = writeAtomic(path, body)
    if not ok then info("Error: " .. tostring(err)) return end
    rebuild(st)
end

local function deleteFile(st, name)
    confirm("Delete file?\n" .. name, "Delete", function()
        local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
        os.remove(path)
        if st.ed and st.ed.path == path then st.ed, st.ed_open = nil, false end
        rebuild(st)
    end)
end

local function deleteSketch(st, name)
    if not name:match(NAME_PAT) then return end
    confirm("Delete sketch '" .. name .. "' and all its files?", "Delete", function()
        os.execute("rm -rf " .. shq(SKETCHES .. "/" .. name) .. " " .. shq(BUILD .. "/" .. name))
        if st.sketch == name then st.sketch = nil end
        if st.ed and st.ed.path:find(SKETCHES .. "/" .. name .. "/", 1, true) == 1 then
            st.ed, st.ed_open = nil, false
        end
        saveSettings(st)
        rebuild(st)
    end)
end

---------------------------------------------------------------------------
-- Wi-Fi / OTA: eingebettete C++-Dateien, Staging, Upload, Geraete-Suche
---------------------------------------------------------------------------
local OTA_H = [=====[
// AppDuino OTA -- von AppDuino IDE erzeugt. Nicht von Hand aendern,
// die IDE ueberschreibt diese Datei bei jedem Build.
#pragma once
#include <Arduino.h>
#include <IPAddress.h>

#define APPDUINO_OTA_VERSION 1

// Fuer eigene Sketche nutzbar:
bool appduinoConnected();   // Wi-Fi verbunden?
IPAddress appduinoIP();     // eigene IP

// Serial-Weiche: schreibt auf die echte Serial UND per Wi-Fi (TCP-Port 2323)
// zum Serial-Monitor der AppDuino IDE. Eingaben aus der IDE kommen bei
// Serial.read()/available() an.
class AppDuinoSerialClass : public Stream {
public:
  template <typename... Args> void begin(Args... args) { ::Serial.begin(args...); }
  void end() { ::Serial.end(); }
  size_t write(uint8_t c) override;
  size_t write(const uint8_t *buf, size_t n) override;
  int available() override;
  int read() override;
  int peek() override;
  void flush() override;
  int availableForWrite() { return ::Serial.availableForWrite(); }
  void setDebugOutput(bool on) { ::Serial.setDebugOutput(on); }
  size_t setRxBufferSize(size_t n) { return ::Serial.setRxBufferSize(n); }
  explicit operator bool() const { return true; }
  using Print::write;
};
extern AppDuinoSerialClass AppSerial;

// In Sketch-Dateien ersetzt 'Serial' durch die Weiche.
// Abschalten: Kommentar  // appduino:no-serial-tee  in den Sketch schreiben.
#if !defined(APPDUINO_IMPL) && !defined(APPDUINO_NO_SERIAL_TEE)
#define Serial AppSerial
#endif
]=====]

local OTA_CPP = [=====[
// AppDuino OTA -- von AppDuino IDE erzeugt. Startet sich selbst (eigener Task):
//  * Wi-Fi-Verbindung   * ArduinoOTA (Flashen per Wi-Fi, UDP 3232)
//  * Serial-Monitor per TCP (Port 2323)   * UDP-Beacon (Port 4210) zum Finden
#define APPDUINO_IMPL 1
#include "appduino_ota.h"
#include "appduino_cfg.h"
#include <WiFi.h>
#include <WiFiUdp.h>
#include <WiFiClient.h>
#include <WiFiServer.h>
#include <ArduinoOTA.h>

AppDuinoSerialClass AppSerial;

#define TX_SIZE 4096u   // Zweierpotenz!
#define RX_SIZE 256u
static uint8_t txBuf[TX_SIZE];
static volatile uint32_t txWritten = 0;
static uint8_t rxBuf[RX_SIZE];
static volatile uint16_t rxHead = 0, rxTail = 0;
static portMUX_TYPE appMux = portMUX_INITIALIZER_UNLOCKED;

size_t AppDuinoSerialClass::write(const uint8_t *buf, size_t n) {
  if (!buf || !n) return 0;
  ::Serial.write(buf, n);
  size_t total = n;
  portENTER_CRITICAL(&appMux);
  if (n > TX_SIZE) { txWritten += (uint32_t)(n - TX_SIZE); buf += (n - TX_SIZE); n = TX_SIZE; }
  for (size_t i = 0; i < n; i++) txBuf[(txWritten + i) & (TX_SIZE - 1)] = buf[i];
  txWritten += (uint32_t)n;
  portEXIT_CRITICAL(&appMux);
  return total;
}
size_t AppDuinoSerialClass::write(uint8_t c) { return write(&c, 1); }

int AppDuinoSerialClass::available() {
  int n = ::Serial.available();
  portENTER_CRITICAL(&appMux);
  n += (int)((rxHead + RX_SIZE - rxTail) % RX_SIZE);
  portEXIT_CRITICAL(&appMux);
  return n;
}
int AppDuinoSerialClass::read() {
  if (::Serial.available()) return ::Serial.read();
  int c = -1;
  portENTER_CRITICAL(&appMux);
  if (rxHead != rxTail) { c = rxBuf[rxTail]; rxTail = (rxTail + 1) % RX_SIZE; }
  portEXIT_CRITICAL(&appMux);
  return c;
}
int AppDuinoSerialClass::peek() {
  if (::Serial.available()) return ::Serial.peek();
  int c = -1;
  portENTER_CRITICAL(&appMux);
  if (rxHead != rxTail) c = rxBuf[rxTail];
  portEXIT_CRITICAL(&appMux);
  return c;
}
void AppDuinoSerialClass::flush() { ::Serial.flush(); }

static void rxPush(uint8_t c) {
  portENTER_CRITICAL(&appMux);
  uint16_t next = (rxHead + 1) % RX_SIZE;
  if (next != rxTail) { rxBuf[rxHead] = c; rxHead = next; }
  portEXIT_CRITICAL(&appMux);
}

bool appduinoConnected() { return WiFi.status() == WL_CONNECTED; }
IPAddress appduinoIP() { return WiFi.localIP(); }

static void netTask(void *) {
  vTaskDelay(pdMS_TO_TICKS(1500));   // Arduino-Start (NVS usw.) abwarten
  WiFi.setHostname(APPDUINO_NAME);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.setAutoReconnect(true);
  WiFi.begin(APPDUINO_WIFI_SSID, APPDUINO_WIFI_PASS);

  WiFiServer server(APPDUINO_SERIAL_PORT);
  WiFiClient cli;
  WiFiUDP beacon;
  bool otaOn = false, serverOn = false;
  uint32_t lastTry = millis(), lastBeacon = 0, sent = 0;

  for (;;) {
    if (WiFi.status() == WL_CONNECTED) {
      if (!otaOn) {
        ArduinoOTA.setHostname(APPDUINO_NAME);
        if (strlen(APPDUINO_OTA_PASS) > 0) ArduinoOTA.setPassword(APPDUINO_OTA_PASS);
        ArduinoOTA.onStart([]() { AppSerial.println("[OTA] Update starting ..."); });
        ArduinoOTA.onEnd([]() { AppSerial.println("[OTA] done, restarting"); });
        ArduinoOTA.onError([](ota_error_t e) { AppSerial.printf("[OTA] Error %u\n", (unsigned)e); });
        ArduinoOTA.begin();
        otaOn = true;
        AppSerial.print("[AppDuino] Wi-Fi ok, IP ");
        AppSerial.println(WiFi.localIP());
      }
      if (!serverOn) { server.begin(); server.setNoDelay(true); serverOn = true; }
      ArduinoOTA.handle();

      WiFiClient incoming = server.available();
      if (incoming) {
        if (cli) cli.stop();
        cli = incoming;
        cli.setNoDelay(true);
        portENTER_CRITICAL(&appMux);
        sent = (txWritten > TX_SIZE) ? (txWritten - TX_SIZE) : 0;   // letzte 4 KB nachliefern
        portEXIT_CRITICAL(&appMux);
      }
      if (cli) {
        if (!cli.connected()) {
          cli.stop();
        } else {
          while (cli.available()) { int c = cli.read(); if (c < 0) break; rxPush((uint8_t)c); }
          uint32_t w;
          portENTER_CRITICAL(&appMux);
          w = txWritten;
          portEXIT_CRITICAL(&appMux);
          if ((uint32_t)(w - sent) > TX_SIZE) sent = w - TX_SIZE;
          while (sent != w) {
            uint8_t chunk[256];
            uint32_t n = w - sent;
            if (n > sizeof(chunk)) n = sizeof(chunk);
            portENTER_CRITICAL(&appMux);
            for (uint32_t i = 0; i < n; i++) chunk[i] = txBuf[(sent + i) & (TX_SIZE - 1)];
            portEXIT_CRITICAL(&appMux);
            if (cli.write(chunk, n) != n) { cli.stop(); break; }
            sent += n;
          }
        }
      }
      if (millis() - lastBeacon > 2000) {
        lastBeacon = millis();
        IPAddress ip = WiFi.localIP(), m = WiFi.subnetMask();
        IPAddress b(ip[0] | (uint8_t)~m[0], ip[1] | (uint8_t)~m[1], ip[2] | (uint8_t)~m[2], ip[3] | (uint8_t)~m[3]);
        if (beacon.beginPacket(b, APPDUINO_BEACON_PORT)) {
          beacon.printf("APPDUINO1|%s|%s|%s|%d|%d|%d\n", APPDUINO_NAME, ip.toString().c_str(),
                        ESP.getChipModel(), 3232, APPDUINO_SERIAL_PORT,
                        (int)(strlen(APPDUINO_OTA_PASS) > 0));
          beacon.endPacket();
        }
      }
    } else if (millis() - lastTry > 20000) {
      lastTry = millis();
      WiFi.begin(APPDUINO_WIFI_SSID, APPDUINO_WIFI_PASS);
    }
    vTaskDelay(pdMS_TO_TICKS(5));
  }
}

struct AppDuinoAutoStart {
  AppDuinoAutoStart() { xTaskCreate(netTask, "appduino", 10240, NULL, 1, NULL); }
};
static AppDuinoAutoStart appduinoAutoStart;
]=====]

local BOOT_INO = [=====[
// AppDroid-OTA -- einmaliger Start-Sketch fuer den Computer.
// Erzeugt von AppDuino IDE. Danach laeuft alles per Wi-Fi vom Kobo aus.
#include "appduino_ota.h"

void setup() {
  Serial.begin(115200);
  delay(300);
  Serial.println();
  Serial.println("AppDuino OTA ready.");
}

void loop() {
  static uint32_t last = 0;
  if (millis() - last > 5000) {
    last = millis();
    if (appduinoConnected()) {
      Serial.print("Wi-Fi ok, IP: ");
      Serial.println(appduinoIP());
    } else {
      Serial.println("Waiting for Wi-Fi ...");
    }
  }
}
]=====]

local BOOT_README = [=====[
AppDroid-OTA  --  one-time start sketch (upload from a computer)
==================================================================

Why? The Kobo cannot talk to USB devices. From now on everything runs over
Wi-Fi (flashing + serial monitor). To make the ESP32 ready for that, it must
be programmed ONCE from a computer with this sketch.

How
---
1. Connect the Kobo to the computer via USB. COPY the folder "AppDroid-OTA"
   (in the root of the Kobo) to the computer, e.g. to the desktop.
   (Do not open it directly on the Kobo.)
2. In the Arduino IDE: File > Open > AppDroid-OTA.ino
3. The board package "esp32 by Espressif Systems" must be installed.
4. Settings in the Tools menu:
     Board:             ESP32 Dev Module   (for ESP32-S3/C3 pick the matching board)
     Partition Scheme:  Minimal SPIFFS (1.9MB APP with OTA / 190KB SPIFFS)
                        <-- IMPORTANT, otherwise later sketches will not fit.
     Flash Size:        4MB (or whatever your board has)
5. Connect the ESP32 to the computer via USB, select the port, upload.
   If the IDE shows "Connecting......", hold the BOOT button on the board
   until the upload starts.
6. The Serial Monitor (115200 baud) shows "Wi-Fi ok, IP: ..." -> done.
7. Kobo: AppDuino IDE > "Wi-Fi" tab > "Find device".

From then on
------------
* Every sketch built by AppDuino IDE contains the OTA part AUTOMATICALLY.
  You do not have to include anything. "Upload" in the Build tab flashes over Wi-Fi.
* Serial.print() is also sent over Wi-Fi to the "Serial" tab.
* Important: the sketch must not switch Wi-Fi off (no WiFi.mode(WIFI_OFF),
  no access-point mode), otherwise OTA/Serial stops working.
* 2.4 GHz Wi-Fi only. Kobo and ESP32 must be on the same network
  (guest Wi-Fi / "client isolation" blocks this).
* If a sketch breaks (crash loop, Wi-Fi gone), the only fix is this start
  sketch again via USB.

Note: Wi-Fi name/password are stored in plain text in appduino_cfg.h.
Do not share the folder.
]=====]

local function okStr(value, maxlen)
    return type(value) == "string" and #value <= maxlen and value:match("^[ -~]*$") ~= nil
end

local function wifiReady(st)
    return st.ssid ~= ""
end

local function cEscape(s)
    return (tostring(s):gsub('[\\"]', '\\%0'))
end

local function cfgHeader(st)
    return table.concat({
        "// auto-generated by AppDuino IDE",
        '#define APPDUINO_NAME "' .. cEscape(st.devname) .. '"',
        '#define APPDUINO_WIFI_SSID "' .. cEscape(st.ssid) .. '"',
        '#define APPDUINO_WIFI_PASS "' .. cEscape(st.wpass) .. '"',
        '#define APPDUINO_OTA_PASS "' .. cEscape(st.otapass) .. '"',
        "#define APPDUINO_SERIAL_PORT " .. SERIAL_PORT,
        "#define APPDUINO_BEACON_PORT " .. BEACON_PORT,
        "",
    }, "\n")
end

local function writeIfChanged(path, data)
    if readFile(path) == data then return true end
    return writeAtomic(path, data)
end

local function writeOtaFiles(dir, st)
    for name, data in pairs({
        ["appduino_ota.h"] = OTA_H,
        ["appduino_ota.cpp"] = OTA_CPP,
        ["appduino_cfg.h"] = cfgHeader(st),
    }) do
        local ok, err = writeIfChanged(dir .. "/" .. name, data)
        if not ok then return false, tostring(err) end
    end
    return true
end

-- Setzt den OTA-Include an den Anfang; '#line 1' haelt die Zeilennummern stabil.
local function injectOta(text, no_tee)
    if text:find('#include%s+"appduino_ota.h"') then return text end
    local pre = no_tee and "#define APPDUINO_NO_SERIAL_TEE\n" or ""
    return pre .. '#include "appduino_ota.h"\n#line 1\n' .. text
end

-- Kopie des Sketches mit OTA-Teil (der Original-Sketch bleibt unveraendert)
local function stageSketch(st)
    local src = SKETCHES .. "/" .. st.sketch
    local dst = STAGE .. "/" .. st.sketch
    mkdirp(dst)
    local files, texts, no_tee = listFiles(st.sketch), {}, false
    for index, name in ipairs(files) do
        local data = readFile(src .. "/" .. name)
        if not data then return false, "Not readable: " .. name end
        texts[name] = data
        if data:find("appduino:no%-serial%-tee") then no_tee = true end
    end
    local keep = { ["appduino_ota.h"] = true, ["appduino_ota.cpp"] = true, ["appduino_cfg.h"] = true }
    for index, name in ipairs(files) do
        local data = texts[name]
        local ext = (name:match("%.([%w]+)$") or ""):lower()
        if ext == "ino" or ext == "cpp" or ext == "cc" or ext == "cxx" then
            data = injectOta(data, no_tee)
        end
        local ok, err = writeIfChanged(dst .. "/" .. name, data)
        if not ok then return false, tostring(err) end
        keep[name] = true
    end
    for name in lfs.dir(dst) do
        if name ~= "." and name ~= ".." and not keep[name] and mode(dst .. "/" .. name) == "file" then
            os.remove(dst .. "/" .. name)
        end
    end
    return writeOtaFiles(dst, st)
end

local function exportBootstrap(st)
    if not wifiReady(st) then
        info("Enter Wi-Fi name and password first.", 6)
        return
    end
    mkdirp(EXPORT_DIR)
    if mode(EXPORT_DIR) ~= "directory" then
        info("Cannot create " .. EXPORT_DIR .. ".", 6)
        return
    end
    for index, item in ipairs({ { "AppDroid-OTA.ino", BOOT_INO }, { "README.txt", BOOT_README } }) do
        local ok, err = writeIfChanged(EXPORT_DIR .. "/" .. item[1], item[2])
        if not ok then info("Error: " .. tostring(err), 6) return end
    end
    local ok, err = writeOtaFiles(EXPORT_DIR, st)
    if not ok then info("Error: " .. tostring(err), 6) return end
    st.net_text = "Start sketch is in:\n" .. EXPORT_DIR .. "\n\n"
        .. "Connect the Kobo to the computer via USB, COPY the folder, open AppDroid-OTA.ino in the Arduino IDE\n"
        .. "and upload it to the ESP32 ONCE.\n"
        .. "Partition Scheme: 'Minimal SPIFFS (1.9MB APP with OTA)'.\n"
        .. "More: README.txt in the folder.\n\n"
        .. "Afterwards tap 'Find device' here."
    st.net_off = 0
    rebuild(st)
    info("Start sketch created:\n" .. EXPORT_DIR, 6)
end

---------------------------------------------------------------------------
-- MD5 (fuer das ArduinoOTA-Protokoll)
---------------------------------------------------------------------------
local function md5String(s)
    local ok, sha2 = pcall(require, "ffi/sha2")
    if ok and type(sha2) == "table" and sha2.md5 then
        local ok2, hex = pcall(sha2.md5, s)
        if ok2 and type(hex) == "string" and #hex == 32 then return hex:lower() end
    end
    local pipe = io.popen("printf '%s' " .. shq(s) .. " | md5sum 2>/dev/null")
    if pipe then
        local out = pipe:read("*a") or ""
        pipe:close()
        local hex = out:match("^(%x+)")
        if hex and #hex == 32 then return hex:lower() end
    end
    return nil
end

local function fileMd5(path)
    local pipe = io.popen("md5sum " .. shq(path) .. " 2>/dev/null")
    if pipe then
        local out = pipe:read("*a") or ""
        pipe:close()
        local hex = out:match("^(%x+)")
        if hex and #hex == 32 then return hex:lower() end
    end
    local data = readFile(path)
    return data and md5String(data) or nil
end

---------------------------------------------------------------------------
-- OTA-Upload: ArduinoOTA-Protokoll (wie espota.py), laeuft im Unterprozess
---------------------------------------------------------------------------
local function readAvail(socket, conn, wait)
    local ready = socket.select({ conn }, nil, wait)
    if not ready or next(ready) == nil then return nil, "timeout" end
    conn:settimeout(0)
    local data, err, partial = conn:receive(64)
    local got = data or partial or ""
    if got == "" and err == "closed" then return nil, "closed" end
    return got
end

local function otaPush(ip, binpath, password)
    local okreq, socket = pcall(require, "socket")
    if not okreq then return false, "LuaSocket missing" end
    local size = lfs.attributes(binpath, "size") or 0
    if size < 1024 then return false, "Firmware missing or empty" end
    local md5 = fileMd5(binpath)
    if not md5 then return false, "Cannot compute MD5 (md5sum missing?)" end

    local server, berr = socket.bind("*", 0)
    if not server then return false, "No free port: " .. tostring(berr) end
    local _, lport = server:getsockname()
    lport = tonumber(lport)

    local udp = socket.udp()
    udp:setpeername(ip, OTA_PORT)
    local invite = string.format("0 %d %d %s\n", lport, size, md5)
    local resp
    for attempt = 1, 3 do
        udp:settimeout(4)
        udp:send(invite)
        resp = udp:receive()
        if resp then break end
    end
    if not resp then
        server:close() udp:close()
        return false, "Device " .. ip .. " is not responding (OTA port " .. OTA_PORT .. ").\n"
            .. "Powered on? Same Wi-Fi? IP still correct?"
    end
    if resp:sub(1, 4) == "AUTH" then
        local nonce = resp:match("AUTH%s+(%S+)")
        if password == "" or not nonce then
            server:close() udp:close()
            return false, "The device requires an OTA password (Wi-Fi tab)."
        end
        local cnonce = md5String(binpath .. size .. md5 .. ip .. tostring(os.time()))
        local passmd5 = md5String(password)
        local result = cnonce and passmd5 and md5String(passmd5 .. ":" .. nonce .. ":" .. cnonce)
        if not result then server:close() udp:close() return false, "MD5 error" end
        udp:settimeout(10)
        udp:send(string.format("200 %s %s\n", cnonce, result))
        resp = udp:receive()
    end
    if not resp or not resp:find("OK", 1, true) then
        server:close() udp:close()
        return false, "Device refused: " .. tostring(resp or "no response")
            .. "\n(Wrong OTA password?)"
    end

    server:settimeout(15)
    local conn = server:accept()
    if not conn then
        udp:settimeout(0.5)
        local why = udp:receive()
        server:close() udp:close()
        if why and why:find("ERR", 1, true) then
            return false, "Device reports: " .. why .. "\n(Sketch too large? Partition 'Minimal SPIFFS' used for the start sketch?)"
        end
        return false, "Device does not connect back.\nFirewall or Wi-Fi client isolation?"
    end
    udp:close()

    local f = io.open(binpath, "rb")
    if not f then conn:close() server:close() return false, "Firmware not readable" end
    local ok_seen = false
    while true do
        local chunk = f:read(1460)
        if not chunk then break end
        conn:settimeout(10)
        local sent, serr = conn:send(chunk)
        if not sent then
            f:close() conn:close() server:close()
            return false, "Sending aborted: " .. tostring(serr)
        end
        local got, gerr = readAvail(socket, conn, 10)
        if got and got:find("OK", 1, true) then ok_seen = true end
        if not got and gerr == "closed" and not ok_seen then
            f:close() conn:close() server:close()
            return false, "Device closed the connection (flash error?)"
        end
        if not got and gerr == "timeout" then
            f:close() conn:close() server:close()
            return false, "No confirmation from device (timeout)"
        end
    end
    f:close()
    local waited = 0
    while not ok_seen and waited < 60 do
        local got, gerr = readAvail(socket, conn, 2)
        if got and got:find("OK", 1, true) then ok_seen = true break end
        if not got and gerr == "closed" then break end
        waited = waited + 2
    end
    conn:close()
    server:close()
    if ok_seen then return true end
    return false, "Device did not confirm the upload."
end

local function otaUpload(st, bin)
    if mode(bin) ~= "file" then
        info("Firmware not found:\n" .. bin, 8)
        return
    end
    local size = lfs.attributes(bin, "size") or 0
    local ip, pass = st.devip, st.otapass
    local Trapper = require("ui/trapper")
    st.status = "OTA-Upload ..."
    rebuild(st)
    Trapper:wrap(function()
        local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
            return otaPush(ip, bin, pass)
        end, string.format("OTA upload to %s (%d KB) ...\nTap to cancel.", ip, math.floor(size / 1024)))
        Trapper:clear()
        if not completed then
            st.status = "OTA cancelled"
            rebuild(st)
            return
        end
        if not ok then
            st.status = "OTA failed"
            st.log_text = (st.log_text or "") .. "\n[OTA] " .. tostring(err)
            st.log_off = 0
            rebuild(st)
            info("OTA failed:\n" .. tostring(err), 12)
            return
        end
        st.status = "OTA: OK, device is restarting"
        st.log_text = (st.log_text or "") .. "\n[OTA] Upload done, device is restarting."
        st.log_off = 0
        st.ota_ready = true
        saveSettings(st)
        rebuild(st)
        info("Upload done.\nThe device is restarting.", 5)
    end)
end

---------------------------------------------------------------------------
-- Geraete-Suche (UDP-Beacon der Firmware, Port 4210)
---------------------------------------------------------------------------
local function scanDevices(seconds)
    local okreq, socket = pcall(require, "socket")
    if not okreq then return nil, "LuaSocket missing" end
    local udp = socket.udp()
    udp:setoption("reuseaddr", true)
    local bound, err = udp:setsockname("*", BEACON_PORT)
    if not bound then
        udp:close()
        return nil, tostring(err)
    end
    udp:settimeout(0.3)
    local found, list = {}, {}
    local t0 = socket.gettime()
    while socket.gettime() - t0 < seconds do
        local data, from = udp:receivefrom()
        if data then
            local name, dip, chip, auth = data:match("^APPDUINO1|([^|]*)|([^|]*)|([^|]*)|%d+|%d+|(%d)")
            local ip = (from and from:match("^%d+%.%d+%.%d+%.%d+$")) and from or dip
            if name and ip and ip:match("^%d+%.%d+%.%d+%.%d+$") and not found[ip] then
                found[ip] = true
                list[#list + 1] = { name = name:sub(1, 30), ip = ip, chip = chip:sub(1, 20), auth = auth == "1" }
            end
        end
    end
    udp:close()
    return list
end

local function setDevice(st, ip)
    st.devip = ip
    st.ota_ready = true
    st.next_conn = 0
    saveSettings(st)
    rebuild(st)
end

local function scanAndPick(st)
    info("Searching for devices (approx. 4 s) ...", 5)
    UIManager:scheduleIn(0.4, function()
        local list, err = scanDevices(4)
        local entries = {}
        for index, dev in ipairs(list or {}) do
            entries[#entries + 1] = {
                text = string.format("%s  %s  (%s)%s", dev.name, dev.ip, dev.chip, dev.auth and " [password]" or ""),
                callback = function() setDevice(st, dev.ip) end,
            }
        end
        entries[#entries + 1] = { text = "Enter IP manually ...", callback = function()
            prompt("ESP32 IP (e.g. 192.168.1.50)", st.devip, "OK", function(value)
                if type(value) == "string" and value:match("^%d+%.%d+%.%d+%.%d+$") then
                    setDevice(st, value)
                else
                    info("Invalid IP.")
                end
            end)
        end }
        local title = "Choose device"
        if not list then
            title = "Search failed: " .. tostring(err)
        elseif #list == 0 then
            title = "Nothing found. Start sketch flashed? Same Wi-Fi?"
        end
        choose(title, entries)
    end)
end

local function showIntro(st)
    local ConfirmBox = require("ui/widget/confirmbox")
    local dialog
    dialog = ConfirmBox:new{
        text = "AppDuino IDE: everything over Wi-Fi\n\n"
            .. "The Kobo cannot talk to USB devices, so flashing and the serial monitor run over Wi-Fi.\n\n"
            .. "Required ONCE:\n"
            .. "1. 'Wi-Fi' tab: enter Wi-Fi name and password (2.4 GHz).\n"
            .. "2. 'Create start sketch' (puts AppDroid-OTA into /mnt/onboard).\n"
            .. "3. Connect the Kobo to a computer, copy the folder, open it in the Arduino IDE and upload it to the ESP32 via USB ONCE.\n"
            .. "4. Back on the Kobo: 'Find device'.\n\n"
            .. "After that, every build contains the OTA part automatically.",
        ok_text = "Go to Wi-Fi tab",
        cancel_text = "Close",
        ok_callback = function()
            UIManager:close(dialog)
            st.tab = "wlan"
            rebuild(st)
        end,
    }
    UIManager:show(dialog)
end

---------------------------------------------------------------------------
-- Build / Upload
---------------------------------------------------------------------------
local function buildCommand(st, fqbn)
    local sketch_dir = STAGE .. "/" .. st.sketch
    local build_dir = BUILD .. "/" .. st.sketch
    return string.format(
        "%s compile --fqbn %s --build-path %s %s && echo && echo 'Output: %s' && ls -l %s/*.ino.bin 2>/dev/null",
        shq(CLI), shq(fqbn), shq(build_dir), shq(sketch_dir), build_dir, shq(build_dir))
end

local function runBuild(st, with_upload)
    if not st.sketch then info("Open a sketch first ('Code' tab).") return end
    local fqbn = currentFqbn(st)
    if not validFqbn(fqbn) then info("Invalid FQBN. Choose the board again.") return end
    if mode(A15 .. "/packages/esp32") ~= "directory" then
        info("ESP32 core is missing. Please install it in the 'Setup' tab.", 6)
        return
    end
    do
        local ver = (readFile(A15 .. "/.appduino-core", 40) or ""):gsub("%s+", "")
        if ver ~= CORE_VERSION then
            info("The installed ESP32 tools are an old version that does not run on this device.\n"
                .. "Open the Setup guide (step 'Download') and tap 'Start download' once more.", 9)
            st.wiz, st.page, st.wiz_picked = 3, 1, true
            rebuild(st)
            return
        end
    end
    if st.ed then st.ed.kb = false end   -- Tastatur zu, damit die Konsole Platz hat
    do
        local have = readFile(A15 .. "/.appduino-chip", 40) or ""
        have = have:gsub("%s+", "")
        local want = chipOf(st)
        if have ~= "" and have ~= want then
            info("Your ESP32 tools are installed for " .. have .. " only, but the selected board is " .. want
                .. ".\nRun the 'Setup guide' (Setup tab) to switch the chip.", 9)
            return
        end
    end
    if not wifiReady(st) then
        info("Enter Wi-Fi credentials first ('Wi-Fi' tab). They are compiled into every build.", 7)
        st.tab = "wlan"
        rebuild(st)
        return
    end
    if with_upload and st.devip == "" then
        info("No device selected.\nTab 'Wi-Fi' -> 'Find device'.", 6)
        st.tab = "wlan"
        rebuild(st)
        return
    end
    local ok, err = stageSketch(st)
    if not ok then info("Preparation failed: " .. tostring(err), 8) return end
    local after
    if with_upload then
        local bin = BUILD .. "/" .. st.sketch .. "/" .. st.sketch .. ".ino.bin"
        after = function() otaUpload(st, bin) end
    end
    startJob(st, with_upload and "Compile + OTA" or "Compile", buildCommand(st, fqbn), true, after)
end

local function pickBoard(st)
    local entries = {}
    for index, board in ipairs(BOARDS) do
        entries[#entries + 1] = { text = board.name, callback = function()
            if board.custom then
                prompt("FQBN (e.g. esp32:esp32:esp32s3)", st.custom_fqbn or "", "OK", function(value)
                    if validFqbn(value) then
                        st.custom_fqbn = value
                        st.board = index
                        saveSettings(st)
                        rebuild(st)
                    else
                        info("Invalid FQBN.")
                    end
                end)
            else
                st.board = index
                saveSettings(st)
                rebuild(st)
            end
        end }
    end
    choose("Choose board", entries)
end

---------------------------------------------------------------------------
-- UI-Bausteine
---------------------------------------------------------------------------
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
pcall(function()
    COLOR_UI = (Device.hasColorScreen and Device:hasColorScreen())
        or (Device.screen.isColorScreen and Device.screen:isColorScreen())
        or Device.screen:isColorEnabled() or false
end)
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

do
---------------------------------------------------------------------------
-- Code-Editor: eigenes Textfeld (Widget) + eigene Tastatur, kein InputDialog
---------------------------------------------------------------------------
local UCHAR = "[%z\1-\127\194-\244][\128-\191]*"
local LIGHT = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE

function ulen(s)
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

-- C/C++-Tokenizer (eine Zeile; inc = Zeile beginnt in /* ... */)
local function tokenize(line, inc)
    local segs = {}
    local n = #line
    local function push(a, b, cls)
        if b >= a then segs[#segs + 1] = { line:sub(a, b), cls } end
    end
    local i = 1
    if inc then
        local e = line:find("*/", 1, true)
        if not e then
            push(1, n, "comment")
            return segs, true
        end
        push(1, e + 1, "comment")
        i, inc = e + 2, false
    end
    while i <= n do
        local c = line:sub(i, i)
        local two = line:sub(i, i + 1)
        if two == "//" then
            push(i, n, "comment")
            i = n + 1
        elseif two == "/*" then
            local e = line:find("*/", i + 2, true)
            if e then
                push(i, e + 1, "comment")
                i = e + 2
            else
                push(i, n, "comment")
                inc = true
                i = n + 1
            end
        elseif c == '"' or c == "'" then
            local j = i + 1
            while j <= n do
                local d = line:sub(j, j)
                if d == "\\" then j = j + 2
                elseif d == c then break
                else j = j + 1 end
            end
            push(i, math.min(j, n), "string")
            i = j + 1
        elseif c == "#" and line:sub(1, i - 1):match("^%s*$") then
            local cs = line:find("//", i, true)
            push(i, (cs or (n + 1)) - 1, "pre")
            i = cs or (n + 1)
        elseif c:match("%d") then
            local s, e = line:find("^0[xXbB]%x+[uUlL]*", i)
            if not s then
                s, e = line:find("^%d+%.?%d*", i)
                local s2, e2 = line:find("^[eE][+-]?%d+", e + 1)
                if s2 then e = e2 end
                local s3, e3 = line:find("^[fFuUlL]+", e + 1)
                if s3 then e = e3 end
            end
            push(i, e, "num")
            i = e + 1
        elseif c:match("[%a_]") then
            local s, e = line:find("^[%a_][%w_]*", i)
            local word = line:sub(s, e)
            local cls = "plain"
            if KEYWORDS[word] then cls = "kw"
            elseif TYPES[word] then cls = "type"
            elseif CONSTS[word] then cls = "const"
            elseif BUILTINS[word] then cls = "builtin" end
            push(s, e, cls)
            i = e + 1
        else
            local s, e = line:find("^[^%a_%d\"'/#]+", i)
            if not s then s, e = i, i end
            push(s, e, "plain")
            i = e + 1
        end
    end
    return segs, inc
end

local function nextState(line, inc)
    if inc then
        if not line:find("*/", 1, true) then return true end
    elseif not line:find("/*", 1, true) then
        return false
    end
    local segs, state = tokenize(line, inc)
    return state
end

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
    if text == "}" and a:match("^%s*$") and #a >= 2 then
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
    local extra = a:match("{%s*$") and "  " or ""
    touch(ed, ed.cy)
    if extra ~= "" and b:match("^%s*}") then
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
    if rest:sub(1, 2) == "//" then
        local stripped = rest:gsub("^//%s?", "", 1)
        ed.cx = math.max(0, ed.cx - (ulen(rest) - ulen(stripped)))
        ed.lines[ed.cy] = indent .. stripped
    else
        ed.lines[ed.cy] = indent .. "// " .. rest
        ed.cx = ed.cx + 3
    end
    touch(ed, ed.cy)
end

local function edIndent(ed, delta)
    local line = ed.lines[ed.cy]
    if delta > 0 then
        ed.lines[ed.cy] = "  " .. line
        ed.cx = ed.cx + 2
    else
        local lead = #line:match("^ *")
        local remove = math.min(2, lead)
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
        RenderText:renderUtf8Text(bb, px_, baseline, M.face, text, false, entry[2], entry[1])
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
            textKey("Tab", "  ", 1.4), textKey(",", ","), textKey(".", "."), bksp })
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
        st.ed_open = false
        st.ed = nil
        rebuild(st)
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
        { label = "Verify", size = px(12), cb = function()
            if edSave(st) then
                st.tab = "code"
                runBuild(st, false)
                rebuild(st)
            end
        end },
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

function edAutoSave(st)
    if st.ed and st.ed.dirty then edSave(st) end
end

function editFile(st, name)
    local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
    if st.ed and st.ed.path ~= path then edAutoSave(st) end
    if not (st.ed and st.ed.path == path) then
        local G = { H = st.ctx and st.ctx.dimen.h or 800,
                    px = st.ctx and st.ctx.px or function(v) return Device.screen:scaleBySize(v) end }
        local ed = edNew(G, path, name)
        if not ed then return end
        st.ed = ed
    end
    st.ed_open = true
    rebuild(st)
end
end

---------------------------------------------------------------------------
-- Tabs
---------------------------------------------------------------------------
local TABS = {
    { id = "code", label = "Code" },
    { id = "build", label = "Build" },
    { id = "serial", label = "Serial" },
    { id = "libs", label = "Libs" },
    { id = "ai", label = "AI" },
    { id = "wlan", label = "Wi-Fi" },
    { id = "setup", label = "Setup" },
}

-- Gemeinsame Log-Ansicht inkl. Scroll-Zeile
local function logSection(ctx, G, st, avail, text, off_key, hint, viewfn)
    local rows = VerticalGroup:new{}
    local scroll_h = G.bh
    local log_h = math.max(G.px(40), avail - scroll_h - G.gap)
    local view, total, visible = (viewfn or logView)(G.px, G.W, G.m, log_h, text, st[off_key], hint)
    rows[#rows + 1] = view
    rows[#rows + 1] = VerticalSpan:new{ width = G.gap }
    local max_off = math.max(0, total - visible)
    rows[#rows + 1] = buttonRow(G.px, G.W, G.m, G.gap, scroll_h, {
        { label = "Up", cb = function()
            st[off_key] = math.min(max_off, st[off_key] + math.max(1, visible - 2))
            rebuild(st)
        end },
        { label = "Down", cb = function()
            st[off_key] = math.max(0, st[off_key] - math.max(1, visible - 2))
            rebuild(st)
        end },
        { label = "End", cb = function() st[off_key] = 0 rebuild(st) end },
    })
    return rows
end

local function pagedItems(items, st, avail, rowh, gap, px, W, m, make_row)
    local rows = VerticalGroup:new{}
    local per = math.max(1, math.floor((avail + gap) / (rowh + gap)) - 1)
    local pages = math.max(1, math.ceil(#items / per))
    st.page = math.max(1, math.min(st.page, pages))
    local from = (st.page - 1) * per + 1
    for index = from, math.min(#items, from + per - 1) do
        rows[#rows + 1] = make_row(items[index])
        rows[#rows + 1] = VerticalSpan:new{ width = gap }
    end
    if pages > 1 then
        rows[#rows + 1] = buttonRow(px, W, m, gap, rowh, {
            { label = "<", weight = 1, cb = function() st.page = st.page - 1 rebuild(st) end,
              disabled = st.page <= 1 },
            { label = st.page .. " / " .. pages, weight = 2, disabled = true },
            { label = ">", weight = 1, cb = function() st.page = st.page + 1 rebuild(st) end,
              disabled = st.page >= pages },
        })
    end
    return rows
end

local function codeTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    if not st.sketch then
        body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
            { label = "+ New sketch", primary = true, cb = function()
                prompt("Sketch name", "", "Create", function(value) createSketch(st, value) end)
            end },
        })
        body[#body + 1] = VerticalSpan:new{ width = G.gap }
        body[#body + 1] = sectionLabel(G.px, G.W, G.m, "YOUR SKETCHES")
        body[#body + 1] = VerticalSpan:new{ width = G.px(3) }
        local sketches = listSketches()
        if #sketches == 0 then
            body[#body + 1] = textLine(G.px, G.W, G.m, "No sketches yet.", G.px(13))
        else
            body[#body + 1] = pagedItems(sketches, st, avail - G.bh - G.gap, G.bh, G.gap, G.px, G.W, G.m,
                function(name)
                    return buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
                        { label = name, weight = 5, left = true, cb = function()
                            edAutoSave(st)
                            st.ed, st.ed_open = nil, false
                            st.sketch = name
                            st.page = 1
                            saveSettings(st)
                            editFile(st, name .. ".ino")
                        end },
                        { label = "x", weight = 1, cb = function() deleteSketch(st, name) end },
                    })
                end)
        end
    else
        body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
            { label = "< Sketches", cb = function()
                edAutoSave(st)
                st.ed, st.ed_open = nil, false
                st.sketch = nil
                st.page = 1
                saveSettings(st)
                rebuild(st)
            end },
            { label = "+ File", cb = function()
                prompt("File name (e.g. config.h)", "", "Create", function(value) createFile(st, value) end)
            end },
        })
        body[#body + 1] = VerticalSpan:new{ width = G.gap }
        body[#body + 1] = sectionLabel(G.px, G.W, G.m, "FILES IN " .. st.sketch)
        body[#body + 1] = VerticalSpan:new{ width = G.px(3) }
        local main = st.sketch .. ".ino"
        body[#body + 1] = pagedItems(listFiles(st.sketch), st, avail - G.bh - G.gap, G.bh, G.gap, G.px, G.W, G.m,
            function(name)
                return buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
                    { label = name, weight = 5, left = true, cb = function() editFile(st, name) end },
                    { label = name == main and "-" or "x", weight = 1, disabled = (name == main),
                      cb = function() deleteFile(st, name) end },
                })
            end)
    end
    return body
end

local function buildTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    local board = BOARDS[st.board] or BOARDS[1]
    local label = board.custom and ("FQBN: " .. (st.custom_fqbn or "-")) or ("Board: " .. board.name)
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = label, left = true, cb = function() pickBoard(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Device: " .. (st.devip ~= "" and st.devip or "not selected (tap)"), left = true,
          cb = function() scanAndPick(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Compile", primary = true, disabled = st.job ~= nil, cb = function() runBuild(st, false) end },
        { label = "Upload (Wi-Fi)", primary = true, disabled = st.job ~= nil, cb = function() runBuild(st, true) end },
        { label = "Stop", disabled = st.job == nil, cb = function() cancelJob(st) end, weight = 0.8 },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 3 * G.bh + 3 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.log_text, "log_off",
        "Compile = build only, Upload = build + flash over Wi-Fi.\nThe first build takes several minutes.\nThe OTA part is compiled in automatically.")
    return body
end

local function serialTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = st.mon and "Stop" or "Start", active = st.mon, cb = function()
            if st.mon then monStop(st) rebuild(st) else monStart(st) end
        end },
        { label = "Clear", cb = function()
            writeAtomic(MON_LOG, "")
            st.mon_text = ""
            st.mon_off = 0
            rebuild(st)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Send ...", weight = 1, primary = true, cb = function()
            prompt("An " .. st.devip .. " send", "", "Send", function(value) monSend(st, value) end)
        end },
        { label = st.devip ~= "" and st.devip or "Choose device", weight = 1.4, cb = function() scanAndPick(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 2 * G.bh + 2 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.mon_text, "mon_off",
        "Monitor off. 'Start' connects over Wi-Fi to " .. (st.devip ~= "" and st.devip or "the device") .. ".\n"
        .. "After an upload the monitor reconnects by itself.")
    return body
end

do
---------------------------------------------------------------------------
-- Library Manager
---------------------------------------------------------------------------
local function readProps(path)
    local data = readFile(path, 4096)
    local t = {}
    if data then
        for k, v in data:gmatch("([%w_]+)=([^\r\n]*)") do t[k] = v end
    end
    return t
end

local function installedLibs()
    local list, dir = {}, USERDIR .. "/libraries"
    if mode(dir) ~= "directory" then return list end
    for d in lfs.dir(dir) do
        if d:sub(1, 1) ~= "." and mode(dir .. "/" .. d) == "directory" then
            local p = readProps(dir .. "/" .. d .. "/library.properties")
            list[#list + 1] = {
                dir = d, name = p.name or d, version = p.version or "?",
                sentence = p.sentence or "", author = p.author or "", url = p.url or "",
            }
        end
    end
    table.sort(list, function(a, b) return a.name:lower() < b.name:lower() end)
    return list
end

-- arduino-cli kurz ausfuehren und Ausgabe holen (abbrechbar)
local function cliQuery(st, title, args, on_done)
    if st.job then info("A job is already running: " .. st.job.title) return end
    if mode(CLI) ~= "file" then info("arduino-cli is missing. Please install it first in the 'Setup' tab.") return end
    ensureDirs()
    local Trapper = require("ui/trapper")
    local script = TMP .. "/query.sh"
    writeAtomic(script, "#!/bin/sh\n" .. envExports() .. "\n" .. shq(CLI) .. " " .. args .. "\n")
    Trapper:wrap(function()
        local completed, out = Trapper:dismissableRunInSubprocess(function()
            local pipe = io.popen("sh " .. shq(script))
            local data = pipe and pipe:read("*a") or ""
            if pipe then pipe:close() end
            return data
        end, title .. "\nAntippen bricht ab.")
        Trapper:clear()
        if not completed then
            st.status = "Abgebrochen"
            rebuild(st)
            return
        end
        on_done(out or "")
    end)
end

local function validLibName(name)
    return type(name) == "string" and #name > 0 and #name <= 100 and not name:find("%c")
end

local function libSearch(st, query)
    if not validLibName(query) then info("Invalid search term.") return end
    cliQuery(st, "Searching '" .. query .. "' ...", "lib search " .. shq(query) .. " --format json 2>/dev/null", function(out)
        local okj, json = pcall(require, "json")
        local ok, data = false, nil
        if okj then ok, data = pcall(json.decode, out) end
        local res = {}
        if ok and type(data) == "table" and type(data.libraries) == "table" then
            for _, l in ipairs(data.libraries) do
                local latest = l.latest or {}
                if type(l.name) == "string" then
                    res[#res + 1] = {
                        name = l.name, version = tostring(latest.version or ""),
                        sentence = tostring(latest.sentence or ""), author = tostring(latest.author or ""),
                        url = tostring(latest.website or ""),
                    }
                end
                if #res >= 60 then break end
            end
        elseif not ok then
            info("No valid response. Wi-Fi on? Update the index under 'More'.", 6)
        end
        st.lib_results, st.lib_query, st.page = res, query, 1
        st.status = #res .. " results for '" .. query .. "'"
        rebuild(st)
    end)
end

local function libInstall(st, name)
    if not validLibName(name) then info("Invalid name.") return end
    st.lib_log = true
    startJob(st, "Library " .. name, string.format("%s lib install %s", shq(CLI), shq(name)), true)
end

local function libMenu(st, entry, dir)
    local entries = {}
    entries[#entries + 1] = { text = "Details", callback = function()
        info(entry.name .. "  " .. entry.version .. "\n" .. (entry.author ~= "" and (entry.author .. "\n") or "")
            .. entry.sentence .. (entry.url ~= "" and ("\n" .. entry.url) or ""), 10)
    end }
    entries[#entries + 1] = { text = dir and "Reinstall / update" or "Install",
        callback = function() libInstall(st, entry.name) end }
    if dir then
        entries[#entries + 1] = { text = "Uninstall", callback = function()
            confirm(entry.name .. " - really delete?", "Delete", function()
                os.execute("rm -rf " .. shq(USERDIR .. "/libraries/" .. dir) .. " >/dev/null 2>&1")
                st.status = entry.name .. " removed"
                rebuild(st)
            end)
        end }
    end
    choose(entry.name, entries)
end

local function libMore(st)
    choose("Library Manager", {
        { text = "Update index", callback = function()
            st.lib_log = true
            startJob(st, "Library-Index", shq(CLI) .. " lib update-index", true)
        end },
        { text = "Update all libraries", callback = function()
            st.lib_log = true
            startJob(st, "Updating libraries", shq(CLI) .. " lib upgrade", true)
        end },
        { text = "Install from Git URL", callback = function()
            prompt("Git-URL (https://github.com/...)", "https://", "Install", function(value)
                if type(value) ~= "string" or #value > 200 or not value:match("^https://[%w%._%-/~]+$") then
                    info("Invalid URL (https only).")
                    return
                end
                st.lib_log = true
                startJob(st, "Library (Git)", shq(CLI) .. " lib install --git-url " .. shq(value), true)
            end)
        end },
        { text = "Load GitHub libs (" .. LIBS_REPO .. ")", callback = function() syncLibs(st) end },
    })
end

function libsTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    local function gap() body[#body + 1] = VerticalSpan:new{ width = G.gap } end
    local m = st.lib_mode or "installed"
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Installed", active = (m == "installed"), cb = function()
            st.lib_mode, st.page = "installed", 1
            rebuild(st)
        end },
        { label = "Search", active = (m == "search"), cb = function()
            st.lib_mode, st.page = "search", 1
            rebuild(st)
        end },
        { label = "More", weight = 0.7, disabled = st.job ~= nil, cb = function() libMore(st) end },
    })
    gap()
    local used = G.bh + G.gap
    local installed = installedLibs()
    local by_name = {}
    for _, e in ipairs(installed) do by_name[e.name:lower()] = e.dir end
    local items
    if m == "search" then
        body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
            { label = "Search: " .. (st.lib_query ~= "" and st.lib_query or "enter a name ..."),
              left = true, primary = true, disabled = st.job ~= nil, cb = function()
                prompt("Search library", st.lib_query, "Search", function(value) libSearch(st, value) end)
            end },
        })
        gap()
        used = used + G.bh + G.gap
        items = st.lib_results or {}
        body[#body + 1] = sectionLabel(G.px, G.W, G.m, #items .. " RESULTS (tap to install)")
    else
        items = installed
        body[#body + 1] = sectionLabel(G.px, G.W, G.m, #items .. " LIBRARIES INSTALLED")
    end
    body[#body + 1] = VerticalSpan:new{ width = G.px(3) }
    used = used + G.px(22)
    local log_h = (st.lib_log and st.log_text ~= "") and G.px(96) or 0
    local list_avail = avail - used - (log_h > 0 and (log_h + G.gap) or 0)
    if #items == 0 then
        body[#body + 1] = textLine(G.px, G.W, G.m,
            m == "search" and "Enter a search term, e.g. 'Adafruit GFX'." or "No libraries yet. Use 'Search' or 'More'.",
            G.px(13))
    else
        body[#body + 1] = pagedItems(items, st, list_avail, G.bh, G.gap, G.px, G.W, G.m, function(e)
            local dir = e.dir or by_name[e.name:lower()]
            local label = e.name .. ((e.version and e.version ~= "") and ("   v" .. e.version:gsub("^v", "")) or "")
            if m == "search" and dir then label = label .. "   (installed)" end
            return buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
                { label = label, left = true, bold = false, cb = function() libMenu(st, e, dir) end },
            })
        end)
    end
    if log_h > 0 then
        gap()
        body[#body + 1] = (logView(G.px, G.W, G.m, log_h, st.log_text, 0, ""))
    end
    return body
end
end

local function setupTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    local cli_ok = mode(CLI) == "file"
    local core_ok = mode(A15 .. "/packages/esp32") == "directory"
    body[#body + 1] = textLine(G.px, G.W, G.m,
        "CLI: " .. (cli_ok and "yes" or "no") .. "   ESP32-Core: " .. (core_ok and "yes" or "no"),
        G.px(13), true)
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "1. arduino-cli", disabled = st.job ~= nil, cb = function() installCli(st) end },
        { label = "2. ESP32-Core", disabled = st.job ~= nil, cb = function()
            local chip = chipOf(st)
            confirm("Download the ESP32 tools for your board (" .. chip .. " only, approx. 1.5-2 GB on disk). "
                .. "A disk image (approx. 4 GB) is created if needed. This takes a while. Continue?", "Download", function()
                installCore(st)
            end)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Storage", disabled = st.job ~= nil, cb = function()
            startJob(st, "Storage",
                "df -h " .. shq(ROOT) .. " " .. shq(A15) .. "; echo; du -sh " .. shq(A15) .. " " .. shq(USERDIR) .. " "
                .. shq(BUILD) .. " " .. shq(SKETCHES) .. " 2>&1", false)
        end },
        { label = "Detach image", weight = 1, disabled = st.job ~= nil, cb = function()
            -- vor dem Anschliessen an den Computer (USB) ausfuehren, sonst kann /mnt/onboard nicht ausgehaengt werden
            startJob(st, "Detach image",
                MNT.funcs() .. "sync\nmnt_cleanup\n"
                .. "if [ -f \"$APP_DIR/.appduino-img\" ]; then echo 'Could not detach (file in use?).';"
                .. " else echo 'Image detached. You can connect USB now.'; fi", false)
        end },
        { label = "Stop", weight = 0.7, disabled = st.job == nil, cb = function() cancelJob(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Setup guide", primary = true, cb = function()
            st.wiz, st.page, st.wiz_picked = 0, 1, false
            rebuild(st)
        end },
        { label = "Clear build cache", disabled = st.job ~= nil, cb = function()
            confirm("Delete all build folders? The next build will take long again.", "Clear", function()
                os.execute("rm -rf " .. shq(BUILD) .. "/* " .. shq(TMP) .. "/arduino* >/dev/null 2>&1")
                st.status = "Build cache cleared"
                rebuild(st)
            end)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = G.px(22) + 3 * G.bh + 4 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.log_text, "log_off",
        "Order: 1. arduino-cli, 2. ESP32 core, then libs.\nWi-Fi must be on.")
    return body
end

local function wlanTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    local function gap() body[#body + 1] = VerticalSpan:new{ width = G.gap } end
    local function row(specs) body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, specs) end
    local function ask(title, key, maxlen, pattern, errtext)
        prompt(title, st[key], "OK", function(value)
            if okStr(value, maxlen) and (not pattern or value:match(pattern)) then
                st[key] = value
                saveSettings(st)
                rebuild(st)
            else
                info(errtext, 6)
            end
        end)
    end
    row({ { label = "Wi-Fi name: " .. (st.ssid ~= "" and st.ssid or "-"), left = true, cb = function()
        ask("Wi-Fi name (2.4 GHz)", "ssid", 32, "^.+$", "1-32 characters, ASCII only (no umlauts).")
    end } })
    gap()
    row({ { label = "Wi-Fi password: " .. (st.wpass ~= "" and string.rep("*", math.min(#st.wpass, 12)) or "-"),
            left = true, cb = function()
        ask("Wi-Fi password", "wpass", 63, nil, "Max. 63 characters, ASCII only (no umlauts).")
    end } })
    gap()
    row({
        { label = "Name: " .. st.devname, left = true, cb = function()
            ask("Device name (letters, digits, -)", "devname", 30, "^[%w%-]+$", "Letters, digits and - only.")
        end },
        { label = "OTA-Pass: " .. (st.otapass ~= "" and "set" or "none"), left = true, cb = function()
            ask("OTA password (empty = none)", "otapass", 63, nil, "Max. 63 characters, ASCII only.")
        end },
    })
    gap()
    row({
        { label = "Device: " .. (st.devip ~= "" and st.devip or "-"), left = true, weight = 1.3,
          cb = function() scanAndPick(st) end },
        { label = "Find", weight = 0.7, cb = function() scanAndPick(st) end },
    })
    gap()
    row({
        { label = "Create start sketch", cb = function() exportBootstrap(st) end },
        { label = "Guide", weight = 0.7, cb = function() st.wiz, st.page = 0, 1 rebuild(st) end },
    })
    gap()
    local used = 5 * G.bh + 5 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.net_text, "net_off",
        "Steps (one-time):\n"
        .. "1. Enter Wi-Fi name + password.\n"
        .. "2. 'Create start sketch' -> /mnt/onboard/AppDroid-OTA\n"
        .. "3. Connect the Kobo to a computer, copy the folder, open it in the Arduino IDE,\n"
        .. "   upload it to the ESP32 via USB ONCE\n"
        .. "   (Partition: Minimal SPIFFS with OTA).\n"
        .. "4. Tap 'Find' here: the device appears.\n"
        .. "5. From now on: Build > Upload and Serial over Wi-Fi.\n\n"
        .. "Every build contains the OTA part automatically.")
    return body
end

do
---------------------------------------------------------------------------
-- KI-Chat (Pollinations)
---------------------------------------------------------------------------
local AI_MODELS = { "openai", "openai-fast", "mistral", "deepseek", "gemini", "claude" }

local function aiSystem(st)
    local board = BOARDS[st.board] or BOARDS[1]
    local parts = {
        "You are the AI assistant of AppDuino IDE (Arduino/ESP32 development on a Kobo e-reader). "
        .. "Answer in English, short and precise, without long introductions (small screen). "
        .. "Always give complete code in ```cpp blocks, matching the ESP32 Arduino core 3.x. Board: "
        .. (board.custom and tostring(st.custom_fqbn) or board.name)
        .. ". OTA and serial over Wi-Fi are included in every build automatically.",
    }
    if st.ai_ctx and st.sketch then
        local code = readFile(SKETCHES .. "/" .. st.sketch .. "/" .. st.sketch .. ".ino", 6000)
        if code and code ~= "" then
            parts[#parts + 1] = "Current sketch '" .. st.sketch .. "':\n```cpp\n" .. code .. "\n```"
        end
    end
    return table.concat(parts, "\n\n")
end

-- laeuft im Unterprozess (abbrechbar); gibt nur Strings/Booleans zurueck
local function aiRequest(key, model, messages)
    local https = require("ssl.https")
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local okj, json = pcall(require, "json")
    if not okj then return false, "JSON module missing" end
    local body = json.encode({ model = model, messages = messages, temperature = 0.4, stream = false })
    local targets
    if key ~= "" then
        targets = { "https://gen.pollinations.ai/v1/chat/completions" }
    else
        targets = { "https://text.pollinations.ai/openai", "https://gen.pollinations.ai/v1/chat/completions" }
    end
    local last = "Unknown error"
    for _, url in ipairs(targets) do
        local chunks = {}
        local headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["User-Agent"] = "AppDuino-IDE",
            ["Accept"] = "application/json",
        }
        if key ~= "" then headers["Authorization"] = "Bearer " .. key end
        socketutil:set_timeout(20, 120)
        local result, code = https.request{
            url = url, method = "POST", headers = headers,
            source = ltn12.source.string(body), sink = ltn12.sink.table(chunks),
        }
        socketutil:reset_timeout()
        local raw = table.concat(chunks)
        if result and code == 200 then
            local okd, data = pcall(json.decode, raw)
            local content
            if okd and type(data) == "table" and type(data.choices) == "table" and data.choices[1]
                and type(data.choices[1].message) == "table" then
                content = data.choices[1].message.content
            end
            if type(content) == "string" and content ~= "" then return true, content end
            last = "Empty response from the model."
        else
            last = "HTTP " .. tostring(code) .. ": " .. raw:gsub("%c", " "):sub(1, 160)
            if code == 401 or code == 402 or code == 403 then
                last = last .. "\n(An API key may be required: enter.pollinations.ai, then 'API key'.)"
            end
        end
    end
    return false, last
end

local function aiSend(st, text)
    if st.ai_busy then info("The AI is still answering ...") return end
    st.ai_msgs[#st.ai_msgs + 1] = { role = "user", content = text }
    st.ai_busy, st.ai_off, st.status = true, 0, "AI is thinking ..."
    rebuild(st)
    local msgs = { { role = "system", content = aiSystem(st) } }
    for i = math.max(1, #st.ai_msgs - 9), #st.ai_msgs do msgs[#msgs + 1] = st.ai_msgs[i] end
    local model, key = st.ai_model or "openai", st.ai_key or ""
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local completed, ok, result = Trapper:dismissableRunInSubprocess(function()
            return aiRequest(key, model, msgs)
        end, "KI (" .. model .. ") is answering ...\nTap to cancel.")
        Trapper:clear()
        st.ai_busy = false
        if not completed then
            st.status = "AI cancelled"
        elseif ok then
            st.ai_msgs[#st.ai_msgs + 1] = { role = "assistant", content = tostring(result) }
            st.status = "AI answer received"
        else
            st.ai_msgs[#st.ai_msgs + 1] = { role = "assistant", content = "Error: " .. tostring(result) }
            st.status = "AI error"
        end
        rebuild(st)
    end)
end

local function aiLastCode(st)
    for i = #st.ai_msgs, 1, -1 do
        local m = st.ai_msgs[i]
        if m.role == "assistant" then
            local code
            for c in m.content:gmatch("```[%w%+#]*\r?\n(.-)```") do code = c end
            if code then return code end
        end
    end
end

local function aiApplyCode(st)
    local code = aiLastCode(st)
    if not code then info("No code answer found.") return end
    if not st.sketch then info("Open a sketch first ('Code' tab).") return end
    if #code > MAX_FILE then info("Code too large.") return end
    local dir = SKETCHES .. "/" .. st.sketch
    choose("Apply code", {
        { text = "Replace main file (" .. st.sketch .. ".ino)", callback = function()
            local main = dir .. "/" .. st.sketch .. ".ino"
            local old = readFile(main, MAX_FILE + 1)
            if old then writeAtomic(main .. ".bak", old) end
            local ok, err = writeAtomic(main, code)
            info(ok and "Main file replaced (backup: .ino.bak)." or ("Error: " .. tostring(err)), 5)
        end },
        { text = "Save as new file ...", callback = function()
            prompt("File name (e.g. ai.h)", "ai.h", "Save", function(value)
                local ext = type(value) == "string" and value:match("^[%w_%-]+%.(%w+)$")
                if not ext or not CODE_EXT[ext:lower()] or #value > 40 then info("Invalid file name.") return end
                local ok, err = writeAtomic(dir .. "/" .. value, code)
                info(ok and (value .. " saved.") or ("Error: " .. tostring(err)), 5)
                rebuild(st)
            end)
        end },
    })
end

local function aiClean(text)
    local out, in_code = {}, false
    for raw_line in (text:gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
        local line = raw_line
        if line:match("^%s*```") then
            in_code = not in_code
            out[#out + 1] = in_code and "---- Code ----" or "----------------"
        else
            if not in_code then
                line = line:gsub("%*%*", ""):gsub("^%s*#+%s*", ""):gsub("^(%s*)%* ", "%1- ")
            end
            out[#out + 1] = line
        end
    end
    return table.concat(out, "\n")
end

local function wrapUtf8(text, cols)
    local out = {}
    for raw_line in (text .. "\n"):gmatch("(.-)\n") do
        local line = (raw_line:gsub("\t", "    "))
        while ulen(line) > cols do
            local head, tail = usplit(line, cols)
            local sp = head:match("^.*() ")
            if sp and sp > #head * 0.5 then
                head, tail = line:sub(1, sp - 1), line:sub(sp + 1)
            end
            out[#out + 1] = head
            line = tail
        end
        out[#out + 1] = line
    end
    return out
end

local function chatView(px, W, margin, h, text, offset, empty_hint)
    local size = px(12)
    local inner_w = W - 2 * margin - px(10)
    local cols = math.max(12, math.floor(inner_w / (size * 0.62)))
    local lines = wrapUtf8((text ~= "" and text) or empty_hint, cols)
    local nlines = math.max(1, math.floor((h - px(8)) / (size * 1.5)))
    local last = math.max(1, #lines - offset)
    local first = math.max(1, last - nlines + 1)
    local slice = {}
    for index = first, last do slice[#slice + 1] = lines[index] end
    -- Echte Hoehe messen: lange Antworten duerfen die Buttons darunter nicht verdraengen.
    local max_h = h - px(12)
    local box
    while true do
        box = TextBoxWidget:new{
            text = table.concat(slice, "\n"),
            face = monoFace(size), width = inner_w, fgcolor = Blitbuffer.COLOR_BLACK,
        }
        local box_h = box:getSize().h
        if box_h <= max_h or #slice <= 1 then break end
        box:free()
        local keep = math.max(1, math.min(#slice - 1, math.floor(#slice * max_h / box_h)))
        while #slice > keep do
            -- Ganz oben angekommen: unten kuerzen, sonst oben (neueste Zeilen bleiben).
            if first == 1 and offset > 0 then table.remove(slice) else table.remove(slice, 1) end
        end
        nlines = #slice
    end
    local frame = FrameContainer:new{
        width = W - 2 * margin, height = h,
        padding = px(5), margin = 0, bordersize = px(1), radius = px(10),
        color = EDGE, background = Blitbuffer.COLOR_WHITE,
        box,
    }
    return HorizontalGroup:new{ HorizontalSpan:new{ width = margin }, frame }, #lines, nlines
end

local function chatText(st)
    local parts = {}
    for _, m in ipairs(st.ai_msgs) do
        if m.role == "user" then
            local shown = m.content
            if #shown > 600 then shown = shown:sub(1, 600) .. " ..." end
            parts[#parts + 1] = "YOU:\n" .. shown
        else
            parts[#parts + 1] = "AI:\n" .. aiClean(m.content)
        end
    end
    if st.ai_busy then parts[#parts + 1] = "AI is answering ..." end
    return table.concat(parts, "\n\n")
end

local function aiQuick(st)
    local function ask(text, with_log)
        if with_log then
            local log = (st.log_text or ""):sub(-1800)
            if log == "" then info("No build log yet ('Build' tab).") return end
            text = text .. "\n\nBuild log:\n" .. log
        end
        aiSend(st, text)
    end
    choose("Quick questions", {
        { text = "Explain last build error", callback = function()
            st.ai_ctx = true
            ask("Briefly explain this compile error and show how I fix it in my sketch.", true)
        end },
        { text = "Explain code", callback = function() st.ai_ctx = true ask("Briefly explain my sketch step by step.") end },
        { text = "Find bugs in code", callback = function() st.ai_ctx = true ask("Look for bugs and problems in my sketch and list the fixes.") end },
        { text = "Improve code", callback = function() st.ai_ctx = true ask("Improve my sketch (readability, stability, avoid delay() where sensible). Return the complete code.") end },
        { text = "Add comments", callback = function() st.ai_ctx = true ask("Add helpful English comments to my sketch. Return the complete code.") end },
    })
end

local function aiPickModel(st)
    local entries = {}
    for _, name in ipairs(AI_MODELS) do
        entries[#entries + 1] = { text = name, callback = function()
            st.ai_model = name
            saveSettings(st)
            rebuild(st)
        end }
    end
    entries[#entries + 1] = { text = "Custom model ...", callback = function()
        prompt("Model name (see pollinations.ai)", st.ai_model, "OK", function(value)
            if type(value) == "string" and #value <= 40 and value:match("^[%w%._%-]+$") then
                st.ai_model = value
                saveSettings(st)
                rebuild(st)
            else
                info("Invalid model name.")
            end
        end)
    end }
    choose("AI model", entries)
end

function aiTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    local function gap() body[#body + 1] = VerticalSpan:new{ width = G.gap } end
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "New chat", weight = 1, disabled = st.ai_busy, cb = function()
            st.ai_msgs, st.ai_off = {}, 0
            rebuild(st)
        end },
        { label = st.ai_model or "openai", weight = 1.2, cb = function() aiPickModel(st) end },
        { label = "Code: " .. (st.ai_ctx and "on" or "off"), weight = 1, active = st.ai_ctx, cb = function()
            st.ai_ctx = not st.ai_ctx
            rebuild(st)
        end },
    })
    gap()
    local used = 3 * G.bh + 3 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, chatText(st), "ai_off",
        "AI assistant (Pollinations, free).\nAsk about code, errors or ideas.\n"
        .. "'Code: on' sends your current sketch along.", chatView)
    gap()
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Ask a question ...", weight = 1.6, primary = true, disabled = st.ai_busy, cb = function()
            prompt("Question for the AI", "", "Send", function(value)
                if type(value) == "string" and value:match("%S") then aiSend(st, value) end
            end)
        end },
        { label = "Quick questions", weight = 1.2, disabled = st.ai_busy, cb = function() aiQuick(st) end },
    })
    gap()
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Apply code", weight = 1.6, cb = function() aiApplyCode(st) end },
        { label = (st.ai_key ~= "" and "Key: ok" or "API key"), weight = 1.2, cb = function()
            prompt("Pollinations API key (empty = no key)", st.ai_key, "OK", function(value)
                if type(value) == "string" and #value <= 120 and value:match("^[%w_%.%-]*$") then
                    st.ai_key = value
                    saveSettings(st)
                    rebuild(st)
                else
                    info("Invalid key.")
                end
            end)
        end },
    })
    return body
end

do
---------------------------------------------------------------------------
-- ESP32-Core nur fuer das gewaehlte Board
---------------------------------------------------------------------------
local RISCV_CHIPS = { esp32c2 = true, esp32c3 = true, esp32c5 = true, esp32c6 = true, esp32c61 = true,
    esp32h2 = true, esp32p4 = true }

function chipOf(st)
    local fqbn = currentFqbn(st) or ""
    local id = fqbn:match("^esp32:esp32:([%w_%-]+)") or "esp32"
    local chip = "esp32"
    for _, c in ipairs({ "esp32s3", "esp32s2", "esp32c61", "esp32c6", "esp32c5", "esp32c3", "esp32c2", "esp32h2", "esp32p4" }) do
        if id:sub(1, #c) == c then chip = c break end
    end
    return chip, RISCV_CHIPS[chip] and "riscv" or "xtensa"
end

local function droppedTools(arch)
    if arch == "riscv" then return { "esp-x32", "openocd-esp32", "dfu-util" } end
    return { "esp-rv32", "openocd-esp32", "dfu-util" }
end

-- Entfernt nicht benoetigte Toolchains aus den Abhaengigkeiten im heruntergeladenen Index,
-- damit arduino-cli sie gar nicht erst laedt (reiner Textfilter, JSON bleibt unveraendert gueltig).
local function trimIndex(arch, chip)
    local idx = A15 .. "/package_esp32_index.json"
    local raw = readFile(idx, 24 * 1024 * 1024)
    if not raw or #raw < 1000 then return 0 end
    local removed = 0
    -- Core 4.x: je Chip ein eigenes Paket "<chip>-libs" (ca. 300 MB). Alle ausser dem eigenen weglassen.
    do
        local n
        raw, n = raw:gsub('{%s*"packager"%s*:%s*"[^"]*"%s*,%s*"name"%s*:%s*"(esp32[%w_]-)%-libs"%s*,%s*"version"%s*:%s*"[^"]*"%s*}%s*,?',
            function(name)
                if name == chip then return nil end
                return ""
            end)
        removed = removed + n
    end
    for _, name in ipairs(droppedTools(arch)) do
        local esc = name:gsub("%-", "%%-")
        local pattern = '{%s*"packager"%s*:%s*"[^"]*"%s*,%s*"name"%s*:%s*"' .. esc
            .. '"%s*,%s*"version"%s*:%s*"[^"]*"%s*}%s*,?'
        local n
        raw, n = raw:gsub(pattern, "")
        removed = removed + n
    end
    if removed > 0 then
        raw = raw:gsub(",(%s*)%]", "%1]")
        writeAtomic(idx, raw)
    end
    return removed
end

local function corePrep()
    local img = shq(MNT.img)
    local ok_flag = shq(MNT.img .. ".ok")
    local spec = MNT.size_mb .. "-i8192"
    return table.concat({
        MNT.funcs(),
        "echo 'Cleaning up old mounts/loop devices ...'",
        "mnt_cleanup",
        "if [ ! -f " .. img .. " ] || [ \"$(cat " .. ok_flag .. " 2>/dev/null)\" != '" .. spec .. "' ]; then",
        "  echo 'Creating image (" .. MNT.size_mb .. " MB), this takes a while ...'",
        "  rm -f " .. img .. " " .. ok_flag,
        "  rm -rf \"$APP_DIR\"/* 2>/dev/null",
        "  free_kb=$(df -k /mnt/onboard 2>/dev/null | tail -n 1 | awk '{print $4}')",
        "  if [ -n \"$free_kb\" ] && [ \"$free_kb\" -lt " .. (MNT.size_mb * 1024 + 200000) .. " ]; then",
        "    echo \"Not enough free space on the Kobo: $((free_kb/1024)) MB free, " .. MNT.size_mb + 200 .. " MB needed.\"",
        "    echo 'Delete books/files and try again.'; exit 1",
        "  fi",
        -- in 64-MB-Stuecken mit sync, sonst laeuft der RAM des Kobo voll und KOReader wird beendet
        "  n=0; total=" .. math.floor(MNT.size_mb / 64),
        "  while [ \"$n\" -lt \"$total\" ]; do",
        "    dd if=/dev/zero of=" .. img .. " bs=1M count=64 seek=$((n*64)) conv=notrunc 2>/dev/null"
            .. " || { rm -f " .. img .. "; echo 'dd failed (disk full?)'; exit 1; }",
        "    sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null",
        "    n=$((n+1)); echo \"  $((n*64)) MB / " .. (math.floor(MNT.size_mb / 64) * 64) .. " MB\"",
        "  done",
        "  echo 'Formatting image (ext2) ...'",
        "  mke2fs -F -m 0 -i 8192 " .. img .. " >/dev/null 2>&1"
            .. " || { rm -f " .. img .. "; echo 'mke2fs failed'; exit 1; }",
        "  echo '" .. spec .. "' > " .. ok_flag,
        "fi",
        "mnt_try || {",
        "  echo 'Image could not be mounted. Diagnostics:'",
        "  losetup -a 2>&1 | head -n 3",
        "  dmesg 2>/dev/null | tail -n 4",
        "  exit 1",
        "}",
        "echo 'Image mounted.'",
        "",
    }, "\n")
end

local function coreInstallScript(chip, arch)
    local L = {
        'IDX="$APP_DIR/package_esp32_index.json"',
        'rm -rf "$APP_DIR/tmp"/* 2>/dev/null',
        'if [ -d "$APP_DIR/packages/esp32" ] && [ "$(cat "$APP_DIR/.appduino-core" 2>/dev/null)" != \'' .. CORE_VERSION .. '\' ]; then',
        '  echo "Removing other core version (its esptool does not run on this device) ..."',
        '  ' .. shq(CLI) .. ' core uninstall esp32:esp32 >/dev/null 2>&1',
        '  rm -rf "$APP_DIR/packages/esp32" "$APP_DIR/.appduino-chip" "$APP_DIR/.appduino-core"',
        '  rm -rf "$APP_DIR/staging" 2>/dev/null',
        'fi',
        -- anderer Chip als zuvor installiert: alte Tools entfernen (Platz!)
        'if [ -d "$APP_DIR/packages/esp32" ] && [ "$(cat "$APP_DIR/.appduino-chip" 2>/dev/null)" != \'' .. chip .. '\' ]; then',
        '  echo "Removing tools of the previous chip ..."',
        '  ' .. shq(CLI) .. ' core uninstall esp32:esp32 >/dev/null 2>&1',
        '  rm -rf "$APP_DIR/packages/esp32" "$APP_DIR/.appduino-chip"',
        'fi',
    }
    -- Reste frueherer (abgebrochener) Installationen: Libs anderer Chips freigeben (Platz!)
    L[#L + 1] = 'for d in "$APP_DIR"/packages/esp32/tools/esp32*-libs; do'
    L[#L + 1] = '  [ -d "$d" ] || continue'
    L[#L + 1] = '  b=$(basename "$d")'
    L[#L + 1] = '  case "$b" in esp32-arduino-libs|' .. chip .. '-libs) ;; *) rm -rf "$d" ;; esac'
    L[#L + 1] = 'done'
    -- Sicherheitsnetz: Platzhalter fuer nicht benoetigte Tools (falls der Index-Filter nichts traf)
    for _, name in ipairs(droppedTools(arch)) do
        L[#L + 1] = 'for V in $(tr -d \' \\n\\r\\t\' < "$IDX" 2>/dev/null | grep -o \'"name":"' .. name
            .. '","version":"[^"]*"\' | sed \'s/.*"version":"//;s/"//\' | sort -u); do'
            .. ' mkdir -p "$APP_DIR/packages/esp32/tools/' .. name .. '/$V"; done'
    end
    L[#L + 1] = 'echo "Installing tools for ' .. chip .. ' only ('
        .. (arch == "riscv" and "no Xtensa" or "no RISC-V") .. ' toolchain) ..."'
    L[#L + 1] = '( ' .. shq(CLI) .. ' core install esp32:esp32@' .. CORE_VERSION .. ' 2>&1; echo $? > ' .. shq(TMP .. "/core.rc") .. ' ) | tee '
        .. shq(TMP .. "/core.log")
    L[#L + 1] = 'rc=$(cat ' .. shq(TMP .. "/core.rc") .. ' 2>/dev/null); rc=${rc:-1}'
    L[#L + 1] = 'if [ "$rc" -eq 0 ]; then'
    L[#L + 1] = '  for v in "$APP_DIR"/packages/esp32/tools/esp32-arduino-libs/*; do'
    L[#L + 1] = '    [ -d "$v" ] || continue'
    L[#L + 1] = '    for c in esp32 esp32s2 esp32s3 esp32c2 esp32c3 esp32c5 esp32c6 esp32c61 esp32h2 esp32p4; do'
    L[#L + 1] = '      [ "$c" = \'' .. chip .. '\' ] || rm -rf "$v/$c"'
    L[#L + 1] = '    done'
    L[#L + 1] = '  done'
    L[#L + 1] = '  echo \'' .. chip .. '\' > "$APP_DIR/.appduino-chip"'
    L[#L + 1] = '  echo \'' .. CORE_VERSION .. '\' > "$APP_DIR/.appduino-core"'
    L[#L + 1] = '  for e in "$APP_DIR"/packages/esp32/tools/esptool_py/*/esptool; do'
    L[#L + 1] = '    [ -x "$e" ] || continue'
    L[#L + 1] = '    if ! "$e" version >/dev/null 2>&1; then'
    L[#L + 1] = '      echo "WARNING: esptool does not run on this device:"; "$e" version 2>&1 | head -n 2'
    L[#L + 1] = '      echo "Set CORE_VERSION to an older core (e.g. 3.0.7)."'
    L[#L + 1] = '    fi'
    L[#L + 1] = '  done'
    L[#L + 1] = '  echo "Done."'
    L[#L + 1] = 'else'
    L[#L + 1] = '  echo "exit=$rc"'
    L[#L + 1] = '  echo "--- Space in image (blocks / inodes):"'
    L[#L + 1] = '  df -h "$APP_DIR" 2>&1 | tail -n 1; df -i "$APP_DIR" 2>&1 | tail -n 1'
    L[#L + 1] = '  echo "--- Space on Kobo storage:"; df -h /mnt/onboard 2>&1 | tail -n 1'
    L[#L + 1] = '  du -sh "$APP_DIR"/packages/esp32/tools/* "$APP_DIR"/tmp/* 2>/dev/null | tail -n 8'
    L[#L + 1] = 'fi'
    L[#L + 1] = 'exit $rc'
    return table.concat(L, "\n")
end

local function coreInstalledFor(chip)
    local have = readFile(A15 .. "/.appduino-chip", 40) or ""
    have = have:gsub("%s+", "")
    local ver = (readFile(A15 .. "/.appduino-core", 40) or ""):gsub("%s+", "")
    return have == chip and ver == CORE_VERSION and mode(A15 .. "/packages/esp32") == "directory"
end

function installCore(st, after)
    if st.job then info("A job is already running: " .. st.job.title) return end
    if mode(CLI) ~= "file" then
        info("arduino-cli is missing. Please install it first in the 'Setup' tab.")
        return
    end
    local chip, arch = chipOf(st)
    startJob(st, "Preparing (" .. chip .. ")", corePrep()
        .. 'rm -rf "$APP_DIR/tmp"/* 2>/dev/null\n'
        .. 'echo "Updating package index ..."\n'
        .. shq(CLI) .. " update >/dev/null 2>&1\nexit 0", true, function()
        local removed = trimIndex(arch, chip)
        startJob(st, "ESP32 tools (" .. chip .. ")", coreInstallScript(chip, arch), true, function()
            if after then pcall(after) end
        end)
    end)
end

---------------------------------------------------------------------------
-- Statuszeile + Einrichtungsassistent
---------------------------------------------------------------------------
function statusLine(px, W, margin, st)
    local text = st.status or ""
    local color = T.muted
    local low = text:lower()
    if st.job then color = T.teal
    elseif low:find("error") or low:find("failed") or low:find("cancel") then color = T.err
    elseif low:find(": ok") or low:find("done") then color = T.ok end
    return HorizontalGroup:new{
        HorizontalSpan:new{ width = margin },
        TextWidget:new{
            text = (st.job and "> " or "") .. text, face = Font:getFace("cfont", px(11)), bold = true,
            fgcolor = color, max_width = W - 2 * margin,
        },
    }
end

local WIZ_STEPS = { "Welcome", "Board", "Wi-Fi", "Download", "Prepare", "Connect" }

local WIZ_CARDS = {
    { title = "ESP32", tag = "most common", board = 1,
      sub = "Classic DevKit. The metal shield says ESP32-WROOM-32 (also 'ESP32 DevKit V1', NodeMCU-32S)." },
    { title = "ESP32-WROVER", board = 3,
      sub = "Like the classic ESP32 but with extra memory. The shield says ESP32-WROVER." },
    { title = "ESP32-S3", board = 5,
      sub = "The shield says ESP32-S3 (WROOM-1, N8R2, N16R8 ...). Newer boards, often two USB ports." },
    { title = "ESP32-S2", board = 4,
      sub = "The shield says ESP32-S2 (S2-MINI, S2-SOLO, Wemos S2 mini)." },
    { title = "ESP32-C3", board = 6,
      sub = "The shield says ESP32-C3 (C3-MINI, SuperMini, Xiao C3). Usually very small boards." },
    { title = "ESP32-C6", board = 8,
      sub = "The shield says ESP32-C6 (C6-DevKit, Xiao C6)." },
    { title = "CYD 2.8\" screen", board = 9,
      sub = "'Cheap Yellow Display' ESP32-2432S028: an ESP32 with a 2.8 inch touch screen on the back." },
    { title = "CYD 4\" screen", board = 10,
      sub = "ESP32-4848S040: square 4 inch touch screen (ESP32-S3)." },
    { title = "ESP32-32E Display 4.0\"", board = 2,
      sub = "ESP32-32E board with a 4.0 inch screen (classic ESP32, 4 MB flash)." },
}

local function wizIdeBoard(st)
    local b = st.board
    local chip = chipOf(st)
    if b == 3 then return "ESP32 Wrover Module" end
    if b == 10 then return "ESP32S3 Dev Module  (Flash Size: 16MB, PSRAM: OPI PSRAM)" end
    local names = { esp32 = "ESP32 Dev Module", esp32s2 = "ESP32S2 Dev Module", esp32s3 = "ESP32S3 Dev Module",
        esp32c3 = "ESP32C3 Dev Module", esp32c5 = "ESP32C5 Dev Module", esp32c6 = "ESP32C6 Dev Module" }
    return names[chip] or "ESP32 Dev Module"
end

local function estH(px, text, size, width)
    local cols = math.max(10, math.floor(width / (size * 0.52)))
    local lines = 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        lines = lines + math.max(1, math.ceil(#line / cols))
    end
    return math.floor(lines * size * 1.45) + px(4)
end

local function para(G, text, size, color, bold)
    size = size or G.px(14)
    local width = G.W - 2 * G.m - G.px(10)
    local box = TextBoxWidget:new{
        text = text, face = Font:getFace("cfont", size), width = width,
        fgcolor = color or T.ink, bold = bold or false,
    }
    return HorizontalGroup:new{ HorizontalSpan:new{ width = G.m + G.px(5) }, box }, estH(G.px, text, size, width)
end

local function badge(px, size, label, bg)
    return FrameContainer:new{
        width = size, height = size, padding = 0, margin = 0, bordersize = 0, radius = math.floor(size / 2),
        background = bg or T.teal,
        CenterContainer:new{
            dimen = Geom:new{ w = size, h = size },
            TextWidget:new{ text = label, face = Font:getFace("cfont", math.floor(size * 0.6)), bold = true,
                fgcolor = Blitbuffer.COLOR_WHITE },
        },
    }
end

-- Antippbare Auswahl-Karte (Radio-Punkt links)
local function wizCard(G, h, e, selected, cb)
    local px, w = G.px, G.W - 2 * G.m
    local border = selected and px(3) or px(1)
    local inner_w, inner_h = w - 2 * border, h - 2 * border
    local dot_size = px(22)
    local dot = FrameContainer:new{
        width = dot_size, height = dot_size, padding = 0, margin = 0, bordersize = px(2),
        radius = math.floor(dot_size / 2),
        color = selected and T.tealDark or T.edge,
        background = selected and T.teal or T.card,
        HorizontalSpan:new{ width = 1 },
    }
    local text_w = inner_w - dot_size - px(36)
    local title = TextWidget:new{
        text = e.title .. (e.tag and ("   - " .. e.tag) or ""), face = Font:getFace("cfont", px(16)), bold = true,
        fgcolor = T.navy, max_width = text_w,
    }
    local sub = TextBoxWidget:new{
        text = e.sub, face = Font:getFace("cfont", px(11)), width = text_w, fgcolor = T.muted,
    }
    local frame = FrameContainer:new{
        width = w, height = h, padding = 0, margin = 0, bordersize = border, radius = px(12),
        color = selected and T.teal or T.edge, background = selected and T.cardSel or T.card,
        LeftContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            HorizontalGroup:new{
                align = "center",
                HorizontalSpan:new{ width = px(14) }, dot, HorizontalSpan:new{ width = px(14) },
                VerticalGroup:new{ align = "left", title, VerticalSpan:new{ width = px(3) }, sub },
            },
        },
    }
    return HorizontalGroup:new{
        HorizontalSpan:new{ width = G.m },
        Tap:new{ dimen = Geom:new{ w = w, h = h }, callback = cb, frame },
    }
end

-- Nummerierte Info-Zeile
local function stepRow(G, num, text, state)
    local px, w = G.px, G.W - 2 * G.m
    local text_w = w - px(70)
    local box = TextBoxWidget:new{
        text = text, face = Font:getFace("cfont", px(13)), width = text_w, fgcolor = T.ink,
    }
    local h = math.max(px(46), box:getSize().h + px(18))
    local bg = T.teal
    if state == "done" then bg = T.ok elseif state == "fail" then bg = T.err end
    local frame = FrameContainer:new{
        width = w, height = h, padding = 0, margin = 0, bordersize = px(1), radius = px(12),
        color = T.faint, background = T.card,
        LeftContainer:new{
            dimen = Geom:new{ w = w - 2 * px(1), h = h - 2 * px(1) },
            HorizontalGroup:new{
                align = "center",
                HorizontalSpan:new{ width = px(12) }, badge(px, px(28), tostring(num), bg),
                HorizontalSpan:new{ width = px(12) }, box,
            },
        },
    }
    return HorizontalGroup:new{ HorizontalSpan:new{ width = G.m }, frame }, h
end

local function wizInstall(st)
    if st.job then return end
    if mode(CLI) ~= "file" then
        installCli(st, function() installCore(st) end)
    else
        installCore(st)
    end
end

local function wizFinish(st)
    st.setup_done, st.wiz = true, nil
    st.tab, st.page = "code", 1
    saveSettings(st)
    rebuild(st)
end

local function wizHelp()
    info("How to find out which ESP32 you have:\n\n"
        .. "1. Look at the silver metal shield on the board. The text printed on it (e.g. ESP32-WROOM-32 or ESP32-S3-WROOM-1) is the chip.\n"
        .. "2. Bought a board with a built-in screen? Look for 'CYD', '2432S028' or '4848S040' on the PCB or in the shop listing.\n"
        .. "3. Still unsure? Take the classic 'ESP32'. If it later fails to flash, come back to this guide and pick another card.", 20)
end

function wizardPane(G, st)
    local W, H, px = G.W, G.H, G.px
    local step = st.wiz
    local group = VerticalGroup:new{ align = "left" }
    group[#group + 1] = headerBar(px, W, "Setup guide",
        "Step " .. (step + 1) .. " of " .. #WIZ_STEPS .. "   |   " .. WIZ_STEPS[step + 1])
    group[#group + 1] = VerticalSpan:new{ width = px(10) }

    -- Fortschrittsbalken
    local seg_gap = px(4)
    local total = W - 2 * G.m
    local seg_w = math.floor((total - seg_gap * (#WIZ_STEPS - 1)) / #WIZ_STEPS)
    local bar = HorizontalGroup:new{ HorizontalSpan:new{ width = G.m } }
    for i = 1, #WIZ_STEPS do
        bar[#bar + 1] = FrameContainer:new{
            width = seg_w, height = px(7), padding = 0, margin = 0, bordersize = 0, radius = px(3),
            background = (i <= step + 1) and T.teal or T.faint,
            HorizontalSpan:new{ width = 1 },
        }
        if i < #WIZ_STEPS then bar[#bar + 1] = HorizontalSpan:new{ width = seg_gap } end
    end
    group[#group + 1] = bar
    group[#group + 1] = VerticalSpan:new{ width = px(12) }

    local titles = {
        [0] = "Welcome to AppDuino IDE", "Which ESP32 do you have?", "Your Wi-Fi",
        "Download the tools", "Prepare your ESP32", "Find your ESP32",
    }
    group[#group + 1] = HorizontalGroup:new{
        HorizontalSpan:new{ width = G.m + px(5) },
        TextWidget:new{ text = titles[step], face = Font:getFace("cfont", px(21)), bold = true,
            fgcolor = T.navy, max_width = W - 2 * G.m },
    }
    group[#group + 1] = VerticalSpan:new{ width = px(6) }

    local nav_h = G.bh + px(6)
    -- Kopf wirklich messen (Schaetzung war zu klein -> Buttons rutschten aus dem Bild)
    local head_used = group:getSize().h
    group._size, group._offsets = nil, nil
    if group.resetLayout then pcall(group.resetLayout, group) end
    local avail = H - head_used - nav_h - G.m - px(14)
    local content = VerticalGroup:new{ align = "left" }
    local function add(widget) content[#content + 1] = widget end
    local function gap(v) add(VerticalSpan:new{ width = v or G.gap }) end
    local function text(t, size, color, bold)
        local w, h = para(G, t, size, color, bold)
        add(w)
        return h
    end

    local next_label, next_enabled = "Next", true
    local on_next

    if step == 0 then
        text("Write, build and flash ESP32 programs right on your e-reader. This short guide sets everything up. "
            .. "It takes about 20-30 minutes, mostly downloading.", px(14))
        gap(px(10))
        for index, line in ipairs({
            "Pick your exact ESP32 board",
            "Enter your Wi-Fi",
            "Download the tools (only for YOUR board)",
            "Prepare the ESP32 once from a computer",
        }) do
            local row = stepRow(G, index, line)
            add(row)
            gap(px(6))
        end
        gap(px(6))
        text("Before you start: turn on Wi-Fi on the Kobo and plug in the charger.", px(13), T.warn, true)
        next_label = "Start"
    elseif step == 1 then
        local ph = text("Tap the card that matches the text printed on your board.", px(14))
        gap(px(6))
        local card_h = px(76)
        local help_h = G.bh
        content[#content + 1] = pagedItems(WIZ_CARDS, st, avail - ph - px(6) - help_h - 2 * G.gap, card_h, px(6), px, W, G.m,
            function(e)
                return wizCard(G, card_h, e, st.wiz_picked and st.board == e.board, function()
                    st.board, st.custom_fqbn, st.wiz_picked = e.board, st.custom_fqbn, true
                    saveSettings(st)
                    rebuild(st)
                end)
            end)
        add(buttonRow(px, W, G.m, G.gap, help_h, {
            { label = "Not sure? Help me find out", flat = true, cb = wizHelp },
        }))
        next_enabled = st.wiz_picked
        if st.wiz_picked then
            local chip, arch = chipOf(st)
            next_label = "Next: " .. chip
        end
    elseif step == 2 then
        text("The ESP32 and the Kobo must use the SAME 2.4 GHz Wi-Fi. 5 GHz networks do not work.", px(14))
        gap(px(12))
        add(buttonRow(px, W, G.m, G.gap, G.bh + px(10), {
            { label = "Wi-Fi name:  " .. (st.ssid ~= "" and st.ssid or "tap to enter"), left = true,
              primary = (st.ssid == ""), cb = function()
                prompt("Wi-Fi name (2.4 GHz)", st.ssid, "OK", function(value)
                    if okStr(value, 32) and #value > 0 then
                        st.ssid = value
                        saveSettings(st)
                        rebuild(st)
                    else
                        info("1-32 characters, ASCII only (no umlauts).", 6)
                    end
                end)
            end },
        }))
        gap()
        add(buttonRow(px, W, G.m, G.gap, G.bh + px(10), {
            { label = "Password:  " .. (st.wpass ~= "" and string.rep("*", math.min(#st.wpass, 14)) or "tap to enter"),
              left = true, cb = function()
                prompt("Wi-Fi password", st.wpass, "OK", function(value)
                    if okStr(value, 63) then
                        st.wpass = value
                        saveSettings(st)
                        rebuild(st)
                    else
                        info("Max. 63 characters, ASCII only (no umlauts).", 6)
                    end
                end)
            end },
        }))
        gap(px(12))
        text("Your Wi-Fi data stays on this device. It is built into your programs so the ESP32 can join your network.",
            px(12), T.muted)
        next_enabled = (st.ssid ~= "")
    elseif step == 3 then
        local chip, arch = chipOf(st)
        local cli_ok = mode(CLI) == "file"
        local core_ok = coreInstalledFor(chip)
        local failed = (not st.job) and (st.status or ""):lower():find("error") ~= nil
        text("This downloads the build tools for " .. chip .. " only (no other chips, to save space). "
            .. "About 1.5 GB, 15-40 minutes. Keep Wi-Fi on and the charger plugged in.", px(14))
        gap(px(8))
        local function state_of(done, working)
            if done then return "done" end
            return working and "work" or "todo"
        end
        local r1 = stepRow(G, 1, "arduino-cli  -  " .. (cli_ok and "ready" or "waiting"), cli_ok and "done" or nil)
        add(r1)
        gap(px(6))
        local r2 = stepRow(G, 2, "Tools for " .. chip .. "  -  " .. (core_ok and "ready" or (st.job and "working ..." or "waiting")),
            core_ok and "done" or nil)
        add(r2)
        gap(px(8))
        if failed then
            text("Something went wrong. Check Wi-Fi and free space, then tap 'Try again'. Details are in the log below.",
                px(12), T.err, true)
            gap(px(4))
        end
        local busy = st.job ~= nil
        local all_ok = cli_ok and core_ok
        add(buttonRow(px, W, G.m, G.gap, G.bh + px(8), {
            { label = all_ok and "All downloaded" or (busy and "Downloading ..." or (failed and "Try again" or "Start download")),
              weight = 2, primary = not all_ok, disabled = busy or all_ok, cb = function() wizInstall(st) end },
            { label = "Stop", weight = 0.8, disabled = not busy, cb = function() cancelJob(st) end },
        }))
        gap()
        local used_so_far = content:getSize().h
        -- VerticalGroup merkt sich Groesse/Offsets; da danach noch Elemente folgen, Cache verwerfen
        -- (sonst: "attempt to index a nil value" in verticalgroup.lua:51 -> KOReader-Absturz)
        content._size, content._offsets = nil, nil
        if content.resetLayout then pcall(content.resetLayout, content) end
        local log_h = math.max(px(50), avail - used_so_far - px(6))
        add((logView(px, W, G.m, log_h, st.log_text or "", 0,
            "The download log appears here.")))
        next_enabled = all_ok
    elseif step == 4 then
        local made = mode(EXPORT_DIR .. "/AppDroid-OTA.ino") == "file"
        text("Your Kobo can't talk to USB devices, so the ESP32 needs a small start program ONCE. "
            .. "After that, everything works over Wi-Fi.", px(14))
        gap(px(8))
        add(buttonRow(px, W, G.m, G.gap, G.bh + px(6), {
            { label = made and "Start sketch created (tap to refresh)" or "1. Create the start sketch",
              primary = not made, cb = function()
                exportBootstrap(st)
            end },
        }))
        gap(px(8))
        local board_name = wizIdeBoard(st)
        local rows = {
            "On a computer: copy the folder 'AppDroid-OTA' from the main folder of your Kobo (connect it via USB).",
            "Open AppDroid-OTA.ino in the Arduino IDE (free from arduino.cc). Install 'esp32 by Espressif Systems' if asked.\n"
                .. "Tools > Board: " .. board_name .. "\nTools > Partition Scheme: Minimal SPIFFS (1.9MB APP with OTA)",
            "Plug in the ESP32 and click Upload. If it says 'Connecting......', hold the BOOT button on the board.",
            "Done when the Serial Monitor (115200) shows 'Wi-Fi ok, IP: ...'. Then come back here.",
        }
        for index, line in ipairs(rows) do
            local row = stepRow(G, index + 1, line)
            add(row)
            gap(px(5))
        end
        next_label = "I uploaded it"
        next_enabled = made
    elseif step == 5 then
        text("Power the ESP32 (a USB charger is fine). Wait about 10 seconds, then tap Search.", px(14))
        gap(px(10))
        local found = st.devip ~= "" and st.ota_ready
        if found then
            text("Found your ESP32 at " .. st.devip .. "  -  all set!", px(15), T.ok, true)
            gap(px(8))
        end
        add(buttonRow(px, W, G.m, G.gap, G.bh + px(10), {
            { label = found and "Search again" or "Search for my ESP32", primary = not found,
              cb = function() scanAndPick(st) end },
        }))
        gap(px(10))
        text("Nothing found? Check: same 2.4 GHz Wi-Fi, ESP32 powered, start sketch uploaded, and the Wi-Fi name/password "
            .. "from step 3 are correct.", px(12), T.muted)
        next_label = found and "Finish" or "Skip for now"
        on_next = function() wizFinish(st) end
    end

    group[#group + 1] = content
    local ch = content:getSize().h
    local filler = math.max(px(4), avail - ch)
    group[#group + 1] = VerticalSpan:new{ width = filler }
    group[#group + 1] = buttonRow(px, W, G.m, G.gap, G.bh, {
        { label = "Back", weight = 0.8, disabled = (step == 0), cb = function()
            st.wiz, st.page = step - 1, 1
            rebuild(st)
        end },
        { label = "Skip guide", weight = 0.9, flat = true, cb = function()
            confirm("Skip the setup guide? You can open it again in the 'Setup' tab.", "Skip", function() wizFinish(st) end)
        end },
        { label = next_label, weight = 1.5, primary = true, disabled = not next_enabled, cb = on_next or function()
            st.wiz, st.page = step + 1, 1
            rebuild(st)
        end },
    })

    local pane = WidgetContainer:new{ dimen = Geom:new{ w = W, h = H } }
    pane[1] = FrameContainer:new{
        width = W, height = H, padding = 0, margin = 0, bordersize = 0, background = T.bg,
        group,
    }
    return pane
end
end
end

local TAB_BUILDERS = {
    code = codeTab, build = buildTab, serial = serialTab, libs = libsTab, ai = aiTab, wlan = wlanTab, setup = setupTab,
}

---------------------------------------------------------------------------
-- DApp
---------------------------------------------------------------------------
local safeBuild
do
---------------------------------------------------------------------------
-- Hauptansicht im Stil der Arduino IDE (Tablet):
--   oben Werkzeugleiste (Verify / Upload / Board), darunter Bereitschafts-Chips
--   links Seitenleiste, in der Mitte Dateitabs + Editor, unten die Konsole.
---------------------------------------------------------------------------
local RAIL = {
    { id = "code", label = "Sketch" },
    { id = "serial", label = "Serial" },
    { id = "libs", label = "Libs" },
    { id = "ai", label = "AI" },
    { id = "wlan", label = "Wi-Fi" },
    { id = "setup", label = "Setup" },
}

-- Was fehlt noch? Liefert Text + Aktion fuer den Hinweis-Button ("naechster Schritt").
local function nextStep(st)
    local cli_ok = mode(CLI) == "file"
    local core_ok = mode(A15 .. "/packages/esp32") == "directory"
    if not (cli_ok and core_ok) then
        return "Next: download the tools (guided)", function() st.wiz, st.page, st.wiz_picked = 3, 1, true rebuild(st) end
    end
    if st.ssid == "" then
        return "Next: enter your Wi-Fi", function() st.tab = "wlan" rebuild(st) end
    end
    if st.devip == "" then
        return "Next: find your ESP32 (start sketch needed once)", function()
            if mode(EXPORT_DIR .. "/AppDroid-OTA.ino") ~= "file" then
                st.wiz, st.page, st.wiz_picked = 4, 1, true
                rebuild(st)
            else
                scanAndPick(st)
            end
        end
    end
    if not st.sketch then
        return "Next: create or open a sketch", function() st.tab = "code" rebuild(st) end
    end
    return nil
end

local function chipsRow(px, W, G, st)
    local cli_ok = mode(CLI) == "file"
    local core_ok = mode(A15 .. "/packages/esp32") == "directory"
    local function chip(label, ok, cb)
        return { label = (ok and "OK  " or "!  ") .. label, size = px(12), weight = 1, flat = ok,
                 active = false, primary = not ok, cb = cb }
    end
    return buttonRow(px, W, G.m, px(4), px(34), {
        chip("Tools", cli_ok and core_ok, function() st.wiz, st.page, st.wiz_picked = 3, 1, true rebuild(st) end),
        chip("Wi-Fi", st.ssid ~= "", function() st.tab = "wlan" rebuild(st) end),
        chip("ESP32", st.devip ~= "", function() scanAndPick(st) end),
    })
end

local function fileTabsRow(G, st)
    local files = listFiles(st.sketch)
    local specs = {}
    for _, name in ipairs(files) do
        specs[#specs + 1] = { label = name, size = G.px(12), weight = 1,
            active = (st.ed and st.ed_open and st.ed.name == name),
            cb = function() editFile(st, name) end }
    end
    specs[#specs + 1] = { label = "+", weight = 0.35, size = G.px(16), cb = function()
        prompt("File name (e.g. config.h)", "", "Create", function(value) createFile(st, value) end)
    end }
    return buttonRow(G.px, G.W, G.m, G.px(3), G.px(36), specs)
end

local function consolePanel(G, st, h)
    local rows = VerticalGroup:new{}
    local bar_h = G.px(32)
    rows[#rows + 1] = buttonRow(G.px, G.W, G.m, G.px(3), bar_h, {
        { label = "OUTPUT" .. (st.job and "  (running ...)" or ""), left = true, flat = true, bold = true,
          size = G.px(11), weight = 3 },
        { label = "Up", size = G.px(11), weight = 0.8, cb = function() st.log_off = (st.log_off or 0) + 5 rebuild(st) end },
        { label = "Down", size = G.px(11), weight = 0.8, cb = function() st.log_off = math.max(0, (st.log_off or 0) - 5) rebuild(st) end },
        { label = "Clear", size = G.px(11), weight = 0.8, cb = function() st.log_text, st.log_off = "", 0 rebuild(st) end },
    })
    rows[#rows + 1] = VerticalSpan:new{ width = G.px(3) }
    local text = st.log_text or ""
    local view = logView(G.px, G.W, G.m, h - bar_h - G.px(3), text, st.log_off or 0,
        "Verify = check the code.  Upload = send it to the ESP32 over Wi-Fi.\nThe first build takes several minutes.")
    rows[#rows + 1] = view
    return rows
end

local function buildMain(instance, context)
    local st = stateFor(instance)
    st.ctx = context
    if not st.setup_done and not st.wiz_checked then
        st.wiz_checked = true
        if st.ota_ready then st.setup_done = true else st.wiz = 0 end
    end
    local W, H = context.dimen.w, context.dimen.h
    local px = context.px or function(v) return Device.screen:scaleBySize(v) end
    local G = { W = W, H = H, px = px, m = px(8), gap = px(6), bh = px(40) }

    if st.wiz ~= nil then
        return wizardPane(G, st)
    end

    local board = BOARDS[st.board] or BOARDS[1]
    local top = VerticalGroup:new{ align = "left" }
    local tb_h = px(46)
    local busy = st.job ~= nil

    -- Werkzeugleiste
    top[#top + 1] = VerticalSpan:new{ width = px(4) }
    top[#top + 1] = buttonRow(px, W, G.m, px(4), tb_h, {
        { label = "Verify", primary = true, weight = 1.1, disabled = busy, cb = function() runBuild(st, false) end },
        { label = "Upload", primary = true, weight = 1.1, disabled = busy, cb = function() runBuild(st, true) end },
        { label = busy and "Stop" or (board.custom and "FQBN" or board.name), weight = 3, left = not busy,
          size = px(13), cb = function() if busy then cancelJob(st) else pickBoard(st) end end },
    })
    top[#top + 1] = VerticalSpan:new{ width = px(4) }
    top[#top + 1] = chipsRow(px, W, G, st)
    local used = px(4) + tb_h + px(4) + px(34)

    local hint, act = nextStep(st)
    if hint then
        top[#top + 1] = VerticalSpan:new{ width = px(4) }
        top[#top + 1] = buttonRow(px, W, G.m, px(4), px(36), {
            { label = hint .. "  >", left = true, primary = true, size = px(13), cb = act },
        })
        used = used + px(4) + px(36)
    end
    top[#top + 1] = VerticalSpan:new{ width = px(3) }
    top[#top + 1] = statusLine(px, W, G.m + px(4), st)
    used = used + px(3) + px(20)
    top[#top + 1] = VerticalSpan:new{ width = px(3) }
    used = used + px(3)

    local body_h = math.max(px(120), H - used - px(4))

    -- Seitenleiste
    local rail_w = px(72)
    local rail = VerticalGroup:new{ align = "left" }
    local rail_bh = math.min(px(56), math.floor((body_h - px(4) * #RAIL) / #RAIL))
    for _, tab in ipairs(RAIL) do
        rail[#rail + 1] = makeButton(px, tab.label, rail_w - px(6), rail_bh, function()
            if tab.id ~= "code" then edAutoSave(st) end
            st.tab, st.page = tab.id, 1
            rebuild(st)
        end, { active = (st.tab == tab.id), size = px(12), radius = 8 })
        rail[#rail + 1] = VerticalSpan:new{ width = px(4) }
    end
    local rail_box = FrameContainer:new{
        width = rail_w, height = body_h, padding = 0, margin = 0, bordersize = 0,
        background = T.soft,
        HorizontalGroup:new{ HorizontalSpan:new{ width = px(3) }, rail },
    }

    -- Hauptbereich
    local MW = W - rail_w
    local G2 = { W = MW, H = body_h, px = px, m = px(6), gap = px(6), bh = px(40) }
    local main
    if st.tab == "code" or not TAB_BUILDERS[st.tab] then
        if st.sketch and st.ed_open and st.ed then
            main = VerticalGroup:new{ align = "left" }
            main[#main + 1] = fileTabsRow(G2, st)
            local tabs_h = px(36)
            local con_h = (body_h < px(520)) and px(96) or math.min(px(190), math.floor(body_h * 0.28))
            if st.ed.kb then con_h = px(84) end   -- Tastatur offen: Konsole klein, damit alles passt
            local ed_h = body_h - tabs_h - con_h - px(6)
            local G3 = { W = MW, H = ed_h, px = px, m = G2.m, gap = G2.gap, bh = G2.bh }
            main[#main + 1] = editorScreen(G3, st)
            main[#main + 1] = VerticalSpan:new{ width = px(3) }
            main[#main + 1] = consolePanel(G2, st, con_h)
        else
            main = TAB_BUILDERS.code(context, G2, st, body_h)
        end
    else
        main = TAB_BUILDERS[st.tab](context, G2, st, body_h)
    end

    top[#top + 1] = HorizontalGroup:new{ rail_box, main }

    local pane = WidgetContainer:new{ dimen = Geom:new{ w = W, h = H } }
    pane[1] = FrameContainer:new{
        width = W, height = H, padding = 0, margin = 0, bordersize = 0,
        background = T.bg,
        top,
    }
    return pane
end

-- Faengt Fehler beim Aufbau der Oberflaeche ab: statt eines Absturzes erscheint eine Hilfe-Seite.
function safeBuild(instance, context)
    local ok, res = pcall(buildMain, instance, context)
    if ok and res then return res end
    local st = stateFor(instance)
    local W, H = context.dimen.w, context.dimen.h
    local px = context.px or function(v) return Device.screen:scaleBySize(v) end
    local msg = "Something went wrong while drawing this screen:\n\n" .. tostring(res)
    local group = VerticalGroup:new{ align = "left" }
    group[#group + 1] = VerticalSpan:new{ width = px(12) }
    group[#group + 1] = HorizontalGroup:new{
        HorizontalSpan:new{ width = px(10) },
        TextBoxWidget:new{ text = msg:sub(1, 600), face = Font:getFace("cfont", px(13)),
            width = W - px(20), fgcolor = Blitbuffer.COLOR_BLACK },
    }
    group[#group + 1] = VerticalSpan:new{ width = px(12) }
    group[#group + 1] = buttonRow(px, W, px(10), px(6), px(44), {
        { label = "Back to sketches", primary = true, cb = function()
            st.wiz, st.ed, st.ed_open, st.tab = nil, nil, false, "code"
            rebuild(st)
        end },
    })
    local pane = WidgetContainer:new{ dimen = Geom:new{ w = W, h = H } }
    pane[1] = FrameContainer:new{ width = W, height = H, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, group }
    return pane
end

end

return {
    id = "appduino_ide",
    version = "1.5.0",
    title = "AppDuino IDE",
    subtitle = "Arduino/ESP32: write, build, flash over Wi-Fi",
    symbol = "A",
    logo = "code",

    buildPane = safeBuild,

    -- Optional: .ino aus AppDock Files als neuen Sketch importieren
    openFile = function(instance, path)
        if type(path) ~= "string" or not path:lower():match("%.ino$") then
            return false, "Only .ino files."
        end
        local base = path:match("([^/]+)%.[iI][nN][oO]$")
        if not base or not base:match(NAME_PAT) or #base > 40 then
            return false, "Invalid sketch name."
        end
        if lfs.attributes(path, "mode") ~= "file" then return false, "Not a file." end
        local data = readFile(path, MAX_FILE + 1)
        if not data then return false, "Not readable." end
        if #data > MAX_FILE then return false, "File too large." end
        ensureDirs()
        local st = stateFor(instance)
        local dir = SKETCHES .. "/" .. base
        if mode(dir) ~= "directory" then mkdirp(dir) end
        local ok, err = writeAtomic(dir .. "/" .. base .. ".ino", data)
        if not ok then return false, tostring(err) end
        st.sketch = base
        st.tab = "code"
        saveSettings(st)
        return true
    end,
}
