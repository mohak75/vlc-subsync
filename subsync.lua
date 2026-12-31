--[[
  SubSync: syncs a subtitle file to the movie's audio, from inside VLC.
  https://github.com/mohak75/vlc-subsync
  Copyright (c) 2026 mohak75, MIT license

  Gets a loudness curve out of the audio (100 values a second, voice range
  only), tries the subtitle times against it at every delay and frame rate
  ratio, then rewrites the timestamps with whatever fits best.
]]

SubSync = {}
local M = SubSync

-- VLC loads this once without the standard libraries just to read descriptor(),
-- so math and string can be nil up here.
local math, string = math or {}, string or {}
local floor, log, sqrt, abs = math.floor, math.log, math.sqrt, math.abs
local byte = string.byte

M.FPS = 100              -- loudness values per second
M.MAX_SHIFT = 300        -- seconds
M.SPLIT_REACH = 60       -- same, but from the main delay to a section's own
M.MIN_CUES = 20          -- not enough to go on below this
M.MIN_SCORE = 6.5        -- wrong movies got up to 5.1, real matches start at 6.8
M.SECTION_SCORE = 0.75   -- more sections, more ways to fit by luck
M.MIN_SECTION = 4.5      -- same for one section, false cuts got up to 3.9
M.SPLIT_COST = 2000      -- how much better a new delay has to fit to count as a cut
M.MIN_JUMP = 0.25        -- seconds, you don't notice less than this

-- Frame rate mismatches. The last four are 4% off, so they only get tried when
-- nothing near normal speed fits.
M.RATIOS = {
  1, 24 / (24000 / 1001), (24000 / 1001) / 24,
  25 / (24000 / 1001), (24000 / 1001) / 25, 25 / 24, 24 / 25,
}
M.CLEAR_SCORE = 8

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

-- Running totals of "louder or quieter than the 30 s around it", so the sum over
-- any stretch is one subtraction.
function M.speech_totals(env, n, tick)
  tick = tick or no_tick
  local half = 15 * M.FPS
  local l, sum, sq = {}, { [0] = 0 }, { [0] = 0 }
  local s1, s2 = 0, 0
  for i = 1, n do
    local v = log(env[i] + 8)
    l[i] = v
    s1 = s1 + v
    s2 = s2 + v * v
    sum[i], sq[i] = s1, s2
  end
  tick()
  local total, acc = { [0] = 0 }, 0
  for i = 1, n do
    local a, b = i - half, i + half
    if a < 0 then a = 0 end
    if b > n then b = n end
    local w = b - a
    local mean = (sum[b] - sum[a]) / w
    local var = (sq[b] - sq[a]) / w - mean * mean
    local x = (l[i] - mean) / sqrt((var > 0 and var or 0) + 0.1)
    if x > 2 then x = 2 elseif x < -2 then x = -2 end
    acc = acc + x
    total[i] = acc
  end
  tick()
  return total
end

----------------------------------------------------------------------
-- Matching
----------------------------------------------------------------------

