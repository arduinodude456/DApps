-- AppDuino IDE 1.2.0 -- Arduino/ESP32 IDE fuer AppDock (KOReader, Kobo)
--
-- Sketches + mehrere Dateien, Libraries (GitHub: arduinodude456/appduino-libs),
-- Kompilieren (arduino-cli), Upload und Serial Monitor komplett per WLAN (OTA).
-- Jeder Build enthaelt automatisch den OTA-Teil (ArduinoOTA + Serial ueber TCP).
-- Einmalig muss ein Start-Sketch per USB vom Computer aufgespielt werden
-- (wird nach /mnt/onboard/AppDroid-OTA exportiert).
--
-- Alles Schwere laeuft ueber die offizielle arduino-cli (ARM-Build) als Hintergrundprozess;
-- die DApp ist nur Oberflaeche, Dateiverwaltung und Prozess-Steuerung.
-- Nutzereingaben werden NIE als Lua ausgefuehrt; Shell-Argumente sind immer gequotet.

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
local MAX_FILE = 256 * 1024

-- Board-Tabelle (reine Daten, jederzeit erweiterbar). Pruefen mit:
--   arduino-cli board listall esp32
local BOARDS = {
    -- Partition 'min_spiffs' (1.9 MB App mit OTA) damit WLAN + OTA + eigener Code passen.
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
    { name = "Eigener FQBN ...", custom = true },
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
        end
    end
end

local function stateFor(instance)
    if not instance.appduino then
        instance.appduino = {
            tab = "code", sketch = nil, page = 1,
            board = 1, custom_fqbn = nil, ssid = "", wpass = "", otapass = "", devname = "appduino",
            devip = "", ota_ready = false, intro_shown = false, net_text = "", net_off = 0, sock = nil, next_conn = 0,
            status = "Bereit", log_text = "", log_off = 0,
            job = nil, ed = nil, ed_open = false, mon = false, mon_text = "", mon_off = 0, polling = false,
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
            { text = "Abbrechen", id = "close", callback = function() UIManager:close(dialog) end },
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
    return table.concat(parts, "\n")
end

---------------------------------------------------------------------------
-- Serial ueber WLAN (TCP zum ESP32, Port 2323)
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
    if not okreq then return false, "LuaSocket fehlt" end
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
            if sockConnect(st, 1) then monAppend("[verbunden]\n") end
        end
        return
    end
    for _ = 1, 8 do
        local data, err, partial = st.sock:receive(2048)
        local got = data or partial
        if got and #got > 0 then monAppend(got) end
        if err == "closed" then
            monAppend("\n[Verbindung getrennt, versuche neu ...]\n")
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
    local log_tab = (st.tab == "build" or st.tab == "libs" or st.tab == "setup")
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
            st.status = job.title .. (code == 0 and ": OK" or (": Fehler (" .. code .. ")"))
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
        info("Es laeuft bereits ein Auftrag: " .. st.job.title)
        return
    end
    ensureDirs()
    if needs_cli and mode(CLI) ~= "file" then
        info("arduino-cli fehlt. Bitte zuerst im Tab 'Setup' installieren.")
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
    st.status = "Abbruch angefordert ..."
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
        info("Noch kein Geraet gewaehlt.\nTab 'WLAN' -> 'Geraet suchen'.", 6)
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
        monAppend("[verbunden mit " .. st.devip .. "]\n")
    else
        monAppend("[warte auf " .. st.devip .. ":" .. SERIAL_PORT .. " ... " .. tostring(err) .. "]\n")
        st.next_conn = os.time() + 5
    end
    schedulePoll(st, 1.5)
    rebuild(st)
end

local function monSend(st, text)
    if not (st.mon and st.sock) then
        info("Monitor ist nicht verbunden.")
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
    if not f then return false, "Kann " .. dest .. " nicht schreiben" end
    local result, code = httpsGet(url, ltn12.sink.file(f))
    if not result or code ~= 200 then
        os.remove(dest)
        return false, "HTTP " .. tostring(code)
    end
    local size = lfs.attributes(dest, "size") or 0
    if size < 1024 then
        os.remove(dest)
        return false, "Download zu klein"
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

local function installCli(st)
    if st.job then info("Bitte warten, ein Auftrag laeuft.") return end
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
        end, "arduino-cli (" .. arch .. ") wird geladen ...\nAntippen bricht ab.")
        if not completed then
            Trapper:clear()
            st.status = "Download abgebrochen"
            rebuild(st)
            return
        end
        if not ok then
            Trapper:clear()
            st.status = "Download fehlgeschlagen: " .. tostring(err)
            rebuild(st)
            info(st.status, 8)
            return
        end
        os.execute(string.format("tar xzf %s -C %s arduino-cli && chmod 755 %s && rm -f %s",
            shq(archive), shq(BIN_DIR), shq(CLI), shq(archive)))
        Trapper:clear()
        if mode(CLI) == "file" then
            st.status = "arduino-cli " .. tostring(version) .. " installiert"
        else
            st.status = "Entpacken fehlgeschlagen (tar?)"
        end
        rebuild(st)
        info(st.status, 5)
    end)
end

