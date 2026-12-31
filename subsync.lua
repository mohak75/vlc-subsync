--[[
  SubSync: syncs a subtitle file to the movie's audio, from inside VLC.
  https://github.com/mohak75/vlc-subsync
  Copyright (c) 2026 mohak75, MIT license

  Gets a loudness curve out of the audio (100 values a second, voice range
  only), works out for every line where in the movie it could be, then finds the
  delays and frame rate that suit all of them together and rewrites the
  timestamps.
]]

SubSync = {}
local M = SubSync

-- VLC loads this once without the standard libraries just to read descriptor(),
-- so math and string can be nil up here.
local math, string = math or {}, string or {}
local floor, log, exp, sqrt, abs = math.floor, math.log, math.exp, math.sqrt, math.abs
local byte = string.byte

M.FPS = 100              -- loudness values per second
M.MAX_SHIFT = 360        -- seconds
M.MIN_CUES = 20          -- not enough to go on below this
M.MIN_SCORE = 1          -- wrong movies stay below 0, right ones usually get over 5
M.MAX_DOUBT = 0.15       -- warn about lines that are elsewhere or nowhere with this chance
M.MIN_MARGIN = 5         -- and about sections that don't beat other delays by this (log)

-- frame rate mismatches
M.RATIOS = {
  1, 24 / (24000 / 1001), (24000 / 1001) / 24,
  25 / (24000 / 1001), (24000 / 1001) / 25, 25 / 24, 24 / 25,
}

local function no_tick() end

----------------------------------------------------------------------
-- Subtitle files
----------------------------------------------------------------------

local function utf16_to_utf8(data, big_endian)
  local out, n, i = {}, 0, 3
  local char = string.char
  while i + 1 <= #data do
    local a, b = byte(data, i, i + 1)
    local c = big_endian and a * 256 + b or b * 256 + a
    i = i + 2
    if c >= 0xD800 and c < 0xDC00 and i + 1 <= #data then
      a, b = byte(data, i, i + 1)
      local d = big_endian and a * 256 + b or b * 256 + a
      i = i + 2
      c = 0x10000 + (c - 0xD800) * 0x400 + (d - 0xDC00)
    end
    n = n + 1
    if c < 0x80 then
      out[n] = char(c)
    elseif c < 0x800 then
      out[n] = char(0xC0 + floor(c / 64), 0x80 + c % 64)
    elseif c < 0x10000 then
      out[n] = char(0xE0 + floor(c / 4096), 0x80 + floor(c / 64) % 64, 0x80 + c % 64)
    else
      out[n] = char(0xF0 + floor(c / 262144), 0x80 + floor(c / 4096) % 64,
                    0x80 + floor(c / 64) % 64, 0x80 + c % 64)
    end
  end
  return table.concat(out)
end