-- spoken cues only, sorted, overlaps merged
local function speech_spans(cues)
  local list = {}
  for _, c in ipairs(cues) do
    if c.spoken then list[#list + 1] = { from = c.from, to = c.to } end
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

-- Pads the totals on both ends so shifted cues can't index past them. Worst case
-- is a section at the very edge getting compared with every delay around it.
function M.prepare(env, n, tick)
  local total = M.speech_totals(env, n, tick)
  local margin = (2 * M.MAX_SHIFT + M.SPLIT_REACH + 1) * M.FPS
  local t, last = {}, total[n]
  for i = 1, margin do t[i] = 0 end
  for i = 0, n do t[margin + 1 + i] = total[i] end
  for i = margin + n + 2, 2 * margin + n + 2 do t[i] = last end
  return { t = t, zero = margin + 1, n = n }
end

-- start and end of each span as indexes into the padded totals
local function place(audio, spans, ratio)
  local a, b, fps, zero, n = {}, {}, M.FPS, audio.zero, audio.n
  for i = 1, #spans do
    a[i] = zero + math.min(floor(spans[i].from * ratio * fps + 0.5), n)
    b[i] = zero + math.min(floor(spans[i].to * ratio * fps + 0.5), n)
  end
  return a, b
end

-- Best shift between lo and hi for spans first..last. Also returns how far it is
-- above the average and the variance, so lead / sqrt(var) is a z-score.
local function scan(audio, a, b, first, last, lo, hi, step)
  local t = audio.t
  local scores, count = {}, 0
  local m, v = 0, 0
  for shift = lo, hi, step do
    local s = 0
    for i = first, last do s = s + t[b[i] + shift] - t[a[i] + shift] end
    count = count + 1
    scores[count] = s
    m = m + s
    v = v + s * s
  end
  m = m / count
  v = math.max(v / count - m * m, 1e-9)
  local top = 1
  for i = 2, count do if scores[i] > scores[top] then top = i end end
  return lo + (top - 1) * step, scores[top] - m, v
end

-- Different cuts: lets the delay change between spans, at SPLIT_COST a time
-- (Viterbi over the possible shifts). Returns a list of { first, last, shift }.
local function split(audio, a, b, center, tick)
  local t, step = audio.t, 10
  local reach = M.SPLIT_REACH * M.FPS
  local lo, states = center - reach, 2 * reach / step + 1
  local score, start = {}, {}            -- best total per shift, and where its section began
  for s = 1, states do score[s], start[s] = 0, 1 end
  local came_from = {}                   -- best shift right before each span
  for i = 1, #a do
    local top = 1
    for s = 2, states do if score[s] > score[top] then top = s end end
    came_from[i] = { state = top, start = start[top] }
    local jump = score[top] - M.SPLIT_COST
    local p, q = a[i] + lo - step, b[i] + lo - step
    for s = 1, states do
      p, q = p + step, q + step
      local before = score[s]
      if i > 1 and jump > before then
        before = jump
        start[s] = i
      end
      score[s] = before + t[q] - t[p]
    end
    if i % 100 == 0 then tick() end
  end
  local top = 1
  for s = 2, states do if score[s] > score[top] then top = s end end
  local sections, last, state, first = {}, #a, top, start[top]
  while true do
    table.insert(sections, 1, { first = first, last = last, shift = lo + (state - 1) * step })
    if first == 1 then break end
    local prev = came_from[first]
    last, state, first = first - 1, prev.state, prev.start
  end
  return sections
end

-- Returns { ratio, score, sections }, or nil and the reason. Cues starting at or
-- after a section's `from` (old timing) go to t * ratio + shift.
function M.align(cues, audio, tick)
  tick = tick or no_tick
  local spans = speech_spans(cues)
  if #spans < M.MIN_CUES then return nil, "few_cues" end
  local reach = M.MAX_SHIFT * M.FPS

  local best
  for i, ratio in ipairs(M.RATIOS) do
    if i > 3 and best.score >= M.CLEAR_SCORE then break end
    local a, b = place(audio, spans, ratio)
    local shift, lead, var = scan(audio, a, b, 1, #spans, -reach, reach, 40)
    local score = lead / sqrt(var)
    if not best or score > best.score then
      best = { ratio = ratio, shift = shift, score = score, a = a, b = b }
    end
    tick()
  end

  local a, b = best.a, best.b
  local function measure(s)
    s.shift = scan(audio, a, b, s.first, s.last, s.shift - 30, s.shift + 30, 1)
    -- score the section on its own
    local top, lead, var = scan(audio, a, b, s.first, s.last, s.shift - reach, s.shift + reach, 40)
    s.lead, s.var = abs(top - s.shift) <= 40 and lead or 0, var
    s.score = s.lead / sqrt(var)
    tick()
  end
  local function fit(s, shift)
    local sum = 0
    for i = s.first, s.last do sum = sum + audio.t[b[i] + shift] - audio.t[a[i] + shift] end
    return sum
  end

  local parts = split(audio, a, b, best.shift, tick)
  for _, s in ipairs(parts) do measure(s) end
  -- Music or a long quiet stretch can look like a cut. If a section isn't
  -- convincing by itself it goes with whichever neighbor suits it better.
  while #parts > 1 do
    local weak = 1
    for i = 2, #parts do if parts[i].score < parts[weak].score then weak = i end end
    if parts[weak].score >= M.MIN_SECTION then break end
    local s = table.remove(parts, weak)
    local before, after = parts[weak - 1], parts[weak]
    local into = before or after
    if before and after and fit(s, after.shift) > fit(s, before.shift) then into = after end
    into.first, into.last = math.min(into.first, s.first), math.max(into.last, s.last)
    measure(into)
  end

  local sections, lead, var = {}, 0, 0
  for _, s in ipairs(parts) do
    lead, var = lead + s.lead, var + s.var
    local prev = sections[#sections]
    if not prev or abs(prev.shift - s.shift / M.FPS) >= M.MIN_JUMP then
      sections[#sections + 1] = {
        from = prev and spans[s.first].from or -math.huge,
        shift = s.shift / M.FPS,
        cues = s.last - s.first + 1,
      }
    else
      prev.cues = prev.cues + s.last - s.first + 1
    end
  end
  local score = lead / sqrt(var)
  if score < M.MIN_SCORE + M.SECTION_SCORE * (#sections - 1) then
    return nil, "no_match", score
  end
  return { ratio = best.ratio, score = score, sections = sections }
end

-- new time for t, which is in the cue that starts at cue_from
function M.corrected(result, cue_from, t)
  local shift = result.sections[1].shift
  for i = 2, #result.sections do
    if cue_from >= result.sections[i].from then shift = result.sections[i].shift end
  end
  return t * result.ratio + shift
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
    version = "1.0",
    author = "mohak75",
    url = "https://github.com/mohak75/vlc-subsync",
    shortdesc = "Sync subtitles to audio",
    description = "Lines up a subtitle file with what is said in the movie.",
    capabilities = { "input-listener" },
  }
end

local ui = {}
local undo   -- { path, backup, saved } for the last sync

-- VLC cuts off long labels, so wrap them (labels take HTML). Always 3 lines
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
  while #lines < 3 do lines[#lines + 1] = "&nbsp;" end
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

local function describe(result)
  local s = result.sections
  local text = "Done. Subtitles moved " .. amount(s[1].shift)
  if #s > 1 then
    text = "Done. The movie is a different cut, so " .. #s .. " parts were moved separately: "
    for i = 1, #s do text = text .. (i > 1 and ", " or "") .. amount(s[i].shift) end
  end
  if result.ratio ~= 1 then
    text = text .. string.format(", and speed corrected by %.1f%%", (result.ratio - 1) * 100)
  end
  return text .. "."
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
  if #result.sections == 1 and result.ratio == 1 and abs(result.sections[1].shift) < 0.1 then
    return "Already in sync. Nothing was changed."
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
  return describe(result)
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
