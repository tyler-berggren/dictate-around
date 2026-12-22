-- dictate-around — dictate into one text field while you click and navigate anywhere else.
--
-- A Hammerspoon module, installed by install.sh. https://github.com/tyler-berggren/dictate-around
--
--   hotkey          remember the focused text field, start recording from the configured mic
--   (move around)   click, scroll, switch apps; nothing is typed while you talk
--   hotkey again    stop, transcribe on this Mac with whisper.cpp, paste into the field
--                   where you started, check that it arrived, restore the clipboard
--   menu bar icon   the last few dictations; click one to copy it
--
-- Settings: ~/.config/dictate-around/config.json (every key optional)
--   hotkey           "double-fn" (default), "double-rightcmd", "double-ctrl", ... or a combination
--                    such as "ctrl+alt+d" or "f13"; see bindHotkey below
--   mic              input device name, as in System Settings > Sound; default: the system input
--   model            whisper.cpp model file; default: ~/.local/share/whisper/ggml-large-v3-turbo-q5_0.bin
--   language         spoken language code; default "en"
--   returnToCurrent  after pasting, go back to where you were when you stopped; default false
--   duck             while recording, turn other audio down like macOS Dictation does, on any
--                    output device: "min", "mid" (default), "max", or "off"
--   history          how many dictations to keep as files, default 3; 0 keeps none
--   tapMax           longest Fn press, in seconds, that counts as a tap; default 0.30
--   doubleTapWindow  longest gap, in seconds, between the two taps; default 0.40
--   ffmpeg, whisper  binary paths; default /opt/homebrew/bin/ffmpeg and /opt/homebrew/bin/whisper-cli
--                    (/usr/local/bin on an Intel Mac)
--   duckHelper       default ~/.local/share/dictate-around/dictate-around-duck (built by the installer)

require("hs.ipc") -- lets `hs -c` (and install.sh --status) talk to Hammerspoon

local M = {}

local HOME = os.getenv("HOME")
-- Homebrew lives in /opt/homebrew on Apple silicon and /usr/local on Intel.
local BREW = hs.fs.attributes("/opt/homebrew/bin") and "/opt/homebrew/bin" or "/usr/local/bin"
M.configPath = HOME .. "/.config/dictate-around/config.json"
if not hs.fs.attributes(M.configPath) and hs.fs.attributes(HOME .. "/.config/claude-kit/dictate-around.json") then
  M.configPath = HOME .. "/.config/claude-kit/dictate-around.json" -- older location, until install.sh moves it
end

local defaults = {
  warmMic         = false,
  nativeMic       = false,
  hotkey          = "double-fn",
  mic             = nil,
  model           = HOME .. "/.local/share/whisper/ggml-large-v3-turbo-q5_0.bin",
  language        = "en",
  returnToCurrent = false,
  duck            = "mid",
  history         = 3,
  tapMax          = 0.30,
  doubleTapWindow = 0.40,
  ffmpeg          = BREW .. "/ffmpeg",
  whisper         = BREW .. "/whisper-cli",
  duckHelper      = HOME .. "/.local/share/dictate-around/dictate-around-duck",
}

local function loadConfig()
  local cfg = {}
  for k, v in pairs(defaults) do cfg[k] = v end
  if hs.fs.attributes(M.configPath) then
    local user = hs.json.read(M.configPath)
    if type(user) == "table" then
      for k, v in pairs(user) do cfg[k] = v end
    else
      hs.alert.show("dictate-around: couldn't read " .. M.configPath .. ", using defaults", 4)
    end
  end
  for _, k in ipairs({ "model", "duckHelper" }) do
    if type(cfg[k]) == "string" then cfg[k] = cfg[k]:gsub("^~", HOME) end
  end
  return cfg
end

local cfg = loadConfig()
cfg.history = math.max(0, math.floor(tonumber(cfg.history) or defaults.history))
local wav = (os.getenv("TMPDIR") or "/tmp/") .. "dictate-around.wav"
local state = "idle"   -- idle | starting | recording | stopping | transcribing
local origin = nil     -- { app, win, el } captured when recording starts
local recTask, whisperTask = nil, nil
local duckTask = nil   -- the dictate-around-duck process while other audio is turned down

-- Duck playback without reopening the microphone or changing device volume.
local function duck()
  local level = tostring(cfg.duck or "off"):lower()
  if level == "off" or level == "false" or duckTask then return end
  if not hs.fs.attributes(cfg.duckHelper) then return end -- not built; record without ducking
  duckTask = hs.task.new(cfg.duckHelper, function() duckTask = nil end, { "--level", level })
  if not duckTask:start() then duckTask = nil end
