-- lua5.1 tests/run.lua (from the repo root)
-- Uses fake speech and a fake VLC, so no movies needed.

local ROOT = SUBSYNC_ROOT or "."
local passed, failed = 0, 0

local function check(name, ok, info)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    print("FAIL  " .. name .. (info ~= nil and "  (" .. tostring(info) .. ")" or ""))
  end
end

-- so one crash doesn't stop the rest
local function test(name, body)
  local ok, err = pcall(body)
  if not ok then check(name, false, err) end
end

local function write(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

-- own generator so every machine gets the same numbers
local seed
local function random(lo, hi)
  seed = (seed * 16807) % 2147483647
  return lo + (hi - lo) * seed / 2147483647
end

----------------------------------------------------------------------
-- Loading
----------------------------------------------------------------------

test("loads without standard libraries", function()
  -- VLC does this before anything else, and silently skips the file if it fails
  local chunk, bare = assert(loadfile(ROOT .. "/subsync.lua")), {}
  setfenv(chunk, bare)
  chunk()
  check("descriptor in a bare state", bare.descriptor().title == "SubSync")
end)

dofile(ROOT .. "/subsync.lua")
local M = SubSync

----------------------------------------------------------------------
-- Subtitle files
----------------------------------------------------------------------

local function same(_, t) return t end
local function later(_, t) return t + 1 end

test("srt", function()
  local text = "1\r\n00:00:01,000 --> 00:00:02,500\r\n[door slams]\r\n\r\n"
    .. "2\r\n01:00:03,000 --> 01:00:04,000\r\n<i>Hi --> there</i>\r\n\r\n"
    .. "3\r\n01:00:05,000 --> 01:00:06,000\r\n\226\153\170 la la \226\153\170\r\n"
  local cues, kind = M.parse(text)
  check("srt: number of cues", #cues == 3, #cues)
  check("srt: times", cues[1].to == 2.5 and cues[2].from == 3603)
  check("srt: sounds and lyrics are not speech",
    not cues[1].spoken and cues[2].spoken and not cues[3].spoken)
  check("srt: unchanged when nothing moves", M.retime(text, kind, same) == text)
  check("srt: only times change",
    M.retime(text, kind, later) == (text:gsub(":0(%d),(%d%d%d)", function(s, ms)
      return ":0" .. (s + 1) .. "," .. ms
    end)))
  check("srt: never before zero",
    M.retime(text, kind, function(_, t) return t - 9 end):find("00:00:00,000 --> 00:00:00,000", 1, true))
end)

test("vtt", function()
  local text = "WEBVTT\n\n00:01.500 --> 00:04.000 align:start\nHello\n\n59:59.500 --> 01:00:01.000\nBye\n"
  local cues, kind = M.parse(text)
  check("vtt: times without hours", #cues == 2 and cues[1].from == 1.5 and cues[2].to == 3601)
  check("vtt: hours appear when needed",
    M.retime(text, kind, later):find("01:00:00.500 --> 01:00:02.000", 1, true))
  check("vtt: settings are kept",
    M.retime(text, kind, later):find("00:02.500 --> 00:05.000 align:start", 1, true))
end)

test("ass", function()
  local text = "[Script Info]\nTitle: x\n\n[Events]\n"
    .. "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
    .. "Dialogue: 0,0:00:01.00,0:00:02.50,Default,,0,0,0,,{\\an8}Hello, you\n"
    .. "Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,{\\p1}\n"
  local cues, kind = M.parse(text)
  check("ass: detected", kind == "ass" and #cues == 2)
  check("ass: styling alone is not speech", cues[1].spoken and not cues[2].spoken)
  check("ass: retimed", M.retime(text, kind, later):find("Dialogue: 0,0:00:02.00,0:00:03.50,Default", 1, true))
  check("ass: unchanged when nothing moves", M.retime(text, kind, same) == text)
end)

test("utf-16", function()
  local path = os.tmpname()
  local data = "\255\254" .. ("1\n00:00:01,000 --> 00:00:02,000\nHi "):gsub(".", "%0\0")
  write(path, data .. "\233\0" .. "\60\216\181\223")         -- é and a music emoji
  local text = M.read_text(path)
  os.remove(path)
  check("utf-16: becomes utf-8", text:sub(-6) == "\195\169\240\159\142\181")
  check("utf-16: readable", #M.parse(text) == 1)
end)

----------------------------------------------------------------------
-- Audio
----------------------------------------------------------------------

test("wav", function()
  local function little(v, bytes)
    local s = ""
    for _ = 1, bytes do s, v = s .. string.char(v % 256), math.floor(v / 256) end
    return s
  end
  for _, rate in ipairs({ 48000, 44100, 22050 }) do
    -- 1 s silence, 1 s noise, 1 s silence
    seed = 1
    local out = {}
    for i = 1, 3 * rate do
      out[i] = little(i > rate and i <= 2 * rate and math.floor(random(0, 65535)) or 0, 2)
    end
    local path = os.tmpname()
    write(path, "RIFF" .. little(0, 4) .. "WAVEfmt " .. little(16, 4) .. little(1, 2) .. little(1, 2)
      .. little(rate, 4) .. little(rate * 2, 4) .. little(2, 2) .. little(16, 2)
      .. "data" .. little(0, 4) .. table.concat(out))
    local f = io.open(path, "rb")
    local env, n = M.read_wav(f)
    f:close()
    os.remove(path)
    check("wav " .. rate .. ": length", n >= 299 and n <= 300, n)
    check("wav " .. rate .. ": loud and quiet", env[50] == 0 and env[150] > 5000 and env[250] == 0)
  end
  local path = os.tmpname()
  write(path, "not a wav file, but long enough")
  local f = io.open(path, "rb")
  check("wav: rejects other files", M.read_wav(f) == nil)
  f:close()
  os.remove(path)
end)

----------------------------------------------------------------------
-- Matching
----------------------------------------------------------------------

-- fake movie: dialogue over background noise, plus some loud music
local function movie(number, lines)
  seed = number
  local cues, t = {}, 20
  for i = 1, lines do
    local length = random(0.8, 4)
    cues[i] = { from = t, to = t + length, spoken = true }
    t = t + length + (random(0, 1) < 0.1 and random(8, 40) or random(0.1, 4))
  end
  local env, n = {}, math.floor((t + 30) * M.FPS)
  for i = 1, n do env[i] = random(50, 400) end
  for _ = 1, lines / 10 do
    local from = math.floor(random(1, n - 1500))
    for i = from, from + math.floor(random(200, 1500)) do env[i] = env[i] + random(200, 1500) end
  end
  for _, c in ipairs(cues) do
    for i = math.floor(c.from * M.FPS), math.floor((c.to - 0.3) * M.FPS) do
      env[i] = env[i] + random(0, 2500)
    end
  end
  return cues, env, n
end

local function moved(cues, map)
  local out = {}
  for i, c in ipairs(cues) do out[i] = { from = map(c.from), to = map(c.to), spoken = c.spoken } end
  return out
end

local truth, env, n = movie(7, 400)
local audio = M.prepare(env, n)
local middle, film = truth[200].from, 24000 / 1001

local function recovers(name, map, allowed)
  test(name, function()
    local cues = moved(truth, map)
    local result, why, score = M.align(cues, audio)
    if not result then return check(name, false, why .. " " .. tostring(score)) end
    local off = 0
    for i, c in ipairs(cues) do
      if math.abs(M.corrected(result, c.from, c.from) - truth[i].from) > 0.3 then off = off + 1 end
    end
    check(name, off <= (allowed or 0), off .. " lines are off")
  end)
end

recovers("already in sync", function(t) return t end)
recovers("3.7 s late", function(t) return t + 3.7 end)
recovers("47 s early", function(t) return t - 47 end)
recovers("350 s late", function(t) return t + 350 end)
recovers("made for 25 fps", function(t) return t * film / 25 + 1.2 end)
recovers("made for 24 fps", function(t) return t * film / 24 - 2 end)
recovers("made for 23.976 fps, played at 25", function(t) return t * 25 / film end)
recovers("different cut", function(t) return t > middle and t + 12 or t end, 8)
recovers("different cut, very late", function(t) return t > middle and t + 340 or t + 295 end, 8)
recovers("different cut, very early", function(t) return t > middle and t - 340 or t - 295 end, 8)

recovers("lots of cuts", function(t)
  for i, c in ipairs({ 0.2, 0.4, 0.6, 0.8 }) do
    if t < 2 * middle * c then return t + ({ 3, 20, 14, 60 })[i] end
  end
  return t + 45
end, 8)

-- a line of the subtitle and where it ended up
local function off(result, cues, truth, allowed)
  local wrong, unmarked = 0, 0
  for i, c in ipairs(cues) do
    local unsure
    for _, s in ipairs(result.sections) do
      if c.from >= s.from then unsure = s.unsure end
    end
    if truth[i] and math.abs(M.corrected(result, c.from, c.from) - truth[i]) > 0.3 then
      wrong = wrong + 1
      if not unsure then unmarked = unmarked + 1 end
    end
  end
  return wrong, unmarked
end

test("scene that is not in the movie", function()
  -- lines 200 to 229 come from somewhere else, everything after that is late
  local cues, right, other = {}, {}, (movie(50, 30))
  local start = truth[200].to + 1
  local length = other[30].to + 2
  for i = 1, 200 do cues[i], right[i] = truth[i], truth[i].from end
  for _, c in ipairs(other) do
    cues[#cues + 1] = { from = start + c.from, to = start + c.to, spoken = true }
  end
  for i = 201, #truth do
    cues[#cues + 1] = { from = truth[i].from + length, to = truth[i].to + length, spoken = true }
    right[#cues] = truth[i].from
  end
  local result = assert(M.align(cues, audio))
  local wrong = off(result, cues, right)
  check("scene that is not in the movie", wrong <= 4, wrong .. " lines are off")
  local spots = M.doubts(result, cues)
  check("scene that is not in the movie: warns once", #spots == 1, #spots)
end)

test("door slams next to a cut", function()
  local cues, right = {}, {}
  local function put(from, to, spoken, late)
    cues[#cues + 1] = { from = from + late, to = to + late, spoken = spoken }
    right[#cues] = from
  end
  for i, c in ipairs(truth) do
    if i == 201 then put(c.from - 0.5, c.from - 0.1, false, 12) end
    put(c.from, c.to, true, i > 200 and 12 or 0)
    if i == 200 then put(c.to + 0.1, c.to + 0.5, false, 0) end
  end
  local result = assert(M.align(cues, audio))
  for i = 201, 202 do
    local t = M.corrected(result, cues[i].from, cues[i].from)
    check("door slam on the right side of the cut, " .. i, math.abs(t - right[i]) < 0.3, t - right[i])
  end
end)

-- An action movie did this to the first version: the battles drown out the
-- dialogue, and it took that for a different cut and moved 40% of the lines.
test("noisy ending", function()
  for _, number in ipairs({ 11, 12, 15 }) do
    local cues, env, n = movie(number, 400)
    local i = math.floor(cues[260].from * M.FPS)
    while i < n do
      local stop, loud = math.min(n, i + math.floor(random(100, 1200))), random(0, 1) < 0.5 and 3000 or 300
      for j = i, stop do env[j] = random(50, 400) + random(0, loud) end
      i = stop + 1
    end
    local result = M.align(cues, M.prepare(env, n))
    local same = result ~= nil
    for _, s in ipairs(result and result.sections or {}) do same = same and math.abs(s.shift) < 0.35 end
    check("noisy ending " .. number .. " stays in one piece", same)
  end
end)

-- a cut in the middle of 10 minutes where nothing can be heard
test("unsure part", function()
  local cues, env, n = movie(21, 400)
  local from, to = cues[180].from, cues[260].to
  for i = math.floor(from * M.FPS), math.floor(to * M.FPS) do env[i] = 200 end
  local right = {}
  for i, c in ipairs(cues) do
    right[i] = c.from
    if i > 220 then cues[i] = { from = c.from + 25, to = c.to + 25, spoken = true } end
  end
  local result = assert(M.align(cues, M.prepare(env, n)))
  local _, unmarked = off(result, cues, right)
  check("unsure part: wrong lines are marked", unmarked <= 4, unmarked)
  local spots = M.doubts(result, cues)
  check("unsure part: found once", #spots == 1, #spots)
  check("unsure part: in the right place",
    spots[1] and spots[1].from > from - 60 and spots[1].from < cues[221].from - 25
    and spots[1].to > cues[220].from - 60 and spots[1].to < to + 60)
end)

test("wrong movie", function()
  for number = 100, 102 do
    local result, why = M.align((movie(number, 400)), audio)
    check("wrong movie " .. number .. " is refused", not result and why == "no_match", why)
  end
end)

test("silent movie", function()
  local quiet = {}
  for i = 1, n do quiet[i] = 0 end
  local result, why = M.align(truth, M.prepare(quiet, n))
  check("silent movie is refused", not result and why == "no_match", why)
end)

-- part 1 of 2 with the subtitle for both, or a file that starts late
test("part of the movie is missing", function()
  local function stays(name, audio, late)
    local result, why, score = M.align(truth, audio)
    if not result then return check(name, false, why .. " " .. tostring(score)) end
    check(name, #result.sections == 1 and math.abs(result.sections[1].shift + late) < 0.3,
      #result.sections .. " sections, " .. result.sections[1].shift)
    check(name .. ": no warning", #M.doubts(result, truth) == 0)
  end
  stays("only the first 60 lines", M.prepare(env, math.floor(truth[60].to * M.FPS)), 0)
  stays("only the first 200 lines", M.prepare(env, math.floor(truth[200].to * M.FPS)), 0)
  local late, rest = 200, {}
  for i = late * M.FPS + 1, n do rest[#rest + 1] = env[i] end
  stays("starts late", M.prepare(rest, #rest), late)
end)

test("doubts", function()
  local result = { ratio = 1, sections = {
    { from = -math.huge, shift = 0 }, { from = 100, shift = 0, unsure = true },
    { from = 120, shift = 10, unsure = true }, { from = 140, shift = 10 }, { from = 300, shift = 10, unsure = true },
    { from = 320, shift = 10 }, { from = 500, shift = 10, unsure = true },
  } }
  local cues = {}
  for i = 1, 60 do cues[i] = { from = i * 10, to = i * 10 + 5, spoken = true } end
  local spots = M.doubts(result, cues)
  check("doubts: neighbors are joined, two lines are ignored", #spots == 2, #spots)
  check("doubts: times are the movie's",
    spots[1].from == 100 and spots[1].to == 145 and spots[2].from == 510 and spots[2].to == 615)
end)

test("too few lines", function()
  local result, why = M.align((movie(3, 10)), audio)
  check("too few lines are refused", not result and why == "few_cues", why)
end)

----------------------------------------------------------------------
-- The whole thing, from clicking Sync to the saved file
----------------------------------------------------------------------

test("extension", function()
  local dir = os.tmpname()
  os.remove(dir)
  dir = dir .. " it's a test/"                 -- spaces and quotes on purpose
  os.execute('mkdir -p "' .. dir .. '"')

  local function srt(cues)
    local out = {}
    local function stamp(t)
      local ms = math.floor(t * 1000 + 0.5)
      return string.format("%02d:%02d:%02d,%03d", math.floor(ms / 3600000),
        math.floor(ms / 60000) % 60, math.floor(ms / 1000) % 60, ms % 1000)
    end
    for i, c in ipairs(cues) do
      out[i] = i .. "\n" .. stamp(c.from) .. " --> " .. stamp(c.to) .. "\nLine " .. i .. "!\n"
    end
    return table.concat(out, "\n")
  end
  local curve = {}
  for i = 1, n do
    local v = math.floor(env[i])
    curve[i] = string.char(v % 256, math.floor(v / 256))
  end
  write(dir .. "audio", table.concat(curve))

  local good, bad = dir .. "Some.Movie.2020.en.srt", dir .. "Other.srt"
  local original, unrelated = srt(moved(truth, function(t) return t + 5 end)), srt((movie(100, 400)))
  write(good, original)
  write(bad, unrelated)

  -- fake VLC
  local options, choice, message, lines, loaded, command = {}, 1, nil, 0, nil, nil
  local label = { set_text = function(_, text)
    lines = select(2, text:gsub("<br>", "")) + 1
    message = text:gsub("<br>", " "):gsub("&nbsp;", "")
  end }
  local function nothing() end
  vlc = {
    keep_alive = nothing,
    msg = { err = nothing },
    config = { datadir = function() return "/nowhere/share" end, userdatadir = function() return "/nowhere" end },
    strings = {
      make_path = function() return dir .. "Some.Movie.2020.mkv" end,
      make_uri = function(path) return "file://" .. path end,
    },
    net = { stat = function() return { modification_time = 1 } end },
    io = { readdir = function(path)
      return path == dir and { "Other.srt", "Some.Movie.2020.en.srt", "Some.Movie.2020.mkv", ".hidden.srt" } or nil
    end },
    input = {
      item = function()
        return { uri = function() return "file:///movie" end, duration = function() return n / M.FPS end }
      end,
      add_subtitle = function(path) loaded = path end,
    },
    dialog = function()
      return {
        add_label = function() return label end,
        add_button = nothing, show = nothing, update = nothing, delete = nothing,
        add_dropdown = function()
          return {
            clear = function() options = {} end,
            add_value = function(_, text) options[#options + 1] = text end,
            get_value = function() return choice end,
          }
        end,
      }
    end,
  }
  local open, popen = io.open, io.popen
  io.open = function(path, mode)               -- pretend ffmpeg is there
    return open(path:match("^/usr/bin/ffmpeg$") and dir .. "audio" or path, mode)
  end
  io.popen = function(line)
    command = line
    return open(dir .. "audio", "rb")
  end

  local ok, err = pcall(function()
    activate()
    check("list: best match first", #options == 2 and options[1] == "Some.Movie.2020.en.srt", table.concat(options, ", "))

    sync()
    check("sync: says what it did", message:find("moved 5.%d s earlier") or message:find("moved 4.9 s earlier"), message)
    check("sync: loads the result", loaded == good)
    check("sync: keeps the original", read(good .. ".unsynced") == original)
    local fixed = M.parse(read(good))
    check("sync: the file is right", #fixed == 400 and math.abs(fixed[9].from - truth[9].from) < 0.3)
    check("sync: quotes in the path are escaped", command:find("it'\\''s a test", 1, true), command)

    check("sync: nothing to warn about", not message:find("Not sure"), message)

    sync()
    check("sync again: nothing to do", message:find("Already in sync"), message)
    check("sync again: no second backup", not read(good .. ".unsynced2"))

    undo_sync()
    check("undo: the original is back", read(good) == original)
    check("undo: the backup is gone", not read(good .. ".unsynced"))
    undo_sync()
    check("undo: only once", message:find("Nothing to undo"), message)

    choice = 2
    sync()
    check("wrong subtitle: says so", message:find("does not fit"), message)
    check("wrong subtitle: file untouched", read(bad) == unrelated and not read(bad .. ".unsynced"))

    -- pretend the matching came back with the worst that can happen
    local align, longest = M.align, 0
    choice = 1
    for parts = 1, 9 do
      M.align = function(cues)
        local sections = {}
        for i = 1, 2 * parts do
          sections[i] = { from = cues[20 * i - 19].from, shift = -299.9 + 60 * math.floor(i / 2), unsure = i % 2 == 0 }
        end
        sections[1].from = -math.huge
        return { ratio = 24 / 25, score = 9, sections = sections }
      end
      sync()
      if parts == 1 then
        check("unsure: says where", message:find("Not sure about %d+:%d%d%-%d+:%d%d, have a look there"), message)
      end
      longest = math.max(longest, lines)
      undo_sync()
    end
    check("messages fit in the window", longest <= 4, longest)

    local unsure, shift = false, 7
    M.align = function()
      return { ratio = 1, score = 9, sections = { { from = -math.huge, shift = shift, unsure = unsure } } }
    end
    sync()
    sync()
    check("synced twice: only one backup", not read(good .. ".unsynced2"))
    undo_sync()
    check("synced twice: undo gives back the original", read(good) == original)
    unsure, shift = true, 0
    sync()
    check("already in sync, but unsure", message:find("Already in sync") and message:find("Not sure"), message)
    M.align = align

    vlc.input.item = function() return nil end
    refresh()
    check("no movie: says so", message:find("Open a movie first"), message)
    deactivate()
  end)
  io.open, io.popen = open, popen
  for _, name in ipairs({ "audio", "Some.Movie.2020.en.srt", "Other.srt" }) do os.remove(dir .. name) end
  os.remove(dir)
  if not ok then error(err, 0) end
end)

print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
