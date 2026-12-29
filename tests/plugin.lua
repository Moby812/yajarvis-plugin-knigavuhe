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

-- Validate plugin.json v1.3.0 manifest fields (spoiler, types, live_page, widgets, visible_if, actions)
local pj_f = assert(io.open("plugin.json", "r"))
local pj_raw = pj_f:read("*a")
pj_f:close()
for _, key in ipairs({ "pause_rewind_sec", "seek_step_sec", "volume", "speaker_bookmarks" }) do
  local block = pj_raw:match('"key"%s*:%s*"' .. key .. '"(.-)}')
  assert(block and block:find('"section"%s*:%s*"Дополнительно"'), "Setting " .. key .. " must be in Дополнительно spoiler")
end
assert(pj_raw:find('"key"%s*:%s*"default_sleep_min"'), "default_sleep_min setting missing")
assert(pj_raw:find('"types"%s*:%s*%[%s*"music"%s*,%s*"widget"%s*%]'), "types must include music and widget")
assert(pj_raw:find('"live_page"%s*:%s*true'), "live_page must be true")
assert(pj_raw:find('"widgets"%s*:%s*%[') and pj_raw:find('"id"%s*:%s*"reading"'), "reading widget declaration missing")
assert(pj_raw:find('"visible_if"%s*:%s*%['), "visible_if on clock_show_chapter missing")
assert(pj_raw:find('"id"%s*:%s*"manage%-shelf"'), "manage-shelf action missing")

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
local async_fetches = {}
local sync_fetch_count = 0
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
  fetch = function(url, opts)
    sync_fetch_count = sync_fetch_count + 1
    return fetch_handler(url, opts)
  end,
  fetch_async = function(url, opts, cb)
    async_fetches[#async_fetches + 1] = { url = url, opts = opts, cb = cb }
  end,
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

local function flush_async()
  local q = async_fetches
  async_fetches = {}
  for _, req in ipairs(q) do
    local ok, res = pcall(fetch_handler, req.url, req.opts)
    if ok then
      req.cb(res)
    else
      req.cb({ ok = false, status = 0, error = tostring(res) })
    end
  end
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
      <div class="bookitem_meta_block">
        <span class="bookitem_icon -views"></span>
        <span class="bookitem_meta_label -not_last">12 345</span>
      </div>
    </div>
  </div>
</div>
<div class="bookitem">
  <a class="bookitem_cover" href="/book/kak-priruchit-drakona-1/">
    <img class="bookitem_cover_img" src="https://s5.knigavuhe.org/1/covers/21373/1-1.jpg?v=2" />
  </a>
  <div class="bookitem_right">
    <div class="bookitem_name">
      <a href="/book/kak-priruchit-drakona-1/" class="bookitem_name">Как приручить дракона</a>
    </div>
    <div class="bookitem_about">Заблокированная книга без статистики</div>
    <div class="bookitem_meta">
      <div class="bookitem_meta_block"><span class="bookitem_icon -reader"></span><a href="/reader/larionov/">Сергей Ларионов</a></div>
      <div class="bookitem_meta_block"><span class="bookitem_icon -time"></span><span class="bookitem_meta_time">4 часа 59 минут</span></div>
    </div>
  </div>
</div>
<div class="bookitem">
  <a class="bookitem_cover" href="/book/igra-za-prestol/">
    <img class="bookitem_cover_img" src="https://s9.knigavuhe.org/1/covers/46074/1-1.jpg?v=1" />
  </a>
  <div class="bookitem_right">
    <div class="bookitem_name">
      <a href="/book/igra-za-prestol/" class="bookitem_name">Игра за престол</a>
    </div>
    <div class="bookitem_about">Доступная книга без просмотров, но с комментариями</div>
    <div class="bookitem_meta">
      <div class="bookitem_meta_block"><span class="bookitem_icon -reader"></span><a href="/reader/f/">Дмитрий Файнштейн</a></div>
      <div class="bookitem_meta_block"><span class="bookitem_icon -comments"></span><span>12</span></div>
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
assert(#parsed == 6, "expected 6 raw cards, got " .. #parsed)
assert(parsed[1].id == "11675" and parsed[1].is_blocked == false, "slug book should extract id from cover: " .. tostring(parsed[1].id))
assert(parsed[1].title == "Гарри Поттер & Методы", "unexpected title: " .. parsed[1].title)
assert(parsed[1].author == "Элиезер Юдковский", "unexpected author: " .. parsed[1].author)
assert(parsed[1].reader == "Александр Николенко, Омномном", "unexpected reader: " .. parsed[1].reader)
assert(parsed[1].duration_text == "52 часа 10 минут")
assert(parsed[2].id == "21373" and parsed[2].is_blocked == true, "blocked book without stats must be flagged")
assert(parsed[3].id == "46074" and parsed[3].is_blocked == false, "book with comments but no views must stay available")
assert(parsed[4].id == "546" and parsed[4].title == "«Узник Азкабана»")
assert(parsed[5].is_litres == true)
assert(parsed[6].id == "1127" and parsed[6].author == "Имодиум Генерал" and parsed[6].reader == "ravenhan")

local filtered = filter_and_sort_cards(parsed, "Клюквин")
assert(#filtered == 4, "LitRes and blocked cards should be filtered out, got " .. #filtered)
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

local ok_nobook, nobook_msg = pcall(parse_book_data_json, '["no book files", null]', "21373")
assert(not ok_nobook and nobook_msg:find("заблокирована правообладателем", 1, true), "unexpected blocked msg: " .. tostring(nobook_msg))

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

-- 11. can_prev in build_snapshot() (NowPlaying.svelte 0.11.8+)
music({ op = "play_playlist", args = { id = "book:5230", index = 0 } })
assert(build_snapshot().can_prev == false, "chapter 1 at 0s must disable prev")
state.phase = "playing"
audio_state.pos = 12
assert(build_snapshot().can_prev == true, "chapter 1 past 8s must enable prev (restart chapter)")
music({ op = "next" })
audio_state.pos = 0
assert(state.chapter_idx == 2 and build_snapshot().can_prev == true, "chapter 2 at 0s must enable prev")
halt(false)

-- 12. Async catalog prefetch & stale-while-revalidate (jarvis.fetch_async 0.11.9+)
state.catalog_cache = {}
state.catalog_inflight = {}
async_fetches = {}
timers_after = {}
init()
flush_timers()
assert(#async_fetches == 1 and async_fetches[1].url:find("/popular/", 1, true), "init should warm up /popular/ async")
flush_async()
assert(state.catalog_cache["/popular/"] and #state.catalog_cache["/popular/"].items == 4)
local sync_before = sync_fetch_count
local lib_async = music({ op = "library", args = { refresh = true } }).value
assert(sync_fetch_count == sync_before, "library refresh with cache must not block on sync fetch")
assert(#async_fetches == 1, "stale/refresh library should trigger background fetch_async")
assert(#lib_async.playlists >= 2)
flush_async()

-- Background book_data refresh near URL expiry via fetch_async
music({ op = "play_playlist", args = { id = "book:5230", index = 0 } })
state.phase = "playing"
state.book_cache["5230"].fetched_at = clock - (BOOK_URL_TTL_MS - 1800 * 1000)
state.last_progress_save_ms = clock - PROGRESS_SAVE_INTERVAL_MS - 100
async_fetches = {}
on_tick()
assert(#async_fetches == 1 and async_fetches[1].url:find("/ajax/book_data/5230/", 1, true), "near-expiry book should pre-refresh async")
flush_async()
assert(state.book_cache["5230"].fetched_at == clock)
halt(false)

-- 13. ctx.speaker support in knigavuhe_control & knigavuhe_library tools (0.11.9+)
configure({
  pause_rewind_sec = 5, seek_step_sec = 30, volume = 100, preferred_reader = "", speaker_bookmarks = true,
  clock_display = "До конца книги", clock_show_chapter = true, default_sleep_min = 0,
})
local alice_st_tool = tools[4].handler({ action = "status" }, ctx_alice)
assert(alice_st_tool:find("Гарри Поттер", 1, true) and alice_st_tool:find("глава 2", 1, true), "control status must use ctx.speaker: " .. alice_st_tool)
local bob_st_tool = tools[4].handler({ action = "status" }, ctx_bob)
assert(bob_st_tool:find("Узник Азкабана", 1, true), "control status for Bob: " .. bob_st_tool)
local alice_list_tool = tools[3].handler({ action = "list" }, ctx_alice)
assert(alice_list_tool:find("^1%. Гарри Поттер") and alice_list_tool:find("глава 2", 1, true), "library list must prioritize Alice's book & progress: " .. alice_list_tool)
local bob_resume_tool = tools[4].handler({ action = "resume" }, ctx_bob)
assert(bob_resume_tool:find("Продолжаю", 1, true) and state.book_id == "546" and state.active_speaker_id == "spk_bob")
halt(false)
local bob_goto_tool = tools[4].handler({ action = "goto_chapter", value = 2 }, ctx_bob)
assert(bob_goto_tool:find("Глава 2", 1, true) and state.book_id == "546" and state.chapter_idx == 2)
halt(false)

-- 14. Live settings page (page_render 0.11.9+)
music({ op = "play_playlist", args = { id = "book:5230", index = 0 } })
command("выключи книгу через 20 минут")
local pr_off = page_render({ values = { clock_display = "Часы", speaker_bookmarks = false } })
assert(pr_off.fields.clock_show_chapter and pr_off.fields.clock_show_chapter.hidden == true, "clock_show_chapter should hide when clock_display=Часы")
local pr_rem = page_render({ values = { clock_display = "До конца книги", speaker_bookmarks = true } })
assert(pr_rem.fields.clock_show_chapter.hidden == false and pr_rem.fields.clock_show_chapter.hint:find("1%-2"))
assert(pr_rem.fields.clock_display.hint:find("осталось", 1, true))
assert(pr_rem.fields.default_sleep_min.hint:find("активен таймер сна", 1, true))
assert(pr_rem.fields.preferred_reader.hint:find("Александр Клюквин", 1, true))
assert(pr_rem.fields.speaker_bookmarks.hint:find("Алиса", 1, true) or pr_rem.fields.speaker_bookmarks.hint:find("Боб", 1, true))

-- 15. Home screen widget (widget_render & widget_action 0.11.9+)
local w_active = widget_render({ id = "reading" })
assert(w_active.title:find("Гарри Поттер", 1, true) and w_active.badge == "Читает" and w_active.accent == "ok")
assert(w_active.blocks[1].type == "progress" and w_active.blocks[1].label:find("Глава 1 из 2", 1, true))
-- Row 1: Pause/Resume, Prev, Next, Favorite (rightmost)
assert(w_active.blocks[2].type == "actions" and #w_active.blocks[2].items == 4)
assert(w_active.blocks[2].items[1].action == "pause")
assert(w_active.blocks[2].items[2].action == "prev-chapter")
assert(w_active.blocks[2].items[3].action == "next-chapter")
assert(w_active.blocks[2].items[4].action == "toggle-like")
-- Row 2: Sleep timer buttons
assert(w_active.blocks[3].type == "actions" and #w_active.blocks[3].items >= 2)
-- Shelf rows: 1 book per row as toggle blocks (active book checked=true, other checked=false)
assert(w_active.blocks[4] and w_active.blocks[4].type == "toggle" and w_active.blocks[4].action == "book-5230" and w_active.blocks[4].checked == true)
assert(w_active.blocks[5] and w_active.blocks[5].type == "toggle" and w_active.blocks[5].action == "book-546" and w_active.blocks[5].checked == false)
for bi = 2, 3 do
  for _, btn in ipairs(w_active.blocks[bi].items) do
    assert(btn.action:match("^[a-z0-9][a-z0-9%-]+$"), "invalid widget action id: " .. tostring(btn.action))
    assert(utf8.len(btn.label) <= 48, "widget button label > 48 chars: " .. tostring(btn.label))
  end
end

local wa_pause = widget_action({ id = "reading", action = "pause" })
assert(state.phase == "paused" and wa_pause.badge == "Пауза" and wa_pause.message:find("паузу", 1, true))
local wa_resume = widget_action({ id = "reading", action = "resume" })
assert(is_playing() and wa_resume.badge == "Читает")
local wa_sleep1 = widget_action({ id = "reading", action = "sleep-add" })
assert(state.sleep_until_ms == clock + 15 * 60 * 1000 and wa_sleep1.message:find("15 мин", 1, true))
local wa_sleep2 = widget_action({ id = "reading", action = "sleep-add" })
assert(state.sleep_until_ms == clock + 30 * 60 * 1000 and wa_sleep2.message:find("30 мин", 1, true))
local wa_sleep_ch = widget_action({ id = "reading", action = "sleep-chapter" })
assert(state.sleep_end_of_chapter == true and wa_sleep_ch.message:find("конце главы", 1, true))
local wa_sleep_cancel = widget_action({ id = "reading", action = "sleep-cancel" })
assert(state.sleep_end_of_chapter == false and state.sleep_until_ms == 0)
local wa_next = widget_action({ id = "reading", action = "next-chapter" })
assert(state.chapter_idx == 2 and wa_next.blocks[1].label:find("Глава 2 из 2", 1, true))
local wa_prev = widget_action({ id = "reading", action = "prev-chapter" })
assert(state.chapter_idx == 1 and wa_prev.blocks[1].label:find("Глава 1 из 2", 1, true))
local wa_toggle_other = widget_action({ id = "reading", action = "book-546", payload = { checked = true } })
assert(state.book_id == "546" and wa_toggle_other.title:find("Узник Азкабана", 1, true) and wa_toggle_other.blocks[4].checked == true)
local wa_toggle_off = widget_action({ id = "reading", action = "book-546", payload = { checked = false } })
assert(state.phase == "paused" and wa_toggle_off.blocks[4].checked == false)
-- Switch back to 5230 via toggle so subsequent shelf tests keep 5230 active
widget_action({ id = "reading", action = "book-5230", payload = { checked = true } })
assert(state.book_id == "5230" and is_playing())
local was_liked = state.books["5230"].liked
local wa_like = widget_action({ id = "reading", action = "toggle-like" })
assert(state.books["5230"].liked == (not was_liked) and wa_like.message ~= "")

-- 15b. Widget auto-hides finished (>=99%) books + "Показать прослушанные (N)" + Variant A delete mode
-- Initially neither 5230 nor 546 is finished -> no "Показать прослушанные" button, only "Убрать книги"
local w_no_fin = widget_render({ id = "reading" })
local footer_no_fin = w_no_fin.blocks[#w_no_fin.blocks]
assert(footer_no_fin.type == "actions" and #footer_no_fin.items == 1 and footer_no_fin.items[1].action == "delete-mode")

-- Mark 546 as 100% finished -> hidden from shelf toggles, "Показать прослушанные (1)" appears
state.books["546"].pct = 100
local w_with_fin = widget_render({ id = "reading" })
for _, blk in ipairs(w_with_fin.blocks) do
  assert(not (blk.type == "toggle" and blk.action == "book-546"), "finished book 546 must be hidden automatically")
end
local footer_fin = w_with_fin.blocks[#w_with_fin.blocks]
assert(footer_fin.type == "actions" and footer_fin.items[1].action == "toggle-finished" and footer_fin.items[1].label == "Показать прослушанные (1)")
assert(footer_fin.items[2].action == "delete-mode")

-- Toggle show finished -> 546 reappears in list & button changes to "Скрыть прослушанные"
local w_shown_fin = widget_action({ id = "reading", action = "toggle-finished" })
local saw_546 = false
for _, blk in ipairs(w_shown_fin.blocks) do
  if blk.type == "toggle" and blk.action == "book-546" then saw_546 = true end
end
assert(saw_546, "toggling show finished must reveal book 546")
assert(w_shown_fin.blocks[#w_shown_fin.blocks].items[1].label == "Скрыть прослушанные")

-- Variant A delete mode: enter -> pick 546 -> cancel -> pick 546 -> confirm delete
local w_del_list = widget_action({ id = "reading", action = "delete-mode" })
assert(w_del_list.badge == "Удаление" and w_del_list.accent == "bad")
assert(w_del_list.blocks[1].type == "actions" and w_del_list.blocks[1].items[1].action == "delete-pick")
local w_del_confirm = widget_action({ id = "reading", action = "delete-pick", payload = { id = "546" } })
assert(w_del_confirm.badge == "Удаление" and w_del_confirm.blocks[2].items[1].action == "delete-confirm")
local w_del_cancel = widget_action({ id = "reading", action = "delete-cancel" })
assert(state.widget_delete_mode == true and state.widget_confirm_delete_id == "" and w_del_cancel.badge == "Удаление")
local w_del_done = widget_action({ id = "reading", action = "delete-done" })
assert(state.widget_delete_mode == false and w_del_done.badge == "Читает")

-- Add a temporary 3rd book and delete it via widget confirmation flow
state.books["777"] = {
  id = "777", title = "Временная книга", author = "Тест", reader = "", series = "",
  cover = "", path = "/book/777/", chapter = 1, pos = 0, chapter_count = 5,
  total_duration = 600, pct = 10, liked = false, updated_at = clock,
}
widget_action({ id = "reading", action = "delete-mode" })
widget_action({ id = "reading", action = "delete-pick", payload = { id = "777" } })
local w_deleted = widget_action({ id = "reading", action = "delete-confirm", payload = { id = "777" } })
assert(state.books["777"] == nil and state.widget_delete_mode == false and w_deleted.message:find("Временная книга", 1, true))
-- Restore 546 unfinished for subsequent tests
state.books["546"].pct = 10
state.widget_show_finished = false

-- 16. Shelf management panel_action (reset & remove)
local ms1 = panel_action({ action = "manage-shelf", step = "", value = "" })
assert(ms1.prompt and ms1.prompt.step == "pick-book" and ms1.prompt.type == "select" and #ms1.prompt.options == 2)
local ms2 = panel_action({ action = "manage-shelf", step = "pick-book", value = "5230" })
assert(ms2.prompt and ms2.prompt.step == "shelf-op" and #ms2.prompt.options == 3)
local ms_reset = panel_action({ action = "manage-shelf", step = "shelf-op", value = "reset:5230" })
assert(ms_reset.message:find("сброшен", 1, true) and state.books["5230"].chapter == 1 and state.books["5230"].pos == 0 and state.phase == "idle")
local ms_del = panel_action({ action = "manage-shelf", step = "shelf-op", value = "remove:5230" })
assert(ms_del.message:find("Удалил", 1, true) and state.books["5230"] == nil and state.last_book_id == "546")

-- Empty shelf widget view & manage-shelf empty state after removing last book
local ms_del2 = panel_action({ action = "manage-shelf", step = "shelf-op", value = "remove:546" })
assert(ms_del2.message:find("Удалил", 1, true) and state.last_book_id == "")
local w_empty = widget_render({ id = "reading" })
assert(w_empty.badge == "Полка пуста" and w_empty.blocks[1].type == "text")
local ms_empty = panel_action({ action = "manage-shelf", step = "", value = "" })
assert(ms_empty.prompt == nil and ms_empty.message:find("нет сохранённых книг", 1, true))

-- 17. Backwards compatibility on YaJarvis 0.11.6-0.11.8 (without jarvis.fetch_async)
local saved_fetch_async = jarvis.fetch_async
jarvis.fetch_async = nil
state.catalog_cache = {}
timers_after = {}
init()
assert(#timers_after == 0, "init without fetch_async must not schedule async warmup")
local sync_before_compat = sync_fetch_count
local lib_compat = music({ op = "library", args = { refresh = true } }).value
assert(sync_fetch_count == sync_before_compat + 1 and #lib_compat.playlists >= 4)
jarvis.fetch_async = saved_fetch_async

-- 18. search_and_play skips first unavailable voicing and plays the next working one
local prev_fh = fetch_handler
local blocked_search_html = [[
<div class="bookitem"><a class="bookitem_cover" href="/book/21373-bad/"><img class="bookitem_cover_img" src="https://s5.knigavuhe.org/1/covers/21373/1.jpg"/></a>
  <div class="bookitem_name"><a href="/book/21373-bad/" class="bookitem_name">Тест 1</a></div></div>
<div class="bookitem"><a class="bookitem_cover" href="/book/5230-good/"><img class="bookitem_cover_img" src="https://s5.knigavuhe.org/1/covers/5230/1.jpg"/></a>
  <div class="bookitem_name"><a href="/book/5230-good/" class="bookitem_name">Тест 2</a></div></div>
]]
fetch_handler = function(url)
  if url:find("/search/", 1, true) then
    return { ok = true, status = 200, body = blocked_search_html }
  elseif url:find("/ajax/book_data/21373/", 1, true) then
    return { ok = true, status = 200, body = '["no book files", null]' }
  end
  return prev_fh(url)
end
local fb_tr, fb_bd = search_and_play("редкий тест дракон")
assert(fb_bd.id == "5230" and fb_tr.ID == "book:5230:1", "search_and_play must fall back to next playable voicing")
halt(false)
fetch_handler = prev_fh

print("All knigavuhe plugin tests passed!")
]=]

assert(load(code:sub(1, ret_pos) .. test_body, "@main.lua"))()