end

local function unduck()
  if duckTask then duckTask:interrupt(); duckTask = nil end
end

local function micName()
  if cfg.mic and cfg.mic ~= "" then return cfg.mic end
  local d = hs.audiodevice.defaultInputDevice()
  return d and d:name() or nil
end

local function focusedElement()
  local ok, el = pcall(function()
    return hs.axuielement.systemWideElement():attributeValue("AXFocusedUIElement")
  end)
  return ok and el or nil
end

-- The menu-bar icon is always there: a mic outline when idle, an emoji while working.
local idleIcon
do
  local c = hs.canvas.new({ x = 0, y = 0, w = 18, h = 18 })
  c[1] = { type = "rectangle", action = "fill", fillColor = { white = 0 },
           frame = { x = 6.5, y = 1.5, w = 5, h = 9 }, roundedRectRadii = { xRadius = 2.5, yRadius = 2.5 } }
  c[2] = { type = "segments", action = "stroke", strokeColor = { white = 0 }, strokeWidth = 1.4,
           coordinates = { { x = 4, y = 8 }, { x = 4, y = 9, c1x = 4, c1y = 8.3, c2x = 4, c2y = 8.6 },
             { x = 14, y = 9, c1x = 4.4, c1y = 14.8, c2x = 13.6, c2y = 14.8 }, { x = 14, y = 8 } } }
  c[3] = { type = "segments", action = "stroke", strokeColor = { white = 0 }, strokeWidth = 1.4,
           coordinates = { { x = 9, y = 13.4 }, { x = 9, y = 16.3 } } }
  c[4] = { type = "segments", action = "stroke", strokeColor = { white = 0 }, strokeWidth = 1.4,
           coordinates = { { x = 6, y = 16.3 }, { x = 12, y = 16.3 } } }
  idleIcon = c:imageFromCanvas()
  c:delete()
end

local menu = hs.menubar.new(true, "dictate-around")

local function showIndicator(title)
  if not menu then return end
  menu:setIcon(nil)
  menu:setTitle(title)
end

local function hideIndicator()
  if not menu then return end
  menu:setTitle(nil)
  menu:setIcon(idleIcon, true)
end

local function reset(msg, seconds)
  unduck()
  state, origin, recTask, whisperTask = "idle", nil, nil, nil
  hideIndicator()
  if msg then hs.alert.show(msg, seconds or 3) end
end

-- Hammerspoon stops a timer once Lua garbage-collects it, so a bare hs.timer.doAfter can
-- silently never fire. Every one-shot timer here goes through after(), which holds on to it.
-- An error inside a step resets the state instead of leaving the hotkey dead.
local timers = {}
local function after(seconds, fn)
  local t
  t = hs.timer.doAfter(seconds, function()
    timers[t] = nil
    local ok, err = xpcall(fn, debug.traceback)
    if not ok then
      print("dictate-around: " .. tostring(err))
      reset("dictate-around hit an error. Your dictation is in the menu bar icon.", 6)
    end
  end)
  timers[t] = true
end

-- History: the last cfg.history dictations as <date_time>.wav and .txt, newest first. The audio
-- is filed before transcription starts, so a failure at any later step can't lose it.
local historyDir = HOME .. "/.local/share/dictate-around/history"

local function historyBases()
  local seen, bases = {}, {}
  if hs.fs.attributes(historyDir) then
    for file in hs.fs.dir(historyDir) do
      local base = file:match("^(%d+%-%d+%-%d+_%d+)%.wav$") or file:match("^(%d+%-%d+%-%d+_%d+)%.txt$")
      if base and not seen[base] then seen[base] = true; table.insert(bases, base) end
    end
  end
  table.sort(bases, function(a, b) return a > b end)
  return bases
end

local function dropEntry(base)
  os.remove(historyDir .. "/" .. base .. ".wav")
  os.remove(historyDir .. "/" .. base .. ".txt")
end

local function prune()
  for i, base in ipairs(historyBases()) do
    if i > cfg.history then dropEntry(base) end
  end
end

-- Move the finished recording into the history. Returns its name, or nil if history is off.
local function fileRecording()
  if cfg.history < 1 or not hs.fs.attributes(wav) then return nil end
  if not hs.fs.attributes(historyDir) then
    os.execute("/bin/mkdir -p '" .. historyDir .. "' && /bin/chmod 700 '" .. historyDir .. "'")
  end
  local base = os.date("%Y-%m-%d_%H%M%S")
  if not os.rename(wav, historyDir .. "/" .. base .. ".wav") then return nil end
  return base
