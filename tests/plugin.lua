-- Run from the plugin directory with: lua tests/plugin.lua (Lua 5.4).
-- Mocks only the jarvis runtime, audio, storage and network boundaries.

local f = assert(io.open("main.lua", "r"))
local code = f:read("*a")
f:close()

-- Validate icon.svg safety & size (< 16 KB, inert SVG)
local icon_f = assert(io.open("icon.svg", "r"))
local icon_svg = icon_f:read("*a")
icon_f:close()
assert(#icon_svg > 0 and #icon_svg <= 16384, "icon.svg must be <= 16 KB")
assert(icon_svg:match("^%s*<svg") and icon_svg:find('viewBox="0 0 24 24"', 1, true), "icon.svg must be a 24x24 svg")
for _, bad in ipairs({
  "<script", "javascript:", "<foreignobject", "<iframe", "<object", "<embed",
  "<!entity", "<!doctype", 'href="http', "href='http", 'href="//', "href='//",
  "url%(http", "url%(//", "@import", "%son%a+%s*=",
}) do
  assert(not icon_svg:lower():find(bad), "Forbidden SVG construct in icon.svg: " .. bad)
end

-- Check forbidden sandbox globals are not used as code calls in main.lua
for _, forbidden in ipairs({
  "%f[%a_]os%.", "%f[%a_]io%.", "%f[%a_]package%.", "%f[%a_]require%s*%(",
  "%f[%a_]debug%.", "%f[%a_]coroutine%.", "%f[%a_]dofile%s*%(",
  "%f[%a_]loadfile%s*%(", "%f[%a_]collectgarbage%s*%(",
}) do
  assert(not code:find(forbidden), "Forbidden sandbox identifier matched: " .. forbidden)
end

-- Validate plugin.json spoiler grouping
local pj_f = assert(io.open("plugin.json", "r"))
local pj_raw = pj_f:read("*a")
pj_f:close()
for _, key in ipairs({ "pause_rewind_sec", "seek_step_sec", "volume", "speaker_bookmarks" }) do
  local block = pj_raw:match('"key"%s*:%s*"' .. key .. '"(.-)}')
  assert(block and block:find('"section"%s*:%s*"Дополнительно"'), "Setting " .. key .. " must be in Дополнительно spoiler")
end
assert(pj_raw:find('"key"%s*:%s*"default_sleep_min"'), "default_sleep_min setting missing")

local ret_pos = assert(code:find("\nreturn {\n  init = init,", 1, true))

local test_body = [=[
-- Minimal pure-Lua JSON decoder for test fixtures (objects, arrays, strings, numbers, bools, null sentinel)
local JSON_NULL = newproxy and newproxy() or setmetatable({}, { __tostring = function() return "null" end })

local function json_decode_fixture(str)
  local i = 1
  local n = #str
  local function skip_ws()
    while i <= n do
      local c = str:sub(i, i)
      if c == " " or c == "\t" or c == "\r" or c == "\n" then i = i + 1 else break end
    end
  end
  local parse_val
  local function parse_str()
    i = i + 1 -- skip "
    local out = {}
    while i <= n do
      local c = str:sub(i, i)
      if c == '"' then
        i = i + 1
        return table.concat(out)
      elseif c == "\\" then
        i = i + 1
        local esc = str:sub(i, i)
        if esc == '"' or esc == "\\" or esc == "/" then out[#out + 1] = esc
        elseif esc == "n" then out[#out + 1] = "\n"
        elseif esc == "r" then out[#out + 1] = "\r"
        elseif esc == "t" then out[#out + 1] = "\t"
        elseif esc == "u" then
          local hex = str:sub(i + 1, i + 4)
          i = i + 4
          out[#out + 1] = utf8.char(tonumber(hex, 16))
        end
        i = i + 1
      else
        out[#out + 1] = c
        i = i + 1
      end
    end
    error("unterminated string")
  end
  local function parse_arr()
    i = i + 1 -- skip [
    local out = {}
    local idx = 0
    skip_ws()
    if str:sub(i, i) == "]" then i = i + 1; return out end
    while true do
      skip_ws()
      idx = idx + 1
      out[idx] = parse_val()
      skip_ws()
      local c = str:sub(i, i)
      if c == "]" then i = i + 1; return out end
      assert(c == ",", "expected , in array at " .. i)
      i = i + 1
    end
  end
  local function parse_obj()
    i = i + 1 -- skip {
    local out = {}
    skip_ws()
    if str:sub(i, i) == "}" then i = i + 1; return out end
    while true do
      skip_ws()
      local k = parse_str()
      skip_ws()
      assert(str:sub(i, i) == ":", "expected : at " .. i)
      i = i + 1
      skip_ws()
      out[k] = parse_val()
      skip_ws()
      local c = str:sub(i, i)
      if c == "}" then i = i + 1; return out end
      assert(c == ",", "expected , in object at " .. i)
      i = i + 1
    end
  end
  parse_val = function()
    skip_ws()
    local c = str:sub(i, i)
    if c == '"' then return parse_str()
    elseif c == "[" then return parse_arr()
    elseif c == "{" then return parse_obj()
    elseif str:sub(i, i + 3) == "true" then i = i + 4; return true
    elseif str:sub(i, i + 4) == "false" then i = i + 5; return false
    elseif str:sub(i, i + 3) == "null" then i = i + 4; return nil
    else
      local num = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", i)
      assert(num and #num > 0, "unexpected token at " .. i .. ": " .. str:sub(i, i + 10))
      i = i + #num
      return tonumber(num)
    end
  end
  return parse_val()
end

local clock = 1000000
local store_data = {}
local last_status = ""
local logs = {}
local timers_after = {}
local audio_plays = {}
local audio_stops = 0
local audio_gain = 0.475
local is_online = true
local dialog_active = true
local dialog_closes = 0
local audio_state = { active = false, playing = false, buffering = false, ended = false, pos = 0, dur = 0, error = "", generation = 0 }
local fetch_handler = function(url) error("unexpected fetch: " .. tostring(url)) end

local function cyr_norm(s)
  -- Simple UTF-8 Cyrillic lowercase + ё->е + strip punctuation for tests
  local map = {
    ["А"]="а",["Б"]="б",["В"]="в",["Г"]="г",["Д"]="д",["Е"]="е",["Ё"]="е",["Ж"]="ж",["З"]="з",
    ["И"]="и",["Й"]="й",["К"]="к",["Л"]="л",["М"]="м",["Н"]="н",["О"]="о",["П"]="п",["Р"]="р",
    ["С"]="с",["Т"]="т",["У"]="у",["Ф"]="ф",["Х"]="х",["Ц"]="ц",["Ч"]="ч",["Ш"]="ш",["Щ"]="щ",
    ["Ъ"]="ъ",["Ы"]="ы",["Ь"]="ь",["Э"]="э",["Ю"]="ю",["Я"]="я",["ё"]="е",
  }
  local out = tostring(s or ""):gsub("[A-Z]", string.lower)
  for k, v in pairs(map) do out = out:gsub(k, v) end
  for _, sym in ipairs({ "«", "»", "—", "–" }) do out = out:gsub(sym, " ") end
  out = out:gsub("[%p]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
  return out
end

jarvis = {
  settings = { pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = false },
  now = function() return clock end,
  online = function() return is_online end,
  log = function(s) logs[#logs + 1] = tostring(s) end,
  status = function(s) last_status = tostring(s) end,
  norm = cyr_norm,
  normalize = cyr_norm,
  urlencode = function(s)
    return tostring(s):gsub("([^%w%-_%.~])", function(c) return string.format("%%%02X", string.byte(c)) end)
  end,
  json = {
    decode = json_decode_fixture,
    encode = function() return "{}" end,
  },
  store = {
    get = function(k) return store_data[k] end,
    set = function(k, v) store_data[k] = v end,
  },
  timers = {
    every = function() return 1 end,
    after = function(ms, fn) timers_after[#timers_after + 1] = fn; return #timers_after end,
    cancel = function() end,
  },
  dialog = {
    active = function() return dialog_active end,
    close = function() dialog_closes = dialog_closes + 1; return dialog_active end,
  },
  fetch = function(url, opts) return fetch_handler(url, opts) end,
  audio = {
    play = function(url, opts)
      audio_state.generation = audio_state.generation + 1
      audio_state.active = true
      audio_state.playing = true
      audio_state.ended = false
      audio_state.error = ""
      audio_state.pos = opts.start_sec or 0
      audio_state.dur = opts.duration or 0
      audio_plays[#audio_plays + 1] = { url = url, start_sec = opts.start_sec or 0, duration = opts.duration or 0 }
      return { ok = true, generation = audio_state.generation }
    end,
    stop = function()
      audio_stops = audio_stops + 1
      audio_state.active = false
      audio_state.playing = false
      return true
    end,
    set_gain = function(v) audio_gain = v; return true end,
    state = function() return audio_state end,
  },
}

local function flush_timers()
  local q = timers_after
  timers_after = {}
  for _, fn in ipairs(q) do fn() end
end

-- 1. HTML listing parser tests (desktop + mobile + slug-only + litres + entities)
local desktop_html = [[
<html><body>
<div class="bookitem">
  <a class="bookitem_cover" href="/book/garri-potter-i-metody-racionalnogo-myshlenija/">
    <img class="bookitem_cover_img" src="https://s5.knigavuhe.org/1/covers/11675/2-1.jpg?v=2" alt="alt" />
  </a>
  <div class="bookitem_right">
    <div class="bookitem_name">
      <a href="/book/garri-potter-i-metody-racionalnogo-myshlenija/" class="bookitem_name"> <span class="highlight_keyword">Гарри</span> Поттер &amp; Методы</a>
      <span class="bookitem_author">
        <span class="bookitem_author_label">автор</span>
        <a href="/author/ehliezer-judkovski/">Элиезер Юдковский</a>
      </span>
    </div>
    <div class="bookitem_genre"><a href="/genre/fantastika/">Фантастика</a></div>
    <div class="bookitem_meta">
      <div class="bookitem_meta_block">
        <span class="bookitem_icon -reader"></span>
        <span class="bookitem_meta_label">Читают</span>
        <a href="/reader/aleksandr-nikolenko/">Александр Николенко</a>,
        <a href="/reader/omnomnom/">Омномном</a>
      </div>
      <div class="bookitem_meta_block">
        <span class="bookitem_icon -time"></span>
        <span class="bookitem_meta_time">52 часа 10 минут</span>
      </div>
    </div>
  </div>
</div>
<div class="bookitem">
  <a class="bookitem_cover" href="/book/546-uznik/">
    <img class="bookitem_cover_img" src="https://s5.knigavuhe.org/1/covers/546/2-1.jpg" />
  </a>
  <div class="bookitem_name">
    <a href="/book/546-uznik/" class="bookitem_name">&laquo;Узник Азкабана&raquo;</a>
    <span class="bookitem_author"><a href="/author/r/">Дж. К. Роулинг</a></span>
  </div>
  <div class="bookitem_meta_block">
    <span class="bookitem_icon -reader"></span>
    <a href="/reader/kljukvin/">Александр Клюквин</a>
  </div>
  <div class="bookitem_meta_block">
    <span class="bookitem_icon -time"></span>
    <span class="bookitem_meta_time">11 часов 22 минуты</span>
  </div>
</div>
<span class="bookitem" id="book16572">
  <div class="bookitem_name"><a href="/book/vojjna-i-mir-2/" class="bookitem_name">Война и мир</a></div>
  <div class="bookitem_meta_block -litres"><span class="bookitem_icon -litres"></span></div>
</span>
<span class="bookitem" id="book1127">
  <a class="bookitem_cover" href="/book/warhammer-kozyr/">
    <img class="bookitem_cover_img" src="https://p1.knigavuhe.org/5/1/covers/1127/2-1.jpg" />
  </a>
  <div class="bookitem_name"><a href="/book/warhammer-kozyr/" class="bookitem_name">Warhammer 40000</a></div>
  <div class="bookitem_meta_block"><span class="bookitem_icon -author"></span><a href="/author/a/">Имодиум Генерал</a></div>
  <div class="bookitem_meta_block"><span class="bookitem_icon -reader"></span><a href="/reader/r/">ravenhan</a></div>
</span>
<div class="paginator"><a href="/search/?q=x&page=2">2</a></div>
</body></html>
]]

local parsed = parse_listing_html(desktop_html)
assert(#parsed == 4, "expected 4 raw cards, got " .. #parsed)
assert(parsed[1].id == "11675", "slug book should extract id from cover: " .. tostring(parsed[1].id))
assert(parsed[1].title == "Гарри Поттер & Методы", "unexpected title: " .. parsed[1].title)
assert(parsed[1].author == "Элиезер Юдковский", "unexpected author: " .. parsed[1].author)
assert(parsed[1].reader == "Александр Николенко, Омномном", "unexpected reader: " .. parsed[1].reader)
assert(parsed[1].duration_text == "52 часа 10 минут")
assert(parsed[2].id == "546" and parsed[2].title == "«Узник Азкабана»")
assert(parsed[3].is_litres == true)
assert(parsed[4].id == "1127" and parsed[4].author == "Имодиум Генерал" and parsed[4].reader == "ravenhan")

local filtered = filter_and_sort_cards(parsed, "Клюквин")
assert(#filtered == 3, "LitRes card should be filtered out")
assert(filtered[1].id == "546", "preferred reader should be boosted first")

-- 2. Book data JSON parser tests (including sentinel null, errors, LitRes)
local sample_json = [[
[null, {"result": {"init_data": {
  "id": 5230,
  "book": {"id": 5230, "name": "Гарри Поттер и философский камень", "url": "/book/5230-hp/", "cover": "https://s5.knigavuhe.org/1/covers/5230/3-1.jpg"},
  "playlist": [
    {"id": 101, "title": "Глава 1", "url": "https://s8.knigavuhe.org/1/audio/5230/hash1/01.mp3?1", "duration_float": 300.5, "error": 0, "player_data": {"authors": "Дж. К. Роулинг", "readers": "Александр Клюквин", "series": "Гарри Поттер", "url_refresh_at": 1999999999}},
    {"id": 102, "title": "Глава 2", "url": "https://s8.knigavuhe.org/1/audio/5230/hash2/02.mp3?1", "duration_float": 240.0, "error": 0},
    {"id": 103, "title": "Битая", "url": "https://s8.knigavuhe.org/1/audio/5230/hash3/03.mp3?1", "duration_float": 100.0, "error": 1}
  ],
  "covers": [{"src": "https://s5.knigavuhe.org/1/covers/5230/3.jpg"}]
}}}]
]]
local bd = parse_book_data_json(sample_json, "5230")
assert(bd.id == "5230" and #bd.chapters == 2)
assert(bd.author == "Дж. К. Роулинг" and bd.reader == "Александр Клюквин")
assert(bd.cover == "https://s5.knigavuhe.org/1/covers/5230/3.jpg")

local ok_err, err_msg = pcall(parse_book_data_json, '[{"code":404,"message":"Route not found"}, null]', "999")
assert(not ok_err and err_msg:find("Route not found", 1, true))

local ok_litres, litres_msg = pcall(parse_book_data_json,
  '[null, {"result": {"init_data": {"id": 16572, "book": {"id": 16572, "name": "Война и мир"}, "playlist": [{"id": 1, "url": "https://www.litres.ru/book/123/", "error": 0}]}}}]',
  "16572")
assert(not ok_litres and litres_msg:find("ЛитРес", 1, true))

assert(extract_book_id_from_html('<script>new BookPlayer(11675, {});</script>') == "11675")
assert(extract_book_id_from_html('<script>cur.book = {"id":5230,"name":"x"};</script>') == "5230")

-- 3. Playback, smart rewind, auto-advance, URL refresh on error, cross-chapter seek, sleep timer
local fetch_count_5230 = 0
fetch_handler = function(url)
  if url:find("/ajax/book_data/5230/", 1, true) then
    fetch_count_5230 = fetch_count_5230 + 1
    local body = sample_json:gsub("hash1", "hash1_v" .. fetch_count_5230)
    return { ok = true, status = 200, body = body }
  elseif url:find("/search/", 1, true) or url:find("/popular/", 1, true) or url:find("/new/", 1, true) then
    return { ok = true, status = 200, body = desktop_html }
  end
  return { ok = false, status = 404, body = "" }
end

init()
local rep = music({ op = "play_playlist", args = { id = "book:5230" } })
assert(rep.state.playing == true and state.chapter_idx == 1 and state.pos == 0)
assert(rep.state.dur == 300.5, "expected chapter dur 300.5, got " .. tostring(rep.state.dur))
assert(rep.state.total_pos == 0 and rep.state.total_dur == 540.5, "expected total 0/540.5, got " .. tostring(rep.state.total_pos) .. "/" .. tostring(rep.state.total_dur))
assert(rep.state.chapter == 1 and rep.state.chapters == 2, "expected chapter 1/2")
assert(rep.state.display and rep.state.display.mode == "total_remaining" and rep.state.display.chapter == false and rep.state.display.text == "1-2")
assert(audio_plays[#audio_plays].url:find("hash1_v1", 1, true))

-- Advance time & simulate pause -> smart rewind by 5s (banner cleared after 3s)
audio_state.pos = 120
clock = clock + 15000
on_tick()
assert(state.books["5230"].pos == 120)
local st_ch1 = remote_state()
assert(st_ch1.pos == 120 and st_ch1.total_pos == 120 and st_ch1.total_dur == 540.5 and st_ch1.chapter == 1 and st_ch1.chapters == 2)
assert(st_ch1.display and st_ch1.display.text == nil and st_ch1.display.chapter == false, "chapter banner must stop after 3s")

music({ op = "pause" })
assert(state.phase == "paused" and state.pos == 115, "pause should rewind 5s, got " .. tostring(state.pos))

music({ op = "resume" })
assert(audio_plays[#audio_plays].start_sec == 115)

-- Cross-chapter seek forward: 115 + 200 = 315 > 300.5 -> chapter 2 at ~14.5s
music({ op = "seek", args = { delta = 200 } })
assert(state.chapter_idx == 2 and state.pos > 14 and state.pos < 15)
local st_ch2 = remote_state()
assert(st_ch2.dur == 240 and st_ch2.chapter == 2 and st_ch2.chapters == 2)
assert(math.abs(st_ch2.total_pos - 315.0) < 0.2, "expected total_pos ~315.0, got " .. tostring(st_ch2.total_pos))

-- Cross-chapter seek backward: 14.5 - 30 = -15.5 -> chapter 1 at 300.5 - 15.5 = 285s
music({ op = "seek", args = { delta = -30 } })
assert(state.chapter_idx == 1 and state.pos > 284 and state.pos < 286)

-- Audio error triggers forced book_data refresh once and retries same chapter/pos
audio_state.playing = false
audio_state.ended = true
audio_state.error = "HTTP 403"
on_tick()
assert(fetch_count_5230 == 2, "should refresh book_data on expired link")
assert(state.chapter_idx == 1 and audio_plays[#audio_plays].url:find("hash1_v2", 1, true))

-- Natural chapter end advances to chapter 2
audio_state.playing = false
audio_state.ended = true
audio_state.error = ""
on_tick()
assert(state.chapter_idx == 2, "should auto-advance to chapter 2")

-- Sleep timer at end of chapter pauses cleanly
local sleep_reply = command("выключи книгу в конце главы")
assert(sleep_reply and state.sleep_end_of_chapter == true)
audio_state.playing = false
audio_state.ended = true
audio_state.error = ""
on_tick()
assert(state.phase == "paused" and state.sleep_end_of_chapter == false)

-- Timed sleep timer pauses when clock reaches deadline
music({ op = "resume" })
local sleep_min_reply = command("выключи книгу через 10 минут")
assert(sleep_min_reply and state.sleep_until_ms == clock + 600000)
clock = clock + 601000
on_tick()
assert(state.phase == "paused" and state.sleep_until_ms == 0)

-- Volume ducking + setting multiplier
configure({ pause_rewind_sec = 5, seek_step_sec = 30, volume = 50, preferred_reader = "" })
volume({ v = 0.4 })
assert(math.abs(audio_gain - 0.2) < 0.001, "expected gain 0.2, got " .. tostring(audio_gain))

-- 4. Voice commands & no false positives
assert(command("какая погода сегодня") == nil)
assert(command("переведи слово книга") == nil)
assert(command("включи яндекс музыку") == nil)
local st_reply = command("что за книга")
assert(st_reply and st_reply:find("Гарри Поттер", 1, true))

local play_cmd = command("включи книгу гарри поттер")
assert(play_cmd and play_cmd:find("гарри поттер", 1, true))
flush_timers()

-- 5. Panel actions & LLM tools
local pa1 = panel_action({ action = "add-book", step = "", value = "" })
assert(pa1.prompt and pa1.prompt.step == "book-url")
local pa2 = panel_action({ action = "add-book", step = "book-url", value = "https://knigavuhe.org/book/5230-hp/" })
assert(pa2.message:find("Добавлена книга", 1, true) and state.books["5230"].liked == true)

local lib = music({ op = "library", args = {} }).value
assert(lib.liked == true and lib.liked_count == 1 and #lib.playlists >= 2)

local search_tool = tools[1].handler({ query = "гарри поттер" })
assert(search_tool:find("11675", 1, true))
local lib_tool = tools[3].handler({ action = "favorites" })
assert(lib_tool:find("5230", 1, true))

-- 6. Auto-close dialog (jarvis.dialog.close) on playback tools, NOT on search/status/pause/stop
local closes_before = dialog_closes
tools[1].handler({ query = "гарри поттер" })
assert(dialog_closes == closes_before, "search tool must not close dialog")
tools[4].handler({ action = "status" })
assert(dialog_closes == closes_before, "status tool must not close dialog")
tools[2].handler({ book_id = "5230", chapter = 1 })
assert(dialog_closes == closes_before + 1, "play tool should close dialog")
tools[4].handler({ action = "next_chapter" })
assert(dialog_closes == closes_before + 2, "next_chapter tool should close dialog")
tools[4].handler({ action = "pause" })
assert(dialog_closes == closes_before + 2, "pause tool must not close dialog")
tools[4].handler({ action = "resume" })
assert(dialog_closes == closes_before + 3, "resume tool should close dialog")
tools[4].handler({ action = "stop" })
assert(dialog_closes == closes_before + 3, "stop tool must not close dialog")
local idle_st = remote_state()
assert(idle_st.active == false and idle_st.dur == nil and idle_st.total_pos == nil and idle_st.chapter == nil)

-- 7. Offline check (jarvis.online() == false) fails fast without hitting network
is_online = false
local offline_res = tools[1].handler({ query = "дюна" })
assert(offline_res:find("Нет подключения к интернету", 1, true), "unexpected offline msg: " .. tostring(offline_res))
is_online = true

-- 8. Per-speaker bookmarks (disabled by default, independent positions when enabled)
assert(cfg.speaker_bookmarks == false, "speaker_bookmarks must default to false")
local sample_json_546 = sample_json:gsub("5230", "546"):gsub("Гарри Поттер и философский камень", "Узник Азкабана")
local orig_fetch = fetch_handler
fetch_handler = function(url)
  if url:find("/ajax/book_data/546/", 1, true) then
    return { ok = true, status = 200, body = sample_json_546 }
  end
  return orig_fetch(url)
end
configure({ pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = true })
assert(cfg.speaker_bookmarks == true)

local ctx_alice = { speaker = { id = "spk_alice", name = "Алиса" } }
local ctx_bob = { speaker = { id = "spk_bob", name = "Боб" } }

-- Alice starts book 5230 and reaches chapter 2, 90s
command("включи книгу 5230", ctx_alice)
assert(remote_state().active == true and remote_state().playing == true, "command should immediately mark buffering for adopt_from_command")
flush_timers()
assert(state.active_speaker_id == "spk_alice" and state.book_id == "5230" and state.chapter_idx == 1)
music({ op = "seek", args = { delta = 390 } }) -- -> chapter 2, ~89.5s
assert(state.chapter_idx == 2 and state.pos > 89 and state.pos < 90)
command("останови книгу", ctx_alice)
assert(state.phase == "idle" and state.book_id == "" and state.active_speaker_id == "")

-- Bob opens the SAME book 5230 -> starts fresh at chapter 1, 0s (does NOT jump to Alice's chapter 2!)
command("включи книгу 5230", ctx_bob)
flush_timers()
assert(state.active_speaker_id == "spk_bob" and state.book_id == "5230" and state.chapter_idx == 1 and state.pos == 0)
audio_state.pos = 40
clock = clock + 15000
on_tick()
command("включи книгу 546", ctx_bob)
flush_timers()
assert(state.book_id == "546" and state.active_speaker_id == "spk_bob")
command("останови книгу", ctx_bob)

-- Reload from storage to confirm speaker bookmarks survive restart
load_storage()
local alice_status = command("что за книга", ctx_alice)
assert(alice_status and alice_status:find("глава 2", 1, true), "Alice status should remember chapter 2: " .. tostring(alice_status))
local bob_status = command("что за книга", ctx_bob)
assert(bob_status and bob_status:find("Узник Азкабана", 1, true), "Bob status should remember book 546: " .. tostring(bob_status))

-- Alice says "продолжи книгу" -> resumes book 5230 at chapter 2 (~84.5s after 5s smart rewind)
command("продолжи книгу", ctx_alice)
assert(remote_state().active == true and remote_state().playing == true)
flush_timers()
assert(state.book_id == "5230" and state.chapter_idx == 2 and state.pos > 84 and state.pos < 85, "Alice resume pos: " .. tostring(state.pos))

-- Bob says "продолжи книгу" -> resumes book 546 at chapter 1
command("продолжи книгу", ctx_bob)
flush_timers()
assert(state.book_id == "546" and state.chapter_idx == 1)
command("останови книгу", ctx_bob)

-- Music provider op="play" with args.speaker (from core play_music) respects speaker bookmarks
music({ op = "play", args = { query = "", speaker = ctx_alice.speaker } })
assert(state.book_id == "5230" and state.chapter_idx == 2 and state.active_speaker_id == "spk_alice")
halt(false)

-- Command "следующая глава" when idle immediately marks buffering for adopt_from_command
command("следующая глава", ctx_alice)
assert(remote_state().active == true and remote_state().playing == true)
flush_timers()
assert(state.book_id == "5230")
halt(false)

-- 9. Plugin clock display override settings (mode + chapter toggle)
configure({
  pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = false,
  clock_display = "Как в настройках колонки", clock_show_chapter = false,
})
music({ op = "play_playlist", args = { id = "book:5230", index = 0 } })
local st_def = remote_state()
assert(st_def.display and st_def.display.mode == nil and st_def.display.chapter == false)
assert(st_def.chapter == nil and st_def.chapters == nil, "chapters should be hidden when clock_show_chapter=false")
configure({
  pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = false,
  clock_display = "От начала главы", clock_show_chapter = true,
})
local st_ov = remote_state()
assert(st_ov.display and st_ov.display.mode == "elapsed" and st_ov.display.chapter == false and st_ov.display.text == nil)
assert(st_ov.chapter == 1 and st_ov.chapters == 2)
-- Same-chapter seek does not re-flash chapter banner
clock = clock + 5000
music({ op = "seek", args = { delta = 15 } })
assert(remote_state().display.text == nil, "same-chapter seek must not re-flash chapter")
-- Switching chapter flashes new chapter banner for 3s, then clears
music({ op = "next" })
assert(remote_state().display.text == "2-2", "chapter switch should flash 2-2")
clock = clock + 3500
assert(remote_state().display.text == nil, "chapter banner must clear after 3s")
halt(false)

-- 10. Default auto-sleep timer (off by default; auto-arms on play/resume, does not reset on chapter change)
assert(cfg.default_sleep_min == 0, "default_sleep_min must default to 0")
configure({
  pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = false,
  clock_display = "До конца книги", clock_show_chapter = true, default_sleep_min = 30,
})
music({ op = "play_playlist", args = { id = "book:5230", index = 0 } })
assert(state.sleep_is_auto == true and state.sleep_until_ms == clock + 30 * 60 * 1000)
local original_deadline = state.sleep_until_ms
-- Live audio.state().pos is reflected immediately in remote_state() without waiting for on_tick()
state.phase = "playing"
audio_state.pos = 42.3
assert(math.abs(remote_state().pos - 42.3) < 0.05, "remote_state should read live audio pos")
-- Auto-advancing to chapter 2 keeps the same auto-sleep deadline
clock = clock + 10 * 60 * 1000
audio_state.playing = false
audio_state.ended = true
audio_state.error = ""
on_tick()
assert(state.chapter_idx == 2 and state.sleep_until_ms == original_deadline)
-- Reaching deadline pauses playback
clock = original_deadline + 1000
on_tick()
assert(state.phase == "paused" and state.sleep_until_ms == 0)
-- Resuming re-arms default sleep timer cleanly
music({ op = "resume" })
assert(state.sleep_is_auto == true and state.sleep_until_ms == clock + 30 * 60 * 1000)
-- Disabling default_sleep_min cancels auto-armed timer immediately
configure({
  pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = false,
  clock_display = "До конца книги", clock_show_chapter = true, default_sleep_min = 0,
})
assert(state.sleep_until_ms == 0 and state.sleep_is_auto == false)
halt(false)

print("All knigavuhe plugin tests passed!")
]=]

assert(load(code:sub(1, ret_pos) .. test_body, "@main.lua"))()