function M.read_text(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local data = f:read("*a")
  f:close()
  if not data then return nil, "cannot read " .. path end
  local bom = data:sub(1, 2)
  if bom == "\255\254" then return utf16_to_utf8(data, false) end
  if bom == "\254\255" then return utf16_to_utf8(data, true) end
  return data
end

local function parse_time(s)
  local h, m, sec, frac = s:match("^(%d+):(%d+):(%d+)[%.,:](%d+)$")
  if not h then
    h = "0"
    m, sec, frac = s:match("^(%d+):(%d+)[%.,](%d+)$")
  end
  if not (m and sec and frac) then return nil end
  return h * 3600 + m * 60 + sec + tonumber("0." .. frac)
end

-- same number of digits and separators as the timestamp it replaces
local function format_time(t, like)
  local frac = like:match("(%d+)$")
  local sep = like:match("([%.,:])%d+$")
  local unit = 10 ^ #frac
  local ticks = floor(math.max(t, 0) * unit + 0.5)
  local secs = floor(ticks / unit)
  local h, m, s = floor(secs / 3600), floor(secs / 60) % 60, secs % 60
  local tail = string.format("%s%0" .. #frac .. "d", sep, ticks % unit)
  local hours = like:match("^(%d+):%d+:%d+")
  if not hours and h == 0 then return string.format("%02d:%02d", m, s) .. tail end
  return string.format("%0" .. (hours and #hours or 2) .. "d:%02d:%02d", h, m, s) .. tail
end

local TIME = "%d[%d:]*:%d+[%.,:]%d+"
local ARROW_LINE = "(" .. TIME .. ")([ \t]*%-%->[ \t]*)(" .. TIME .. ")"
local ASS_LINE = "(Dialogue:[^,\r\n]*,[ \t]*)(" .. TIME .. ")([ \t]*,[ \t]*)(" .. TIME .. ")"

-- [door slams] and song lyrics throw the matching off
local function is_spoken(text)
  if text:find("\226\153\170") or text:find("\226\153\171") then return false end
  local bare = text:gsub("<[^>]*>", ""):gsub("{[^}]*}", "")
  bare = bare:gsub("%b[]", ""):gsub("%b()", "")
  return bare:find("[%w\128-\255]") ~= nil
end

-- list of { from, to, spoken }, times in seconds
function M.parse(text)
  local cues = {}
  local function add(from, to, body)
    local a, b = parse_time(from), parse_time(to)
    if a and b then
      cues[#cues + 1] = { from = a, to = b, spoken = b > a and is_spoken(body) }
    end
  end
  if text:find("%[Events%]") then
    for _, from, _, to, rest in text:gmatch(ASS_LINE .. "([^\r\n]*)") do
      -- Style, Name, MarginL, MarginR, MarginV, Effect, Text
      add(from, to, rest:match("^,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)$") or "")
    end
    return cues, "ass"
  end
  local s, e, from, _, to = text:find(ARROW_LINE)
  while s do
    local ns, ne, nfrom, _, nto = text:find(ARROW_LINE, e + 1)
    local body = text:sub(e + 1, (ns or #text + 1) - 1)
    if ns then body = body:gsub("%d+%s*$", "") end   -- number of the next cue
    add(from, to, body)
    s, e, from, to = ns, ne, nfrom, nto
  end
  return cues, "srt"
end

-- map(i, t) returns the new time for t in cue i
function M.retime(text, kind, map)
  local i = 0
  local function pair(from, to)
    local a, b = parse_time(from), parse_time(to)
    if not (a and b) then return from, to end
    i = i + 1
    return format_time(map(i, a), from), format_time(map(i, b), to)
  end
  if kind == "ass" then
    return (text:gsub(ASS_LINE, function(head, from, sep, to)
      from, to = pair(from, to)
      return head .. from .. sep .. to
    end))
  end
  return (text:gsub(ARROW_LINE, function(from, arrow, to)
    from, to = pair(from, to)
    return from .. arrow .. to
  end))
end

----------------------------------------------------------------------
-- Audio
----------------------------------------------------------------------

-- Both of these read from an open file or pipe and return the curve and its
-- length. tick gets called with the length so far.

-- ffmpeg already did the work, this is the curve as 16-bit numbers
function M.read_curve(f, tick)
  tick = tick or no_tick
  local env, n, left = {}, 0, ""
  while true do
    local data = f:read(4096)
    if not data then break end
    data = left .. data
    for i = 1, #data - 1, 2 do
      local lo, hi = byte(data, i, i + 1)
      n = n + 1
      env[n] = hi < 128 and hi * 256 + lo or 0
    end
    left = #data % 2 == 1 and data:sub(-1) or ""
    tick(n)
  end
  return env, n
end

-- 16-bit mono wav from VLC, any sample rate
function M.read_wav(f, tick)
  tick = tick or no_tick
  local function number(s) return byte(s, 1) + byte(s, 2) * 256 + byte(s, 3) * 65536 + byte(s, 4) * 16777216 end
  local riff = f:read(12)
  if not riff or #riff < 12 or riff:sub(1, 4) ~= "RIFF" then return nil, 0 end
  local rate
  while true do
    local head = f:read(8)
    if not head or #head < 8 then return nil, 0 end
    if head:sub(1, 4) == "data" then break end
    local body = f:read(number(head:sub(5, 8)))
    if not body then return nil, 0 end
    if head:sub(1, 4) == "fmt " then rate = number(body:sub(5, 8)) end
  end
  if not rate or rate < 8000 then return nil, 0 end

  -- Diffing samples 1/8000 s apart gets rid of the bass. 32 per value is plenty.
  local gap = 2 * floor(rate / 8000 + 0.5)
  local width = rate / M.FPS
  local hop = 2 * math.max(1, floor(width / 32))
  local env, n, data, first = {}, 0, "", 0     -- first = sample number data starts at
  while true do
    local more = f:read(65536)
    if not more then break end
    data = data .. more
    local samples = first + floor(#data / 2)
    while floor((n + 1) * width) + gap / 2 <= samples do
      local from = (floor(n * width) - first) * 2 + 1
      local to = (floor((n + 1) * width) - first) * 2 - 1
      local sum, count = 0, 0
      for j = from, to, hop do
        local a, b = byte(data, j, j + 1)
        local c, d = byte(data, j + gap, j + gap + 1)
        if b > 127 then b = b - 256 end
        if d > 127 then d = d - 256 end
        local diff = (d - b) * 256 + c - a
        sum = sum + (diff < 0 and -diff or diff)
        count = count + 1
      end
      n = n + 1
      env[n] = 2 * sum / count
    end
    local keep = floor(n * width)
    data = data:sub((keep - first) * 2 + 1)
    first = keep
    tick(n)
  end
  return env, n
end

----------------------------------------------------------------------
-- Matching
----------------------------------------------------------------------

-- Every spoken line gets odds for every delay: how much more does the sound
-- there look like a line than the rest of the movie does. Going through the
-- lines in order with all delays at once gives the speed, whether the subtitle
-- belongs to this movie at all, and the few delays worth a closer look. Those go
-- through a second, stricter round that knows what a cut can look like, and that
-- gives the chance of each delay for each line.

-- Times in here are in steps, 20 a second.
local HZ = 20
local REACH = M.MAX_SHIFT * HZ
local GRID = 4                        -- try a delay every 4 steps
local DELAYS = 2 * REACH / GRID + 1

-- What a line looks like in the three curves below: the whole line, then its
-- start (just before, just after, a bit later) and its end (before, after) with
-- and without a pause next to it, and the pause. I fitted these on 16 movies by
-- having them pick the right delay from 5 lines at a time.
local LOOKS = {
  { line = 0.35, start = { -1.58, 0.30, 1.35 }, start_paused = { -3.27, 1.70, 1.61 },
    stop = { -0.39, -0.93 }, stop_paused = { -0.31, -2.16 }, pause = 0.37 },
  { line = 0.60, start = { -1.31, -0.07, 0.15 }, start_paused = { -1.58, 0.27, -0.32 },
    stop = { -1.10, -0.18 }, stop_paused = { -2.39, -1.03 }, pause = -0.96 },
  { line = -0.09, start = { 0.59, 0.32, 0.17 }, start_paused = { -0.77, 2.82, 0.63 },
    stop = { 0.23, 1.32 }, stop_paused = { 1.16, -1.13 }, pause = -0.51 },
}

-- running totals, so the sum over any stretch is one subtraction
local function totals(x, n)
  local t, sum = { [0] = 0 }, 0
  for i = 1, n do
    sum = sum + x[i]
    t[i] = sum
  end
  return t
end

-- average of value i and the h values on either side
local function around(t, n, i, h)
  local a, b = i - h - 1, i + h
  if a < 0 then a = 0 end
  if b > n then b = n end
  return (t[b] - t[a]) / (b - a)
end

-- Compares every value with the 5 s around it. The average comes off at the end,
-- without that the totals run away on long movies and exp() overflows.
local function level(x, n, floor_var)
  local t, y = totals(x, n), {}
  for i = 1, n do y[i] = x[i] * x[i] end
  local sq, sum = totals(y, n), 0
  for i = 1, n do
    local m = around(t, n, i, 5 * HZ)
    local var = around(sq, n, i, 5 * HZ) - m * m
    local z = (x[i] - m) / sqrt((var > 0 and var or 0) + floor_var)
    if z > 2 then z = 2 elseif z < -2 then z = -2 end
    y[i] = z
    sum = sum + z
  end
  for i = 1, n do y[i] = (y[i] - sum / n) / HZ end
  return totals(y, n)
end

-- Turns the loudness curve into three that tell speech from other noise.
function M.prepare(env, n, tick)
  tick = tick or no_tick
  local per = M.FPS / HZ
  local count, x, out, sum = floor(n / per), {}, {}, 0
  for i = 1, n do sum = sum + env[i] end
  local quiet = 0.2 * sum / n + 1

  -- how loud it is
  for i = 1, n do x[i] = log(env[i] + quiet) end
  local t = totals(x, n)
  for j = 1, count do out[j] = (t[per * j] - t[per * (j - 1)]) / per end
  local loud = level(out, count, 0.1)
  tick()

  -- how much it moves up and down at the speed of syllables
  for i = 1, n do x[i] = abs(around(t, n, i, 3) - around(t, n, i, 12)) end
  t = totals(x, n)
  for j = 1, count do out[j] = around(t, n, per * j - 2, 10) end
  local moving = level(out, count, 0.001)
  tick()

  -- how uneven it is, speech has little gaps and music mostly doesn't
  t = totals(env, n)
  for i = 1, n do x[i] = sqrt(env[i]) end
  local roots = totals(x, n)
  for j = 1, count do
    local m = around(roots, n, per * j - 2, 30)
    local var = around(t, n, per * j - 2, 30) - m * m
    out[j] = log((var > 0 and var or 0) + 0.1)
  end
  local uneven = level(out, count, 0.1)
  tick()
  return { n = count, curves = { loud, moving, uneven } }
end

-- The odds of a line at some delay split into a part for its start and one for
-- its end. With those worked out for the whole movie up front, a line at a delay
-- is only a few lookups.
local function build_tables(audio, power)
  local n = audio.n
  local start, start_paused, stop, stop_paused, before, after = {}, {}, {}, {}, {}, {}
  for t = 0, n do
    start[t], start_paused[t], stop[t], stop_paused[t], before[t] = 0, 0, 0, 0, 0
  end
  for k, looks in ipairs(LOOKS) do
    local c = audio.curves[k]
    local line, pause = looks.line, looks.pause
    local a1, a2, a3 = unpack(looks.start)
    local b1, b2, b3 = unpack(looks.start_paused)
    local c1, c2 = unpack(looks.stop)
    local d1, d2 = unpack(looks.stop_paused)
    for t = 0, n do
      local here = c[t]
      local back6, back8 = c[t > 6 and t - 6 or 0], c[t > 8 and t - 8 or 0]
      local on4, on6, on10 = c[t + 4] or c[n], c[t + 6] or c[n], c[t + 10] or c[n]
      local lead, first, second = here - back6, on4 - here, on10 - on4
      local tail, rest = here - back8, on6 - here
      start[t] = start[t] - line * here + a1 * lead + a2 * first + a3 * second
      start_paused[t] = start_paused[t] - line * here + b1 * lead + b2 * first + b3 * second + pause * back6
      stop[t] = stop[t] + line * here + c1 * tail + c2 * rest
      stop_paused[t] = stop_paused[t] + line * here + d1 * tail + d2 * rest - pause * on6
      before[t] = before[t] - pause * here
    end
  end
  for t = 0, n do
    start[t], start_paused[t] = exp(power * start[t]), exp(power * start_paused[t])
    stop[t], stop_paused[t] = exp(power * stop[t]), exp(power * stop_paused[t])
    before[t] = exp(power * before[t])
    after[t] = 1 / before[t]
  end
  audio.start, audio.start_paused, audio.stop, audio.stop_paused = start, start_paused, stop, stop_paused
  audio.before, audio.after = before, after
end

local function raise_tables(audio, power)
  for _, name in ipairs({ "start", "start_paused", "stop", "stop_paused", "before", "after" }) do
    local t = audio[name]
    for i = 0, audio.n do t[i] = t[i] ^ power end
  end
end

-- spoken cues only, sorted, overlaps merged
local function speech_spans(cues)
  local list = {}
  for _, c in ipairs(cues) do
    if c.spoken and c.to > c.from then list[#list + 1] = { from = c.from, to = c.to } end
  end
  table.sort(list, function(a, b) return a.from < b.from end)
  local out = {}
  for _, c in ipairs(list) do
    local last = out[#out]
    if last and c.from < last.to then
      if c.to > last.to then last.to = c.to end
    else
      out[#out + 1] = c
    end
  end
  return out
end

-- the spans at one speed, and which tables to look them up in
local function place(audio, spans, ratio)
  -- a pause belongs half to the line before it and half to the one after
  local function half(pause)
    local h = floor(pause / 2 * HZ)
    return h < 6 and 6 or h > 300 and 300 or h
  end
  local lines = {}
  for i, s in ipairs(spans) do
    local before = i > 1 and (s.from - spans[i - 1].to) * ratio or 99
    local after = i < #spans and (spans[i + 1].from - s.to) * ratio or 99
    local from, to = floor(s.from * ratio * HZ + 0.5), floor(s.to * ratio * HZ + 0.5)
    lines[i] = {
      from = from, to = to, mean = 0,
      start = before >= 0.3 and audio.start_paused or audio.start,
      stop = after >= 0.3 and audio.stop_paused or audio.stop,
      quiet_from = before >= 0.3 and from - half(before),
      quiet_to = after >= 0.3 and to + half(after),
    }
  end
  return lines
end

-- how much the sound at this delay looks like the line, on no particular scale
local function likeness(audio, l, delay)
  local v = l.start[l.from + delay] * l.stop[l.to + delay]
  if l.quiet_from then
    local t = l.quiet_from + delay
    v = v * audio.before[t < 0 and 0 or t]
  end
  if l.quiet_to then
    local t = l.quiet_to + delay
    v = v * audio.after[t > audio.n and audio.n or t]
  end
  return v
end

local function inside(audio, l, delay) return l.from + delay >= 0 and l.to + delay <= audio.n end

-- One line in ten isn't heard where it should be (whispers, music, bad timing),
-- so no line gets to say a flat no. Before the start and after the end there's
-- nothing to hear, so there the odds are even. The file could be part 1 of 2.
local MISS = 0.1

local function odds(audio, l, delay)
  if not inside(audio, l, delay) then return 1 end
  if l.mean <= 0 then return MISS end
  return MISS + (1 - MISS) * likeness(audio, l, delay) / l.mean
end

-- Likeness at all delays, into out[first] to out[last]. Also sets the line's mean
-- and returns what to multiply with to get odds.
local function sweep(audio, l, out)
  local n = audio.n
  local from, to = l.from - REACH, l.to - REACH
  local first = from < 0 and -floor(from / GRID) or 0
  local last = floor((n - to) / GRID)
  if last > DELAYS - 1 then last = DELAYS - 1 end
  local start, stop, before, after = l.start, l.stop, audio.before, audio.after
  local quiet_from = l.quiet_from and l.quiet_from - REACH
  local quiet_to = l.quiet_to and l.quiet_to - REACH
  local sum = 0
  for s = first, last do
    local d = s * GRID
    local v = start[from + d] * stop[to + d]
    if quiet_from then
      local t = quiet_from + d
      v = v * before[t < 0 and 0 or t]
    end
    if quiet_to then
      local t = quiet_to + d
      v = v * after[t > n and n or t]
    end
    out[s] = v
    sum = sum + v
  end
  local count = last - first + 1
  l.mean = count >= 50 and sum / count or 0     -- hardly inside the movie, says nothing
  return first, last, l.mean > 0 and (1 - MISS) / l.mean or 0
end

-- chance that there's a cut somewhere in this many seconds of silence
local function cut_chance(pause)
  return 0.001 * (pause < 0.05 and 0.05 or pause > 30 and 30 or pause)
end

-- Takes the next line into account. state has the chance of every delay so far.
-- Returns how much better than a random subtitle this line fits (log), the
-- likeliest delay and its chance.
local function step(audio, l, cut, state, buffer)
  local first, last, scale = sweep(audio, l, buffer)
  local chance, keep, jump = state.chance, (1 - cut) / state.sum, cut / DELAYS
  local sum, near, best, at = 0, 0, -1, 0
  local v1, v2, v3, v4, v5 = 0, 0, 0, 0, 0     -- the last five, they count as one place
  for s = 0, DELAYS - 1 do
    local v = chance[s] * keep + jump
    if s >= first and s <= last then v = v * (MISS + scale * buffer[s]) end
    chance[s] = v
    sum = sum + v
    near = near + v - v5
    v1, v2, v3, v4, v5 = v, v1, v2, v3, v4
    if near > best then best, at = near, s end
  end
  state.sum = sum
  return log(sum), math.max(at - 2, 0) * GRID - REACH, best / sum
end

local function new_state()
  local chance = {}
  for s = 0, DELAYS - 1 do chance[s] = 1 / DELAYS end
  return { chance = chance, sum = 1 }
end

-- best delay within `reach` steps for lines first to last, or only for the ones
-- that are at `which` right now
local function refine(audio, lines, first, last, delay, reach, chosen, which)
  local best, at = -math.huge, delay
  for d = delay - reach, delay + reach do
    local sum = 0
    for i = first, last do
      if not chosen or chosen[i] == which then sum = sum + log(odds(audio, lines[i], d)) end
    end
    if sum > best then best, at = sum, d end
  end
  return at
end

-- Delays this close together are the same place. Without this, subtitles that were
-- fine get cut in two over nothing.
local SAME = 8

local function known(delays, d)
  for i, other in ipairs(delays) do
    if abs(other - d) <= SAME then return i end
  end
end

-- Chance per line that a stretch starts where the dialogue can't be made out (a
-- battle, a song, no sound at all), and that it ends.
local LOST, FOUND = 0.01, 0.02

-- Chance of each of a few delays for every line, using what comes before and
-- after it. Where the delay goes up the movie has something the subtitle doesn't,
-- and that fits in any pause. Where it goes down the subtitle has lines that aren't
-- in the movie. Those start in some earlier pause, end in this one, and what's in
-- between has no place.
-- Lines in a lost stretch say nothing about the delay, so it stays what it was
-- instead of running off to wherever the noise happens to fit. In the tables that's
-- the same delay again, n places further on.
local function weigh(audio, lines, spans, ratio, candidates, tick)
  local delays = {}
  for _, d in ipairs(candidates) do
    if not known(delays, d) then delays[#delays + 1] = d end
  end
  local n, count = #delays, #lines
  local slop = 0.15                  -- seconds a line may stick into a pause
  local seen = {}                    -- where to start looking, per pair of delays
  for a = 1, n do
    seen[a] = {}
    for b = 1, n do seen[a][b] = 1 end
  end

  -- all the ways to switch at line j: from delay old[k] at line at[k] to new[k]
  local at, old, new, chance = {}, {}, {}, {}
  local function switches(j)
    local k = 0
    local quiet, speech = spans[j - 1].to * ratio, spans[j].from * ratio
    local function put(i, a, b, c, jump)
      k = k + 1
      -- small cuts are more common than big ones
      at[k], old[k], new[k], chance[k] = i, a, b, c * 0.1 / ((abs(jump) + 1) * log(361))
    end
    for a = 1, n do
      for b = 1, n do
        local jump = (delays[b] - delays[a]) / HZ
        if jump > 0 then
          put(j - 1, a, b, cut_chance(speech - quiet), jump)
        elseif a ~= b then
          local i, edge = seen[a][b], quiet - 2 * slop + jump
          while i < j - 1 and spans[i + 1].from * ratio < edge do i = i + 1 end
          while i > 1 and spans[i].from * ratio >= edge do i = i - 1 end
          seen[a][b] = i
          while i < j and spans[i].to * ratio - jump - slop < speech + slop do
            local from = math.max(spans[i].to * ratio - jump, quiet) - slop
            local to = math.min(spans[i + 1].from * ratio - jump, speech) + slop
            if to > from then put(i, a, b, cut_chance(to - from), jump) end
            i = i + 1
          end
        end
      end
    end
    return k
  end

  local fits, forward, backward, scale = {}, {}, {}, {}
  local function rescale(i, j) return exp(scale[i] - scale[j]) end
  for j = 1, count do
    local e, f, sum = {}, {}, 0
    for c = 1, n do
      e[c] = odds(audio, lines[j], delays[c])
      e[n + c] = 1
    end
    if j == 1 then
      for c = 1, n do f[c], f[n + c] = FOUND, LOST end
    else
      local before, stay = forward[j - 1], 1 - cut_chance((spans[j].from - spans[j - 1].to) * ratio)
      for c = 1, 2 * n do f[c] = before[c] * stay end
      for k = 1, switches(j) do
        local from, a, b = forward[at[k]], old[k], new[k]
        local v = chance[k] * rescale(at[k], j - 1)
        f[b], f[n + b] = f[b] + from[a] * v, f[n + b] + from[n + a] * v
      end
      for c = 1, n do
        local heard, lost = f[c], f[n + c]
        f[c] = heard * (1 - LOST) + lost * FOUND
        f[n + c] = heard * LOST + lost * (1 - FOUND)
      end
    end
    for c = 1, 2 * n do
      f[c] = f[c] * e[c]
      sum = sum + f[c]
    end
    for c = 1, 2 * n do f[c] = f[c] / sum end
    fits[j], forward[j], scale[j] = e, f, (scale[j - 1] or 0) + log(sum)
    if j % 50 == 0 then tick() end
  end

  for j = 1, count do
    backward[j] = {}
    for c = 1, 2 * n do backward[j][c] = j == count and 1 or 0 end
  end
  for j = count, 2, -1 do
    local e, here, before = fits[j], {}, backward[j - 1]
    for c = 1, n do
      local heard, lost = backward[j][c] * e[c], backward[j][n + c] * e[n + c]
      here[c] = heard * (1 - LOST) + lost * LOST
      here[n + c] = heard * FOUND + lost * (1 - FOUND)
    end
    local stay = (1 - cut_chance((spans[j].from - spans[j - 1].to) * ratio)) * rescale(j - 1, j)
    for c = 1, 2 * n do before[c] = before[c] + here[c] * stay end
    for k = 1, switches(j) do
      local to, a, b = backward[at[k]], old[k], new[k]
      local v = chance[k] * rescale(at[k], j)
      to[a], to[n + a] = to[a] + here[b] * v, to[n + a] + here[n + b] * v
    end
    if j % 50 == 0 then tick() end
  end

  local chances = {}
  for j = 1, count do
    local f, b = forward[j], backward[j]
    chances[j] = {}
    for c = 1, n do chances[j][c] = f[c] * b[c] + f[n + c] * b[n + c] end
  end
  return delays, chances
end

-- One delay per line so that as many lines as possible are right. A switch has to
-- win at least one whole line.
local function choose(chances, n)
  local score, from, chosen, top = {}, {}, {}, 1
  for c = 1, n do score[c] = 0 end
  for i = 1, #chances do
    local switch, last = score[top] - 1, top
    from[i], top = {}, 1
    for c = 1, n do
      from[i][c] = c
      if i > 1 and switch > score[c] then score[c], from[i][c] = switch, last end
      score[c] = score[c] + chances[i][c]
      if score[c] > score[top] then top = c end
    end
  end
  for i = #chances, 1, -1 do
    chosen[i] = top
    top = from[i][top]
  end
  return chosen
end

-- How far the odds can be trusted in this movie: the power that makes the lines
-- likeliest where they were found. Noisy movies end up low, clear ones high.
local function trust(audio, lines, delays, chances, chosen)
  local powers, score = {}, {}
  local power = 0.4
  while power < 3.5 do
    powers[#powers + 1], score[#score + 1] = power, 0
    power = power * 1.2
  end
  for i = 1, #lines, math.ceil(#lines / 400) do
    local l, delay = lines[i], delays[chosen[i]]
    if chances[i][chosen[i]] > 0.5 and inside(audio, l, delay) then
      local sum, count = {}, 0
      for p = 1, #powers do sum[p] = 0 end
      for d = -REACH + (i - 1) * 37 % 72, REACH, 72 do
        if inside(audio, l, d) then
          local v = likeness(audio, l, d)
          count = count + 1
          for p = 1, #powers do sum[p] = sum[p] + v ^ powers[p] end
        end
      end
      if count >= 20 then
        local v = likeness(audio, l, delay)
        for p = 1, #powers do
          score[p] = score[p] + log(MISS + (1 - MISS) * v ^ powers[p] * count / sum[p])
        end
      end
    end
  end
  local top = 1
  for p = 2, #powers do if score[p] > score[top] then top = p end end
  return powers[top]
end

-- Looks for delays that got missed: ones that some run of lines likes better than
-- the delay it has now. Returns the delays in use plus up to 12 of those.
local function look_again(audio, lines, delays, chosen, buffer, tick)
  local used, list = {}, {}
  for i = 1, #lines do used[chosen[i]] = true end
  for c, d in ipairs(delays) do if used[c] then list[#list + 1] = d end end

  local run, start, best, first, last = {}, {}, {}, {}, {}
  for s = 0, DELAYS - 1 do run[s], start[s], best[s] = 1, 1, 0 end
  for i, l in ipairs(lines) do
    local from, to, scale = sweep(audio, l, buffer)
    local now = odds(audio, l, delays[chosen[i]])
    for s = 0, DELAYS - 1 do
      local r = run[s]
      if r <= 1 then
        r = 1
        start[s] = i
      end
      if s >= from and s <= to then r = r * (MISS + scale * buffer[s]) end
      r = r / now
      run[s] = r
      if r > best[s] then best[s], first[s], last[s] = r, start[s], i end
    end
    if i % 20 == 0 then tick() end
  end

  for s = 0, DELAYS - 1 do
    local gap = math.huge
    for _, d in ipairs(list) do gap = math.min(gap, abs(s * GRID - REACH - d) / HZ) end
    best[s] = gap >= 0.3 and best[s] / (gap + 1) or 0
  end
  for _ = 1, 12 do
    local top = 0
    for s = 1, DELAYS - 1 do if best[s] > best[top] then top = s end end
    if best[top] < 20 then break end
    list[#list + 1] = refine(audio, lines, first[top], last[top], top * GRID - REACH, 4)
    for s = math.max(top - 3, 0), math.min(top + 3, DELAYS - 1) do best[s] = 0 end
    tick()
  end
  return list
end

-- A section that would fit just as well somewhere else only landed there by luck.
-- Its lines go with the neighbor that suits them better. Returns the lines that
-- happened to, and the ones where it was close.
local function drop_lucky(audio, lines, delays, chosen, buffer, tick)
  local parts, lucky = {}, {}
  for i = 1, #lines do
    if chosen[i] ~= chosen[i - 1] then
      parts[#parts + 1] = { first = i, at = chosen[i] }
    end
    parts[#parts].last = i
  end
  if #parts == 1 then return lucky end

  for _, p in ipairs(parts) do
    local sum, own, delay = {}, 0, delays[p.at]
    for s = 0, DELAYS - 1 do sum[s] = 0 end
    for i = p.first, p.last, floor((p.last - p.first) / 300) + 1 do
      local from, to, scale = sweep(audio, lines[i], buffer)
      for s = from, to do sum[s] = sum[s] + log(MISS + scale * buffer[s]) end
      own = own + log(odds(audio, lines[i], delay))
      if i % 20 == 0 then tick() end
    end
    local top = -math.huge
    for s = 0, DELAYS - 1 do
      if abs(s * GRID - REACH - delay) > HZ and sum[s] > top then top = sum[s] end
    end
    p.margin = own - top
    tick()
  end

  while #parts > 1 do
    local worst = 1
    for i = 2, #parts do if parts[i].margin < parts[worst].margin then worst = i end end
    if parts[worst].margin >= 0 then break end
    local p = table.remove(parts, worst)
    local function fit(neighbor)
      if not neighbor then return -math.huge end
      local sum = 0
      for i = p.first, p.last do sum = sum + log(odds(audio, lines[i], delays[neighbor.at])) end
      return sum
    end
    local before, after = parts[worst - 1], parts[worst]
    local into = fit(after) > fit(before) and after or before
    for i = p.first, p.last do chosen[i], lucky[i] = into.at, true end
    into.first, into.last = math.min(into.first, p.first), math.max(into.last, p.last)
    if before and after and before.at == after.at then
      before.last, before.margin = after.last, math.max(before.margin, after.margin)
      table.remove(parts, worst)
    end
  end
  for _, p in ipairs(#parts > 1 and parts or {}) do
    for i = p.first, p.last do lucky[i] = lucky[i] or p.margin < M.MIN_MARGIN end
  end
  return lucky
end

-- Finds the speed and, for every line on its own, the likeliest delay. The third
-- result says how much better than a random subtitle it all fits (log).
local function first_look(audio, spans, buffer, tick)
  local runs, best = {}, nil
  for i, ratio in ipairs(M.RATIOS) do
    runs[i] = { ratio = ratio, lines = place(audio, spans, ratio), state = new_state(), fit = 0 }
  end
  -- 300 lines are enough to pick the speed. Hopeless ones drop out on the way.
  local every, count = math.max(1, floor(#spans / 300)), 0
  for i = 1, #spans, every do
    for _, r in ipairs(runs) do
      local cut = i > 1 and cut_chance((spans[i].from - spans[i - every].to) * r.ratio) or 0
      r.fit = r.fit + step(audio, r.lines[i], cut, r.state, buffer)
    end
    tick()
    count = count + 1
    if count % 20 == 0 or i + every > #spans then
      best = runs[1]
      for _, r in ipairs(runs) do if r.fit > best.fit then best = r end end
      local left = {}
      for _, r in ipairs(runs) do if r.fit >= best.fit - 20 then left[#left + 1] = r end end
      runs = left
    end
  end

  local state, fit, found = new_state(), 0, {}
  for i, l in ipairs(best.lines) do
    local cut = i > 1 and cut_chance((spans[i].from - spans[i - 1].to) * best.ratio) or 0
    local gain, delay, chance = step(audio, l, cut, state, buffer)
    fit = fit + gain
    found[i] = { delay = delay, chance = chance }
    if i % 20 == 0 then tick() end
  end
  return best, found, fit
end

-- Returns { ratio, score, sections }, or nil and the reason. Cues starting at or
-- after a section's `from` (old timing) go to t * ratio + shift. `unsure` sections
-- could be somewhere else, or not in the movie at all.
function M.align(cues, audio, tick)
  tick = tick or no_tick
  local spans = speech_spans(cues)
  if #spans < M.MIN_CUES then return nil, "few_cues" end
  build_tables(audio, 0.6)           -- lines next to each other share a lot of sound
  tick()

  local buffer = {}
  local best, found, fit = first_look(audio, spans, buffer, tick)
  local score = fit / 10
  if not (score > M.MIN_SCORE) then return nil, "no_match", score end

  local lines, ratio = best.lines, best.ratio
  local delays, chosen = {}, {}
  for i, f in ipairs(found) do
    if f.chance >= 0.1 then
      chosen[i] = known(delays, f.delay)
      if not chosen[i] and #delays < 28 then
        delays[#delays + 1] = f.delay
        chosen[i] = #delays
      end
    end
  end
  if #delays == 0 then return nil, "no_match", score end

  local function refine_all(reach)
    for c, d in ipairs(delays) do
      delays[c] = refine(audio, lines, 1, #lines, d, reach, chosen, c)
      tick()
    end
  end
  local chances
  refine_all(12)
  delays, chances = weigh(audio, lines, spans, ratio, delays, tick)
  chosen = choose(chances, #delays)
  refine_all(8)

  raise_tables(audio, 0.65 * trust(audio, lines, delays, chances, chosen))
  tick()
  delays = look_again(audio, lines, delays, chosen, buffer, tick)
  delays, chances = weigh(audio, lines, spans, ratio, delays, tick)
  chosen = choose(chances, #delays)
  local lucky = drop_lucky(audio, lines, delays, chosen, buffer, tick)

  local sections = {}
  local function add(from, delay, unsure)
    local last = sections[#sections]
    if last and last.shift == delay / HZ and last.unsure == unsure then return end
    sections[#sections + 1] = { from = from, shift = delay / HZ, unsure = unsure }
  end
  for i, s in ipairs(spans) do
    local delay, doubt = delays[chosen[i]], 1
    for c, d in ipairs(delays) do
      -- nobody needs a warning about half a second
      if abs(d - delay) <= 0.5 * HZ then doubt = doubt - chances[i][c] end
    end
    if i > 1 and chosen[i] ~= chosen[i - 1] then
      -- [door slams] and the like between the two lines. No way to know which side
      -- of the cut they're on, so go by the widest gap.
      local previous, old = spans[i - 1], delays[chosen[i - 1]]
      local between = {}
      for _, c in ipairs(cues) do
        if c.from > previous.from + 0.001 and c.from < s.from then between[#between + 1] = c end
      end
      table.sort(between, function(a, b) return a.from < b.from end)
      between[#between + 1] = s
      local stop, widest, switch = previous.to, -math.huge, s.from
      for _, c in ipairs(between) do
        if c.spoken then
          widest = -math.huge       -- second speaker, belongs to the line before
        elseif c.from - stop > widest then
          widest, switch = c.from - stop, c.from
        end
        stop = math.max(stop, c.to)
      end
      local unsure = abs(delay - old) > 0.5 * HZ
      if between[1].from < switch then add(between[1].from, old, unsure) end
      if switch < s.from then add(switch, delay, unsure) end
    end
    add(i > 1 and s.from or -math.huge, delay, lucky[i] or doubt >= M.MAX_DOUBT)
  end
  return { ratio = ratio, score = score, sections = sections }
end

-- new time for t, which is in the cue that starts at cue_from
function M.corrected(result, cue_from, t)
  local shift = result.sections[1].shift
  for i = 2, #result.sections do
    if cue_from >= result.sections[i].from then shift = result.sections[i].shift end
  end
  return t * result.ratio + shift
end

-- Where in the movie the unsure parts are. One or two lines next to a cut aren't
-- worth a warning.
function M.doubts(result, cues)
  local spots, big = {}, {}
  for i, s in ipairs(result.sections) do
    local after = result.sections[i + 1]
    local from, to, count = math.huge, -math.huge, 0
    for _, c in ipairs(s.unsure and cues or {}) do
      if c.from >= s.from and not (after and c.from >= after.from) then
        from = math.min(from, c.from * result.ratio + s.shift)
        to = math.max(to, c.to * result.ratio + s.shift)
        count = count + 1
      end
    end
    local last = spots[#spots]
    if last and from - last.to < 60 then
      last.from, last.to = math.min(last.from, from), math.max(last.to, to)
      last.count = last.count + count
    elseif count > 0 then
      spots[#spots + 1] = { from = from, to = to, count = count }
    end
  end
  for _, s in ipairs(spots) do
    if s.count > 2 then big[#big + 1] = s end
  end
  return big
end

----------------------------------------------------------------------
-- Decoding the movie
----------------------------------------------------------------------

local function exists(path)
  local f = io.open(path, "rb")
  if f then f:close() end
  return f ~= nil
end

local function file_size(path)
  local f = io.open(path, "rb")
  if not f then return 0 end
  local size = f:seek("end")
  f:close()
  return size or 0
end

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- VLC doesn't get the shell's PATH when you open it from the Dock
local function find_ffmpeg()
  for _, dir in ipairs({ "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin" }) do
    if exists(dir .. "/ffmpeg") then return dir .. "/ffmpeg" end
  end
end

local function find_vlc()
  local bundled = vlc.config.datadir():gsub("/share/?$", "/VLC")
  if exists(bundled) then return bundled end
  for _, path in ipairs({ "/usr/bin/vlc", "/usr/local/bin/vlc", "/snap/bin/vlc" }) do
    if exists(path) then return path end
  end
end

-- mostly center channel, that's where the dialogue is in 5.1
local FILTER = "pan=mono|c0=FC+0.2*FL+0.2*FR,aresample=8000,highpass=f=250,lowpass=f=3000,"
  .. "volume=4,aeval=abs(val(0)):c=same,aresample=" .. M.FPS

-- commands that write the audio to stdout, best one first
local function decoders(movie)
  local list = {}
  local ffmpeg, player = find_ffmpeg(), find_vlc()
  if ffmpeg then
    list[#list + 1] = {
      read = M.read_curve,
      command = quote(ffmpeg) .. " -nostdin -v error -i " .. quote(movie)
        .. " -map 0:a:0 -vn -sn -dn -af " .. quote(FILTER) .. " -flush_packets 1 -f s16le -",
    }
  end
  if player then
    -- Don't set samplerate here. VLC's resampler drops samples and by the end of
    -- a 24 min episode it was 5 s off.
    list[#list + 1] = {
      read = M.read_wav,
      command = quote(player) .. " -I dummy --quiet --no-media-library --no-video --no-spu"
        .. " --no-sout-video --no-sout-spu --no-sub-autodetect-file"
        .. " --sout '#transcode{acodec=s16l,channels=1}:std{access=file,mux=wav,dst=-}' "
        .. quote(vlc.strings.make_uri(movie)) .. " vlc://quit",
    }
  end
  return list
end

local function load_audio(movie, seconds, progress)
  for _, d in ipairs(decoders(movie)) do
    local pipe = io.popen(d.command .. " </dev/null 2>/dev/null", "r")
    if pipe then
      local env, n = d.read(pipe, function(frames)
        vlc.keep_alive()
        if seconds > 0 then progress(math.min(frames / M.FPS / seconds, 1)) end
      end)
      pipe:close()
      -- way too short means it died halfway
      if env and n > 0 and n >= 0.8 * seconds * M.FPS then return env, n end
    end
  end
end

----------------------------------------------------------------------
-- Finding and saving subtitle files
----------------------------------------------------------------------

local EXTENSIONS = { srt = true, vtt = true, ass = true, ssa = true }

local function split_path(path)
  local dir, name = path:match("^(.*/)([^/]*)$")
  return dir or "", name or path
end

-- how many words of the movie's name are in the subtitle's name, 0 to 1
local function similarity(movie, subtitle)
  local words, hits, count = {}, 0, 0
  for w in subtitle:lower():gmatch("[%w\128-\255]+") do words[w] = true end
  for w in movie:lower():gmatch("[%w\128-\255]+") do
    count = count + 1
    if words[w] then hits = hits + 1 end
  end
  return count > 0 and hits / count or 0
end

-- Looks next to the movie, in Subs folders, and in VLSub's own folder (it saves
-- there when it can't write next to the movie). Best guess first.
local function find_subtitles(movie)
  local dir, name = split_path(movie)
  local base = name:gsub("%.[^.]*$", "")
  local found = {}
  local vlsub = vlc.config.userdatadir() .. "/lua/extensions/userdata/vlsub/"
  for _, folder in ipairs({ dir, dir .. "Subs/", dir .. "Subtitles/", vlsub }) do
    local ok, entries = pcall(vlc.io.readdir, folder)
    for _, entry in ipairs(ok and entries or {}) do
      local ext = entry:match("%.([^.]+)$")
      if ext and EXTENSIONS[ext:lower()] and entry:sub(1, 1) ~= "." then
        local stat = vlc.net.stat(folder .. entry)
        found[#found + 1] = {
          path = folder .. entry,
          label = (folder == dir and "" or folder:match("([^/]+)/$") .. "/") .. entry,
          match = floor(similarity(base, entry) * 10 + 0.5),
          time = stat and stat.modification_time or 0,
        }
      end
    end
  end
  table.sort(found, function(a, b)
    if a.match ~= b.match then return a.match > b.match end
    if a.time ~= b.time then return a.time > b.time end
    return a.path < b.path
  end)
  return found
end

local function write_file(path, data)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local ok = f:write(data)
  ok = f:close() and ok
  if not ok or file_size(path) ~= #data then
    os.remove(path)
    return nil, "disk full?"
  end
  return true
end

-- write to a temp file first so a full disk can't eat the subtitle
local function replace_file(path, data)
  local temp = path .. ".subsync-tmp"
  local ok, err = write_file(temp, data)
  if ok then ok, err = os.rename(temp, path) end
  return ok, err
end

local function read_bytes(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

-- .unsynced so VLC doesn't list the backup as a subtitle
local function back_up(path)
  local data = read_bytes(path)
  if not data then return nil, "cannot read the subtitle" end
  local backup, i = path .. ".unsynced", 1
  while exists(backup) do
    i = i + 1
    backup = path .. ".unsynced" .. i
  end
  local ok, err = write_file(backup, data)
  return ok and backup, err
end

----------------------------------------------------------------------
-- The VLC extension
----------------------------------------------------------------------

function descriptor()
  return {
    title = "SubSync",
    version = "1.1",
    author = "mohak75",
    url = "https://github.com/mohak75/vlc-subsync",
    shortdesc = "Sync subtitles to audio",
    description = "Lines up a subtitle file with what is said in the movie.",
    capabilities = { "input-listener" },
  }
end

local ui = {}
local undo   -- { path, backup, saved } for the last sync

-- VLC cuts off long labels, so wrap them (labels take HTML). Always 4 lines
-- because the window won't grow later.
local function wrap(text, width)
  local lines, line = {}, ""
  for word in text:gmatch("%S+") do
    if #line > 0 and #line + #word >= width then
      lines[#lines + 1], line = line, word
    else
      line = #line > 0 and line .. " " .. word or word
    end
  end
  lines[#lines + 1] = line
  while #lines < 4 do lines[#lines + 1] = "&nbsp;" end
  return table.concat(lines, "<br>")
end

-- Long names push the dropdown out of the window. Keeps the end since that's
-- where the language is. The gsubs are for half cut UTF-8 characters.
local function shorten(name)
  if #name <= 34 then return name end
  local head = name:sub(1, 15):gsub("[\192-\255][\128-\191]*$", "")
  local tail = name:sub(-16):gsub("^[\128-\191]+", "")
  return head .. "..." .. tail
end

local function say(text)
  ui.status:set_text(wrap(text, 54))
  ui.dialog:update()
  vlc.keep_alive()
end

local function current_movie()
  local item = vlc.input.item()
  if not item then return nil, "Open a movie first, then press Refresh." end
  local uri = item:uri() or ""
  if not uri:match("^file://") then return nil, "SubSync only works on movies stored on this computer." end
  return vlc.strings.make_path(uri), nil, item:duration() or 0
end

function refresh()
  local movie, problem = current_movie()
  ui.files = movie and find_subtitles(movie) or {}
  ui.list:clear()
  for i, s in ipairs(ui.files) do
    if i > 40 then break end
    ui.list:add_value(shorten(s.label), i)
  end
  if problem then
    say(problem)
  elseif #ui.files == 0 then
    say("No subtitle file found next to this movie. Get one with VLSub, then press Refresh.")
  else
    say("Pick the subtitle and press Sync.")
  end
end

local function amount(seconds)
  return string.format("%.1f s %s", abs(seconds), seconds < 0 and "earlier" or "later")
end

local function clock(t)
  t = math.max(floor(t), 0)
  if t < 3600 then return string.format("%d:%02d", floor(t / 60), t % 60) end
  return string.format("%d:%02d:%02d", floor(t / 3600), floor(t / 60) % 60, t % 60)
end

-- delay of each part, unsure sections don't count as their own
local function shifts(result)
  local list = {}
  for _, s in ipairs(result.sections) do
    if s.shift ~= list[#list] then list[#list + 1] = s.shift end
  end
  return list
end

-- brief: there's a warning coming after it and only 4 lines of space
local function describe(result, brief)
  local list = shifts(result)
  local text = "Done. Subtitles moved " .. amount(list[1])
  if #list > 1 then
    text = "Done. The movie is a different cut, so " .. #list .. " parts were moved separately"
    if #list <= 4 and not brief then
      for i, s in ipairs(list) do text = text .. (i > 1 and ", " or ": ") .. amount(s) end
    elseif not brief then
      text = text .. ", " .. amount(math.min(unpack(list))) .. " to " .. amount(math.max(unpack(list)))
    end
  end
  if result.ratio ~= 1 then
    text = text .. string.format(", and speed corrected by %.1f%%", (result.ratio - 1) * 100)
  end
  return text .. "."
end

local function warning(spots)
  if #spots == 0 then return "" end
  local text = " Not sure about "
  for i = 1, math.min(#spots, 3) do
    text = text .. (i > 1 and ", " or "") .. clock(spots[i].from) .. "-" .. clock(spots[i].to)
  end
  if #spots > 3 then text = text .. " and " .. #spots - 3 .. " more" end
  return text .. ", have a look there."
end

local function sync_file(movie, seconds, path)
  local text = M.read_text(path)
  if not text then return "Could not read that subtitle file." end
  local cues, kind = M.parse(text)
  if #cues == 0 then return "That file has no subtitles SubSync can read." end

  say("Listening to the movie...")
  local shown = 0
  local env, n = load_audio(movie, seconds, function(part)
    local percent = floor(part * 100)
    if percent > shown then
      shown = percent
      say("Listening to the movie... " .. percent .. "%")
    end
  end)
  if not env then return "Could not read the movie's audio." end

  say("Matching subtitles to speech...")
  local result, why = M.align(cues, M.prepare(env, n, vlc.keep_alive), vlc.keep_alive)
  if why == "few_cues" then return "Too few spoken lines in that subtitle to match. Nothing was changed." end
  if not result then
    return "This subtitle does not fit this movie's audio. Nothing was changed. Try another one."
  end
  local spots = M.doubts(result, cues)
  if #shifts(result) == 1 and result.ratio == 1 and abs(result.sections[1].shift) < 0.25 then
    return "Already in sync. Nothing was changed." .. warning(spots)
  end

  local fixed = M.retime(text, kind, function(i, t) return M.corrected(result, cues[i].from, t) end)
  -- synced twice in a row, the real original is already backed up
  local again = undo and undo.path == path and read_bytes(path) == undo.saved
  local backup, err = again and undo.backup
  if not again then backup, err = back_up(path) end
  if not backup then return "Could not save next to the subtitle: " .. tostring(err) end
  local ok
  ok, err = replace_file(path, fixed)
  if not ok then
    if not again then os.remove(backup) end
    return "Could not save the subtitle: " .. tostring(err)
  end
  undo = { path = path, backup = backup, saved = fixed }
  vlc.input.add_subtitle(path, true)
  return describe(result, #spots > 0) .. warning(spots)
end

function sync()
  local movie, problem, seconds = current_movie()
  if not movie then return say(problem) end
  local choice = ui.files[ui.list:get_value()]
  if not choice then return say("Pick a subtitle first.") end
  local ok, message = pcall(sync_file, movie, seconds, choice.path)
  if not ok then
    vlc.msg.err("[SubSync] " .. tostring(message))
    message = "Something went wrong: " .. tostring(message)
  end
  say(message)
  collectgarbage()   -- the audio data is big
end

function undo_sync()
  if not undo then return say("Nothing to undo.") end
  local data = read_bytes(undo.backup)
  if not (data and replace_file(undo.path, data)) then return say("Could not restore the subtitle.") end
  os.remove(undo.backup)
  vlc.input.add_subtitle(undo.path, true)
  undo = nil
  say("The original timing is back.")
end

function activate()
  ui.dialog = vlc.dialog("SubSync")
  -- keep everything 1 column wide, VLC on Mac gets the window size wrong otherwise
  ui.list = ui.dialog:add_dropdown(1, 1, 1, 1)
  ui.dialog:add_button("Refresh", refresh, 2, 1, 1, 1)
  ui.dialog:add_button("Sync", sync, 1, 2, 1, 1)
  ui.dialog:add_button("Undo", undo_sync, 2, 2, 1, 1)
  ui.status = ui.dialog:add_label("", 1, 3, 1, 1)
  refresh()          -- before show(), that's when the window gets its size
  ui.dialog:show()
end

function input_changed()
  if ui.dialog then refresh() end
end

function close() vlc.deactivate() end

function deactivate()
  if ui.dialog then ui.dialog:delete() end
  ui = {}
end