end

local function readText(base)
  local f = io.open(historyDir .. "/" .. base .. ".txt", "r")
  if not f then return nil end
  local text = f:read("a")
  f:close()
  return text
end

local function saveText(base, text)
  local f = io.open(historyDir .. "/" .. base .. ".txt", "w")
  if f then f:write(text); f:close() end
end

-- A recording that broke off part-way: keep what there is.
local function salvage(msg)
  if (hs.fs.attributes(wav, "size") or 0) > 32000 and fileRecording() then -- over a second
    prune()
    msg = msg .. "\nThe audio so far is in the menu bar icon."
  end
  reset(msg, 6)
end

local function sameWindow(a, b)
  return a and b and a:id() == b:id()
end

-- How much text a field holds, or nil if it can't be read. This is how a paste is checked.
local function textLength(el)
  if not el then return nil end
  local ok, n = pcall(function()
    local v = el:attributeValue("AXValue")
    if type(v) == "string" then return #v end
    return el:attributeValue("AXNumberOfCharacters")
  end)
  return ok and type(n) == "number" and n or nil
end

local PASTE_CHECK = 2   -- seconds to wait for the text to show up in the field
local FOCUS_WAIT  = 20  -- seconds to wait for a dialog that has taken the keyboard to go away

local function insert(text)
  local o = origin
  local here = { win = hs.window.focusedWindow(), el = focusedElement() }

  -- Never lose the text: leave it on the clipboard and say so.
  local function giveUp(why)
    hs.pasteboard.setContents(text)
    reset(why .. "\nYour dictation is on the clipboard: press ⌘V.", 8)
  end

  if not o or not o.app then return giveUp("Couldn't tell where you started.") end

  local function originIsFront()
    local f = hs.application.frontmostApplication()
    return f and f:pid() == o.app:pid()
  end

  -- A system dialog can hold the keyboard while the original app still counts as frontmost.
  -- True only when another process is known to have it.
  local function keyboardIsElsewhere()
    local el = focusedElement()
    local ok, pid = pcall(function() return el and el:pid() end)
    return ok and pid and pid ~= o.app:pid()
  end

  local function finish()
    if cfg.returnToCurrent and here.win and not sameWindow(here.win, o.win) then
      here.win:focus()
      if here.el then
        after(0.2, function()
          pcall(function() here.el:setAttributeValue("AXFocused", true) end)
        end)
      end
    end
    reset()
  end

  local function paste()
    if o.el then pcall(function() o.el:setAttributeValue("AXFocused", true) end) end
    after(0.1, function()
      if not originIsFront() or keyboardIsElsewhere() then
        return giveUp("Something else took the keyboard, so nothing was pasted.")
      end
      local field = focusedElement()
      local before = textLength(field)
      local saved = hs.pasteboard.readAllData()
      hs.pasteboard.setContents(text)
      local change = hs.pasteboard.changeCount()
      hs.eventtap.keyStroke({ "cmd" }, "v", 0)

      local function restore()
        -- unless something else was copied meanwhile
        if hs.pasteboard.changeCount() == change then hs.pasteboard.writeAllData(saved) end
        finish()
      end
      local waited = 0
      local function check()
        waited = waited + 0.1
        local now = textLength(field)
        if before and now and now ~= before then
          after(0.3, restore)
        elseif waited < PASTE_CHECK then
          after(0.1, check)
        elseif before and now then
          giveUp("The paste didn't reach " .. (o.app:name() or "the app") .. ".")
        else
          restore() -- this field can't be read, so there's no telling; the history has the text
        end
      end
      after(0.1, check)
    end)
  end

  -- Bring the original window forward and wait until its app is really frontmost and has the
  -- keyboard. Activation is asynchronous on recent macOS; pasting earlier lands in the wrong app.
  local function raise()
    if o.win then o.win:focus() else o.app:activate() end
  end
  raise()
  local waited, told = 0, false
  local function poll()
    waited = waited + 0.05
    local front = originIsFront()
    if front and not keyboardIsElsewhere() then
      after(0.1, paste)
    elseif waited >= (front and FOCUS_WAIT or 2) then
      giveUp("Couldn't return to " .. (o.app:name() or "the app") .. ".")
    else
      if front and waited > 1 and not told then
        told = true
        hs.alert.show("Another window has the keyboard. Close it and your dictation will be pasted.", 6)
      elseif not front and waited > 0.5 and math.fmod(waited, 0.5) < 0.05 then
        raise() -- nudge again
      end
      after(0.05, poll)
    end
  end
  after(0.05, poll)
