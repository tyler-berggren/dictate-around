-- dictate-around — dictate into one text field while you click and navigate anywhere else.
--
-- A Hammerspoon module, installed by install.sh. https://github.com/tyler-berggren/dictate-around
--
--   hotkey          remember the focused text field, start recording from the configured mic
--   (move around)   click, scroll, switch apps; nothing is typed while you talk
--   hotkey again    stop, transcribe on this Mac with whisper.cpp, paste into the field
--                   where you started, restore the clipboard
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
local wav = (os.getenv("TMPDIR") or "/tmp/") .. "dictate-around.wav"
local state = "idle"   -- idle | starting | recording | stopping | transcribing
local origin = nil     -- { app, win, el } captured when recording starts
local recTask, indicator = nil, nil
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

local function showIndicator(title)
  if not indicator then indicator = hs.menubar.new() end
  indicator:setTitle(title)
end

local function hideIndicator()
  if indicator then indicator:delete(); indicator = nil end
end

local function reset(msg)
  unduck()
  state, origin, recTask = "idle", nil, nil
  hideIndicator()
  if msg then hs.alert.show(msg, 3) end
end

local function sameWindow(a, b)
  return a and b and a:id() == b:id()
end

local function insert(text)
  local o = origin
  local here = { win = hs.window.focusedWindow(), el = focusedElement() }

  local function originIsFront()
    local f = hs.application.frontmostApplication()
    return f and f:pid() == o.app:pid()
  end

  local function finish()
    if cfg.returnToCurrent and here.win and not sameWindow(here.win, o.win) then
      here.win:focus()
      if here.el then
        hs.timer.doAfter(0.2, function()
          pcall(function() here.el:setAttributeValue("AXFocused", true) end)
        end)
      end
    end
    reset()
  end

  local function paste()
    if o.el then pcall(function() o.el:setAttributeValue("AXFocused", true) end) end
    hs.timer.doAfter(0.1, function()
      local saved = hs.pasteboard.readAllData()
      hs.pasteboard.setContents(text)
      hs.eventtap.keyStroke({ "cmd" }, "v", 0)
      hs.timer.doAfter(0.4, function()
        hs.pasteboard.writeAllData(saved)
        finish()
      end)
    end)
  end

  -- Bring the original window forward and wait (up to 2s) until its app is really frontmost.
  -- Activation is asynchronous on recent macOS; pasting earlier lands in the wrong app.
  if o.win then o.win:focus() else o.app:activate() end
  local waited = 0
  local poll
  poll = hs.timer.doEvery(0.05, function()
    waited = waited + 0.05
    if originIsFront() then
      poll:stop()
      hs.timer.doAfter(0.1, paste)
    elseif waited >= 2 then
      poll:stop()
      hs.pasteboard.setContents(text)
      reset("Couldn't return to " .. o.app:name() .. " — text is on your clipboard")
    elseif o.win and waited > 0.5 and math.fmod(waited, 0.5) < 0.05 then
      o.win:focus() -- nudge again
    end
  end)
end

local function transcribe()
  state = "transcribing"
  showIndicator("✍︎")
  hs.task.new(cfg.whisper, function(code, out, err)
    if code ~= 0 then return reset("Transcription failed: " .. (err or ""):sub(1, 200)) end
    local text = (out or "")
      :gsub("%[[^%]]*%]", "") -- drop [BLANK_AUDIO] and similar
      :gsub("%s+", " ")
      :gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return reset("No speech detected") end
    insert(text)
  end, { "-m", cfg.model, "-f", wav, "-l", cfg.language, "-np" }):start()
end

local function startRecording()
  local mic = micName()
  if not mic then return reset("dictate-around: no input device found") end
  os.remove(wav)
  state = "starting"
  recTask = hs.task.new(cfg.ffmpeg, function(_, _, err)
    if state == "stopping" then
      transcribe() -- ffmpeg exits 255 on SIGINT; the file is complete
    elseif state == "starting" or state == "recording" then
      reset("Recording failed (is \"" .. mic .. "\" connected?)\n" .. (err or ""):sub(-200))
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
    hs.timer.doAfter(0.25, function()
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
      reset("Microphone stream interrupted: " .. mic)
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
          hs.timer.doAfter(0, toggle)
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
  return string.format("listening=%s hotkey=%s accessibility=%s state=%s mic=%s model=%s duck=%s warmMic=%s",
    tostring(listening), bindError and ("ERROR " .. bindError) or cfg.hotkey,
    tostring(hs.accessibilityState()), state,
    tostring(micName()), hs.fs.attributes(cfg.model) and "ok" or "missing",
    tostring(cfg.duck) .. ((tostring(cfg.duck) ~= "off" and not hs.fs.attributes(cfg.duckHelper)) and " (helper not built)" or ""), cfg.warmMic and (warmReady and "ready" or "warming") or "off")
end

if bindError then
  hs.alert.show("dictate-around: hotkey " .. bindError .. " — check " .. M.configPath, 6)
else
  hs.alert.show("dictate-around ready (" .. cfg.hotkey .. ")", 1.5)
end

return M