local function syncLibs(st)
    if st.job then info("Bitte warten, ein Auftrag laeuft.") return end
    ensureDirs()
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local archive = TMP .. "/appduino-libs.tar.gz"
        local url = string.format("https://codeload.github.com/%s/tar.gz/refs/heads/%s",
            LIBS_REPO, LIBS_BRANCH)
        local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
            return fetchToFile(url, archive)
        end, "Libraries werden geladen (" .. LIBS_REPO .. ") ...")
        Trapper:clear()
        if not completed then
            st.status = "Library-Sync abgebrochen"
            rebuild(st)
            return
        end
        if not ok then
            st.status = "Library-Sync fehlgeschlagen: " .. tostring(err)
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
        st.status = count .. " Libraries synchronisiert"
        if count == 0 then
            st.status = "Keine library.properties im Repo gefunden"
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
  Serial.println("Hallo von AppDuino IDE!");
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
        info("Ungueltiger Name. Erlaubt: Buchstaben, Ziffern, _ (nicht mit Ziffer beginnen).", 6)
        return
    end
    local dir = SKETCHES .. "/" .. name
    if mode(dir) then info("Sketch existiert bereits.") return end
    ensureDirs()
    mkdirp(dir)
    local ok, err = writeAtomic(dir .. "/" .. name .. ".ino", SKETCH_TEMPLATE)
    if not ok then info("Fehler: " .. tostring(err)) return end
    st.sketch = name
    st.page = 1
    saveSettings(st)
    rebuild(st)
end

local function createFile(st, name)
    if not st.sketch then return end
    if type(name) ~= "string" or #name > 60 or not name:match("^[%w_%-%.]+$") or name:find("%.%.") then
        info("Ungueltiger Dateiname.")
        return
    end
    if not name:match("%.[%w]+$") then name = name .. ".h" end
    local ext = name:match("%.([%w]+)$"):lower()
    if not CODE_EXT[ext] then info("Endung nicht erlaubt: ." .. ext) return end
    local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
    if mode(path) then info("Datei existiert bereits.") return end
    local body = ""
    if ext == "h" or ext == "hpp" then
        body = "#pragma once\n\n"
    elseif ext == "cpp" or ext == "cc" or ext == "c" then
        body = "// " .. name .. "\n\n"
    end
    local ok, err = writeAtomic(path, body)
    if not ok then info("Fehler: " .. tostring(err)) return end
    rebuild(st)
end

local function deleteFile(st, name)
    confirm("Datei loeschen?\n" .. name, "Loeschen", function()
        local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
        os.remove(path)
        if st.ed and st.ed.path == path then st.ed, st.ed_open = nil, false end
        rebuild(st)
    end)
end