end

-- Run whisper on a file, then call done(text) or failed(message).
local function runWhisper(path, done, failed)
  whisperTask = hs.task.new(cfg.whisper, function(code, out, err)
    if code ~= 0 then return failed("Transcription failed: " .. (err or ""):sub(1, 200)) end
    done(((out or "")
      :gsub("%[[^%]]*%]", "") -- drop [BLANK_AUDIO] and similar
      :gsub("%s+", " ")
      :gsub("^%s+", ""):gsub("%s+$", "")))
  end, { "-m", cfg.model, "-f", path, "-l", cfg.language, "-np" })
  if not whisperTask or not whisperTask:start() then failed("Couldn't start " .. cfg.whisper) end
end

local function transcribe()
  state = "transcribing"
  showIndicator("✍︎")
  local base = fileRecording()
  prune()
  runWhisper(base and (historyDir .. "/" .. base .. ".wav") or wav, function(text)
    if text == "" then
      if base then dropEntry(base) end
      return reset("No speech detected")
    end
    if base then saveText(base, text) end
    insert(text)
  end, function(msg)
    reset(msg .. (base and "\nThe audio is in the menu bar icon; click it to try again." or ""), 6)
  end)
end

-- Menu: click a dictation to copy it. One without text (its transcription failed) is
-- transcribed first.
local function copyEntry(base)
  local text = readText(base)
  if text then
    hs.pasteboard.setContents(text)
    return hs.alert.show("Dictation copied", 1.5)
  end
  if state ~= "idle" then return hs.alert.show("dictate-around is busy; try again in a moment", 2) end
  state = "transcribing"
  showIndicator("✍︎")
  runWhisper(historyDir .. "/" .. base .. ".wav", function(result)
    if result == "" then return reset("No speech detected") end
    saveText(base, result)
    hs.pasteboard.setContents(result)
    reset("Dictation copied", 1.5)
  end, function(msg) reset(msg, 6) end)
end

local function preview(text)
  local cut = utf8.len(text) and utf8.offset(text, 56)
  return cut and cut <= #text and text:sub(1, cut - 1) .. "…" or text
end

