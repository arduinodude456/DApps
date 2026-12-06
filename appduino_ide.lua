-- AppDuino IDE 1.0.0 -- Arduino/ESP32 IDE fuer AppDock (KOReader, Kobo)
--
-- Sketches + mehrere Dateien, Libraries (GitHub: arduinodude456/appduino-libs),
-- Kompilieren (arduino-cli), Upload per USB (esptool via arduino-cli), Serial Monitor.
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
    { name = "ESP32 WROOM (Dev Module)", fqbn = "esp32:esp32:esp32" },
    { name = "ESP32 WROVER", fqbn = "esp32:esp32:esp32wrover" },
    { name = "ESP32-S2", fqbn = "esp32:esp32:esp32s2" },
    { name = "ESP32-S3", fqbn = "esp32:esp32:esp32s3" },
    { name = "ESP32-C3", fqbn = "esp32:esp32:esp32c3" },
    { name = "ESP32-C5", fqbn = "esp32:esp32:esp32c5" },
    { name = "ESP32-C6", fqbn = "esp32:esp32:esp32c6" },
    { name = "CYD 2.8\" (ESP32-2432S028)", fqbn = "esp32:esp32:esp32:PartitionScheme=huge_app" },
    { name = "CYD 4\" (ESP32-4848S040, S3)",
      fqbn = "esp32:esp32:esp32s3:FlashSize=16M,PSRAM=opi,PartitionScheme=app3M_fat9M_16MB" },
    { name = "Eigener FQBN ...", custom = true },
}
local BAUDS = { 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600 }

---------------------------------------------------------------------------
-- Pfade
---------------------------------------------------------------------------
local ROOT = DataStorage:getDataDir() .. "/appduino"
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
    for index, dir in ipairs({ BIN_DIR, A15, USERDIR .. "/libraries", DLDIR, SKETCHES, BUILD, TMP }) do
        if mode(dir) ~= "directory" then mkdirp(dir) end
    end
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
        "port=" .. st.port,
        "baud=" .. tostring(st.baud),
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
        elseif key == "port" and value:match("^/dev/[%w_%-%.]+$") then
            st.port = value
        elseif key == "baud" and tonumber(value) then
            st.baud = tonumber(value)
        elseif key == "sketch" and value:match(NAME_PAT) then
            st.sketch = value
        end
    end
end

local function stateFor(instance)
    if not instance.appduino then
        instance.appduino = {
            tab = "code", sketch = nil, page = 1,
            board = 1, custom_fqbn = nil, port = "/dev/ttyACM0", baud = 115200,
            status = "Bereit", log_text = "", log_off = 0,
            job = nil, mon = false, mon_text = "", mon_off = 0, polling = false,
        }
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
    return table.concat(parts, "\n")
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
            st.status = st.job.title .. (code == 0 and ": OK" or (": Fehler (" .. code .. ")"))
            st.job = nil
            changed = true
            if st.ctx and st.ctx.notify then
                pcall(st.ctx.notify, {
                    title = "AppDuino IDE",
                    message = st.status,
                })
            end
        end
    end
    if st.mon then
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

local function startJob(st, title, command, needs_cli)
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
    st.job = { title = title, started = os.time() }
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
    local pid = readFile(MON_PID, 32)
    pid = pid and pid:match("%d+")
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
    os.remove(MON_PID)
    st.mon = false
end

local function monStart(st)
    if mode(st.port) ~= "char device" and mode(st.port) ~= "other" then
        info("Port nicht gefunden: " .. st.port .. "\nTab 'Setup' -> 'USB pruefen'.")
        return
    end
    monStop(st)
    ensureDirs()
    writeAtomic(MON_LOG, "")
    os.execute(string.format(
        "( stty -F %s %d raw -echo -hupcl >/dev/null 2>&1; exec cat %s ) >> %s 2>&1 & echo $! > %s",
        shq(st.port), st.baud, shq(st.port), shq(MON_LOG), shq(MON_PID)))
    st.mon = true
    st.mon_text = ""
    st.mon_off = 0
    schedulePoll(st, 1.5)
    rebuild(st)
end

local function monSend(st, text)
    if not st.mon then
        info("Monitor ist nicht gestartet.")
        return
    end
    os.execute(string.format("printf '%%s\\n' %s > %s 2>/dev/null", shq(text), shq(st.port)))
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