local function deleteSketch(st, name)
    if not name:match(NAME_PAT) then return end
    confirm("Sketch '" .. name .. "' mit allen Dateien loeschen?", "Loeschen", function()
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
-- WLAN / OTA: eingebettete C++-Dateien, Staging, Upload, Geraete-Suche
---------------------------------------------------------------------------
local OTA_H = [=====[
// AppDuino OTA -- von AppDuino IDE erzeugt. Nicht von Hand aendern,
// die IDE ueberschreibt diese Datei bei jedem Build.
#pragma once
#include <Arduino.h>
#include <IPAddress.h>

#define APPDUINO_OTA_VERSION 1

// Fuer eigene Sketche nutzbar:
bool appduinoConnected();   // WLAN verbunden?
IPAddress appduinoIP();     // eigene IP

// Serial-Weiche: schreibt auf die echte Serial UND per WLAN (TCP-Port 2323)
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
//  * WLAN-Verbindung   * ArduinoOTA (Flashen per WLAN, UDP 3232)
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
        ArduinoOTA.onStart([]() { AppSerial.println("[OTA] Update startet ..."); });
        ArduinoOTA.onEnd([]() { AppSerial.println("[OTA] fertig, Neustart"); });
        ArduinoOTA.onError([](ota_error_t e) { AppSerial.printf("[OTA] Fehler %u\n", (unsigned)e); });
        ArduinoOTA.begin();
        otaOn = true;
        AppSerial.print("[AppDuino] WLAN ok, IP ");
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
// Erzeugt von AppDuino IDE. Danach laeuft alles per WLAN vom Kobo aus.
#include "appduino_ota.h"

void setup() {
  Serial.begin(115200);
  delay(300);
  Serial.println();
  Serial.println("AppDuino OTA bereit.");
}

void loop() {
  static uint32_t last = 0;
  if (millis() - last > 5000) {
    last = millis();
    if (appduinoConnected()) {
      Serial.print("WLAN ok, IP: ");
      Serial.println(appduinoIP());
    } else {
      Serial.println("Warte auf WLAN ...");
    }
  }
}
]=====]

local BOOT_README = [=====[
AppDroid-OTA  --  einmaliger Start-Sketch (vom Computer hochladen)
==================================================================

Warum? Der Kobo kann kein USB-Geraet ansprechen. Darum laeuft ab jetzt
alles per WLAN (Flashen + Serial Monitor). Damit der ESP32 dafuer bereit ist,
muss er EINMAL mit diesem Sketch vom Computer aus programmiert werden.

So geht's
---------
1. Kobo per USB an den Computer. Den Ordner "AppDroid-OTA" (liegt direkt im
   Hauptverzeichnis des Kobo) auf den Computer KOPIEREN, z. B. auf den Desktop.
   (Nicht direkt auf dem Kobo oeffnen.)
2. In der Arduino IDE: Datei > Oeffnen > AppDroid-OTA.ino
3. Board-Paket "esp32 by Espressif Systems" muss installiert sein.
4. Einstellungen im Menue Werkzeuge:
     Board:             ESP32 Dev Module   (bei ESP32-S3/C3 das passende Board)
     Partition Scheme:  Minimal SPIFFS (1.9MB APP with OTA / 190KB SPIFFS)
                        <-- WICHTIG, sonst passen spaetere Sketche nicht.
     Flash Size:        4MB (bzw. wie dein Board)
5. ESP32 per USB an den Computer, Port waehlen, Hochladen.
   Meldet die IDE "Connecting......", dann die BOOT-Taste am Board gedrueckt
   halten, bis der Upload startet.
6. Im Serial Monitor (115200 Baud) erscheint "WLAN ok, IP: ..." -> fertig.
7. Kobo: AppDuino IDE > Tab "WLAN" > "Geraet suchen".

Ab dann
-------
* Jeder Sketch, den AppDuino IDE baut, enthaelt den OTA-Teil AUTOMATISCH.
  Du musst nichts einbinden. "Upload" im Tab Build flasht per WLAN.
* Serial.print() geht zusaetzlich per WLAN an den Tab "Serial".
* Wichtig: Der Sketch darf WLAN nicht umschalten (kein WiFi.mode(WIFI_OFF),
  kein Access-Point-Modus), sonst bricht OTA/Serial ab.
* Nur 2,4-GHz-WLAN. Kobo und ESP32 muessen im selben Netz sein
  (Gaeste-WLAN / "Client-Isolation" blockiert das).
* Geht ein Sketch kaputt (Absturz-Schleife, WLAN weg), hilft nur dieser
  Start-Sketch erneut per USB.

Hinweis: WLAN-Name/Passwort stehen im Klartext in appduino_cfg.h.
Den Ordner nicht weitergeben.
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
        "// automatisch erzeugt von AppDuino IDE",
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
        if not data then return false, "Nicht lesbar: " .. name end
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
        info("Zuerst WLAN-Name und Passwort eintragen.", 6)
        return
    end
    mkdirp(EXPORT_DIR)
    if mode(EXPORT_DIR) ~= "directory" then
        info("Kann " .. EXPORT_DIR .. " nicht anlegen.", 6)
        return
    end
    for index, item in ipairs({ { "AppDroid-OTA.ino", BOOT_INO }, { "LIESMICH.txt", BOOT_README } }) do
        local ok, err = writeIfChanged(EXPORT_DIR .. "/" .. item[1], item[2])
        if not ok then info("Fehler: " .. tostring(err), 6) return end
    end
    local ok, err = writeOtaFiles(EXPORT_DIR, st)
    if not ok then info("Fehler: " .. tostring(err), 6) return end
    st.net_text = "Start-Sketch liegt in:\n" .. EXPORT_DIR .. "\n\n"
        .. "Kobo per USB an den Computer, Ordner KOPIEREN, AppDroid-OTA.ino in der Arduino IDE\n"
        .. "oeffnen und EINMAL auf den ESP32 hochladen.\n"
        .. "Partition Scheme: 'Minimal SPIFFS (1.9MB APP with OTA)'.\n"
        .. "Mehr: LIESMICH.txt im Ordner.\n\n"
        .. "Danach hier 'Geraet suchen'."
    st.net_off = 0
    rebuild(st)
    info("Start-Sketch erzeugt:\n" .. EXPORT_DIR, 6)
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
    if not okreq then return false, "LuaSocket fehlt" end
    local size = lfs.attributes(binpath, "size") or 0
    if size < 1024 then return false, "Firmware fehlt oder ist leer" end
    local md5 = fileMd5(binpath)
    if not md5 then return false, "MD5 nicht berechenbar (md5sum fehlt?)" end

    local server, berr = socket.bind("*", 0)
    if not server then return false, "Kein freier Port: " .. tostring(berr) end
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
        return false, "Geraet " .. ip .. " antwortet nicht (OTA Port " .. OTA_PORT .. ").\n"
            .. "Eingeschaltet? Gleiches WLAN? IP noch richtig?"
    end
    if resp:sub(1, 4) == "AUTH" then
        local nonce = resp:match("AUTH%s+(%S+)")
        if password == "" or not nonce then
            server:close() udp:close()
            return false, "Das Geraet verlangt ein OTA-Passwort (Tab WLAN)."
        end
        local cnonce = md5String(binpath .. size .. md5 .. ip .. tostring(os.time()))
        local passmd5 = md5String(password)
        local result = cnonce and passmd5 and md5String(passmd5 .. ":" .. nonce .. ":" .. cnonce)
        if not result then server:close() udp:close() return false, "MD5-Fehler" end
        udp:settimeout(10)
        udp:send(string.format("200 %s %s\n", cnonce, result))
        resp = udp:receive()
    end
    if not resp or not resp:find("OK", 1, true) then
        server:close() udp:close()
        return false, "Geraet lehnt ab: " .. tostring(resp or "keine Antwort")
            .. "\n(Falsches OTA-Passwort?)"
    end

    server:settimeout(15)
    local conn = server:accept()
    if not conn then
        udp:settimeout(0.5)
        local why = udp:receive()
        server:close() udp:close()
        if why and why:find("ERR", 1, true) then
            return false, "Geraet meldet: " .. why .. "\n(Sketch zu gross? Partition 'Minimal SPIFFS' beim Start-Sketch?)"
        end
        return false, "Geraet verbindet nicht zurueck.\nFirewall oder WLAN-Client-Isolation?"
    end
    udp:close()

    local f = io.open(binpath, "rb")
    if not f then conn:close() server:close() return false, "Firmware nicht lesbar" end
    local ok_seen = false
    while true do
        local chunk = f:read(1460)
        if not chunk then break end
        conn:settimeout(10)
        local sent, serr = conn:send(chunk)
        if not sent then
            f:close() conn:close() server:close()
            return false, "Senden abgebrochen: " .. tostring(serr)
        end
        local got, gerr = readAvail(socket, conn, 10)
        if got and got:find("OK", 1, true) then ok_seen = true end
        if not got and gerr == "closed" and not ok_seen then
            f:close() conn:close() server:close()
            return false, "Geraet hat die Verbindung beendet (Flash-Fehler?)"
        end
        if not got and gerr == "timeout" then
            f:close() conn:close() server:close()
            return false, "Keine Bestaetigung vom Geraet (Timeout)"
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
    return false, "Geraet hat den Upload nicht bestaetigt."
end

local function otaUpload(st, bin)
    if mode(bin) ~= "file" then
        info("Firmware nicht gefunden:\n" .. bin, 8)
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
        end, string.format("OTA-Upload an %s (%d KB) ...\nAntippen bricht ab.", ip, math.floor(size / 1024)))
        Trapper:clear()
        if not completed then
            st.status = "OTA abgebrochen"
            rebuild(st)
            return
        end
        if not ok then
            st.status = "OTA fehlgeschlagen"
            st.log_text = (st.log_text or "") .. "\n[OTA] " .. tostring(err)
            st.log_off = 0
            rebuild(st)
            info("OTA fehlgeschlagen:\n" .. tostring(err), 12)
            return
        end
        st.status = "OTA: OK, Geraet startet neu"
        st.log_text = (st.log_text or "") .. "\n[OTA] Upload fertig, Geraet startet neu."
        st.log_off = 0
        st.ota_ready = true
        saveSettings(st)
        rebuild(st)
        info("Upload fertig.\nDas Geraet startet neu.", 5)
    end)
end

---------------------------------------------------------------------------
-- Geraete-Suche (UDP-Beacon der Firmware, Port 4210)
---------------------------------------------------------------------------
local function scanDevices(seconds)
    local okreq, socket = pcall(require, "socket")
    if not okreq then return nil, "LuaSocket fehlt" end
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
    info("Suche Geraete (ca. 4 s) ...", 5)
    UIManager:scheduleIn(0.4, function()
        local list, err = scanDevices(4)
        local entries = {}
        for index, dev in ipairs(list or {}) do
            entries[#entries + 1] = {
                text = string.format("%s  %s  (%s)%s", dev.name, dev.ip, dev.chip, dev.auth and " [Passwort]" or ""),
                callback = function() setDevice(st, dev.ip) end,
            }
        end
        entries[#entries + 1] = { text = "IP manuell eingeben ...", callback = function()
            prompt("IP des ESP32 (z. B. 192.168.1.50)", st.devip, "OK", function(value)
                if type(value) == "string" and value:match("^%d+%.%d+%.%d+%.%d+$") then
                    setDevice(st, value)
                else
                    info("Ungueltige IP.")
                end
            end)
        end }
        local title = "Geraet waehlen"
        if not list then
            title = "Suche fehlgeschlagen: " .. tostring(err)
        elseif #list == 0 then
            title = "Nichts gefunden. Start-Sketch geflasht? Gleiches WLAN?"
        end
        choose(title, entries)
    end)
end

local function showIntro(st)
    local ConfirmBox = require("ui/widget/confirmbox")
    local dialog
    dialog = ConfirmBox:new{
        text = "AppDuino IDE: alles per WLAN\n\n"
            .. "Der Kobo kann kein USB-Geraet ansprechen. Flashen und Serial Monitor laufen darum per WLAN.\n\n"
            .. "EINMALIG noetig:\n"
            .. "1. Tab 'WLAN': WLAN-Name und Passwort eintragen (2,4 GHz).\n"
            .. "2. 'Start-Sketch erzeugen' (legt AppDroid-OTA in /mnt/onboard ab).\n"
            .. "3. Kobo an den Computer, Ordner kopieren, in der Arduino IDE oeffnen und EINMAL per USB auf den ESP32 hochladen.\n"
            .. "4. Zurueck am Kobo: 'Geraet suchen'.\n\n"
            .. "Danach enthaelt jeder Build den OTA-Teil automatisch.",
        ok_text = "Zum Tab WLAN",
        cancel_text = "Schliessen",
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
        "%s compile --fqbn %s --build-path %s %s && echo && echo 'Ausgabe: %s' && ls -l %s/*.ino.bin 2>/dev/null",
        shq(CLI), shq(fqbn), shq(build_dir), shq(sketch_dir), build_dir, shq(build_dir))
end

local function runBuild(st, with_upload)
    if not st.sketch then info("Zuerst einen Sketch oeffnen (Tab 'Code').") return end
    local fqbn = currentFqbn(st)
    if not validFqbn(fqbn) then info("Ungueltiger FQBN. Board neu waehlen.") return end
    if mode(A15 .. "/packages/esp32") ~= "directory" then
        info("ESP32-Core fehlt. Bitte im Tab 'Setup' installieren.", 6)
        return
    end
    if not wifiReady(st) then
        info("Zuerst WLAN-Daten eintragen (Tab 'WLAN'). Sie werden in jeden Build einkompiliert.", 7)
        st.tab = "wlan"
        rebuild(st)
        return
    end
    if with_upload and st.devip == "" then
        info("Kein Geraet gewaehlt.\nTab 'WLAN' -> 'Geraet suchen'.", 6)
        st.tab = "wlan"
        rebuild(st)
        return
    end
    local ok, err = stageSketch(st)
    if not ok then info("Vorbereiten fehlgeschlagen: " .. tostring(err), 8) return end
    local after
    if with_upload then
        local bin = BUILD .. "/" .. st.sketch .. "/" .. st.sketch .. ".ino.bin"
        after = function() otaUpload(st, bin) end
    end
    startJob(st, with_upload and "Kompilieren + OTA" or "Kompilieren", buildCommand(st, fqbn), true, after)
end

local function pickBoard(st)
    local entries = {}
    for index, board in ipairs(BOARDS) do
        entries[#entries + 1] = { text = board.name, callback = function()
            if board.custom then
                prompt("FQBN (z. B. esp32:esp32:esp32s3)", st.custom_fqbn or "", "OK", function(value)
                    if validFqbn(value) then
                        st.custom_fqbn = value
                        st.board = index
                        saveSettings(st)
                        rebuild(st)
                    else
                        info("Ungueltiger FQBN.")
                    end
                end)
            else
                st.board = index
                saveSettings(st)
                rebuild(st)
            end
        end }
    end
    choose("Board waehlen", entries)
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

local function makeButton(px, label, w, h, callback, opts)
    opts = opts or {}
    local border = px(1)
    local active, disabled = opts.active, opts.disabled
    local fg = Blitbuffer.COLOR_BLACK
    if active then fg = Blitbuffer.COLOR_WHITE elseif disabled then fg = Blitbuffer.COLOR_DARK_GRAY end
    local inner_w, inner_h = math.max(1, w - 2 * border), math.max(1, h - 2 * border)
    local text = TextWidget:new{
        text = label,
        face = Font:getFace("cfont", opts.size or px(14)),
        fgcolor = fg,
        bold = not opts.left,
        max_width = inner_w - px(10),
    }
    local content
    if opts.left then
        content = LeftContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            HorizontalGroup:new{ HorizontalSpan:new{ width = px(8) }, text },
        }
    else
        content = CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = inner_h }, text }
    end
    local frame = FrameContainer:new{
        width = w, height = h, padding = 0, margin = 0,
        bordersize = border, radius = px(5),
        color = disabled and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
        background = active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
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
        color = Blitbuffer.COLOR_DARK_GRAY,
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

local function usplit(s, n)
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
    local color = false
    pcall(function() color = Device.screen:isColorEnabled() end)
    local function c(hex, fallback)
        if color and Blitbuffer.colorFromString then
            local ok, value = pcall(Blitbuffer.colorFromString, hex)
            if ok and value then return value end
        end
        return fallback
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
        info("Datei zu gross (max. 256 KiB).")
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
        info("Datei zu gross (max. 256 KiB).")
        return false
    end
    local ok, err = writeAtomic(ed.path, text)
    if not ok then
        info("Speichern fehlgeschlagen: " .. tostring(err))
        return false
    end
    ed.dirty = false
    st.status = ed.name .. " gespeichert"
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
    info("Nicht gefunden: " .. query)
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
        { label = "Entf", weight = 1.2, size = px(12), cb = function()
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
    choose("Ungespeicherte Aenderungen", {
        { text = "Speichern und schliessen", callback = function()
            if edSave(st) then closeNow() end
        end },
        { text = "Verwerfen", callback = closeNow },
        { text = "Abbrechen", callback = function() end },
    })
end

local function edMenu(st)
    local ed = st.ed
    local entries = {
        { text = "Suchen ...", callback = function()
            prompt("Suchen", ed.find or "", "Suchen", function(value)
                if value and value ~= "" then
                    ed.find = value
                    edFind(st, value, false)
                    rebuild(st)
                end
            end)
        end },
    }
    if ed.find then
        entries[#entries + 1] = { text = "Weitersuchen: " .. ed.find:sub(1, 24), callback = function()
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
    entries[#entries + 1] = { text = "Gehe zu Zeile ...", callback = function()
        prompt("Zeilennummer (1-" .. #ed.lines .. ")", "", "Gehe zu", function(value)
            local n = tonumber(value)
            if n then
                ed.cy, ed.cx, ed.want = math.floor(n), 0, nil
                ensureVisible(ed)
                ed.top = math.max(1, ed.cy - math.floor(ed.rows / 2))
                rebuild(st)
            end
        end)
    end }
    op("Zeile (aus)kommentieren", "misc", function() edToggleComment(ed) end)
    op("Zeile einruecken", "misc", function() edIndent(ed, 1) end)
    op("Zeile ausruecken", "misc", function() edIndent(ed, -1) end)
    entries[#entries + 1] = { text = "Zeile kopieren", callback = function()
        ed.clip = ed.lines[ed.cy]
    end }
    op("Zeile ausschneiden", "misc", function()
        ed.clip = ed.lines[ed.cy]
        if #ed.lines > 1 then table.remove(ed.lines, ed.cy) else ed.lines[1] = "" end
        ed.cy = math.min(ed.cy, #ed.lines)
        ed.cx = 0
        touch(ed, ed.cy)
    end)
    if ed.clip then
        op("Zeile einfuegen", "misc", function()
            table.insert(ed.lines, ed.cy + 1, ed.clip)
            ed.cy, ed.cx = ed.cy + 1, 0
            touch(ed, ed.cy - 1)
        end)
    end
    entries[#entries + 1] = { text = "Schrift groesser", callback = function()
        ed.fs_step = math.min(10, (ed.fs_step or 0) + 1)
        rebuild(st)
    end }
    entries[#entries + 1] = { text = "Schrift kleiner", callback = function()
        ed.fs_step = math.max(-4, (ed.fs_step or 0) - 1)
        rebuild(st)
    end }
    choose("Editor-Menue", entries)
end

local function editorScreen(G, st)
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
        { label = "Menue", size = px(12), cb = function() edMenu(st) end },
        { label = "Build", size = px(12), cb = function()
            if edSave(st) then
                st.ed_open = false
                st.tab = "build"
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
        string.format("%s/%s%s   Z %d  S %d  (%d Zeilen)", st.sketch or "?", ed.name,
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

local function editFile(st, name)
    local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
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

---------------------------------------------------------------------------
-- Tabs
---------------------------------------------------------------------------
local TABS = {
    { id = "code", label = "Code" },
    { id = "build", label = "Build" },
    { id = "serial", label = "Serial" },
    { id = "libs", label = "Libs" },
    { id = "wlan", label = "WLAN" },
    { id = "setup", label = "Setup" },
}

-- Gemeinsame Log-Ansicht inkl. Scroll-Zeile
local function logSection(ctx, G, st, avail, text, off_key, hint)
    local rows = VerticalGroup:new{}
    local scroll_h = G.bh
    local log_h = math.max(G.px(40), avail - scroll_h - G.gap)
    local view, total, visible = logView(G.px, G.W, G.m, log_h, text, st[off_key], hint)
    rows[#rows + 1] = view
    rows[#rows + 1] = VerticalSpan:new{ width = G.gap }
    local max_off = math.max(0, total - visible)
    rows[#rows + 1] = buttonRow(G.px, G.W, G.m, G.gap, scroll_h, {
        { label = "Hoch", cb = function()
            st[off_key] = math.min(max_off, st[off_key] + math.max(1, visible - 2))
            rebuild(st)
        end },
        { label = "Runter", cb = function()
            st[off_key] = math.max(0, st[off_key] - math.max(1, visible - 2))
            rebuild(st)
        end },
        { label = "Ende", cb = function() st[off_key] = 0 rebuild(st) end },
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
            { label = "+ Neuer Sketch", cb = function()
                prompt("Sketch-Name", "", "Anlegen", function(value) createSketch(st, value) end)
            end },
        })
        body[#body + 1] = VerticalSpan:new{ width = G.gap }
        local sketches = listSketches()
        if #sketches == 0 then
            body[#body + 1] = textLine(G.px, G.W, G.m, "Noch keine Sketches.", G.px(13))
        else
            body[#body + 1] = pagedItems(sketches, st, avail - G.bh - G.gap, G.bh, G.gap, G.px, G.W, G.m,
                function(name)
                    return buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
                        { label = name, weight = 5, left = true, cb = function()
                            st.sketch = name
                            st.page = 1
                            saveSettings(st)
                            rebuild(st)
                        end },
                        { label = "x", weight = 1, cb = function() deleteSketch(st, name) end },
                    })
                end)
        end
    else
        body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
            { label = "< Sketches", cb = function()
                st.sketch = nil
                st.page = 1
                saveSettings(st)
                rebuild(st)
            end },
            { label = "+ Datei", cb = function()
                prompt("Dateiname (z. B. config.h)", "", "Anlegen", function(value) createFile(st, value) end)
            end },
        })
        body[#body + 1] = VerticalSpan:new{ width = G.gap }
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
        { label = "Geraet: " .. (st.devip ~= "" and st.devip or "nicht gewaehlt (antippen)"), left = true,
          cb = function() scanAndPick(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Compile", disabled = st.job ~= nil, cb = function() runBuild(st, false) end },
        { label = "Upload (WLAN)", disabled = st.job ~= nil, cb = function() runBuild(st, true) end },
        { label = "Stopp", disabled = st.job == nil, cb = function() cancelJob(st) end, weight = 0.8 },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 3 * G.bh + 3 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.log_text, "log_off",
        "Compile = nur bauen, Upload = bauen + per WLAN flashen.\nErster Build dauert mehrere Minuten.\nDer OTA-Teil wird automatisch einkompiliert.")
    return body
end

local function serialTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = st.mon and "Stopp" or "Start", active = st.mon, cb = function()
            if st.mon then monStop(st) rebuild(st) else monStart(st) end
        end },
        { label = "Leeren", cb = function()
            writeAtomic(MON_LOG, "")
            st.mon_text = ""
            st.mon_off = 0
            rebuild(st)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Senden ...", weight = 1, cb = function()
            prompt("An " .. st.devip .. " senden", "", "Senden", function(value) monSend(st, value) end)
        end },
        { label = st.devip ~= "" and st.devip or "Geraet waehlen", weight = 1.4, cb = function() scanAndPick(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 2 * G.bh + 2 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.mon_text, "mon_off",
        "Monitor aus. 'Start' verbindet per WLAN mit " .. (st.devip ~= "" and st.devip or "dem Geraet") .. ".\n"
        .. "Nach einem Upload verbindet sich der Monitor selbst neu.")
    return body
end

local function libsTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "GitHub-Libs laden", cb = function() syncLibs(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Per Name installieren", cb = function()
            prompt("Library-Name (Arduino Library Manager)", "", "Installieren", function(value)
                if type(value) ~= "string" or value == "" or #value > 80
                    or not value:match("^[%w%s%._%-%+]+$") then
                    info("Ungueltiger Name.")
                    return
                end
                startJob(st, "Library " .. value,
                    string.format("%s lib install %s", shq(CLI), shq(value)), true)
            end)
        end },
        { label = "Liste", weight = 0.6, cb = function()
            local names = {}
            local dir = USERDIR .. "/libraries"
            if mode(dir) == "directory" then
                for name in lfs.dir(dir) do
                    if name ~= "." and name ~= ".." and mode(dir .. "/" .. name) == "directory" then
                        names[#names + 1] = name
                    end
                end
            end
            table.sort(names, function(a, b) return a:lower() < b:lower() end)
            st.log_text = (#names == 0) and "Keine Libraries installiert."
                or (#names .. " Libraries:\n" .. table.concat(names, "\n"))
            st.log_off = 0
            rebuild(st)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 2 * G.bh + 2 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.log_text, "log_off",
        "Repo: " .. LIBS_REPO .. "\nJede Library braucht library.properties.")
    return body
end

local function setupTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    local cli_ok = mode(CLI) == "file"
    local core_ok = mode(A15 .. "/packages/esp32") == "directory"
    body[#body + 1] = textLine(G.px, G.W, G.m,
        "CLI: " .. (cli_ok and "ja" or "nein") .. "   ESP32-Core: " .. (core_ok and "ja" or "nein"),
        G.px(13), true)
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "1. arduino-cli", disabled = st.job ~= nil, cb = function() installCli(st) end },
        { label = "2. ESP32-Core", disabled = st.job ~= nil, cb = function()
            confirm("ESP32-Core laden (ca. 500 MB Download, ca. 3 GB belegt; ohne RISC-V-Toolchain, also nur ESP32/S2/S3). Dafuer wird ein Image (ca. 4 GB) angelegt bzw. neu aufgebaut, das dauert einige Minuten. Fortfahren?", "Laden", function()
                local img = shq(MNT.img)
                local ok_flag = shq(MNT.img .. ".ok")
                local spec = MNT.size_mb .. "-i8192"
                local prep = table.concat({
                    MNT.funcs(),
                    "echo 'Raeume alte Mounts/Loop-Devices auf ...'",
                    "mnt_cleanup",
                    -- Image neu anlegen, wenn es fehlt oder Groesse/Format nicht zur Kennung passen.
                    -- ext2: kennt Hard- und Symlinks, laeuft sicher auf dem Kobo-Kernel.
                    "if [ ! -f " .. img .. " ] || [ \"$(cat " .. ok_flag .. " 2>/dev/null)\" != '" .. spec .. "' ]; then",
                    "  echo 'Erstelle Image (" .. MNT.size_mb .. " MB), das dauert etwas ...'",
                    "  rm -f " .. img .. " " .. ok_flag,
                    "  rm -rf \"$APP_DIR\"/* 2>/dev/null",
                    "  dd if=/dev/zero of=" .. img .. " bs=1M count=" .. MNT.size_mb
                        .. " 2>&1 || { rm -f " .. img .. "; echo 'dd fehlgeschlagen'; exit 1; }",
                    "  echo 'Formatiere Image (ext2) ...'",
                    "  mke2fs -F -m 0 -i 8192 " .. img .. " >/dev/null 2>&1"
                        .. " || { rm -f " .. img .. "; echo 'mke2fs fehlgeschlagen'; exit 1; }",
                    "  echo '" .. spec .. "' > " .. ok_flag,
                    "fi",
                    "mnt_try || {",
                    "  echo 'Image konnte nicht eingehaengt werden. Diagnose:'",
                    "  losetup -a 2>&1 | head -n 3",
                    "  dmesg 2>/dev/null | tail -n 4",
                    "  exit 1",
                    "}",
                    "echo 'Image eingehaengt.'",
                    "",
                }, "\n")
                startJob(st, "ESP32-Core", prep .. "rm -rf \"$APP_DIR/tmp\"/* 2>/dev/null\n"
                    .. shq(CLI) .. " update >/dev/null 2>&1; "
                    -- Platzfix: Das Image ist durch FAT32 auf <4 GB begrenzt, der komplette 3.x-Core
                    -- (inkl. RISC-V-Toolchain fuer C3/C5/C6/H2, ca. 1 GB) passt nicht hinein.
                    -- Platzhalter-Ordner => arduino-cli haelt die Toolchain fuer "installiert" und laedt sie nicht.
                    -- Fuer ESP32/S2/S3 (Xtensa) wird sie nicht gebraucht.
                    .. 'IDX="$APP_DIR/package_esp32_index.json"; '
                    .. [[RV=$(tr -d ' \n\r\t' < "$IDX" 2>/dev/null | grep -o '"name":"esp-rv32","version":"[^"]*"' | sed 's/.*"version":"//;s/"//' | sort -u | tail -n 1); ]]
                    .. 'RV=${RV:-2512}; mkdir -p "$APP_DIR/packages/esp32/tools/esp-rv32/$RV"; '
                    .. "echo \"RISC-V-Toolchain uebersprungen (v$RV, spart ca. 1 GB; C3/C5/C6 dann nicht baubar).\"; "
                    .. shq(CLI) .. " core install esp32:esp32 > " .. shq(TMP .. "/core.log") .. " 2>&1; rc=$?; "
                    .. "echo \"exit=$rc\"; grep -iE 'error|cannot|failed|denied|symlink|not permitted|no space' "
                    .. shq(TMP .. "/core.log") .. " | tail -n 15; "
                    .. "echo '--- Platz im Image (Bloecke / Inodes):'; "
                    .. "df -h \"$APP_DIR\" 2>&1 | tail -n 1; df -i \"$APP_DIR\" 2>&1 | tail -n 1; exit $rc", true)
            end)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Speicher", disabled = st.job ~= nil, cb = function()
            startJob(st, "Speicher",
                "df -h " .. shq(ROOT) .. " " .. shq(A15) .. "; echo; du -sh " .. shq(A15) .. " " .. shq(USERDIR) .. " "
                .. shq(BUILD) .. " " .. shq(SKETCHES) .. " 2>&1", false)
        end },
        { label = "Image trennen", weight = 1, disabled = st.job ~= nil, cb = function()
            -- vor dem Anschliessen an den Computer (USB) ausfuehren, sonst kann /mnt/onboard nicht ausgehaengt werden
            startJob(st, "Image trennen",
                MNT.funcs() .. "sync\nmnt_cleanup\n"
                .. "if [ -f \"$APP_DIR/.appduino-img\" ]; then echo 'Konnte nicht trennen (Datei in Benutzung?).';"
                .. " else echo 'Image getrennt. USB kann jetzt angeschlossen werden.'; fi", false)
        end },
        { label = "Stopp", weight = 0.7, disabled = st.job == nil, cb = function() cancelJob(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Build-Cache leeren", disabled = st.job ~= nil, cb = function()
            confirm("Alle Build-Ordner loeschen? Der naechste Build dauert wieder lang.", "Leeren", function()
                os.execute("rm -rf " .. shq(BUILD) .. "/* " .. shq(TMP) .. "/arduino* >/dev/null 2>&1")
                st.status = "Build-Cache geleert"
                rebuild(st)
            end)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = G.px(22) + 3 * G.bh + 4 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.log_text, "log_off",
        "Reihenfolge: 1. arduino-cli, 2. ESP32-Core, dann Libs.\nWLAN muss aktiv sein.")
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
    row({ { label = "WLAN-Name: " .. (st.ssid ~= "" and st.ssid or "-"), left = true, cb = function()
        ask("WLAN-Name (2,4 GHz)", "ssid", 32, "^.+$", "1-32 Zeichen, nur ASCII (keine Umlaute).")
    end } })
    gap()
    row({ { label = "WLAN-Passwort: " .. (st.wpass ~= "" and string.rep("*", math.min(#st.wpass, 12)) or "-"),
            left = true, cb = function()
        ask("WLAN-Passwort", "wpass", 63, nil, "Max. 63 Zeichen, nur ASCII (keine Umlaute).")
    end } })
    gap()
    row({
        { label = "Name: " .. st.devname, left = true, cb = function()
            ask("Geraetename (Buchstaben, Ziffern, -)", "devname", 30, "^[%w%-]+$", "Nur Buchstaben, Ziffern und -.")
        end },
        { label = "OTA-Pass: " .. (st.otapass ~= "" and "gesetzt" or "kein"), left = true, cb = function()
            ask("OTA-Passwort (leer = keins)", "otapass", 63, nil, "Max. 63 Zeichen, nur ASCII.")
        end },
    })
    gap()
    row({
        { label = "Geraet: " .. (st.devip ~= "" and st.devip or "-"), left = true, weight = 1.3,
          cb = function() scanAndPick(st) end },
        { label = "Suchen", weight = 0.7, cb = function() scanAndPick(st) end },
    })
    gap()
    row({
        { label = "Start-Sketch erzeugen", cb = function() exportBootstrap(st) end },
        { label = "Anleitung", weight = 0.7, cb = function() showIntro(st) end },
    })
    gap()
    local used = 5 * G.bh + 5 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.net_text, "net_off",
        "Ablauf (einmalig):\n"
        .. "1. WLAN-Name + Passwort eintragen.\n"
        .. "2. 'Start-Sketch erzeugen' -> /mnt/onboard/AppDroid-OTA\n"
        .. "3. Kobo an den Computer, Ordner kopieren, in der Arduino IDE oeffnen,\n"
        .. "   per USB EINMAL auf den ESP32 hochladen\n"
        .. "   (Partition: Minimal SPIFFS mit OTA).\n"
        .. "4. Hier 'Suchen': das Geraet erscheint.\n"
        .. "5. Ab jetzt: Build > Upload und Serial per WLAN.\n\n"
        .. "Jeder Build enthaelt den OTA-Teil automatisch.")
    return body
end

local TAB_BUILDERS = {
    code = codeTab, build = buildTab, serial = serialTab, libs = libsTab, wlan = wlanTab, setup = setupTab,
}

---------------------------------------------------------------------------
-- DApp
---------------------------------------------------------------------------
return {
    id = "appduino_ide",
    version = "1.2.0",
    title = "AppDuino IDE",
    subtitle = "Arduino/ESP32: schreiben, bauen, per WLAN flashen",
    symbol = "A",
    logo = "code",

    buildPane = function(instance, context)
        local st = stateFor(instance)
        st.ctx = context
        if not st.ota_ready and not st.intro_shown then
            st.intro_shown = true
            UIManager:scheduleIn(0.6, function() showIntro(st) end)
        end
        local W, H = context.dimen.w, context.dimen.h
        local px = context.px or function(v) return Device.screen:scaleBySize(v) end
        local G = {
            W = W, H = H, px = px,
            m = px(8), gap = px(6), bh = px(40),
        }

        local group = VerticalGroup:new{ align = "left" }
        if st.ed_open and st.ed then
            local pane = WidgetContainer:new{ dimen = Geom:new{ w = W, h = H } }
            pane[1] = FrameContainer:new{
                width = W, height = H, padding = 0, margin = 0, bordersize = 0,
                background = Blitbuffer.COLOR_WHITE,
                editorScreen(G, st),
            }
            return pane
        end
        local header_h = px(48)
        local sketch = st.sketch or "-"
        local board = BOARDS[st.board] or BOARDS[1]
        group[#group + 1] = VerticalSpan:new{ width = px(4) }
        group[#group + 1] = textLine(px, W, G.m,
            "AppDuino  " .. sketch .. "  |  " .. (board.custom and "FQBN" or board.name), px(13), true)
        group[#group + 1] = textLine(px, W, G.m, st.status or "", px(11))
        local tab_buttons = {}
        for index, tab in ipairs(TABS) do
            tab_buttons[#tab_buttons + 1] = {
                label = tab.label,
                size = px(13),
                active = (st.tab == tab.id),
                cb = function()
                    st.tab = tab.id
                    st.page = 1
                    rebuild(st)
                end,
            }
        end
        group[#group + 1] = VerticalSpan:new{ width = px(2) }
        group[#group + 1] = buttonRow(px, W, G.m, px(4), G.bh, tab_buttons)
        group[#group + 1] = VerticalSpan:new{ width = G.gap }

        local used = px(4) + header_h + px(18) + px(2) + G.bh + G.gap
        local avail = math.max(px(60), H - used - G.m)
        local builder = TAB_BUILDERS[st.tab] or codeTab
        group[#group + 1] = builder(context, G, st, avail)

        local pane = WidgetContainer:new{ dimen = Geom:new{ w = W, h = H } }
        pane[1] = FrameContainer:new{
            width = W, height = H, padding = 0, margin = 0, bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            group,
        }
        return pane
    end,

    -- Optional: .ino aus AppDock Files als neuen Sketch importieren
    openFile = function(instance, path)
        if type(path) ~= "string" or not path:lower():match("%.ino$") then
            return false, "Nur .ino-Dateien."
        end
        local base = path:match("([^/]+)%.[iI][nN][oO]$")
        if not base or not base:match(NAME_PAT) or #base > 40 then
            return false, "Ungueltiger Sketch-Name."
        end
        if lfs.attributes(path, "mode") ~= "file" then return false, "Keine Datei." end
        local data = readFile(path, MAX_FILE + 1)
        if not data then return false, "Nicht lesbar." end
        if #data > MAX_FILE then return false, "Datei zu gross." end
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