local function buildMenu()
  local items = {}
  for i, base in ipairs(historyBases()) do
    if i > cfg.history then break end
    local date, h, m = base:match("^(.-)_(%d%d)(%d%d)")
    local when = h .. ":" .. m
    if date ~= os.date("%Y-%m-%d") then when = date .. " " .. when end
    local size = hs.fs.attributes(historyDir .. "/" .. base .. ".wav", "size")
    if size then -- 16 kHz, mono, 16-bit
      local secs = math.floor(size / 32000 + 0.5)
      when = string.format("%s  (%d:%02d)", when, secs // 60, secs % 60)
    end
    local text = readText(base)
    table.insert(items, { title = when .. "  " .. (text and preview(text) or "Not transcribed: click to try again"),
                          tooltip = text, fn = function() copyEntry(base) end })
  end
  if #items == 0 then
    return { { title = cfg.history < 1 and "History is off" or "No dictations yet", disabled = true } }
  end
  table.insert(items, 1, { title = "Click to copy", disabled = true })
  table.insert(items, { title = "-" })
  table.insert(items, { title = "Show Files in Finder", fn = function()
    hs.task.new("/usr/bin/open", nil, { historyDir }):start()
  end })
  return items
end

if menu then menu:setMenu(buildMenu) end
hideIndicator()

local function startRecording()
  local mic = micName()
  if not mic then return reset("dictate-around: no input device found") end
  os.remove(wav)
  state = "starting"
  recTask = hs.task.new(cfg.ffmpeg, function(_, _, err)
    if state == "stopping" then
      transcribe() -- ffmpeg exits 255 on SIGINT; the file is complete
    elseif state == "starting" or state == "recording" then
      salvage("Recording failed (is \"" .. mic .. "\" connected?)\n" .. (err or ""):sub(-200))
    end
  end, { "-hide_banner", "-loglevel", "error", "-y",
         "-f", "avfoundation", "-probesize", "32", "-analyzeduration", "1",
         "-thread_queue_size", "512", "-i", ":" .. mic,
         "-ac", "1", "-ar", "16000", "-flush_packets", "1", wav })
  if not recTask:start() then return reset("dictate-around: couldn't start ffmpeg") end
  origin = {
    app = hs.application.frontmostApplication(),
    win = hs.window.focusedWindow(),
    el  = focusedElement(),
  }
  showIndicator("⌛")
  local task = recTask
  local ready
  ready = hs.timer.doEvery(0.03, function()
    if recTask ~= task or state ~= "starting" then ready:stop(); return end
    -- A flushed WAV larger than its header contains captured microphone samples.
    if (hs.fs.attributes(wav, "size") or 0) <= 128 then return end
    ready:stop()
    state = "recording"
    showIndicator("🎙")
    hs.sound.getByName("Tink"):play()
    after(0.25, function()
      if recTask == task and state == "recording" then duck() end
    end)
  end)
end

local function stopRecording()
  state = "stopping"
  unduck()
  hs.sound.getByName("Pop"):play()
  recTask:interrupt() -- SIGINT lets ffmpeg finish writing the file
end

-- The warm helper owns the mic between takes. A marker opens the WAV on the next
-- audio block. Removing it closes the WAV before Whisper starts.
local warmTask, marker, warmReady, warmMic
local helper = HOME .. "/.hammerspoon/dictate-around-capture.py"

local function arm()
  local mic = micName()
  if not mic or warmTask then return end
  marker = os.tmpname()
  os.remove(marker)
  warmReady, warmMic = false, mic
  warmTask = hs.task.new("/usr/bin/python3", function(code)
    warmTask, warmReady = nil, false
    os.remove(marker)
    if state == "stopping" and code == 0 then transcribe()
    elseif state == "recording" or state == "starting" or state == "stopping" then
      salvage("Microphone stream interrupted: " .. mic)
    end
  end, function(_, out)
    if out and out:find("ready", 1, true) then
      warmReady = true
      if state == "starting" then
        state = "recording"
        showIndicator("🎙")
        hs.sound.getByName("Tink"):play()
        duck()
      end
    end
    return true
  end, { helper, HOME .. "/.local/share/dictate-around/dictate-around-mic", mic, marker, wav })
  if not warmTask:start() then warmTask = nil end
end

local function startNative()
  if not warmTask then arm() end
  if not warmTask then return reset("Couldn't open the microphone") end
  os.remove(wav)
  local file = io.open(marker, "w")
  if not file then
    warmTask:terminate()
    return reset("Couldn't start the recording")
  end
  file:close()
  state = warmReady and "recording" or "starting"
  origin = { app = hs.application.frontmostApplication(), win = hs.window.focusedWindow(),
             el = focusedElement() }
  showIndicator(warmReady and "🎙" or "⌛")
  if warmReady then hs.sound.getByName("Tink"):play(); duck() end
end

local function toggle()
  if cfg.warmMic or cfg.nativeMic then
    if state == "idle" then startNative()
    elseif state == "recording" or state == "starting" then
      state = "stopping"
      local file = io.open(marker, "a")
      if file then file:write("stop"); file:close() else warmTask:terminate() end
      unduck()
      hs.sound.getByName("Pop"):play()
    end
    return
  end
  if state == "idle" then startRecording()
  elseif state == "starting" or state == "recording" then stopRecording()
  end -- taps while stopping or transcribing are ignored
end

-- Hotkey. Two forms:
--   "double-<modifier>"  two clean taps of a modifier, nothing else pressed in between:
--                        fn, cmd, alt (option), ctrl, shift, or a side: leftcmd, rightcmd,
--                        leftalt, rightalt, leftctrl, rightctrl, leftshift, rightshift
--   "<mods>+<key>"       a key combination, pressed once to start and again to stop:
--                        "ctrl+alt+d", "cmd+shift+space", "f13"
local MODS = {
  fn    = { flag = "fn" },
  cmd   = { flag = "cmd" },   leftcmd   = { flag = "cmd",   code = 55 }, rightcmd   = { flag = "cmd",   code = 54 },
  alt   = { flag = "alt" },   leftalt   = { flag = "alt",   code = 58 }, rightalt   = { flag = "alt",   code = 61 },
  ctrl  = { flag = "ctrl" },  leftctrl  = { flag = "ctrl",  code = 59 }, rightctrl  = { flag = "ctrl",  code = 62 },
  shift = { flag = "shift" }, leftshift = { flag = "shift", code = 56 }, rightshift = { flag = "shift", code = 60 },
}
local ALIASES = { option = "alt", opt = "alt", command = "cmd", control = "ctrl", globe = "fn",
                  leftoption = "leftalt", rightoption = "rightalt", leftcommand = "leftcmd",
                  rightcommand = "rightcmd", leftcontrol = "leftctrl", rightcontrol = "rightctrl" }
local FLAGS = { "fn", "cmd", "alt", "ctrl", "shift" }

local function norm(word)
  word = word:lower():gsub("%s+", ""):gsub("[-_]", "")
  return ALIASES[word] or word
end

local function doubleTapWatcher(target)
  local types = hs.eventtap.event.types
  local down, dirty, downAt, lastTap = false, false, 0, 0
  local function othersHeld(f)
    for _, name in ipairs(FLAGS) do
      if name ~= target.flag and f[name] then return true end
    end
    return false
  end
  return hs.eventtap.new({ types.flagsChanged, types.keyDown }, function(e)
    if e:getType() == types.keyDown then
      if e:getKeyCode() == 179 then return false end -- the Globe key event macOS sends on Fn release
      if down then dirty = true end
      lastTap = 0
      return false
    end
    local f, code = e:getFlags(), e:getKeyCode()
    local now = hs.timer.secondsSinceEpoch()
    local isTarget = not target.code or code == target.code
    if f[target.flag] and not down and isTarget then
      down, downAt, dirty = true, now, othersHeld(f)
    elseif not f[target.flag] and down then
      down = false
      if not dirty and isTarget and now - downAt <= cfg.tapMax then
        if now - lastTap <= cfg.doubleTapWindow then
          lastTap = 0
          after(0, toggle)
        else
          lastTap = now
        end
      else
        lastTap = 0
      end
    elseif down and (othersHeld(f) or not isTarget) then
      dirty = true
    else
      lastTap = 0 -- some other modifier was used between the taps
    end
    return false
  end)
end

local function bindHotkey(spec)
  spec = (spec or "double-fn"):gsub("^%s+", ""):gsub("%s+$", "")
  local double = spec:lower():match("^double[-_ ]?(.+)$")
  if double then
    local target = MODS[norm(double)]
    if not target then return nil, "unknown modifier \"" .. double .. "\"" end
    local w = doubleTapWatcher(target)
    w:start()
    return w
  end
  local parts = {}
  for part in spec:gmatch("[^+]+") do table.insert(parts, part) end
  local key = table.remove(parts)
  if not key or key == "" then return nil, "no key in \"" .. spec .. "\"" end
  local mods = {}
  for _, m in ipairs(parts) do
    local n = norm(m)
    if not MODS[n] or MODS[n].code then return nil, "unknown modifier \"" .. m .. "\"" end
    table.insert(mods, MODS[n].flag)
  end
  local ok, hk = pcall(hs.hotkey.bind, mods, key:lower(), toggle)
  if not ok or not hk then return nil, "can't bind \"" .. spec .. "\"" end
  return hk
end

local bindError
M.tap, bindError = bindHotkey(cfg.hotkey)

if cfg.warmMic and M.tap then
  arm()
  M.rearm = hs.timer.doEvery(1, function()
    if state ~= "idle" and state ~= "transcribing" then return end
    if warmTask and micName() ~= warmMic then warmTask:terminate()
    elseif not warmTask then arm() end
  end)
end

-- One-line health report, for `install.sh --status`.
function M.status()
  local listening = false
  if M.tap then
    -- an eventtap reports isEnabled(); a bound hs.hotkey is live as long as it exists
    if M.tap.isEnabled then listening = M.tap:isEnabled() else listening = true end
  end
  return string.format("listening=%s hotkey=%s accessibility=%s state=%s mic=%s model=%s duck=%s warmMic=%s history=%d/%d",
    tostring(listening), bindError and ("ERROR " .. bindError) or cfg.hotkey,
    tostring(hs.accessibilityState()), state,
    tostring(micName()), hs.fs.attributes(cfg.model) and "ok" or "missing",
    tostring(cfg.duck) .. ((tostring(cfg.duck) ~= "off" and not hs.fs.attributes(cfg.duckHelper)) and " (helper not built)" or ""), cfg.warmMic and (warmReady and "ready" or "warming") or "off",
    #historyBases(), cfg.history)
end

if bindError then
  hs.alert.show("dictate-around: hotkey " .. bindError .. " — check " .. M.configPath, 6)
else
  hs.alert.show("dictate-around ready (" .. cfg.hotkey .. ")", 1.5)
end

return M