local function editFile(st, name)
    local path = SKETCHES .. "/" .. st.sketch .. "/" .. name
    local data = readFile(path, MAX_FILE + 1) or ""
    if #data > MAX_FILE then
        info("Datei zu gross (max. 256 KiB).")
        return
    end
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = st.sketch .. "/" .. name,
        input = data,
        input_type = "text",
        fullscreen = true,
        condensed = true,
        allow_newline = true,
        scroll_by_pan = true,
        add_scroll_buttons = true,
        buttons = {{
            { text = "Schliessen", id = "close", callback = function() UIManager:close(dialog) end },
            { text = "Speichern", callback = function()
                local ok, err = writeAtomic(path, dialog:getInputText())
                if ok then
                    st.status = name .. " gespeichert"
                    UIManager:close(dialog)
                    rebuild(st)
                else
                    info("Speichern fehlgeschlagen: " .. tostring(err))
                end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function deleteFile(st, name)
    confirm("Datei loeschen?\n" .. name, "Loeschen", function()
        os.remove(SKETCHES .. "/" .. st.sketch .. "/" .. name)
        rebuild(st)
    end)
end

local function deleteSketch(st, name)
    if not name:match(NAME_PAT) then return end
    confirm("Sketch '" .. name .. "' mit allen Dateien loeschen?", "Loeschen", function()
        os.execute("rm -rf " .. shq(SKETCHES .. "/" .. name) .. " " .. shq(BUILD .. "/" .. name))
        if st.sketch == name then st.sketch = nil end
        saveSettings(st)
        rebuild(st)
    end)
end

---------------------------------------------------------------------------
-- Build / Upload
---------------------------------------------------------------------------
local function buildCommand(st, fqbn, with_upload)
    local sketch_dir = SKETCHES .. "/" .. st.sketch
    local build_dir = BUILD .. "/" .. st.sketch
    local cmd = string.format("%s compile --fqbn %s --build-path %s %s",
        shq(CLI), shq(fqbn), shq(build_dir), shq(sketch_dir))
    if with_upload then
        cmd = cmd .. string.format(" && %s upload -p %s --fqbn %s --input-dir %s %s",
            shq(CLI), shq(st.port), shq(fqbn), shq(build_dir), shq(sketch_dir))
    else
        cmd = cmd .. string.format(" && echo && echo 'Ausgabe: %s' && ls -l %s/*.bin 2>/dev/null",
            build_dir, shq(build_dir))
    end
    return cmd
end

local function runBuild(st, with_upload)
    if not st.sketch then info("Zuerst einen Sketch oeffnen (Tab 'Code').") return end
    local fqbn = currentFqbn(st)
    if not validFqbn(fqbn) then info("Ungueltiger FQBN. Board neu waehlen.") return end
    if mode(A15 .. "/packages/esp32") ~= "directory" then
        info("ESP32-Core fehlt. Bitte im Tab 'Setup' installieren.", 6)
        return
    end
    if with_upload then
        if mode(st.port) ~= "char device" and mode(st.port) ~= "other" then
            info("Port nicht gefunden: " .. st.port .. "\nTab 'Setup' -> 'USB pruefen'.", 6)
            return
        end
        monStop(st)
    end
    startJob(st, with_upload and "Kompilieren + Upload" or "Kompilieren",
        buildCommand(st, fqbn, with_upload), true)
end

local function listPorts()
    local out = {}
    for name in lfs.dir("/dev") do
        if name:match("^ttyACM%d+$") or name:match("^ttyUSB%d+$") then
            out[#out + 1] = "/dev/" .. name
        end
    end
    table.sort(out)
    return out
end

local function pickPort(st)
    local entries = {}
    for index, port in ipairs(listPorts()) do
        entries[#entries + 1] = { text = port, callback = function()
            st.port = port
            saveSettings(st)
            rebuild(st)
        end }
    end
    entries[#entries + 1] = { text = "Manuell eingeben ...", callback = function()
        prompt("Port (z. B. /dev/ttyUSB0)", st.port, "OK", function(value)
            if type(value) == "string" and value:match("^/dev/[%w_%-%.]+$") then
                st.port = value
                saveSettings(st)
                rebuild(st)
            else
                info("Ungueltiger Port.")
            end
        end)
    end }
    choose("Port waehlen", entries)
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
-- Tabs
---------------------------------------------------------------------------
local TABS = {
    { id = "code", label = "Code" },
    { id = "build", label = "Build" },
    { id = "serial", label = "Serial" },
    { id = "libs", label = "Libs" },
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
        { label = "Port: " .. st.port, left = true, cb = function() pickPort(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Compile", disabled = st.job ~= nil, cb = function() runBuild(st, false) end },
        { label = "Upload", disabled = st.job ~= nil, cb = function() runBuild(st, true) end },
        { label = "Stopp", disabled = st.job == nil, cb = function() cancelJob(st) end, weight = 0.8 },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 3 * G.bh + 3 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.log_text, "log_off",
        "Compile = nur bauen, Upload = bauen + flashen.\nErster Build dauert mehrere Minuten.")
    return body
end

local function serialTab(ctx, G, st, avail)
    local body = VerticalGroup:new{}
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = st.mon and "Stopp" or "Start", active = st.mon, cb = function()
            if st.mon then monStop(st) rebuild(st) else monStart(st) end
        end },
        { label = tostring(st.baud) .. " Baud", cb = function()
            local entries = {}
            for index, baud in ipairs(BAUDS) do
                entries[#entries + 1] = { text = tostring(baud), callback = function()
                    st.baud = baud
                    saveSettings(st)
                    if st.mon then monStart(st) else rebuild(st) end
                end }
            end
            choose("Baudrate", entries)
        end },
        { label = "Leeren", cb = function()
            writeAtomic(MON_LOG, "")
            st.mon_text = ""
            st.mon_off = 0
            rebuild(st)
        end, weight = 0.8 },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "Senden ...", weight = 1, cb = function()
            prompt("An " .. st.port .. " senden", "", "Senden", function(value) monSend(st, value) end)
        end },
        { label = st.port, weight = 1.4, cb = function() pickPort(st) end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    local used = 2 * G.bh + 2 * G.gap
    body[#body + 1] = logSection(ctx, G, st, avail - used, st.mon_text, "mon_off",
        "Monitor aus. 'Start' oeffnet " .. st.port .. ".")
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
            confirm("ESP32-Core laden (ca. 500 MB Download, ca. 2 GB belegt). Fortfahren?", "Laden", function()
                startJob(st, "ESP32-Core",
                    shq(CLI) .. " update && " .. shq(CLI) .. " core install esp32:esp32", true)
            end)
        end },
    })
    body[#body + 1] = VerticalSpan:new{ width = G.gap }
    body[#body + 1] = buttonRow(G.px, G.W, G.m, G.gap, G.bh, {
        { label = "USB pruefen", disabled = st.job ~= nil, cb = function()
            startJob(st, "USB-Check", table.concat({
                "echo '== Serielle Ports =='; ls -l /dev/ttyACM* /dev/ttyUSB* 2>&1",
                "echo; echo '== USB-Geraete =='",
                "for d in /sys/bus/usb/devices/*; do [ -f \"$d/product\" ] && echo \"$(basename $d): $(cat $d/product) [$(cat $d/idVendor):$(cat $d/idProduct)]\"; done",
                "echo; echo '== Kernel =='; uname -r",
                "grep -E 'cdc_acm|cp210x|ch341|ftdi_sio' /proc/modules 2>&1",
                "ls /lib/modules/$(uname -r)/kernel/drivers/usb/serial 2>&1 | head -n 20",
                "echo; dmesg 2>/dev/null | tail -n 20",
            }, "\n"), false)
        end },
        { label = "Speicher", disabled = st.job ~= nil, cb = function()
            startJob(st, "Speicher",
                "df -h " .. shq(ROOT) .. "; echo; du -sh " .. shq(A15) .. " " .. shq(USERDIR) .. " "
                .. shq(BUILD) .. " " .. shq(SKETCHES) .. " 2>&1", false)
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

local TAB_BUILDERS = {
    code = codeTab, build = buildTab, serial = serialTab, libs = libsTab, setup = setupTab,
}

---------------------------------------------------------------------------
-- DApp
---------------------------------------------------------------------------
return {
    id = "appduino_ide",
    version = "1.0.0",
    title = "AppDuino IDE",
    subtitle = "Arduino/ESP32: schreiben, bauen, flashen",
    symbol = "A",
    logo = "code",

    buildPane = function(instance, context)
        local st = stateFor(instance)
        st.ctx = context
        local W, H = context.dimen.w, context.dimen.h
        local px = context.px or function(v) return Device.screen:scaleBySize(v) end
        local G = {
            W = W, H = H, px = px,
            m = px(8), gap = px(6), bh = px(40),
        }

        local group = VerticalGroup:new{ align = "left" }
        local header_h = px(26)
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
