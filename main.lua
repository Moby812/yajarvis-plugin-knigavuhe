-- Книга в ухе (knigavuhe.org): Lua-плагин аудиокниг для YaJarvis.
-- Потоковое воспроизведение глав MP3 через jarvis.audio без сохранения файлов на диск.

local SITE = "https://knigavuhe.org"
local BOOK_URL_TTL_MS = 20 * 60 * 60 * 1000 -- обновлять кэш ссылок на MP3 раз в 20 часов (на сайте ~66 ч)
local CATALOG_TTL_MS = 15 * 60 * 1000
local PROGRESS_SAVE_INTERVAL_MS = 10 * 1000
local CHAPTER_BANNER_MS = 3 * 1000
local MAX_SAVED_BOOKS = 60
local MAX_HISTORY = 30
local MAX_SPEAKERS = 16
local MAX_SPEAKER_BOOKS = 40
local DEFAULT_AUDIO_GAIN = 0.475

local function arr(t)
  if type(t) ~= "table" or #t == 0 then
    return jarvis.json.decode("[]")
  end
  return t
end

local function trim(s)
  return tostring(s or ""):match("^%s*(.-)%s*$")
end

local function norm(s)
  return jarvis.norm(tostring(s or ""))
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function format_duration(sec)
  local total = math.max(0, math.floor(tonumber(sec) or 0))
  local h = math.floor(total / 3600)
  local m = math.floor((total % 3600) / 60)
  local s = total % 60
  if h > 0 then
    return string.format("%d ч %02d мин", h, m)
  elseif m > 0 then
    return string.format("%d мин", m)
  end
  return string.format("%d с", s)
end

local function chapter_count_label(n)
  local count = math.floor(tonumber(n) or 0)
  if count <= 0 then return "" end
  local mod100 = count % 100
  local mod10 = count % 10
  local word = "глав"
  if mod100 < 11 or mod100 > 19 then
    if mod10 == 1 then
      word = "глава"
    elseif mod10 >= 2 and mod10 <= 4 then
      word = "главы"
    end
  end
  return tostring(count) .. " " .. word
end

local HTML_ENTITIES = {
  quot = '"',
  apos = "'",
  amp = "&",
  lt = "<",
  gt = ">",
  nbsp = " ",
  laquo = "«",
  raquo = "»",
  mdash = "—",
  ndash = "–",
  hellip = "…",
  copy = "©",
  bull = "•",
}

local function decode_html(s)
  s = tostring(s or "")
  if not s:find("&", 1, true) then return s end
  s = s:gsub("&#x(%x+);", function(hex)
    local n = tonumber(hex, 16)
    if n and n > 0 and n <= 0x10FFFF then
      local ok, ch = pcall(utf8.char, n)
      if ok then return ch end
    end
    return ""
  end)
  s = s:gsub("&#(%d+);", function(dec)
    local n = tonumber(dec, 10)
    if n and n > 0 and n <= 0x10FFFF then
      local ok, ch = pcall(utf8.char, n)
      if ok then return ch end
    end
    return ""
  end)
  s = s:gsub("&(%a+);", function(name)
    return HTML_ENTITIES[name:lower()] or ("&" .. name .. ";")
  end)
  return s
end

local function strip_tags(s)
  local cleaned = tostring(s or ""):gsub("<!%-%-.-%-%->", " "):gsub("<[^>]+>", " ")
  cleaned = decode_html(cleaned)
  return trim(cleaned:gsub("%s+", " "))
end

local function abs_site_url(raw)
  local s = trim(raw)
  if s == "" then return "" end
  if s:match("^https?://") then return s end
  if s:sub(1, 2) == "//" then return "https:" .. s end
  if s:sub(1, 1) == "/" then return SITE .. s end
  return SITE .. "/" .. s
end

local function normalize_site_url(raw)
  local s = trim(raw)
  if s == "" then return "" end
  if not s:match("^https?://") then
    if s:sub(1, 1) == "/" then
      s = SITE .. s
    else
      s = "https://" .. s
    end
  end
  s = s:gsub("^http://", "https://")
  s = s:gsub("://m%.knigavuhe%.org", "://knigavuhe.org")
  s = s:gsub("://www%.knigavuhe%.org", "://knigavuhe.org")
  return s
end

local function is_site_audio_url(url)
  local s = trim(url)
  if not s:match("^https?://") then return false end
  local host = s:match("^https?://([^/:?#]+)")
  if not host then return false end
  host = host:lower()
  return host == "knigavuhe.org" or host:sub(-14) == ".knigavuhe.org"
end

local function extract_book_id_from_url(raw)
  local s = trim(raw)
  if s == "" then return nil end
  if s:match("^%d+$") then return s end
  local id = s:match("^book:(%d+)")
  if id then return id end
  id = s:match("/book/(%d+)%-")
  if id then return id end
  id = s:match("/book/(%d+)/")
  if id then return id end
  id = s:match("/ajax/book_data/(%d+)")
  if id then return id end
  id = s:match("/covers/(%d+)/")
  if id then return id end
  return nil
end

local function extract_book_id_from_html(html)
  if type(html) ~= "string" or html == "" then return nil end
  local id = html:match("new%s+BookPlayer%(%s*(%d+)")
  if id then return id end
  id = html:match('cur%.book%s*=%s*{[^}]*"id"%s*:%s*(%d+)')
  if id then return id end
  id = html:match('data%-book%-id%s*=%s*"(%d+)"')
  return id
end

local function parse_book_track_id(raw)
  local s = trim(raw)
  local bid, cidx = s:match("^book:(%d+):(%d+)$")
  if bid and cidx then
    return bid, tonumber(cidx)
  end
  bid = extract_book_id_from_url(s)
  if bid then
    return bid, nil
  end
  return nil, nil
end

local function empty_track()
  return {
    ID = "",
    Title = "",
    Author = "",
    Album = "",
    Art = "",
    Url = "",
    Duration = 0,
  }
end

local CLOCK_DISPLAY_MODES = {
  ["Как в настройках колонки"] = "",
  ["Часы"] = "off",
  ["От начала главы"] = "elapsed",
  ["До конца главы"] = "remaining",
  ["От начала книги"] = "total_elapsed",
  ["До конца книги"] = "total_remaining",
  default = "",
  off = "off",
  elapsed = "elapsed",
  remaining = "remaining",
  total_elapsed = "total_elapsed",
  total_remaining = "total_remaining",
}

local cfg = {
  pause_rewind_sec = 5,
  seek_step_sec = 30,
  volume_pct = 100,
  preferred_reader = "",
  speaker_bookmarks = false,
  clock_display_mode = "total_remaining",
  clock_show_chapter = true,
  default_sleep_min = 0,
}

local state = {
  phase = "idle", -- idle | loading | buffering | playing | paused
  book_id = "",
  chapter_idx = 0, -- 1-based index into current book's chapters
  pos = 0,
  dur = 0,
  track = empty_track(),
  error = "",
  audio_gen = 0,
  duck_gain = DEFAULT_AUDIO_GAIN,
  repeat_mode = "off", -- off | one | all
  consecutive_errors = 0,
  retried_refresh = false,
  last_progress_save_ms = 0,
  sleep_until_ms = 0,
  sleep_end_of_chapter = false,
  sleep_is_auto = false,
  chapter_banner_until_ms = 0,
  active_speaker_id = "",
  -- Persistent data (jarvis.store)
  books = {}, -- map[book_id] = saved record
  last_book_id = "",
  history = {},
  speaker_bookmarks = {}, -- map[speaker_id] = { name, last_book_id, updated_at, positions = { [book_id] = { chapter, pos, pct, updated_at } } }
  -- RAM caches
  book_cache = {}, -- map[book_id] = { data = ..., fetched_at = ms }
  catalog_cache = {}, -- map[path] = { items = ..., fetched_at = ms }
  catalog_inflight = {}, -- map[path] = true
  book_refresh_inflight = {}, -- map[book_id] = true
  last_search = {},
  -- Widget UI state (in-memory)
  widget_show_finished = false,
  widget_delete_mode = false,
  widget_confirm_delete_id = "",
}

local function close_dialog_after_reply()
  if jarvis.dialog and type(jarvis.dialog.close) == "function" then
    pcall(jarvis.dialog.close)
  end
end

local function apply_audio_gain()
  if not jarvis.audio then return end
  local mult = clamp(cfg.volume_pct, 10, 100) / 100.0
  local effective = clamp((state.duck_gain or DEFAULT_AUDIO_GAIN) * mult, 0.0, 1.0)
  pcall(jarvis.audio.set_gain, effective)
end

local function is_playing()
  return state.phase == "playing" or state.phase == "buffering"
end

local function is_active()
  return state.phase ~= "idle"
end

local function clip_utf8(s, max_chars)
  local txt = trim(s)
  local len = utf8.len(txt)
  if not len or len <= max_chars then return txt end
  local cut = utf8.offset(txt, max_chars)
  if not cut then return txt end
  return txt:sub(1, cut - 1) .. "…"
end

local function short_people_list(raw, max_names)
  local s = trim(raw)
  if s == "" then return "" end
  local names = {}
  for part in s:gmatch("[^,]+") do
    local p = trim(part)
    if p ~= "" then names[#names + 1] = p end
  end
  if #names <= max_names then return table.concat(names, ", ") end
  local head = {}
  for i = 1, max_names do head[i] = names[i] end
  return table.concat(head, ", ") .. " и др."
end

local function book_author_line(author, reader, pct)
  local parts = {}
  local short_author = short_people_list(author, 2)
  local short_reader = short_people_list(reader, 2)
  if short_author ~= "" then parts[#parts + 1] = short_author end
  if short_reader ~= "" then parts[#parts + 1] = "озв. " .. short_reader end
  if pct and pct > 0 then
    if pct >= 99 then
      parts[#parts + 1] = "прослушано"
    else
      parts[#parts + 1] = tostring(math.floor(pct)) .. "%"
    end
  end
  return table.concat(parts, " · ")
end

local function compute_book_total_pos(book_data, chapter_idx, pos_sec)
  if not book_data or type(book_data.chapters) ~= "table" or #book_data.chapters == 0 then
    return nil, nil
  end
  local total = tonumber(book_data.total_duration) or 0
  if total <= 0 then
    return nil, nil
  end
  local idx = clamp(math.floor(tonumber(chapter_idx) or 1), 1, #book_data.chapters)
  local elapsed = 0
  for i = 1, idx - 1 do
    elapsed = elapsed + (tonumber(book_data.chapters[i].duration) or 0)
  end
  elapsed = elapsed + math.max(0, tonumber(pos_sec) or 0)
  return clamp(elapsed, 0, total), total
end

local function compute_book_progress_pct(book_data, chapter_idx, pos_sec)
  if not book_data or type(book_data.chapters) ~= "table" or #book_data.chapters == 0 then
    return 0
  end
  local elapsed, total = compute_book_total_pos(book_data, chapter_idx, pos_sec)
  if not total or total <= 0 then
    if chapter_idx <= 0 then return 0 end
    return clamp(math.floor((chapter_idx - 1) * 100 / #book_data.chapters), 0, 100)
  end
  return clamp(math.floor(elapsed * 100 / total + 0.5), 0, 100)
end

local function saved_book_pct(rec)
  if type(rec) ~= "table" then return 0 end
  if (tonumber(rec.pct) or 0) > 0 then
    return clamp(math.floor(tonumber(rec.pct)), 0, 100)
  end
  local total = tonumber(rec.total_duration) or 0
  local elapsed = tonumber(rec.elapsed) or 0
  if total > 0 and elapsed > 0 then
    return clamp(math.floor(elapsed * 100 / total + 0.5), 0, 100)
  end
  local ch = tonumber(rec.chapter) or 0
  local cnt = tonumber(rec.chapter_count) or 0
  if ch > 1 and cnt > 0 then
    return clamp(math.floor((ch - 1) * 100 / cnt), 0, 100)
  end
  return 0
end

local function book_count_all()
  local n = 0
  for _ in pairs(state.books) do n = n + 1 end
  return n
end

local function update_status_badge()
  if is_active() and state.book_id ~= "" then
    local rec = state.books[state.book_id]
    local title = (rec and rec.title ~= "") and rec.title or state.track.Album
    local ch_text = state.chapter_idx > 0 and (" · гл. " .. tostring(state.chapter_idx)) or ""
    if state.phase == "paused" then
      jarvis.status("Пауза: " .. title .. ch_text)
    else
      jarvis.status("Читает: " .. title .. ch_text)
    end
    return
  end
  local cnt = book_count_all()
  if cnt > 0 then
    local last = state.books[state.last_book_id]
    if last and trim(last.title) ~= "" then
      local pct = saved_book_pct(last)
      local suf = pct > 0 and (" (" .. tostring(pct) .. "%)") or ""
      jarvis.status(last.title .. suf)
      return
    end
    jarvis.status("Книг на полке: " .. tostring(cnt))
  else
    jarvis.status("Готов · knigavuhe.org")
  end
end

-- Persistence -----------------------------------------------------------------

local function prune_saved_books()
  local list = {}
  for id, rec in pairs(state.books) do
    list[#list + 1] = { id = id, rec = rec }
  end
  if #list <= MAX_SAVED_BOOKS then return end
  table.sort(list, function(a, b)
    local al = a.rec.liked == true and 1 or 0
    local bl = b.rec.liked == true and 1 or 0
    if al ~= bl then return al > bl end
    if a.id == state.last_book_id then return true end
    if b.id == state.last_book_id then return false end
    return (tonumber(a.rec.updated_at) or 0) > (tonumber(b.rec.updated_at) or 0)
  end)
  local kept = {}
  for i = 1, math.min(#list, MAX_SAVED_BOOKS) do
    kept[list[i].id] = list[i].rec
  end
  state.books = kept
end

local function prune_speaker_bookmarks()
  local speakers = {}
  for sid, slot in pairs(state.speaker_bookmarks) do
    if type(slot) == "table" then
      local pos_list = {}
      if type(slot.positions) == "table" then
        for bid, bm in pairs(slot.positions) do
          if type(bm) == "table" then
            pos_list[#pos_list + 1] = { bid = bid, bm = bm }
          end
        end
      end
      if #pos_list > MAX_SPEAKER_BOOKS then
        table.sort(pos_list, function(a, b)
          if a.bid == slot.last_book_id then return true end
          if b.bid == slot.last_book_id then return false end
          return (tonumber(a.bm.updated_at) or 0) > (tonumber(b.bm.updated_at) or 0)
        end)
        local kept_pos = {}
        for i = 1, MAX_SPEAKER_BOOKS do
          kept_pos[pos_list[i].bid] = pos_list[i].bm
        end
        slot.positions = kept_pos
      end
      speakers[#speakers + 1] = { sid = sid, slot = slot }
    end
  end
  if #speakers > MAX_SPEAKERS then
    table.sort(speakers, function(a, b)
      if a.sid == state.active_speaker_id then return true end
      if b.sid == state.active_speaker_id then return false end
      return (tonumber(a.slot.updated_at) or 0) > (tonumber(b.slot.updated_at) or 0)
    end)
    local kept = {}
    for i = 1, MAX_SPEAKERS do
      kept[speakers[i].sid] = speakers[i].slot
    end
    state.speaker_bookmarks = kept
  end
end

local function extract_speaker(ctx)
  if not cfg.speaker_bookmarks then return nil, nil end
  if type(ctx) ~= "table" or type(ctx.speaker) ~= "table" then return nil, nil end
  local sid = trim(ctx.speaker.id)
  if sid == "" then return nil, nil end
  return sid, trim(ctx.speaker.name)
end

local function get_speaker_bookmark(sid, book_id)
  if not cfg.speaker_bookmarks or trim(sid) == "" or trim(book_id) == "" then
    return nil
  end
  local slot = state.speaker_bookmarks[sid]
  if type(slot) ~= "table" or type(slot.positions) ~= "table" then
    return nil
  end
  return slot.positions[book_id]
end

local function save_speaker_progress(sid, sname, book_id, chapter, pos, pct)
  sid = trim(sid)
  book_id = trim(book_id)
  if not cfg.speaker_bookmarks or sid == "" or book_id == "" then return end
  local now = jarvis.now()
  local slot = state.speaker_bookmarks[sid]
  if type(slot) ~= "table" then
    slot = { name = "", last_book_id = "", updated_at = now, positions = {} }
    state.speaker_bookmarks[sid] = slot
  end
  if trim(sname) ~= "" then slot.name = trim(sname) end
  if type(slot.positions) ~= "table" then slot.positions = {} end
  local prev = slot.positions[book_id]
  slot.last_book_id = book_id
  slot.updated_at = now
  slot.positions[book_id] = {
    chapter = math.max(1, math.floor(tonumber(chapter) or 1)),
    pos = math.floor(math.max(0, tonumber(pos) or 0) * 10) / 10,
    pct = pct ~= nil and clamp(math.floor(tonumber(pct) or 0), 0, 100) or (prev and prev.pct or 0),
    updated_at = now,
  }
end

local function save_storage()
  if not jarvis.store then return end
  prune_saved_books()
  prune_speaker_bookmarks()
  local list = {}
  for id, rec in pairs(state.books) do
    list[#list + 1] = {
      id = id,
      title = trim(rec.title),
      author = trim(rec.author),
      reader = trim(rec.reader),
      series = trim(rec.series),
      cover = trim(rec.cover),
      path = trim(rec.path),
      chapter = tonumber(rec.chapter) or 1,
      pos = math.floor((tonumber(rec.pos) or 0) * 10) / 10,
      chapter_count = tonumber(rec.chapter_count) or 0,
      total_duration = math.floor(tonumber(rec.total_duration) or 0),
      pct = tonumber(rec.pct) or 0,
      liked = rec.liked == true,
      updated_at = tonumber(rec.updated_at) or 0,
    }
  end
  local sp_out = {}
  for sid, slot in pairs(state.speaker_bookmarks) do
    if type(slot) == "table" then
      local pos_out = {}
      if type(slot.positions) == "table" then
        for bid, bm in pairs(slot.positions) do
          if type(bm) == "table" then
            pos_out[bid] = {
              chapter = math.max(1, math.floor(tonumber(bm.chapter) or 1)),
              pos = math.floor(math.max(0, tonumber(bm.pos) or 0) * 10) / 10,
              pct = clamp(math.floor(tonumber(bm.pct) or 0), 0, 100),
              updated_at = tonumber(bm.updated_at) or 0,
            }
          end
        end
      end
      sp_out[sid] = {
        name = trim(slot.name),
        last_book_id = trim(slot.last_book_id),
        updated_at = tonumber(slot.updated_at) or 0,
        positions = pos_out,
      }
    end
  end
  pcall(jarvis.store.set, "books", arr(list))
  pcall(jarvis.store.set, "last_book_id", state.last_book_id or "")
  pcall(jarvis.store.set, "history", arr(state.history))
  pcall(jarvis.store.set, "speaker_bookmarks", sp_out)
end

local function load_storage()
  state.books = {}
  state.last_book_id = ""
  state.history = {}
  state.speaker_bookmarks = {}
  if not jarvis.store then return end
  local ok_b, saved = pcall(jarvis.store.get, "books")
  if ok_b and type(saved) == "table" then
    for _, item in ipairs(saved) do
      if type(item) == "table" then
        local id = trim(item.id)
        if id ~= "" then
          state.books[id] = {
            id = id,
            title = trim(item.title),
            author = trim(item.author),
            reader = trim(item.reader),
            series = trim(item.series),
            cover = trim(item.cover),
            path = trim(item.path),
            chapter = math.max(1, math.floor(tonumber(item.chapter) or 1)),
            pos = math.max(0, tonumber(item.pos) or 0),
            chapter_count = math.max(0, math.floor(tonumber(item.chapter_count) or 0)),
            total_duration = math.max(0, math.floor(tonumber(item.total_duration) or 0)),
            pct = clamp(math.floor(tonumber(item.pct) or 0), 0, 100),
            liked = item.liked == true,
            updated_at = tonumber(item.updated_at) or 0,
          }
        end
      end
    end
  end
  local ok_l, last_id = pcall(jarvis.store.get, "last_book_id")
  if ok_l and type(last_id) == "string" and trim(last_id) ~= "" then
    state.last_book_id = trim(last_id)
  end
  local ok_h, hist = pcall(jarvis.store.get, "history")
  if ok_h and type(hist) == "table" then
    local out = {}
    for _, t in ipairs(hist) do
      if type(t) == "table" and trim(t.ID) ~= "" and trim(t.Title) ~= "" then
        out[#out + 1] = {
          ID = trim(t.ID),
          Title = trim(t.Title),
          Author = trim(t.Author),
          Album = trim(t.Album),
          Art = trim(t.Art),
          Url = trim(t.Url),
          Duration = tonumber(t.Duration) or 0,
          Updated = tonumber(t.Updated) or 0,
        }
        if #out >= MAX_HISTORY then break end
      end
    end
    state.history = out
  end
  local ok_sp, sp_saved = pcall(jarvis.store.get, "speaker_bookmarks")
  if ok_sp and type(sp_saved) == "table" then
    for sid, slot in pairs(sp_saved) do
      local clean_sid = trim(sid)
      if clean_sid ~= "" and type(slot) == "table" then
        local positions = {}
        if type(slot.positions) == "table" then
          for bid, bm in pairs(slot.positions) do
            local clean_bid = trim(bid)
            if clean_bid ~= "" and type(bm) == "table" then
              positions[clean_bid] = {
                chapter = math.max(1, math.floor(tonumber(bm.chapter) or 1)),
                pos = math.max(0, tonumber(bm.pos) or 0),
                pct = clamp(math.floor(tonumber(bm.pct) or 0), 0, 100),
                updated_at = tonumber(bm.updated_at) or 0,
              }
            end
          end
        end
        state.speaker_bookmarks[clean_sid] = {
          name = trim(slot.name),
          last_book_id = trim(slot.last_book_id),
          updated_at = tonumber(slot.updated_at) or 0,
          positions = positions,
        }
      end
    end
  end
end

local function record_history(track)
  if not track or trim(track.ID) == "" then return end
  local entry = {
    ID = trim(track.ID),
    Title = trim(track.Title),
    Author = trim(track.Author),
    Album = trim(track.Album),
    Art = trim(track.Art),
    Url = trim(track.Url),
    Duration = tonumber(track.Duration) or 0,
    Updated = jarvis.now(),
  }
  local next_hist = { entry }
  for _, old in ipairs(state.history) do
    if old.ID ~= entry.ID then
      next_hist[#next_hist + 1] = old
      if #next_hist >= MAX_HISTORY then break end
    end
  end
  state.history = next_hist
end

local function upsert_book_record(book_data, extra)
  extra = type(extra) == "table" and extra or {}
  local id = trim(book_data.id)
  if id == "" then return nil end
  local rec = state.books[id] or {
    id = id,
    title = "",
    author = "",
    reader = "",
    series = "",
    cover = "",
    path = "",
    chapter = 1,
    pos = 0,
    chapter_count = 0,
    total_duration = 0,
    pct = 0,
    liked = false,
    updated_at = 0,
  }
  if trim(book_data.title) ~= "" then rec.title = trim(book_data.title) end
  if trim(book_data.author) ~= "" then rec.author = trim(book_data.author) end
  if trim(book_data.reader) ~= "" then rec.reader = trim(book_data.reader) end
  if trim(book_data.series) ~= "" then rec.series = trim(book_data.series) end
  if trim(book_data.cover) ~= "" then rec.cover = trim(book_data.cover) end
  if trim(book_data.path) ~= "" then rec.path = trim(book_data.path) end
  if type(book_data.chapters) == "table" and #book_data.chapters > 0 then
    rec.chapter_count = #book_data.chapters
  end
  if (tonumber(book_data.total_duration) or 0) > 0 then
    rec.total_duration = math.floor(tonumber(book_data.total_duration))
  end
  if extra.chapter ~= nil then rec.chapter = math.max(1, math.floor(tonumber(extra.chapter) or 1)) end
  if extra.pos ~= nil then rec.pos = math.max(0, tonumber(extra.pos) or 0) end
  if extra.liked ~= nil then rec.liked = extra.liked == true end
  if extra.pct ~= nil then
    rec.pct = clamp(math.floor(tonumber(extra.pct) or 0), 0, 100)
  elseif type(book_data.chapters) == "table" and #book_data.chapters > 0 then
    rec.pct = compute_book_progress_pct(book_data, rec.chapter, rec.pos)
  end
  rec.updated_at = jarvis.now()
  state.books[id] = rec
  return rec
end

local function persist_current_progress(rewind_on_pause)
  if state.book_id == "" then return end
  local cached = state.book_cache[state.book_id]
  local book_data = cached and cached.data or nil
  local pos = math.max(0, tonumber(state.pos) or 0)
  if rewind_on_pause and cfg.pause_rewind_sec > 0 then
    pos = math.max(0, pos - cfg.pause_rewind_sec)
    state.pos = pos
  end
  local pct = book_data and compute_book_progress_pct(book_data, state.chapter_idx, pos) or nil
  if cfg.speaker_bookmarks and state.active_speaker_id ~= "" then
    if book_data then
      -- Сохраняем метаданные книги на общую полку, не перетирая чужую позицию.
      upsert_book_record(book_data, {})
    end
    save_speaker_progress(state.active_speaker_id, nil, state.book_id, state.chapter_idx, pos, pct)
    if state.last_book_id == "" then
      state.last_book_id = state.book_id
    end
  else
    if book_data then
      upsert_book_record(book_data, {
        chapter = state.chapter_idx,
        pos = pos,
        pct = pct,
      })
    elseif state.books[state.book_id] then
      local rec = state.books[state.book_id]
      rec.chapter = math.max(1, state.chapter_idx)
      rec.pos = pos
      rec.updated_at = jarvis.now()
    end
    state.last_book_id = state.book_id
  end
  state.last_progress_save_ms = jarvis.now()
  save_storage()
end

-- HTTP & Parsing (knigavuhe.org) ----------------------------------------------

local function http_get(url, timeout_ms)
  if type(jarvis.online) == "function" then
    local ok_net, is_online = pcall(jarvis.online)
    if ok_net and is_online == false then
      error("Нет подключения к интернету")
    end
  end
  -- Не передаём мобильный User-Agent и лишние headers, чтобы сайт не редиректил
  -- на m.knigavuhe.org (кросс-доменный редирект с headers запрещён песочницей).
  local ok_req, resp = pcall(jarvis.fetch, url, {
    method = "GET",
    timeout_ms = timeout_ms or 10000,
  })
  if not ok_req then
    error("Ошибка сети knigavuhe.org: " .. tostring(resp))
  end
  if not resp or type(resp) ~= "table" then
    error("Пустой ответ от knigavuhe.org")
  end
  if not resp.ok then
    error("knigavuhe.org вернул HTTP " .. tostring(resp.status))
  end
  return tostring(resp.body or "")
end

local function parse_book_data_json(raw, fallback_id)
  local ok_dec, data = pcall(jarvis.json.decode, raw)
  if not ok_dec or type(data) ~= "table" then
    error("knigavuhe.org вернул некорректный JSON")
  end
  -- Ответ /ajax/book_data/<id>/ — массив [error, payload].
  -- В Lua JSON null может декодироваться как nil или userdata-сентинел (mlua::null),
  -- поэтому ошибкой считаем только таблицу (не содержащую .result), непустую строку или ненулевое число.
  local payload = nil
  local err_val = data[1]
  if type(data[2]) == "table" then
    payload = data[2]
  elseif type(data[1]) == "table" and type(data[1].result) == "table" then
    payload = data[1]
    err_val = nil
  elseif type(data.result) == "table" then
    payload = data
    err_val = nil
  end

  if type(err_val) == "table" then
    local msg = trim(err_val.message or err_val.error or "")
    if msg:lower() == "no book files" then
      error("Книга недоступна на knigavuhe.org (заблокирована правообладателем)")
    end
    error(msg ~= "" and ("Книга в ухе: " .. msg) or "Книга в ухе вернула ошибку")
  elseif type(err_val) == "string" and trim(err_val) ~= "" then
    local msg = trim(err_val)
    if msg:lower() == "no book files" then
      error("Книга недоступна на knigavuhe.org (заблокирована правообладателем)")
    end
    error("Книга в ухе: " .. msg)
  elseif type(err_val) == "number" and err_val ~= 0 then
    error("Книга в ухе: ошибка " .. tostring(err_val))
  end

  if not payload then
    error("knigavuhe.org не вернул данные книги")
  end
  local result = type(payload.result) == "table" and payload.result or payload
  local init_data = type(result.init_data) == "table" and result.init_data or nil
  if not init_data or type(init_data.book) ~= "table" then
    error("knigavuhe.org не вернул структуру книги")
  end

  local book = init_data.book
  local raw_id = tonumber(init_data.id) or tonumber(book.id) or tonumber(fallback_id)
  if not raw_id or raw_id <= 0 then
    error("Не удалось определить ID книги")
  end
  local book_id = tostring(math.floor(raw_id))
  local title = decode_html(trim(book.name))
  if title == "" then title = "Книга #" .. book_id end
  local path = trim(book.url)
  if path == "" then path = "/book/" .. book_id .. "/" end

  local raw_playlist = type(init_data.playlist) == "table" and init_data.playlist or {}
  local chapters = {}
  local has_litres = false
  local total_dur = 0
  local first_meta = nil

  for _, item in ipairs(raw_playlist) do
    if type(item) == "table" then
      local url = trim(item.url)
      if url:lower():find("litres%.ru") then
        has_litres = true
      end
      local err_code = tonumber(item.error) or 0
      if err_code == 0 and is_site_audio_url(url) then
        local dur = tonumber(item.duration_float) or tonumber(item.duration) or 0
        if dur < 0 then dur = 0 end
        local ch_title = decode_html(trim(item.title))
        if ch_title == "" then
          ch_title = "Глава " .. tostring(#chapters + 1)
        end
        chapters[#chapters + 1] = {
          index = #chapters + 1,
          id = tostring(math.floor(tonumber(item.id) or (#chapters + 1))),
          title = ch_title,
          url = url,
          duration = dur,
        }
        total_dur = total_dur + dur
        if not first_meta and type(item.player_data) == "table" then
          first_meta = item.player_data
        end
      end
    end
  end

  if #chapters == 0 then
    if book.blocked == true then
      error("Книга «" .. title .. "» недоступна на knigavuhe.org (заблокирована правообладателем)")
    end
    if has_litres or book.has_litres == true then
      error("Книга «" .. title .. "» недоступна для прослушивания (только на ЛитРес)")
    end
    error("У книги «" .. title .. "» нет доступных глав")
  end

  local author = first_meta and decode_html(trim(first_meta.authors)) or ""
  local reader = first_meta and decode_html(trim(first_meta.readers)) or ""
  local series = first_meta and decode_html(trim(first_meta.series)) or ""

  if author == "" and type(book.authors) == "table" then
    local names = {}
    for _, v in pairs(book.authors) do
      if type(v) == "table" and trim(v.name) ~= "" then
        names[#names + 1] = decode_html(trim(v.name))
      end
    end
    author = table.concat(names, ", ")
  end
  if reader == "" and type(book.readers) == "table" then
    local names = {}
    for _, v in pairs(book.readers) do
      if type(v) == "table" and trim(v.name) ~= "" then
        names[#names + 1] = decode_html(trim(v.name))
      end
    end
    reader = table.concat(names, ", ")
  end

  local cover = ""
  if type(init_data.covers) == "table" and type(init_data.covers[1]) == "table" then
    cover = abs_site_url(init_data.covers[1].src)
  end
  if cover == "" then cover = abs_site_url(book.cover) end
  if cover == "" and first_meta then cover = abs_site_url(first_meta.cover) end

  local refresh_at = first_meta and tonumber(first_meta.url_refresh_at) or 0

  return {
    id = book_id,
    title = title,
    path = path,
    url = abs_site_url(path),
    author = author,
    reader = reader,
    series = series,
    cover = cover,
    chapters = chapters,
    total_duration = total_dur,
    url_refresh_at = refresh_at,
  }
end

local function fetch_book_data(book_id, force_refresh)
  local id = extract_book_id_from_url(book_id)
  if not id then
    error("Некорректный ID книги")
  end
  local now = jarvis.now()
  local cached = state.book_cache[id]
  if not force_refresh and cached and cached.data then
    local age_ok = (now - cached.fetched_at) < BOOK_URL_TTL_MS
    local refresh_at_ms = (tonumber(cached.data.url_refresh_at) or 0) * 1000
    local not_expired = (refresh_at_ms == 0) or (now < refresh_at_ms - 3600 * 1000)
    if age_ok and not_expired then
      return cached.data
    end
  end
  local raw = http_get(SITE .. "/ajax/book_data/" .. jarvis.urlencode(id) .. "/", 12000)
  local data = parse_book_data_json(raw, id)
  state.book_cache[data.id] = { data = data, fetched_at = now }
  return data
end

local function resolve_book_id(input)
  local id = extract_book_id_from_url(input)
  if id then return id end
  local url = normalize_site_url(input)
  if not url:find("knigavuhe.org/", 1, true) then
    error("Укажите ссылку на knigavuhe.org или числовой ID книги")
  end
  local html = http_get(url, 10000)
  local resolved = extract_book_id_from_html(html)
  if not resolved then
    error("Не удалось найти ID книги на странице")
  end
  return resolved
end

local function extract_links_text(fragment, href_prefix)
  local names = {}
  local seen = {}
  for attrs, inner in tostring(fragment or ""):gmatch("<a([^>]*)>(.-)</a>") do
    local ok_href = true
    if href_prefix and href_prefix ~= "" then
      local href = attrs:match('href="([^"]+)"') or ""
      ok_href = href:find(href_prefix, 1, true) ~= nil
    end
    if ok_href then
      local txt = strip_tags(inner)
      if txt ~= "" and not seen[txt] then
        seen[txt] = true
        names[#names + 1] = txt
      end
    end
  end
  return table.concat(names, ", ")
end

local function parse_listing_html(html)
  if type(html) ~= "string" or html == "" then return {} end
  local starts = {}
  local pos = 1
  while true do
    local s, e = html:find('<%a+%s+[^>]-class="[^"]*bookk?item[%s"]', pos)
    if not s then break end
    -- Проверяем, что это именно карточка bookitem/bookkitem, а не bookitem_name/bookitem_cover
    local open_tag = html:sub(s, e)
    if open_tag:match('class="[^"]*%f[%a_]bookk?item%f[^%a_]') then
      starts[#starts + 1] = s
    end
    pos = e + 1
  end

  local paginator_pos = html:find('class="[^"]*paginator', starts[1] or 1)
  local items = {}
  local seen_keys = {}

  for i = 1, #starts do
    local from_i = starts[i]
    local to_i = starts[i + 1] and (starts[i + 1] - 1) or (paginator_pos and (paginator_pos - 1) or #html)
    local chunk = html:sub(from_i, to_i)
    local is_litres = chunk:find("-litres", 1, true) ~= nil
      or chunk:find("bookitem_litres_icon", 1, true) ~= nil
      or chunk:find("bookkitem_litres_icon", 1, true) ~= nil

    local open_tag = chunk:match("^<[^>]+>") or ""
    local attr_id = open_tag:match('id="book(%d+)"')

    -- Ссылка и название
    local href, title_html
    for attrs, inner in chunk:gmatch("<a([^>]+)>(.-)</a>") do
      if attrs:match('class="[^"]*%f[%a_]bookk?item_name%f[^%a_]') then
        href = attrs:match('href="([^"]+)"')
        title_html = inner
        break
      end
    end
    if not href then
      for attrs in chunk:gmatch("<a([^>]+)>") do
        if attrs:match('class="[^"]*%f[%a_]bookk?item_cover%f[^%a_]') then
          href = attrs:match('href="([^"]+)"')
          break
        end
      end
    end

    if href and href ~= "" then
      local paid_link = href:find("/paid/", 1, true) ~= nil
      local card_litres = is_litres or paid_link
      local is_desktop_card = chunk:find("bookitem_right", 1, true) ~= nil
        or chunk:find("bookitem_about", 1, true) ~= nil
      local has_stats = chunk:find("-views", 1, true) ~= nil
        or chunk:find("-comments", 1, true) ~= nil
        or chunk:find("-likes", 1, true) ~= nil
        or chunk:find("-dislikes", 1, true) ~= nil
      local is_blocked = is_desktop_card and (not card_litres) and (not has_stats)

      local title = strip_tags(title_html or "")
      -- Обложка
      local cover = ""
      for attrs in chunk:gmatch("<img([^>]+)>") do
        if attrs:match('class="[^"]*%f[%a_]bookk?item_cover_img%f[^%a_]') then
          local src = attrs:match('src="([^"]+)"')
          if src and src ~= "" then
            cover = abs_site_url(src)
            break
          end
        end
      end
      if title == "" then
        local alt = chunk:match('<img[^>]-alt="([^"]+)"')
        if alt then title = decode_html(trim(alt)) end
      end

      local book_id = extract_book_id_from_url(href)
        or extract_book_id_from_url(cover)
        or attr_id

      -- Авторы, чтецы и жанры по ссылкам (/author/, /reader/, /genre/) — устойчиво к вложенным <span> и мобильной вёрстке
      local authors = extract_links_text(chunk, "/author/")
      if authors == "" then
        local author_block = chunk:match('class="[^"]*bookk?item_author[^"]*"[^>]*>(.-)</div>')
        if author_block then authors = extract_links_text(author_block) end
      end
      if authors == "" then
        local mob_author = chunk:match('bookk?item_icon%s+%-author.-</div>')
        if mob_author then authors = extract_links_text(mob_author) end
      end

      local readers = extract_links_text(chunk, "/reader/")
      if readers == "" then
        local reader_block = chunk:match('bookk?item_icon%s+%-reader.-</div>')
        if reader_block then readers = extract_links_text(reader_block) end
      end

      local genre = extract_links_text(chunk, "/genre/")
      if genre == "" then
        local genre_block = chunk:match('<div[^>]-class="[^"]*bookk?item_genre[^"]*"[^>]*>(.-)</div>')
        if genre_block then genre = extract_links_text(genre_block) end
      end

      -- Длительность
      local dur_html = chunk:match('<span[^>]-class="[^"]*bookk?item_meta_time[^"]*"[^>]*>(.-)</span>')
      local duration_text = dur_html and strip_tags(dur_html) or ""

      local dedup_key = book_id or href
      if title ~= "" and not seen_keys[dedup_key] then
        seen_keys[dedup_key] = true
        items[#items + 1] = {
          id = book_id or "",
          path = href,
          url = abs_site_url(href),
          title = title,
          author = authors,
          reader = readers,
          genre = genre,
          cover = cover,
          duration_text = duration_text,
          is_litres = card_litres,
          is_blocked = is_blocked,
        }
      end
    end
  end
  return items
end

local function filter_and_sort_cards(cards, reader_filter)
  local available = {}
  for _, c in ipairs(cards) do
    if not c.is_litres and not c.is_blocked then
      available[#available + 1] = c
    end
  end
  local pref = norm(reader_filter ~= nil and reader_filter or cfg.preferred_reader)
  if pref ~= "" then
    local matched, other = {}, {}
    for _, c in ipairs(available) do
      if norm(c.reader):find(pref, 1, true) then
        matched[#matched + 1] = c
      else
        other[#other + 1] = c
      end
    end
    local combined = {}
    for _, c in ipairs(matched) do combined[#combined + 1] = c end
    for _, c in ipairs(other) do combined[#combined + 1] = c end
    return combined
  end
  return available
end

local function api_search_books(query, reader_filter)
  local q = trim(query)
  if q == "" then return {} end
  local url = SITE .. "/search/?q=" .. jarvis.urlencode(q)
  local html = http_get(url, 10000)
  local cards = filter_and_sort_cards(parse_listing_html(html), reader_filter)
  state.last_search = cards
  return cards
end

local function api_catalog(path, force_refresh)
  local now = jarvis.now()
  local cached = state.catalog_cache[path]
  if not force_refresh and cached and (now - cached.fetched_at) < CATALOG_TTL_MS then
    return cached.items
  end
  local html = http_get(SITE .. path, 10000)
  local cards = filter_and_sort_cards(parse_listing_html(html), nil)
  state.catalog_cache[path] = { items = cards, fetched_at = now }
  return cards
end

local function refresh_catalog_async(path)
  if type(jarvis.fetch_async) ~= "function" then return false end
  if state.catalog_inflight[path] then return true end
  if type(jarvis.online) == "function" then
    local ok_net, is_online = pcall(jarvis.online)
    if ok_net and is_online == false then return false end
  end
  state.catalog_inflight[path] = true
  local ok_call = pcall(jarvis.fetch_async, SITE .. path, {
    method = "GET",
    timeout_ms = 10000,
  }, function(resp)
    state.catalog_inflight[path] = nil
    if type(resp) == "table" and resp.ok and type(resp.body) == "string" then
      local ok_parse, raw_cards = pcall(parse_listing_html, resp.body)
      if ok_parse and type(raw_cards) == "table" then
        local cards = filter_and_sort_cards(raw_cards, nil)
        state.catalog_cache[path] = { items = cards, fetched_at = jarvis.now() }
      end
    end
  end)
  if not ok_call then
    state.catalog_inflight[path] = nil
    return false
  end
  return true
end

local function maybe_refresh_book_async(book_id)
  if type(jarvis.fetch_async) ~= "function" then return false end
  local id = trim(book_id)
  if id == "" or state.book_refresh_inflight[id] then return false end
  local cached = state.book_cache[id]
  if not cached or not cached.data then return false end
  local now = jarvis.now()
  local age_due = (now - (cached.fetched_at or 0)) >= (BOOK_URL_TTL_MS - 3600 * 1000)
  local refresh_at_ms = (tonumber(cached.data.url_refresh_at) or 0) * 1000
  local url_due = refresh_at_ms > 0 and now >= (refresh_at_ms - 2 * 3600 * 1000)
  if not age_due and not url_due then return false end
  if type(jarvis.online) == "function" then
    local ok_net, is_online = pcall(jarvis.online)
    if ok_net and is_online == false then return false end
  end
  state.book_refresh_inflight[id] = true
  local url = SITE .. "/ajax/book_data/" .. jarvis.urlencode(id) .. "/"
  local ok_call = pcall(jarvis.fetch_async, url, {
    method = "GET",
    timeout_ms = 12000,
  }, function(resp)
    state.book_refresh_inflight[id] = nil
    if type(resp) == "table" and resp.ok and type(resp.body) == "string" then
      local ok_parse, data = pcall(parse_book_data_json, resp.body, id)
      if ok_parse and type(data) == "table" then
        state.book_cache[data.id] = { data = data, fetched_at = jarvis.now() }
      end
    end
  end)
  if not ok_call then
    state.book_refresh_inflight[id] = nil
    return false
  end
  return true
end

-- Chapter & Snapshot builders -------------------------------------------------

local function build_chapter_track(book_data, ch, pct)
  local author_line = book_author_line(book_data.author, book_data.reader, pct)
  local chapter_label = string.format("%s · %d/%d", ch.title, ch.index, #book_data.chapters)
  return {
    kind = "track",
    ID = "book:" .. book_data.id .. ":" .. tostring(ch.index),
    Title = chapter_label,
    Author = author_line,
    Album = book_data.title,
    Art = book_data.cover,
    Thumb = book_data.cover,
    Url = book_data.url,
    Duration = math.floor(tonumber(ch.duration) or 0),
  }
end

local function build_book_playlist_item(rec_or_card, is_generated)
  local id = trim(rec_or_card.id)
  local pct = saved_book_pct(rec_or_card)
  local author_line = book_author_line(rec_or_card.author, rec_or_card.reader, pct)
  local count_text = ""
  if (tonumber(rec_or_card.chapter_count) or 0) > 0 then
    count_text = chapter_count_label(rec_or_card.chapter_count)
  elseif trim(rec_or_card.duration_text) ~= "" then
    count_text = trim(rec_or_card.duration_text)
  end
  local item_id = id ~= "" and ("book:" .. id) or ("path:" .. trim(rec_or_card.path))
  return {
    kind = "playlist",
    ID = item_id,
    Title = trim(rec_or_card.title),
    Author = author_line,
    Count = count_text,
    Art = trim(rec_or_card.cover),
    Thumb = trim(rec_or_card.cover),
    Url = abs_site_url(rec_or_card.path ~= "" and rec_or_card.path or ("/book/" .. id .. "/")),
    Liked = rec_or_card.liked == true,
    Generated = is_generated == true,
  }
end

local function arm_default_sleep()
  if cfg.default_sleep_min > 0 then
    state.sleep_end_of_chapter = false
    state.sleep_until_ms = jarvis.now() + cfg.default_sleep_min * 60 * 1000
    state.sleep_is_auto = true
  end
end

local function format_chapter_banner(current, total)
  if current <= 99 and total <= 99 then
    return string.format("%d-%d", current, total)
  end
  return "c" .. tostring(math.min(999, current))
end

local function trigger_chapter_banner()
  if cfg.clock_show_chapter and cfg.clock_display_mode ~= "off" then
    state.chapter_banner_until_ms = jarvis.now() + CHAPTER_BANNER_MS
  else
    state.chapter_banner_until_ms = 0
  end
end

local function sync_live_audio_pos()
  if state.phase == "playing" and jarvis.audio then
    local ok_a, ast = pcall(jarvis.audio.state)
    if ok_a and type(ast) == "table" and tonumber(ast.generation) == state.audio_gen and ast.playing then
      local live_pos = tonumber(ast.pos)
      if live_pos and live_pos > (state.pos or 0) then
        state.pos = live_pos
      end
      local live_dur = tonumber(ast.dur)
      if live_dur and live_dur > 0 then
        state.dur = live_dur
      end
    end
  end
end

local function remote_state()
  local active = is_active()
  sync_live_audio_pos()
  local status_text
  if state.phase == "idle" then
    status_text = state.error ~= "" and state.error or "Аудиокнига не играет"
  elseif state.phase == "loading" or state.phase == "buffering" then
    status_text = "Загружаю «" .. (state.track.Album ~= "" and state.track.Album or state.track.Title) .. "»"
  elseif state.phase == "paused" then
    status_text = "На паузе «" .. state.track.Album .. "» (" .. state.track.Title .. ")"
  else
    status_text = "Читает «" .. state.track.Album .. "» (" .. state.track.Title .. ")"
  end
  local res = {
    playing = is_playing(),
    active = active,
    paused = state.phase == "paused",
    proposal = false,
    personal_search = false,
    ["repeat"] = state.repeat_mode == "one",
    cur = active and state.track or empty_track(),
    pos = active and (math.floor((state.pos or 0) * 10 + 0.5) / 10) or 0,
    status = status_text,
  }
  if active then
    local dur = (state.dur and state.dur > 0) and state.dur or (state.track.Duration or 0)
    if dur > 0 then
      res.dur = math.floor(dur * 10 + 0.5) / 10
    end
    local cached = state.book_id ~= "" and state.book_cache[state.book_id] or nil
    local bd = cached and cached.data or nil
    local rec = state.book_id ~= "" and state.books[state.book_id] or nil
    local total_pos, total_dur = compute_book_total_pos(bd, state.chapter_idx, state.pos)
    if total_pos ~= nil and total_dur ~= nil then
      res.total_pos = math.floor(total_pos * 10 + 0.5) / 10
      res.total_dur = math.floor(total_dur * 10 + 0.5) / 10
    elseif rec and (tonumber(rec.total_duration) or 0) > 0 then
      res.total_dur = math.floor(tonumber(rec.total_duration) * 10 + 0.5) / 10
    end
    local ch_total = (bd and type(bd.chapters) == "table" and #bd.chapters)
      or (rec and tonumber(rec.chapter_count) or 0)
    if cfg.clock_show_chapter then
      if state.chapter_idx > 0 then
        res.chapter = state.chapter_idx
      end
      if ch_total > 0 then
        res.chapters = ch_total
      end
    end
    -- Плагин сам решает, когда показать номер главы: только на 3 с при запуске,
    -- возобновлении и смене главы (через display.text), без циклического мельтешения.
    local disp = {
      chapter = false,
    }
    if cfg.clock_display_mode ~= "" then
      disp.mode = cfg.clock_display_mode
    end
    if cfg.clock_show_chapter
      and cfg.clock_display_mode ~= "off"
      and state.chapter_idx > 0
      and ch_total > 0
      and jarvis.now() < (state.chapter_banner_until_ms or 0)
    then
      disp.text = format_chapter_banner(state.chapter_idx, ch_total)
    end
    res.display = disp
  end
  return res
end

local function build_snapshot()
  local active = is_active()
  sync_live_audio_pos()
  local next_list = {}
  local remaining_chapters = 0
  if active and state.book_id ~= "" then
    local cached = state.book_cache[state.book_id]
    local book_data = cached and cached.data or nil
    if book_data and type(book_data.chapters) == "table" then
      local pct = compute_book_progress_pct(book_data, state.chapter_idx, state.pos)
      remaining_chapters = math.max(0, #book_data.chapters - state.chapter_idx)
      for i = state.chapter_idx + 1, math.min(#book_data.chapters, state.chapter_idx + 50) do
        next_list[#next_list + 1] = build_chapter_track(book_data, book_data.chapters[i], pct)
      end
    end
  end

  local liked_list = {}
  for id, rec in pairs(state.books) do
    if rec.liked == true then
      liked_list[#liked_list + 1] = "book:" .. id
    end
  end
  local cur_liked = false
  if active and state.book_id ~= "" then
    local rec = state.books[state.book_id]
    cur_liked = rec ~= nil and rec.liked == true
    if cur_liked and state.track.ID ~= "" then
      liked_list[#liked_list + 1] = state.track.ID
    end
  end

  local tr = active and state.track or empty_track()
  local dur = 0
  if active then
    dur = (state.dur and state.dur > 0) and state.dur or (tr.Duration or 0)
  end

  return {
    source = "knigavuhe",
    source_name = "Книга в ухе",
    playing = is_playing(),
    paused = state.phase == "paused",
    loading = state.phase == "loading" or state.phase == "buffering",
    track = tr,
    album = active and tr.Album or "",
    cover = active and tr.Art or "",
    link = active and tr.Url or "",
    pos = active and (state.pos or 0) or 0,
    dur = dur,
    next = arr(next_list),
    queue = remaining_chapters,
    can_prev = active and (state.chapter_idx > 1 or (state.pos or 0) > 8),
    can_next = remaining_chapters > 0 or state.repeat_mode == "all",
    can_reorder = false,
    repeat_mode = state.repeat_mode,
    ["repeat"] = state.repeat_mode == "one",
    liked = cur_liked,
    can_like = active and state.book_id ~= "",
    liked_ids = arr(liked_list),
    history = arr(state.history),
    error = state.error,
  }
end

local function ok_reply(value)
  return { state = remote_state(), value = value }
end

-- Playback engine -------------------------------------------------------------

local function stop_audio_only()
  if jarvis.audio then
    pcall(jarvis.audio.stop)
  end
  state.audio_gen = state.audio_gen + 1
end

local function halt(pause)
  if is_active() then
    persist_current_progress(pause == true)
  end
  stop_audio_only()
  state.sleep_until_ms = 0
  state.sleep_end_of_chapter = false
  state.sleep_is_auto = false
  state.chapter_banner_until_ms = 0
  if pause and is_active() and state.book_id ~= "" then
    state.phase = "paused"
  else
    state.phase = "idle"
    state.book_id = ""
    state.chapter_idx = 0
    state.active_speaker_id = ""
    state.track = empty_track()
    state.pos = 0
    state.dur = 0
    state.error = ""
  end
  update_status_badge()
end

local function start_chapter(book_data, chapter_idx, start_sec, speaker_id, speaker_name)
  local chapters = book_data.chapters
  if type(chapters) ~= "table" or #chapters == 0 then
    error("У книги нет доступных глав")
  end
  local idx = clamp(math.floor(tonumber(chapter_idx) or 1), 1, #chapters)
  local ch = chapters[idx]
  local ch_dur = tonumber(ch.duration) or 0
  local sec = math.max(0, tonumber(start_sec) or 0)
  if ch_dur > 2 and sec >= ch_dur - 1 then
    sec = 0
  end

  local pct = compute_book_progress_pct(book_data, idx, sec)
  local tr = build_chapter_track(book_data, ch, pct)
  local should_show_chapter = (not is_playing()) or (state.book_id ~= book_data.id) or (state.chapter_idx ~= idx)

  if speaker_id ~= nil then
    state.active_speaker_id = cfg.speaker_bookmarks and trim(speaker_id) or ""
  elseif not cfg.speaker_bookmarks then
    state.active_speaker_id = ""
  end

  state.book_id = book_data.id
  state.chapter_idx = idx
  state.pos = sec
  state.dur = ch_dur
  state.track = tr
  state.phase = "buffering"
  state.error = ""
  if should_show_chapter then
    trigger_chapter_banner()
  end

  if cfg.speaker_bookmarks and state.active_speaker_id ~= "" then
    upsert_book_record(book_data, {})
    save_speaker_progress(state.active_speaker_id, speaker_name, book_data.id, idx, sec, pct)
    if state.last_book_id == "" then
      state.last_book_id = book_data.id
    end
  else
    state.last_book_id = book_data.id
    upsert_book_record(book_data, {
      chapter = idx,
      pos = sec,
      pct = pct,
    })
  end
  record_history(tr)
  save_storage()

  apply_audio_gain()
  local res = jarvis.audio.play(ch.url, {
    start_sec = sec,
    duration = ch_dur,
  })
  if type(res) == "table" and res.ok == false then
    error("Не удалось запустить воспроизведение главы")
  end
  state.audio_gen = tonumber(type(res) == "table" and res.generation) or (state.audio_gen + 1)
  state.last_progress_save_ms = jarvis.now()
  update_status_badge()
  return tr
end

local function open_and_play_book(book_id_or_path, chapter_idx, start_sec, restart, speaker_id, speaker_name, fallback_shared_pos)
  local id
  local raw = trim(book_id_or_path)
  if raw:sub(1, 5) == "path:" then
    id = resolve_book_id(raw:sub(6))
  else
    id = resolve_book_id(raw)
  end
  local book_data = fetch_book_data(id, false)
  local was_playing = is_playing()
  local prev_book = state.book_id
  if is_active() and state.book_id ~= "" and state.book_id ~= book_data.id then
    persist_current_progress(false)
  end
  local sid = (cfg.speaker_bookmarks and speaker_id ~= nil) and trim(speaker_id) or ""
  local saved = state.books[book_data.id]
  local sp_bm = sid ~= "" and get_speaker_bookmark(sid, book_data.id) or nil
  local target_ch = chapter_idx
  local target_sec = start_sec

  if restart then
    target_ch = 1
    target_sec = 0
  elseif target_ch == nil then
    if sid ~= "" then
      if sp_bm and (tonumber(sp_bm.chapter) or 0) >= 1 then
        target_ch = sp_bm.chapter
        target_sec = math.max(0, (tonumber(sp_bm.pos) or 0) - cfg.pause_rewind_sec)
      elseif fallback_shared_pos and saved and (tonumber(saved.chapter) or 0) >= 1 then
        target_ch = saved.chapter
        target_sec = math.max(0, (tonumber(saved.pos) or 0) - cfg.pause_rewind_sec)
      else
        target_ch = 1
        target_sec = 0
      end
    elseif saved and (tonumber(saved.chapter) or 0) >= 1 then
      target_ch = saved.chapter
      target_sec = math.max(0, (tonumber(saved.pos) or 0) - cfg.pause_rewind_sec)
    else
      target_ch = 1
      target_sec = 0
    end
  elseif target_sec == nil then
    target_sec = 0
  end

  state.consecutive_errors = 0
  state.retried_refresh = false
  local eff_sid = speaker_id ~= nil and sid or ""
  local tr = start_chapter(book_data, target_ch, target_sec, eff_sid, speaker_name)
  if (not was_playing or prev_book ~= book_data.id)
    and (state.sleep_is_auto or (state.sleep_until_ms == 0 and not state.sleep_end_of_chapter))
  then
    arm_default_sleep()
  end
  return tr, book_data
end

local function advance_chapter(delta, manual)
  if state.book_id == "" then
    if state.last_book_id ~= "" then
      local tr = open_and_play_book(state.last_book_id, nil, nil, false)
      return tr
    end
    return nil
  end
  local book_data = fetch_book_data(state.book_id, false)
  local total = #book_data.chapters
  if not manual and state.repeat_mode == "one" then
    return start_chapter(book_data, state.chapter_idx, 0)
  end
  local target = state.chapter_idx + delta
  if target > total then
    if state.repeat_mode == "all" then
      target = 1
    else
      if cfg.speaker_bookmarks and state.active_speaker_id ~= "" then
        save_speaker_progress(state.active_speaker_id, nil, book_data.id, total, 0, 100)
      else
        upsert_book_record(book_data, { chapter = total, pos = 0, pct = 100 })
      end
      save_storage()
      halt(false)
      return nil
    end
  elseif target < 1 then
    target = 1
  end
  state.consecutive_errors = 0
  state.retried_refresh = false
  return start_chapter(book_data, target, 0)
end

local function seek_relative(delta_sec)
  if not is_active() or state.book_id == "" then
    error("Сейчас книга не играет")
  end
  local book_data = fetch_book_data(state.book_id, false)
  local ch = book_data.chapters[state.chapter_idx]
  local dur = (state.dur and state.dur > 0) and state.dur or (ch and ch.duration or 0)
  local target = (state.pos or 0) + delta_sec
  if target < 0 then
    if state.chapter_idx > 1 then
      local prev_ch = book_data.chapters[state.chapter_idx - 1]
      local prev_pos = math.max(0, (prev_ch.duration or 0) + target)
      return start_chapter(book_data, state.chapter_idx - 1, prev_pos)
    end
    target = 0
  elseif dur > 1 and target >= dur - 1 then
    if state.chapter_idx < #book_data.chapters then
      return start_chapter(book_data, state.chapter_idx + 1, math.max(0, target - dur))
    end
    target = math.max(0, dur - 2)
  end
  return start_chapter(book_data, state.chapter_idx, target)
end

local function on_tick()
  if not (state.phase == "playing" or state.phase == "buffering") then
    return
  end
  local now = jarvis.now()
  if state.sleep_until_ms > 0 and now >= state.sleep_until_ms then
    state.sleep_until_ms = 0
    state.sleep_end_of_chapter = false
    state.sleep_is_auto = false
    jarvis.log("Книга в ухе: сработал таймер сна")
    halt(true)
    return
  end
  if not jarvis.audio then return end
  local ast = jarvis.audio.state()
  if type(ast) ~= "table" or tonumber(ast.generation) ~= state.audio_gen then
    return
  end

  if ast.playing then
    state.phase = "playing"
    state.pos = tonumber(ast.pos) or state.pos
    if (tonumber(ast.dur) or 0) > 0 then
      state.dur = tonumber(ast.dur)
    end
    state.consecutive_errors = 0
    state.retried_refresh = false
    if now - state.last_progress_save_ms >= PROGRESS_SAVE_INTERVAL_MS then
      persist_current_progress(false)
      update_status_badge()
      maybe_refresh_book_async(state.book_id)
    end
  elseif ast.ended then
    local err = trim(ast.error)
    if err ~= "" then
      jarvis.log("Книга в ухе: ошибка аудио: " .. err)
      state.error = err
      -- Ссылки на MP3 ротируются раз в ~66 часов: при первой ошибке обновляем book_data и повторяем главу.
      if not state.retried_refresh and state.book_id ~= "" then
        state.retried_refresh = true
        local ok_ref, fresh = pcall(fetch_book_data, state.book_id, true)
        if ok_ref and fresh then
          local ok_retry = pcall(start_chapter, fresh, state.chapter_idx, state.pos)
          if ok_retry then return end
        end
      end
      state.consecutive_errors = (state.consecutive_errors or 0) + 1
      if state.consecutive_errors >= 3 then
        halt(false)
        state.error = err
        return
      end
      pcall(advance_chapter, 1, false)
    else
      if state.sleep_end_of_chapter then
        state.sleep_end_of_chapter = false
        state.sleep_until_ms = 0
        -- Ставим позицию на начало следующей главы и останавливаемся.
        local cached = state.book_cache[state.book_id]
        local bd = cached and cached.data or nil
        if bd and state.chapter_idx < #bd.chapters then
          state.chapter_idx = state.chapter_idx + 1
          state.pos = 0
        end
        halt(true)
        return
      end
      state.consecutive_errors = 0
      state.retried_refresh = false
      pcall(advance_chapter, 1, false)
    end
  end
end

-- Library helpers -------------------------------------------------------------

local function sorted_saved_books(only_liked)
  local list = {}
  for _, rec in pairs(state.books) do
    if (not only_liked) or rec.liked == true then
      list[#list + 1] = rec
    end
  end
  table.sort(list, function(a, b)
    if a.id == state.last_book_id and b.id ~= state.last_book_id then return true end
    if b.id == state.last_book_id and a.id ~= state.last_book_id then return false end
    return (tonumber(a.updated_at) or 0) > (tonumber(b.updated_at) or 0)
  end)
  return list
end

local function last_book_id_for_speaker(sid)
  if cfg.speaker_bookmarks and trim(sid) ~= "" then
    local slot = state.speaker_bookmarks[sid]
    if type(slot) == "table" and trim(slot.last_book_id) ~= "" then
      return trim(slot.last_book_id), true
    end
  end
  if state.last_book_id ~= "" then
    return state.last_book_id, false
  end
  local saved = sorted_saved_books(false)
  if saved[1] then
    return saved[1].id, false
  end
  return "", false
end

local function search_and_play(query, reader_filter, speaker_id, speaker_name)
  local q = trim(query)
  if q == "" then
    local last_id, is_personal = last_book_id_for_speaker(speaker_id)
    if last_id ~= "" then
      return open_and_play_book(last_id, nil, nil, false, speaker_id, speaker_name, not is_personal)
    end
    local pop = api_catalog("/popular/", false)
    if pop[1] then
      return open_and_play_book(pop[1].id ~= "" and pop[1].id or ("path:" .. pop[1].path), nil, nil, false, speaker_id, speaker_name, false)
    end
    error("Не удалось найти книгу для запуска")
  end

  local direct_id = extract_book_id_from_url(q)
  if direct_id or q:find("knigavuhe.org/", 1, true) then
    return open_and_play_book(q, nil, nil, false, speaker_id, speaker_name, false)
  end

  -- Сначала проверяем книги, которые уже есть на полке (мгновенно и без лишней сети)
  local nq = norm(q)
  for _, rec in ipairs(sorted_saved_books(false)) do
    local nt = norm(rec.title)
    local na = norm(rec.author)
    if nt == nq or (nq ~= "" and #nq >= 4 and (nt:find(nq, 1, true) or (na ~= "" and (na .. " " .. nt):find(nq, 1, true)))) then
      if not reader_filter or norm(rec.reader):find(norm(reader_filter), 1, true) then
        return open_and_play_book(rec.id, nil, nil, false, speaker_id, speaker_name, false)
      end
    end
  end

  local cards = api_search_books(q, reader_filter)
  if #cards == 0 then
    error("На knigavuhe.org нет доступных аудиокниг по запросу «" .. q .. "»")
  end
  local last_err = nil
  for i = 1, math.min(#cards, 3) do
    local c = cards[i]
    local target = c.id ~= "" and c.id or ("path:" .. c.path)
    local ok, tr, bd = pcall(open_and_play_book, target, nil, nil, false, speaker_id, speaker_name, false)
    if ok then
      return tr, bd
    end
    last_err = tr
  end
  error(tostring(last_err or ("Не удалось запустить книгу по запросу «" .. q .. "»")))
end

-- Voice command & number parsing ----------------------------------------------

local RU_NUMBERS = {
  ["один"] = 1, ["одну"] = 1, ["первая"] = 1, ["первую"] = 1, ["первой"] = 1,
  ["два"] = 2, ["две"] = 2, ["вторая"] = 2, ["вторую"] = 2, ["второй"] = 2,
  ["три"] = 3, ["третья"] = 3, ["третью"] = 3, ["третьей"] = 3,
  ["четыре"] = 4, ["четвертая"] = 4, ["четвертую"] = 4,
  ["пять"] = 5, ["пятая"] = 5, ["пятую"] = 5,
  ["шесть"] = 6, ["шестая"] = 6, ["шестую"] = 6,
  ["семь"] = 7, ["седьмая"] = 7, ["седьмую"] = 7,
  ["восемь"] = 8, ["восьмая"] = 8, ["восьмую"] = 8,
  ["девять"] = 9, ["девятая"] = 9, ["девятую"] = 9,
  ["десять"] = 10, ["десятая"] = 10, ["десятую"] = 10,
  ["пятнадцать"] = 15, ["двадцать"] = 20, ["тридцать"] = 30,
  ["сорок"] = 40, ["сорок пять"] = 45, ["пятьдесят"] = 50, ["шестьдесят"] = 60,
}

local function parse_number_token(raw)
  local s = trim(raw)
  if s == "" then return nil end
  local d = s:match("(%d+)")
  if d then return tonumber(d) end
  local n = norm(s)
  if RU_NUMBERS[n] then return RU_NUMBERS[n] end
  for k, v in pairs(RU_NUMBERS) do
    if n:find(k, 1, true) then return v end
  end
  return nil
end

local function parse_duration_seconds(text)
  local n = norm(text)
  if n:find("полчаса", 1, true) then return 1800 end
  if n:find("полминуты", 1, true) then return 30 end
  local val = parse_number_token(n)
  if not val then return nil end
  if n:find("час", 1, true) then return val * 3600 end
  if n:find("мин", 1, true) then return val * 60 end
  if n:find("сек", 1, true) then return val end
  return val
end

local function status_speech(sid)
  if not is_active() or state.book_id == "" then
    local last_id, is_personal = last_book_id_for_speaker(sid)
    if last_id ~= "" and state.books[last_id] then
      local b = state.books[last_id]
      local bm = is_personal and get_speaker_bookmark(sid, last_id) or nil
      local ch = bm and bm.chapter or b.chapter
      local pct = bm and bm.pct or saved_book_pct(b)
      return "Сейчас книга не играет. Последняя книга: " .. b.title
        .. ", глава " .. tostring(ch) .. ", прослушано " .. tostring(pct) .. " процентов."
    end
    return "Сейчас аудиокнига не играет."
  end
  local rec = state.books[state.book_id]
  local cached = state.book_cache[state.book_id]
  local bd = cached and cached.data or nil
  local title = (bd and bd.title) or (rec and rec.title) or state.track.Album
  local author = (bd and bd.author) or (rec and rec.author) or ""
  local reader = (bd and bd.reader) or (rec and rec.reader) or ""
  local total_ch = bd and #bd.chapters or (rec and rec.chapter_count or 0)
  local pct = bd and compute_book_progress_pct(bd, state.chapter_idx, state.pos) or saved_book_pct(rec)

  local parts = { "Сейчас играет книга «" .. title .. "»" }
  if author ~= "" then parts[#parts + 1] = "автор " .. author end
  if reader ~= "" then parts[#parts + 1] = "читает " .. reader end
  if total_ch > 0 then
    parts[#parts + 1] = "глава " .. tostring(state.chapter_idx) .. " из " .. tostring(total_ch)
  else
    parts[#parts + 1] = "глава " .. tostring(state.chapter_idx)
  end
  parts[#parts + 1] = "прослушано " .. tostring(pct) .. " процентов"
  return table.concat(parts, ", ") .. "."
end

local function parse_voice_command(raw)
  local n = norm(raw)
  local changed = true
  while changed do
    changed = false
    for _, lead in ipairs({ "эй ", "слушай ", "джарвис ", "jarvis ", "алиса ", "пожалуйста " }) do
      if n:sub(1, #lead) == lead then
        n = trim(n:sub(#lead + 1))
        changed = true
      end
    end
  end
  if n == "" then return nil end

  -- Остановка книги
  for _, p in ipairs({
    "останови книгу", "выключи книгу", "стоп книга",
    "останови аудиокнигу", "выключи аудиокнигу", "хватит читать",
  }) do
    if n == p then return { kind = "stop" } end
  end

  -- Продолжить последнюю книгу
  for _, p in ipairs({
    "продолжи книгу", "продолжи аудиокнигу", "продолжи чтение",
    "включи книгу", "включи аудиокнигу", "включи аудиокниги",
    "включи книгу в ухе", "книга в ухе",
  }) do
    if n == p then return { kind = "continue" } end
  end

  -- С начала
  if n == "начни книгу сначала" or n == "книгу сначала" or n == "включи книгу сначала" then
    return { kind = "restart_book" }
  end
  if is_active() and (n == "главу сначала" or n == "начни главу сначала" or n == "эту главу сначала") then
    return { kind = "restart_chapter" }
  end

  -- Статус книги
  if n == "что за книга" or n == "какая книга играет" or n == "что читает"
    or (is_active() and (n == "какая глава" or n == "сколько осталось" or n == "статус книги"))
  then
    return { kind = "status" }
  end

  -- Таймер сна (только при активной книге или явном упоминании книги)
  if n == "отмени таймер сна" or n == "выключи таймер сна" then
    if is_active() and (state.sleep_until_ms > 0 or state.sleep_end_of_chapter) then
      return { kind = "sleep_cancel" }
    end
  end
  if (is_active() or n:find("книг", 1, true)) and (
    n:find("в конце главы", 1, true) or n:find("до конца главы", 1, true)
  ) and (n:find("выключи", 1, true) or n:find("останови", 1, true) or n:find("таймер", 1, true)) then
    return { kind = "sleep_chapter" }
  end
  local sleep_tail = n:match("^выключи%s+книгу%s+через%s+(.+)$")
    or n:match("^останови%s+книгу%s+через%s+(.+)$")
    or n:match("^выключи%s+аудиокнигу%s+через%s+(.+)$")
    or (is_active() and n:match("^таймер%s+сна%s+на%s+(.+)$"))
  if sleep_tail then
    local sec = parse_duration_seconds(sleep_tail)
    if sec and sec >= 60 then
      return { kind = "sleep_minutes", seconds = sec }
    end
  end

  -- Главы (только когда активна книга или явно упомянута глава)
  if n == "следующая глава" or n == "следующую главу" or n == "включи следующую главу" then
    return { kind = "next_chapter" }
  end
  if n == "предыдущая глава" or n == "предыдущую главу" or n == "включи предыдущую главу" then
    return { kind = "prev_chapter" }
  end
  local ch_raw = n:match("^включи%s+главу%s+(.+)$")
    or n:match("^перейди%s+к%s+главе%s+(.+)$")
    or n:match("^переключи%s+на%s+главу%s+(.+)$")
    or n:match("^глава%s+(%d+)$")
  if ch_raw then
    local ch_num = parse_number_token(ch_raw)
    if ch_num and ch_num >= 1 then
      return { kind = "goto_chapter", chapter = ch_num }
    end
  end

  -- Перемотка (при активной книге или с явным «книгу»)
  if is_active() or n:find("книг", 1, true) then
    if n:match("^отмотай%s+назад") or n:match("^перемотай%s+назад") or n:match("^перемотай%s+книгу%s+назад") then
      local sec = parse_duration_seconds(n) or cfg.seek_step_sec
      return { kind = "seek", delta = -sec }
    end
    if n:match("^перемотай%s+вперед") or n:match("^перемотай%s+книгу%s+вперед")
      or (is_active() and n:match("^перемотай%s+на%s+"))
    then
      local sec = parse_duration_seconds(n) or cfg.seek_step_sec
      return { kind = "seek", delta = sec }
    end
  end

  -- Избранное при активной книге
  if is_active() then
    if n == "добавь книгу в избранное" or n == "сохрани книгу" then
      return { kind = "like", liked = true }
    end
    if n == "убери книгу из избранного" or n == "удали книгу из избранного" then
      return { kind = "like", liked = false }
    end
  end

  -- Поиск и запуск конкретной книги: «включи книгу ...», «включи аудиокнигу ...», «найди аудиокнигу ...»
  local book_query = n:match("^включи%s+аудиокнигу%s+(.+)$")
    or n:match("^поставь%s+аудиокнигу%s+(.+)$")
    or n:match("^запусти%s+аудиокнигу%s+(.+)$")
    or n:match("^найди%s+аудиокнигу%s+(.+)$")
    or n:match("^включи%s+книгу%s+(.+)$")
    or n:match("^поставь%s+книгу%s+(.+)$")
    or n:match("^запусти%s+книгу%s+(.+)$")
    or n:match("^найди%s+книгу%s+(.+)$")
  if book_query and trim(book_query) ~= "" then
    -- Не перехватываем «включи книгу в ухе» без запроса
    local cleaned = trim(book_query)
    for _, suf in ipairs({ " на книге в ухе", " в книге в ухе", " книга в ухе" }) do
      if #cleaned > #suf and cleaned:sub(-#suf) == suf then
        cleaned = trim(cleaned:sub(1, #cleaned - #suf))
      end
    end
    if cleaned ~= "" then
      return { kind = "play_query", query = cleaned }
    end
  end

  return nil
end

-- Settings & lifecycle --------------------------------------------------------

local function apply_settings(s)
  s = type(s) == "table" and s or {}
  cfg.pause_rewind_sec = clamp(math.floor(tonumber(s.pause_rewind_sec) or 5), 0, 60)
  cfg.seek_step_sec = clamp(math.floor(tonumber(s.seek_step_sec) or 30), 5, 120)
  cfg.volume_pct = clamp(math.floor(tonumber(s.volume) or 100), 10, 100)
  cfg.preferred_reader = trim(s.preferred_reader)
  cfg.speaker_bookmarks = s.speaker_bookmarks == true
  if not cfg.speaker_bookmarks then
    state.active_speaker_id = ""
  end
  local raw_disp = trim(s.clock_display)
  if raw_disp == "" then
    cfg.clock_display_mode = "total_remaining"
  else
    cfg.clock_display_mode = CLOCK_DISPLAY_MODES[raw_disp] or ""
  end
  cfg.clock_show_chapter = s.clock_show_chapter ~= false
  if not cfg.clock_show_chapter or cfg.clock_display_mode == "off" then
    state.chapter_banner_until_ms = 0
  end
  local prev_sleep = cfg.default_sleep_min
  cfg.default_sleep_min = clamp(math.floor(tonumber(s.default_sleep_min) or 0), 0, 180)
  if is_playing() then
    if cfg.default_sleep_min == 0 and state.sleep_is_auto then
      state.sleep_until_ms = 0
      state.sleep_is_auto = false
    elseif cfg.default_sleep_min > 0 and cfg.default_sleep_min ~= prev_sleep
      and (state.sleep_is_auto or (state.sleep_until_ms == 0 and not state.sleep_end_of_chapter))
    then
      arm_default_sleep()
    end
  end
  apply_audio_gain()
  update_status_badge()
end

function init()
  load_storage()
  apply_settings(jarvis.settings)
  jarvis.timers.every(500, on_tick)
  if type(jarvis.fetch_async) == "function" then
    jarvis.timers.after(1500, function()
      refresh_catalog_async("/popular/")
    end)
  end
end

function configure(s)
  apply_settings(s)
end

function stop()
  halt(false)
end

function volume(req)
  if type(req) == "table" and tonumber(req.v) then
    state.duck_gain = clamp(tonumber(req.v), 0.0, 1.0)
    apply_audio_gain()
  end
  return true
end

-- Music provider contract -----------------------------------------------------

function music(req)
  req = type(req) == "table" and req or {}
  local op = trim(req.op)
  local args = type(req.args) == "table" and req.args or {}

  if op == "state" or op == "status" then
    return ok_reply(remote_state())
  elseif op == "snapshot" then
    return ok_reply(build_snapshot())
  elseif op == "search" then
    local q = trim(args.query)
    if q == "" then return ok_reply({ items = arr({}) }) end
    local cards = api_search_books(q, nil)
    local out = {}
    for _, c in ipairs(cards) do
      out[#out + 1] = build_book_playlist_item(c, false)
    end
    return ok_reply({ items = arr(out), playlists = arr(out) })
  elseif op == "library" then
    local refresh = args.refresh == true
    local saved = sorted_saved_books(false)
    local liked_books = sorted_saved_books(true)
    local pls = {}
    local seen_ids = {}

    if #liked_books > 0 then
      pls[#pls + 1] = {
        kind = "playlist",
        ID = "liked",
        Title = "Избранные книги",
        Count = tostring(#liked_books),
        Liked = true,
      }
    end
    for _, rec in ipairs(saved) do
      seen_ids[rec.id] = true
      pls[#pls + 1] = build_book_playlist_item(rec, false)
    end

    local pop_cards = nil
    local cached_pop = state.catalog_cache["/popular/"]
    if cached_pop and type(cached_pop.items) == "table" and type(jarvis.fetch_async) == "function" then
      pop_cards = cached_pop.items
      if refresh or (jarvis.now() - (cached_pop.fetched_at or 0)) >= CATALOG_TTL_MS then
        refresh_catalog_async("/popular/")
      end
    else
      local ok_pop, fetched_pop = pcall(api_catalog, "/popular/", refresh)
      if ok_pop and type(fetched_pop) == "table" then
        pop_cards = fetched_pop
      end
    end
    if type(pop_cards) == "table" then
      for _, c in ipairs(pop_cards) do
        if c.id == "" or not seen_ids[c.id] then
          if c.id ~= "" then seen_ids[c.id] = true end
          pls[#pls + 1] = build_book_playlist_item(c, true)
        end
      end
    end

    local sections = {
      { id = "popular", label = "Популярные", icon = "play", kind = "playlist" },
      { id = "new", label = "Новинки", icon = "refresh", kind = "playlist" },
    }
    return ok_reply({
      liked = #liked_books > 0,
      liked_count = #liked_books,
      sections = arr(sections),
      playlists = arr(pls),
      items = arr(pls),
      albums = arr({}),
      artists = arr({}),
    })
  elseif op == "playlist_items" or op == "playlist_tracks" then
    local raw_id = trim(args.id)
    local refresh = args.refresh == true
    if raw_id == "liked" then
      local out = {}
      for _, rec in ipairs(sorted_saved_books(true)) do
        out[#out + 1] = build_book_playlist_item(rec, false)
      end
      return ok_reply({ items = arr(out), tracks = arr(out), title = "Избранные книги" })
    elseif raw_id == "popular" or raw_id == "new" then
      local path = raw_id == "popular" and "/popular/" or "/new/"
      local title = raw_id == "popular" and "Популярные книги" or "Новинки"
      local cards = api_catalog(path, refresh)
      local out = {}
      for _, c in ipairs(cards) do
        out[#out + 1] = build_book_playlist_item(c, true)
      end
      return ok_reply({ items = arr(out), tracks = arr(out), title = title })
    end
    local id = raw_id:sub(1, 5) == "path:" and resolve_book_id(raw_id:sub(6)) or resolve_book_id(raw_id)
    local book_data = fetch_book_data(id, refresh)
    local saved = state.books[book_data.id]
    local pct = saved and saved_book_pct(saved) or 0
    local tracks = {}
    for _, ch in ipairs(book_data.chapters) do
      tracks[#tracks + 1] = build_chapter_track(book_data, ch, pct)
    end
    return ok_reply({ items = arr(tracks), tracks = arr(tracks), title = book_data.title })
  elseif op == "play" then
    local sid, sname = extract_speaker(args)
    local q = trim(args.query)
    if args.id and trim(args.id) ~= "" then
      local bid, cidx = parse_book_track_id(args.id)
      local target = bid or trim(args.id)
      local tr = open_and_play_book(target, cidx, nil, false, sid, sname, false)
      return ok_reply(tr)
    end
    local tr = search_and_play(q, nil, sid, sname)
    return ok_reply(tr)
  elseif op == "play_id" or op == "play_track" then
    local sid, sname = extract_speaker(args)
    local raw_id = trim(args.id or args.track_id)
    if raw_id == "" then error("Не указан ID книги или главы") end
    if raw_id == "liked" then
      local liked = sorted_saved_books(true)
      if not liked[1] then error("В избранном пока нет книг") end
      local idx = clamp(math.floor(tonumber(args.index) or 0) + 1, 1, #liked)
      local tr = open_and_play_book(liked[idx].id, nil, nil, false, sid, sname, false)
      return ok_reply(tr)
    end
    local bid, cidx = parse_book_track_id(raw_id)
    local target = bid or raw_id
    local tr = open_and_play_book(target, cidx, nil, false, sid, sname, false)
    return ok_reply(tr)
  elseif op == "play_playlist" or op == "play_album" then
    local sid, sname = extract_speaker(args)
    local raw_id = trim(args.id)
    if raw_id == "" then
      local tr = search_and_play(trim(args.query), nil, sid, sname)
      return ok_reply(tr)
    end
    if raw_id == "liked" then
      local liked = sorted_saved_books(true)
      if not liked[1] then error("В избранном пока нет книг") end
      local idx = clamp(math.floor(tonumber(args.index) or 0) + 1, 1, #liked)
      local tr = open_and_play_book(liked[idx].id, nil, nil, false, sid, sname, false)
      return ok_reply(tr)
    elseif raw_id == "popular" or raw_id == "new" then
      local path = raw_id == "popular" and "/popular/" or "/new/"
      local cards = api_catalog(path, false)
      if #cards == 0 then error("Список книг пуст") end
      local idx = clamp(math.floor(tonumber(args.index) or 0) + 1, 1, #cards)
      local c = cards[idx]
      local tr = open_and_play_book(c.id ~= "" and c.id or ("path:" .. c.path), nil, nil, false, sid, sname, false)
      return ok_reply(tr)
    end
    local ch_idx = nil
    if args.index ~= nil then
      ch_idx = math.floor(tonumber(args.index) or 0) + 1
    end
    local tr = open_and_play_book(raw_id, ch_idx, nil, false, sid, sname, false)
    return ok_reply(tr)
  elseif op == "play_liked" then
    local sid, sname = extract_speaker(args)
    local liked = sorted_saved_books(true)
    if not liked[1] then error("В избранном пока нет книг") end
    local idx = clamp(math.floor(tonumber(args.index) or 0) + 1, 1, #liked)
    local tr = open_and_play_book(liked[idx].id, nil, nil, false, sid, sname, false)
    return ok_reply(tr)
  elseif op == "pause" then
    if is_playing() then
      halt(true)
    end
    return ok_reply(remote_state())
  elseif op == "resume" or op == "resume_saved" then
    if state.phase == "paused" and state.book_id ~= "" then
      local book_data = fetch_book_data(state.book_id, false)
      local tr = start_chapter(book_data, state.chapter_idx, state.pos)
      if state.sleep_until_ms == 0 and not state.sleep_end_of_chapter then
        arm_default_sleep()
      end
      return ok_reply(tr)
    end
    if state.last_book_id ~= "" then
      local tr = open_and_play_book(state.last_book_id, nil, nil, false, "", nil, false)
      return ok_reply(tr)
    end
    local saved = sorted_saved_books(false)
    if saved[1] then
      local tr = open_and_play_book(saved[1].id, nil, nil, false, "", nil, false)
      return ok_reply(tr)
    end
    error("Нет книги для продолжения")
  elseif op == "stop" then
    halt(false)
    return ok_reply(remote_state())
  elseif op == "next" or op == "related" then
    local tr = advance_chapter(1, true)
    if tr then return ok_reply("Включаю: " .. tr.Title) end
    return ok_reply("Книга дослушана.")
  elseif op == "prev" then
    if is_active() and (state.pos or 0) > 8 then
      local book_data = fetch_book_data(state.book_id, false)
      local tr = start_chapter(book_data, state.chapter_idx, 0)
      return ok_reply(tr)
    end
    local tr = advance_chapter(-1, true)
    if tr then return ok_reply(tr) end
    error("Нет предыдущей главы")
  elseif op == "seek" then
    if not is_active() or state.book_id == "" then
      error("Сейчас книга не играет")
    end
    local delta = tonumber(args.delta) or tonumber(args.sec) or 0
    if args.abs == true or args.sec ~= nil then
      local book_data = fetch_book_data(state.book_id, false)
      local tr = start_chapter(book_data, state.chapter_idx, math.max(0, delta))
      return ok_reply(tr)
    end
    local tr = seek_relative(delta)
    return ok_reply(tr)
  elseif op == "queue_play" then
    local idx = tonumber(args.index)
    if not idx or idx < 0 or idx ~= math.floor(idx) then
      error("Неверная позиция главы")
    end
    if state.book_id == "" then error("Нет активной книги") end
    local book_data = fetch_book_data(state.book_id, false)
    local target_ch = state.chapter_idx + 1 + idx
    if target_ch > #book_data.chapters then
      error("Глава не найдена")
    end
    local tr = start_chapter(book_data, target_ch, 0)
    return ok_reply(tr)
  elseif op == "like" or op == "dislike" then
    local target_id = extract_book_id_from_url(args.id) or state.book_id
    if not target_id or target_id == "" then
      error("Нет выбранной книги")
    end
    local rec = state.books[target_id]
    if not rec then
      local bd = fetch_book_data(target_id, false)
      rec = upsert_book_record(bd, {})
    end
    local next_liked
    if op == "dislike" then
      next_liked = false
    elseif args.liked ~= nil then
      next_liked = args.liked == true
    else
      next_liked = not (rec.liked == true)
    end
    rec.liked = next_liked
    rec.updated_at = jarvis.now()
    save_storage()
    return ok_reply({ id = "book:" .. target_id, liked = next_liked })
  elseif op == "repeat" then
    local mode = trim(args.mode)
    if mode == "one" or mode == "all" or mode == "off" then
      state.repeat_mode = mode
    elseif args.on ~= nil then
      state.repeat_mode = args.on == true and "one" or "off"
    else
      state.repeat_mode = state.repeat_mode == "one" and "off" or "one"
    end
    return ok_reply(state.repeat_mode == "one")
  else
    error("Операция не поддерживается: " .. op)
  end
end

-- Fast voice commands ---------------------------------------------------------

local function prepare_buffering_for_command(target_id)
  state.phase = "buffering"
  state.error = ""
  local bid = trim(target_id)
  if bid ~= "" and state.book_id == "" then
    state.book_id = bid
    local rec = state.books[bid]
    if rec and state.track.ID == "" then
      state.track = {
        ID = "book:" .. bid .. ":" .. tostring(rec.chapter or 1),
        Title = rec.title ~= "" and rec.title or ("Книга #" .. bid),
        Author = book_author_line(rec.author, rec.reader, saved_book_pct(rec)),
        Album = rec.title,
        Art = rec.cover,
        Url = abs_site_url(rec.path ~= "" and rec.path or ("/book/" .. bid .. "/")),
        Duration = 0,
      }
    end
  end
end

function command(text, ctx)
  local act = parse_voice_command(text)
  if not act then return nil end
  local sid, sname = extract_speaker(ctx)

  if act.kind == "stop" then
    halt(false)
    return "Остановил аудиокнигу."
  elseif act.kind == "status" then
    return status_speech(sid)
  elseif act.kind == "sleep_cancel" then
    state.sleep_until_ms = 0
    state.sleep_end_of_chapter = false
    state.sleep_is_auto = false
    return "Таймер сна отменён."
  elseif act.kind == "sleep_chapter" then
    if not is_active() then return "Сейчас книга не играет." end
    state.sleep_until_ms = 0
    state.sleep_end_of_chapter = true
    state.sleep_is_auto = false
    return "Остановлю книгу в конце этой главы."
  elseif act.kind == "sleep_minutes" then
    if not is_active() then return "Сейчас книга не играет." end
    state.sleep_end_of_chapter = false
    state.sleep_until_ms = jarvis.now() + act.seconds * 1000
    state.sleep_is_auto = false
    return "Выключу книгу через " .. format_duration(act.seconds) .. "."
  elseif act.kind == "like" then
    if state.book_id == "" then return "Сейчас книга не играет." end
    local rec = state.books[state.book_id]
    if rec then
      rec.liked = act.liked
      rec.updated_at = jarvis.now()
      save_storage()
    end
    return act.liked and "Добавил книгу в избранное." or "Убрал книгу из избранного."
  elseif act.kind == "continue" then
    local target, is_personal = last_book_id_for_speaker(sid)
    if target == "" then
      return "На полке пока нет книг. Скажите, какую книгу найти и включить."
    end
    local title = state.books[target] and state.books[target].title or "последнюю книгу"
    prepare_buffering_for_command(target)
    jarvis.timers.after(10, function()
      local ok, err = pcall(open_and_play_book, target, nil, nil, false, sid, sname, not is_personal)
      if not ok then
        jarvis.log("Книга в ухе (continue): " .. tostring(err))
        halt(false)
        state.error = tostring(err)
      end
    end)
    close_dialog_after_reply()
    return "Продолжаю книгу «" .. title .. "»."
  elseif act.kind == "restart_book" then
    local target = state.book_id ~= "" and state.book_id or (last_book_id_for_speaker(sid))
    if target == "" then return "Нет выбранной книги." end
    prepare_buffering_for_command(target)
    jarvis.timers.after(10, function()
      local ok, err = pcall(open_and_play_book, target, 1, 0, true, sid, sname, false)
      if not ok then
        jarvis.log("Книга в ухе (restart): " .. tostring(err))
        halt(false)
        state.error = tostring(err)
      end
    end)
    close_dialog_after_reply()
    return "Включаю книгу сначала."
  elseif act.kind == "restart_chapter" then
    if state.book_id == "" then return "Сейчас книга не играет." end
    prepare_buffering_for_command(state.book_id)
    jarvis.timers.after(10, function()
      local ok, err = pcall(function()
        local bd = fetch_book_data(state.book_id, false)
        start_chapter(bd, state.chapter_idx, 0, sid, sname)
      end)
      if not ok then jarvis.log("Книга в ухе (restart_chapter): " .. tostring(err)) end
    end)
    close_dialog_after_reply()
    return "Начинаю главу сначала."
  elseif act.kind == "next_chapter" then
    local target = state.book_id ~= "" and state.book_id or (last_book_id_for_speaker(sid))
    if target == "" then return "Сейчас книга не играет." end
    local was_idle = state.book_id == ""
    prepare_buffering_for_command(target)
    jarvis.timers.after(10, function()
      local ok, err
      if was_idle then
        ok, err = pcall(open_and_play_book, target, nil, nil, false, sid, sname, true)
      else
        ok, err = pcall(advance_chapter, 1, true)
      end
      if not ok then jarvis.log("Книга в ухе (next): " .. tostring(err)) end
    end)
    close_dialog_after_reply()
    return "Следующая глава."
  elseif act.kind == "prev_chapter" then
    local target = state.book_id ~= "" and state.book_id or (last_book_id_for_speaker(sid))
    if target == "" then return "Сейчас книга не играет." end
    local was_idle = state.book_id == ""
    prepare_buffering_for_command(target)
    jarvis.timers.after(10, function()
      local ok, err
      if was_idle then
        ok, err = pcall(open_and_play_book, target, nil, nil, false, sid, sname, true)
      else
        ok, err = pcall(advance_chapter, -1, true)
      end
      if not ok then jarvis.log("Книга в ухе (prev): " .. tostring(err)) end
    end)
    close_dialog_after_reply()
    return "Предыдущая глава."
  elseif act.kind == "goto_chapter" then
    local target = state.book_id ~= "" and state.book_id or (last_book_id_for_speaker(sid))
    if target == "" then return "Сначала выберите книгу." end
    local ch = act.chapter
    prepare_buffering_for_command(target)
    jarvis.timers.after(10, function()
      local ok, err = pcall(open_and_play_book, target, ch, 0, false, sid, sname, false)
      if not ok then jarvis.log("Книга в ухе (goto_chapter): " .. tostring(err)) end
    end)
    close_dialog_after_reply()
    return "Включаю главу " .. tostring(ch) .. "."
  elseif act.kind == "seek" then
    if not is_active() then return "Сейчас книга не играет." end
    local delta = act.delta
    prepare_buffering_for_command(state.book_id)
    jarvis.timers.after(10, function()
      local ok, err = pcall(seek_relative, delta)
      if not ok then jarvis.log("Книга в ухе (seek): " .. tostring(err)) end
    end)
    close_dialog_after_reply()
    if delta < 0 then
      return "Отматываю назад на " .. format_duration(-delta) .. "."
    end
    return "Перематываю вперёд на " .. format_duration(delta) .. "."
  elseif act.kind == "play_query" then
    local q = act.query
    prepare_buffering_for_command("")
    jarvis.timers.after(10, function()
      local ok, err = pcall(search_and_play, q, nil, sid, sname)
      if not ok then
        jarvis.log("Книга в ухе (play_query): " .. tostring(err))
        halt(false)
        state.error = tostring(err)
      end
    end)
    close_dialog_after_reply()
    return "Ищу и включаю книгу «" .. q .. "»."
  end

  return nil
end

-- Panel actions ---------------------------------------------------------------

local function remove_book_from_shelf(bid)
  bid = trim(bid)
  local rec = state.books[bid]
  if not rec then return nil end
  local title = rec.title
  if is_active() and state.book_id == bid then
    halt(false)
  end
  state.books[bid] = nil
  state.book_cache[bid] = nil
  for _, slot in pairs(state.speaker_bookmarks) do
    if type(slot) == "table" then
      if type(slot.positions) == "table" then
        slot.positions[bid] = nil
      end
      if slot.last_book_id == bid then
        slot.last_book_id = ""
      end
    end
  end
  if state.last_book_id == bid then
    local rest = sorted_saved_books(false)
    state.last_book_id = rest[1] and rest[1].id or ""
  end
  save_storage()
  update_status_badge()
  return title
end

function panel_action(req)
  req = type(req) == "table" and req or {}
  local action = trim(req.action)
  local step = trim(req.step)

  if action == "check" then
    local ok, cards = pcall(api_catalog, "/popular/", true)
    if not ok then
      return { message = "Не удалось подключиться к knigavuhe.org: " .. tostring(cards) }
    end
    return { message = "Доступ к knigavuhe.org есть. Найдено популярных книг: " .. tostring(#cards) .. "." }
  elseif action == "continue-book" then
    local target = state.last_book_id
    if target == "" then
      local saved = sorted_saved_books(false)
      target = saved[1] and saved[1].id or ""
    end
    if target == "" then
      return { message = "На полке пока нет книг. Добавьте книгу по ссылке или найдите её в плеере." }
    end
    local tr, bd = open_and_play_book(target, nil, nil, false)
    return { message = "Включил «" .. bd.title .. "» (" .. tr.Title .. ")." }
  elseif action == "add-book" then
    if step == "" then
      return {
        message = "Вставьте ссылку на книгу с knigavuhe.org или её числовой ID (например 5230).",
        prompt = {
          step = "book-url",
          type = "text",
          label = "Ссылка на knigavuhe.org или ID книги",
        },
      }
    elseif step == "book-url" then
      local val = trim(req.value)
      if val == "" then return { message = "Ссылка или ID не указаны." } end
      local ok, id_or_err = pcall(resolve_book_id, val)
      if not ok then return { message = tostring(id_or_err) } end
      local ok_bd, bd = pcall(fetch_book_data, id_or_err, true)
      if not ok_bd then return { message = tostring(bd) } end
      upsert_book_record(bd, { liked = true })
      save_storage()
      update_status_badge()
      local meta = book_author_line(bd.author, bd.reader, 0)
      local info = meta ~= "" and (" (" .. meta .. ")") or ""
      return {
        message = "Добавлена книга «" .. bd.title .. "»" .. info .. ", "
          .. chapter_count_label(#bd.chapters) .. ", " .. format_duration(bd.total_duration) .. ".",
      }
    end
    return { message = "Шаг устарел. Нажмите кнопку ещё раз." }
  elseif action == "manage-shelf" then
    if step == "" then
      local saved = sorted_saved_books(false)
      if #saved == 0 then
        return { message = "На полке пока нет сохранённых книг." }
      end
      local opts = {}
      for i = 1, math.min(#saved, 100) do
        local rec = saved[i]
        local pct = saved_book_pct(rec)
        local star = rec.liked == true and "★ " or ""
        local lbl = string.format("%s%s (%d%% · гл. %d)", star, clip_utf8(rec.title, 70), pct, tonumber(rec.chapter) or 1)
        opts[#opts + 1] = { value = rec.id, label = lbl }
      end
      return {
        message = "Выберите книгу с полки, чтобы сбросить прогресс, отметить избранным или удалить.",
        prompt = {
          step = "pick-book",
          type = "select",
          label = "Книга на полке",
          options = arr(opts),
        },
      }
    elseif step == "pick-book" then
      local bid = trim(req.value)
      local rec = state.books[bid]
      if not rec then
        return { message = "Книга не найдена на полке." }
      end
      local opts = {
        { value = "reset:" .. bid, label = "Сбросить прогресс на главу 1" },
        {
          value = (rec.liked == true and "unlike:" or "like:") .. bid,
          label = rec.liked == true and "Убрать из избранного" or "Добавить в избранное",
        },
        { value = "remove:" .. bid, label = "Удалить книгу с полки" },
      }
      return {
        message = "«" .. rec.title .. "» — глава " .. tostring(rec.chapter or 1)
          .. ", " .. tostring(saved_book_pct(rec)) .. "%. Выберите действие.",
        prompt = {
          step = "shelf-op",
          type = "select",
          label = "Действие для книги",
          options = arr(opts),
        },
      }
    elseif step == "shelf-op" then
      local op_kind, bid = trim(req.value):match("^([a-z]+):(%d+)$")
      local rec = bid and state.books[bid] or nil
      if not op_kind or not rec then
        return { message = "Книга не найдена на полке." }
      end
      local title = rec.title
      if op_kind == "reset" then
        if is_active() and state.book_id == bid then
          halt(false)
        end
        rec.chapter = 1
        rec.pos = 0
        rec.pct = 0
        rec.updated_at = jarvis.now()
        for _, slot in pairs(state.speaker_bookmarks) do
          if type(slot) == "table" and type(slot.positions) == "table" then
            slot.positions[bid] = nil
          end
        end
        save_storage()
        update_status_badge()
        return { message = "Прогресс книги «" .. title .. "» сброшен на начало (глава 1)." }
      elseif op_kind == "like" or op_kind == "unlike" then
        rec.liked = (op_kind == "like")
        rec.updated_at = jarvis.now()
        save_storage()
        return {
          message = rec.liked and ("Добавил «" .. title .. "» в избранное.")
            or ("Убрал «" .. title .. "» из избранного."),
        }
      elseif op_kind == "remove" then
        local removed_title = remove_book_from_shelf(bid)
        if not removed_title then
          return { message = "Книга не найдена на полке." }
        end
        return { message = "Удалил «" .. removed_title .. "» с полки." }
      end
      return { message = "Неизвестное действие с полкой." }
    end
    return { message = "Шаг устарел. Нажмите кнопку ещё раз." }
  end

  error("Неизвестное действие: " .. action)
end

-- Live settings page & Home screen widget (YaJarvis 0.11.9+) ------------------

local function current_sleep_summary(now)
  now = now or jarvis.now()
  if state.sleep_end_of_chapter then
    return "до конца главы"
  end
  if (state.sleep_until_ms or 0) > now then
    return "через " .. format_duration((state.sleep_until_ms - now) / 1000)
  end
  return nil
end

local function current_book_overview()
  sync_live_audio_pos()
  local active = is_active() and state.book_id ~= ""
  local bid = active and state.book_id or state.last_book_id
  if bid == "" then
    local saved = sorted_saved_books(false)
    bid = saved[1] and saved[1].id or ""
  end
  if bid == "" then return nil end

  local rec = state.books[bid]
  local cached = state.book_cache[bid]
  local bd = cached and cached.data or nil
  local title = (bd and bd.title ~= "" and bd.title)
    or (rec and rec.title ~= "" and rec.title)
    or (active and state.track.Album ~= "" and state.track.Album)
    or ("Книга #" .. bid)
  local author = (bd and bd.author) or (rec and rec.author) or ""
  local reader = (bd and bd.reader) or (rec and rec.reader) or ""
  local ch = active and state.chapter_idx or (rec and tonumber(rec.chapter) or 1)
  local pos = active and (state.pos or 0) or (rec and tonumber(rec.pos) or 0)
  local ch_total = (bd and type(bd.chapters) == "table" and #bd.chapters)
    or (rec and tonumber(rec.chapter_count) or 0)

  local total_pos, total_dur = compute_book_total_pos(bd, ch, pos)
  local pct
  local rem_book = nil
  if total_pos ~= nil and total_dur ~= nil and total_dur > 0 then
    pct = compute_book_progress_pct(bd, ch, pos)
    rem_book = math.max(0, total_dur - total_pos)
  else
    pct = saved_book_pct(rec)
    local est_dur = rec and tonumber(rec.total_duration) or 0
    if est_dur > 0 then
      total_dur = est_dur
      total_pos = est_dur * pct / 100
      rem_book = math.max(0, est_dur - total_pos)
    end
  end
  local ch_dur = active and ((state.dur and state.dur > 0) and state.dur or (state.track.Duration or 0))
    or (bd and bd.chapters and bd.chapters[ch] and tonumber(bd.chapters[ch].duration) or 0)
  local rem_ch = ch_dur > 0 and math.max(0, ch_dur - pos) or nil

  return {
    id = bid,
    active = active,
    title = title,
    author = author,
    reader = reader,
    chapter = math.max(1, math.floor(tonumber(ch) or 1)),
    chapters = math.max(0, math.floor(tonumber(ch_total) or 0)),
    pos = math.max(0, tonumber(pos) or 0),
    dur = math.max(0, tonumber(ch_dur) or 0),
    total_pos = total_pos,
    total_dur = total_dur,
    rem_book = rem_book,
    rem_ch = rem_ch,
    pct = clamp(math.floor(tonumber(pct) or 0), 0, 100),
    liked = rec ~= nil and rec.liked == true,
  }
end

function page_render(req)
  req = type(req) == "table" and req or {}
  local vals = type(req.values) == "table" and req.values or {}
  local fields = {}
  local now = jarvis.now()
  local ov = current_book_overview()

  local raw_disp = trim(vals.clock_display)
  local disp_mode
  if raw_disp == "" then
    disp_mode = cfg.clock_display_mode
  else
    disp_mode = CLOCK_DISPLAY_MODES[raw_disp] or ""
  end

  if disp_mode == "off" then
    fields.clock_display = {
      hint = "Во время аудиокниги на экране колонки останутся обычные часы.",
    }
    fields.clock_show_chapter = { hidden = true }
  else
    local preview = nil
    if ov then
      if disp_mode == "total_remaining" and ov.rem_book then
        preview = "для «" .. ov.title .. "»: осталось " .. format_duration(ov.rem_book)
      elseif disp_mode == "total_elapsed" and ov.total_pos then
        preview = "для «" .. ov.title .. "»: прошло " .. format_duration(ov.total_pos)
      elseif disp_mode == "remaining" and ov.rem_ch then
        preview = "для текущей главы: осталось " .. format_duration(ov.rem_ch)
      elseif disp_mode == "elapsed" then
        preview = "для текущей главы: прошло " .. format_duration(ov.pos)
      end
    end
    if preview then
      fields.clock_display = {
        hint = "Сейчас " .. preview .. ". Настраивается отдельно от общей настройки для музыки.",
      }
    end
    local ch_example = (ov and ov.chapters > 0) and format_chapter_banner(ov.chapter, ov.chapters) or "2-16"
    fields.clock_show_chapter = {
      hidden = false,
      hint = "Показывает номер главы (сейчас " .. ch_example .. ") на 3 секунды при запуске, возобновлении и смене главы, без постоянного мельтешения.",
    }
  end

  local sleep_txt = current_sleep_summary(now)
  if sleep_txt then
    fields.default_sleep_min = {
      hint = "Сейчас активен таймер сна (" .. sleep_txt .. "). Настройка задаёт автовыключение по умолчанию при каждом запуске (0 — выкл.).",
    }
  end

  -- Подсказка чтецов с полки без сетевых запросов
  local readers = {}
  local seen_readers = {}
  for _, rec in ipairs(sorted_saved_books(false)) do
    for part in tostring(rec.reader or ""):gmatch("[^,]+") do
      local r = trim(part)
      if r ~= "" and not seen_readers[r] then
        seen_readers[r] = true
        readers[#readers + 1] = r
        if #readers >= 5 then break end
      end
    end
    if #readers >= 5 then break end
  end
  if #readers > 0 then
    fields.preferred_reader = {
      hint = "Чтецы с вашей полки: " .. table.concat(readers, ", ") .. ". Озвучки указанного чтеца поднимаются выше в поиске.",
    }
  end

  local sp_names = {}
  local sp_count = 0
  for sid, slot in pairs(state.speaker_bookmarks) do
    if type(slot) == "table" then
      sp_count = sp_count + 1
      if #sp_names < 4 then
        sp_names[#sp_names + 1] = trim(slot.name) ~= "" and trim(slot.name) or sid
      end
    end
  end
  local sp_enabled = cfg.speaker_bookmarks
  if vals.speaker_bookmarks ~= nil then
    sp_enabled = vals.speaker_bookmarks == true
  end
  if sp_count > 0 then
    fields.speaker_bookmarks = {
      hint = "Сохранены закладки по голосу (" .. tostring(sp_count) .. "): " .. table.concat(sp_names, ", ") .. ".",
    }
  elseif sp_enabled then
    fields.speaker_bookmarks = {
      hint = "Раздельные закладки включены. Появятся после первой голосовой команды от узнанного члена семьи.",
    }
  end

  return { fields = fields }
end

local function partition_widget_shelf(ov)
  local all = sorted_saved_books(false)
  local unfinished = {}
  local finished = {}
  for _, rec in ipairs(all) do
    local is_cur = ov and ov.active and rec.id == ov.id
    local bpct = is_cur and ov.pct or saved_book_pct(rec)
    if (not is_cur) and bpct >= 99 then
      finished[#finished + 1] = rec
    else
      unfinished[#unfinished + 1] = rec
    end
  end
  if #finished == 0 then
    state.widget_show_finished = false
  end
  return all, unfinished, finished
end

local function build_reading_widget_view()
  local now = jarvis.now()
  local ov = current_book_overview()
  if not ov then
    state.widget_delete_mode = false
    state.widget_confirm_delete_id = ""
    state.widget_show_finished = false
    return {
      title = "Книга в ухе",
      subtitle = "knigavuhe.org",
      badge = "Полка пуста",
      blocks = {
        {
          type = "text",
          text = "Скажите «Джарвис, включи книгу …» или добавьте книгу по ссылке в настройках плагина.",
          muted = true,
        },
      },
    }
  end

  local shelf_all, shelf_unfinished, shelf_finished = partition_widget_shelf(ov)
  local finished_count = #shelf_finished

  -- Режим удаления книг с полки (Вариант А: выбор книги -> подтверждение -> возврат)
  if state.widget_delete_mode then
    local confirm_id = trim(state.widget_confirm_delete_id)
    local confirm_rec = confirm_id ~= "" and state.books[confirm_id] or nil
    if confirm_rec then
      return {
        title = "Убрать книгу с полки?",
        subtitle = clip_utf8(confirm_rec.title, 120),
        badge = "Удаление",
        accent = "bad",
        blocks = {
          {
            type = "text",
            text = "Книга «" .. clip_utf8(confirm_rec.title, 100)
              .. "» и сохранённая позиция чтения будут удалены с полки.",
          },
          {
            type = "actions",
            items = {
              { label = "Да, удалить", action = "delete-confirm", payload = { id = confirm_rec.id }, danger = true },
              { label = "Отмена", action = "delete-cancel", primary = true },
            },
          },
        },
      }
    end
    state.widget_confirm_delete_id = ""

    local del_list = (state.widget_show_finished or #shelf_unfinished == 0) and shelf_all or shelf_unfinished
    local del_blocks = {}
    local shown = 0
    for i = 1, #del_list do
      local rec = del_list[i]
      if rec.id:match("^%d+$") and #rec.id <= 26 then
        local is_cur = ov.active and rec.id == ov.id
        local bpct = is_cur and ov.pct or saved_book_pct(rec)
        local pct_suffix = bpct >= 99 and " · 100%" or (" · " .. tostring(bpct) .. "%")
        del_blocks[#del_blocks + 1] = {
          type = "actions",
          items = {
            {
              label = "✕ " .. clip_utf8(rec.title, 34) .. pct_suffix,
              action = "delete-pick",
              payload = { id = rec.id },
              danger = true,
            },
          },
        }
        shown = shown + 1
        if shown >= 6 then break end
      end
    end
    local footer = {
      { label = "Готово", action = "delete-done", primary = true },
    }
    if finished_count > 0 and #shelf_unfinished > 0 then
      footer[#footer + 1] = {
        label = state.widget_show_finished
          and "Скрыть прослушанные"
          or ("Показать прослушанные (" .. tostring(finished_count) .. ")"),
        action = "toggle-finished",
      }
    end
    del_blocks[#del_blocks + 1] = { type = "actions", items = arr(footer) }
    return {
      title = "Убрать книги с полки",
      subtitle = "Нажмите на книгу, чтобы удалить её из списка",
      badge = "Удаление",
      accent = "bad",
      blocks = arr(del_blocks),
    }
  end

  local badge = "На полке"
  local accent = "acc"
  if ov.active then
    if is_playing() then
      badge = "Читает"
      accent = "ok"
    elseif state.phase == "paused" then
      badge = "Пауза"
      accent = "warn"
    end
  end

  local subtitle = book_author_line(ov.author, ov.reader, nil)
  if subtitle == "" then subtitle = "Книга в ухе" end

  local ch_label = ov.chapters > 0
    and ("Глава " .. tostring(ov.chapter) .. " из " .. tostring(ov.chapters))
    or ("Глава " .. tostring(ov.chapter))
  local sleep_txt = ov.active and current_sleep_summary(now) or nil
  if sleep_txt then
    ch_label = ch_label .. " · сон " .. sleep_txt
  end

  local prog_hint = tostring(ov.pct) .. "%"
  if ov.rem_book and ov.rem_book > 0 then
    prog_hint = prog_hint .. " · осталось " .. format_duration(ov.rem_book)
  elseif ov.pct >= 99 then
    prog_hint = "Прослушано"
  end

  local blocks = {
    {
      type = "progress",
      label = ch_label,
      value = ov.pct,
      max = 100,
      hint = prog_hint,
      tone = accent,
    },
  }

  -- Ряд 1: Пауза/Продолжить, Пред./След. глава, В избранное (справа)
  local row_playback = {}
  if ov.active and is_playing() then
    row_playback[#row_playback + 1] = { label = "Пауза", action = "pause", primary = true }
  else
    row_playback[#row_playback + 1] = { label = "Продолжить", action = "resume", primary = true }
  end
  row_playback[#row_playback + 1] = { label = "◀ Пред.", action = "prev-chapter" }
  row_playback[#row_playback + 1] = { label = "След. ▶", action = "next-chapter" }
  row_playback[#row_playback + 1] = {
    label = ov.liked and "★ В избр." or "☆ В избр.",
    action = "toggle-like",
  }
  blocks[#blocks + 1] = { type = "actions", items = arr(row_playback) }

  -- Ряд 2: Таймер сна
  local row_sleep = {}
  if sleep_txt then
    row_sleep[#row_sleep + 1] = { label = "+15 мин", action = "sleep-add" }
    if not state.sleep_end_of_chapter then
      row_sleep[#row_sleep + 1] = { label = "До конца главы", action = "sleep-chapter" }
    end
    row_sleep[#row_sleep + 1] = { label = "Сон: отмена", action = "sleep-cancel", danger = true }
  else
    row_sleep[#row_sleep + 1] = { label = "Сон 15 мин", action = "sleep-add" }
    row_sleep[#row_sleep + 1] = { label = "До конца главы", action = "sleep-chapter" }
  end
  blocks[#blocks + 1] = { type = "actions", items = arr(row_sleep) }

  -- Интерактивный список книг полки (прослушанные >=99% скрываются автоматически)
  local visible_shelf = state.widget_show_finished and shelf_all or shelf_unfinished
  if #visible_shelf > 1 or (state.widget_show_finished and #visible_shelf >= 1) then
    local shown = 0
    for i = 1, #visible_shelf do
      local rec = visible_shelf[i]
      if rec.id:match("^%d+$") and #rec.id <= 26 then
        local is_cur = ov.active and rec.id == ov.id
        local bpct = is_cur and ov.pct or saved_book_pct(rec)
        local bch = is_cur and ov.chapter or (tonumber(rec.chapter) or 1)
        local hint_parts = {}
        if rec.liked == true then hint_parts[#hint_parts + 1] = "★" end
        hint_parts[#hint_parts + 1] = bpct >= 99 and "Прослушано" or (tostring(bpct) .. "%")
        hint_parts[#hint_parts + 1] = "гл. " .. tostring(bch)
        local short_auth = short_people_list(rec.author, 1)
        if short_auth ~= "" then hint_parts[#hint_parts + 1] = short_auth end
        blocks[#blocks + 1] = {
          type = "toggle",
          label = rec.title,
          hint = table.concat(hint_parts, " · "),
          action = "book-" .. rec.id,
          checked = is_cur and is_playing(),
        }
        shown = shown + 1
        if shown >= 5 then break end
      end
    end
  end

  -- Нижняя панель полки: показать/скрыть прослушанные (только если они есть) + режим удаления
  local row_shelf = {}
  if finished_count > 0 then
    row_shelf[#row_shelf + 1] = {
      label = state.widget_show_finished
        and "Скрыть прослушанные"
        or ("Показать прослушанные (" .. tostring(finished_count) .. ")"),
      action = "toggle-finished",
    }
  end
  if #shelf_all > 0 then
    row_shelf[#row_shelf + 1] = { label = "Убрать книги", action = "delete-mode" }
  end
  if #row_shelf > 0 then
    blocks[#blocks + 1] = { type = "actions", items = arr(row_shelf) }
  end

  return {
    title = ov.title,
    subtitle = subtitle,
    badge = badge,
    accent = accent,
    blocks = arr(blocks),
  }
end

function widget_render(req)
  return build_reading_widget_view()
end

function widget_action(req)
  req = type(req) == "table" and req or {}
  local act = trim(req.action)
  local msg = ""

  if act == "pause" then
    if is_playing() then
      halt(true)
      msg = "Поставил книгу на паузу"
    else
      msg = "Книга уже на паузе"
    end
  elseif act == "resume" then
    local ok, res = pcall(music, { op = "resume" })
    if ok then
      local ov = current_book_overview()
      msg = ov and ("Продолжаю «" .. ov.title .. "»") or "Продолжаю книгу"
    else
      msg = tostring(res)
    end
  elseif act == "prev-chapter" then
    local ok, tr
    if state.book_id == "" then
      local ov = current_book_overview()
      if not ov then
        msg = "На полке нет книг"
      else
        local target_ch = math.max(1, (ov.chapter or 1) - 1)
        ok, tr = pcall(open_and_play_book, ov.id, target_ch, 0, false)
        msg = ok and ("Включил: " .. tr.Title) or tostring(tr)
      end
    else
      ok, tr = pcall(advance_chapter, -1, true)
      if ok then
        msg = tr and ("Включил: " .. tr.Title) or "Это первая глава"
      else
        msg = tostring(tr)
      end
    end
  elseif act == "next-chapter" then
    local ok, tr
    if state.book_id == "" then
      local ov = current_book_overview()
      if not ov then
        msg = "На полке нет книг"
      else
        local target_ch = (ov.chapter or 1) + 1
        if ov.chapters > 0 and target_ch > ov.chapters then target_ch = ov.chapters end
        ok, tr = pcall(open_and_play_book, ov.id, target_ch, 0, false)
        msg = ok and ("Включил: " .. tr.Title) or tostring(tr)
      end
    else
      ok, tr = pcall(advance_chapter, 1, true)
      if ok then
        msg = tr and ("Включил: " .. tr.Title) or "Книга дослушана"
      else
        msg = tostring(tr)
      end
    end
  elseif act == "play-book" then
    local bid = type(req.payload) == "table" and trim(req.payload.id) or ""
    if bid == "" then
      msg = "Не указана книга для запуска"
    else
      local ok, tr, bd = pcall(open_and_play_book, bid, nil, nil, false)
      if ok then
        local title = (bd and bd.title) or (tr and tr.Album) or ("Книга #" .. bid)
        msg = "Включаю «" .. title .. "»"
      else
        msg = tostring(tr)
      end
    end
  elseif act:match("^book%-(%d+)$") then
    local bid = act:match("^book%-(%d+)$")
    local want_on = type(req.payload) ~= "table" or req.payload.checked ~= false
    if want_on then
      if state.phase == "paused" and state.book_id == bid then
        local ok, err = pcall(music, { op = "resume" })
        local ov = current_book_overview()
        msg = ok and (ov and ("Продолжаю «" .. ov.title .. "»") or "Продолжаю книгу") or tostring(err)
      else
        local ok, tr, bd = pcall(open_and_play_book, bid, nil, nil, false)
        if ok then
          local title = (bd and bd.title) or (tr and tr.Album) or ("Книга #" .. bid)
          msg = "Включаю «" .. title .. "»"
        else
          msg = tostring(tr)
        end
      end
    else
      if is_playing() and state.book_id == bid then
        halt(true)
        msg = "Поставил книгу на паузу"
      else
        msg = "Книга уже на паузе"
      end
    end
  elseif act == "sleep-add" then
    if not is_active() then
      msg = "Сначала включите книгу"
    else
      local now = jarvis.now()
      local base = (state.sleep_until_ms and state.sleep_until_ms > now) and state.sleep_until_ms or now
      local added = math.min(base + 15 * 60 * 1000, now + 180 * 60 * 1000)
      state.sleep_end_of_chapter = false
      state.sleep_until_ms = added
      state.sleep_is_auto = false
      msg = "Таймер сна: через " .. format_duration((added - now) / 1000)
    end
  elseif act == "sleep-chapter" then
    if not is_active() then
      msg = "Сначала включите книгу"
    else
      state.sleep_until_ms = 0
      state.sleep_end_of_chapter = true
      state.sleep_is_auto = false
      msg = "Остановлю книгу в конце главы"
    end
  elseif act == "sleep-cancel" then
    state.sleep_until_ms = 0
    state.sleep_end_of_chapter = false
    state.sleep_is_auto = false
    msg = "Таймер сна отменён"
  elseif act == "toggle-finished" then
    state.widget_show_finished = not state.widget_show_finished
    msg = state.widget_show_finished and "Показаны прослушанные книги" or "Прослушанные книги скрыты"
  elseif act == "delete-mode" then
    if book_count_all() == 0 then
      msg = "На полке нет книг"
    else
      state.widget_delete_mode = true
      state.widget_confirm_delete_id = ""
    end
  elseif act == "delete-done" then
    state.widget_delete_mode = false
    state.widget_confirm_delete_id = ""
  elseif act == "delete-pick" then
    local bid = type(req.payload) == "table" and trim(req.payload.id) or ""
    if bid ~= "" and state.books[bid] then
      state.widget_delete_mode = true
      state.widget_confirm_delete_id = bid
    else
      msg = "Книга не найдена"
    end
  elseif act == "delete-cancel" then
    state.widget_confirm_delete_id = ""
  elseif act == "delete-confirm" then
    local bid = type(req.payload) == "table" and trim(req.payload.id) or trim(state.widget_confirm_delete_id)
    local removed_title = remove_book_from_shelf(bid)
    state.widget_confirm_delete_id = ""
    state.widget_delete_mode = false
    if removed_title then
      msg = "Удалил «" .. removed_title .. "» с полки"
    else
      msg = "Книга не найдена"
    end
  elseif act == "toggle-like" then
    local ov = current_book_overview()
    if not ov then
      msg = "На полке нет книг"
    else
      local rec = state.books[ov.id]
      if rec then
        rec.liked = not (rec.liked == true)
        rec.updated_at = jarvis.now()
        save_storage()
        msg = rec.liked and "Добавил в избранное" or "Убрал из избранного"
      end
    end
  else
    msg = "Неизвестное действие"
  end

  local view = build_reading_widget_view()
  view.message = msg
  return view
end

-- LLM tools -------------------------------------------------------------------

local tools = {
  {
    name = "knigavuhe_search",
    description = "Ищет аудиокниги на knigavuhe.org по названию, автору или чтецу.",
    parameters = {
      type = "object",
      properties = {
        query = { type = "string", description = "Название книги, автор или чтец" },
        reader = { type = "string", description = "Предпочтительный чтец (необязательно)" },
      },
      required = { "query" },
    },
    handler = function(args)
      local q = type(args) == "table" and trim(args.query) or ""
      local reader = type(args) == "table" and trim(args.reader) or ""
      if q == "" then return "Укажите название книги или автора для поиска." end
      local ok, cards = pcall(api_search_books, q, reader ~= "" and reader or nil)
      if not ok then return tostring(cards) end
      if #cards == 0 then return "По запросу «" .. q .. "» доступных аудиокниг не найдено." end
      local lines = {}
      for i = 1, math.min(#cards, 6) do
        local c = cards[i]
        local meta = book_author_line(c.author, c.reader, 0)
        local id_part = c.id ~= "" and ("ID " .. c.id) or c.path
        local dur_part = c.duration_text ~= "" and (", " .. c.duration_text) or ""
        lines[#lines + 1] = tostring(i) .. ". " .. c.title
          .. (meta ~= "" and (" — " .. meta) or "")
          .. dur_part .. " (" .. id_part .. ")"
      end
      return table.concat(lines, ". ")
    end,
  },
  {
    name = "knigavuhe_play",
    description = "Включает или продолжает аудиокнигу с knigavuhe.org по ID, ссылке, номеру из последнего поиска или поисковому запросу.",
    parameters = {
      type = "object",
      properties = {
        book_id = { type = "string", description = "Числовой ID книги или путь (необязательно)" },
        query = { type = "string", description = "Название книги для поиска, если ID неизвестен" },
        search_index = { type = "integer", description = "Номер книги из последнего поиска, начиная с 1" },
        chapter = { type = "integer", description = "Номер главы с 1 (если не указан — продолжит с сохранённого места)" },
        restart = { type = "boolean", description = "Начать книгу с первой главы" },
      },
      required = {},
    },
    handler = function(args, ctx)
      args = type(args) == "table" and args or {}
      local sid, sname = extract_speaker(ctx)
      local target = trim(args.book_id)
      local s_idx = tonumber(args.search_index)
      if target == "" and s_idx and state.last_search[s_idx] then
        local c = state.last_search[s_idx]
        target = c.id ~= "" and c.id or ("path:" .. c.path)
      end
      local ch = tonumber(args.chapter)
      local restart = args.restart == true
      local ok, tr, bd
      if target ~= "" then
        ok, tr, bd = pcall(open_and_play_book, target, ch, nil, restart, sid, sname, false)
      else
        local q = trim(args.query)
        if q ~= "" then
          ok, tr, bd = pcall(search_and_play, q, nil, sid, sname)
          if ok and (ch or restart) and bd then
            ok, tr = pcall(start_chapter, bd, restart and 1 or ch, 0, sid, sname)
          end
        else
          local last, is_personal = last_book_id_for_speaker(sid)
          if last == "" then return "Укажите название или ID книги." end
          ok, tr, bd = pcall(open_and_play_book, last, ch, nil, restart, sid, sname, not is_personal)
        end
      end
      if not ok then return tostring(tr) end
      close_dialog_after_reply()
      local title = bd and bd.title or tr.Album
      return "Включаю книгу «" .. title .. "», " .. tr.Title .. "."
    end,
  },
  {
    name = "knigavuhe_library",
    description = "Показывает полку пользователя, избранные, популярные или новые аудиокниги на knigavuhe.org, либо добавляет/убирает книгу из избранного.",
    parameters = {
      type = "object",
      properties = {
        action = {
          type = "string",
          enum = { "list", "favorites", "popular", "new", "like", "unlike" },
          description = "Действие с библиотекой",
        },
        book_id = { type = "string", description = "ID книги для like/unlike (по умолчанию текущая)" },
      },
      required = { "action" },
    },
    handler = function(args, ctx)
      args = type(args) == "table" and args or {}
      local sid = extract_speaker(ctx)
      local act = trim(args.action)
      if act == "list" or act == "favorites" then
        local list = sorted_saved_books(act == "favorites")
        if #list == 0 then
          return act == "favorites" and "В избранном пока нет аудиокниг." or "На полке пока нет аудиокниг."
        end
        local sp_last = (cfg.speaker_bookmarks and sid) and (state.speaker_bookmarks[sid] and trim(state.speaker_bookmarks[sid].last_book_id) or "") or ""
        if sp_last ~= "" then
          table.sort(list, function(a, b)
            if a.id == sp_last and b.id ~= sp_last then return true end
            if b.id == sp_last and a.id ~= sp_last then return false end
            return (tonumber(a.updated_at) or 0) > (tonumber(b.updated_at) or 0)
          end)
        end
        local lines = {}
        for i = 1, math.min(#list, 8) do
          local b = list[i]
          local bm = sid and get_speaker_bookmark(sid, b.id) or nil
          local ch = bm and bm.chapter or b.chapter
          local pct = bm and bm.pct or saved_book_pct(b)
          lines[#lines + 1] = tostring(i) .. ". " .. b.title
            .. " — глава " .. tostring(ch) .. ", " .. tostring(pct) .. "% (ID " .. b.id .. ")"
        end
        return table.concat(lines, ". ")
      elseif act == "popular" or act == "new" then
        local ok, cards = pcall(api_catalog, act == "popular" and "/popular/" or "/new/", false)
        if not ok then return tostring(cards) end
        if #cards == 0 then return "Список книг пуст." end
        state.last_search = cards
        local lines = {}
        for i = 1, math.min(#cards, 6) do
          local c = cards[i]
          local meta = book_author_line(c.author, c.reader, 0)
          lines[#lines + 1] = tostring(i) .. ". " .. c.title .. (meta ~= "" and (" — " .. meta) or "")
        end
        return table.concat(lines, ". ")
      elseif act == "like" or act == "unlike" then
        local id = extract_book_id_from_url(args.book_id) or state.book_id or state.last_book_id
        if not id or id == "" then return "Нет выбранной книги." end
        local rec = state.books[id]
        if not rec then
          local ok, bd = pcall(fetch_book_data, id, false)
          if not ok then return tostring(bd) end
          rec = upsert_book_record(bd, {})
        end
        rec.liked = (act == "like")
        rec.updated_at = jarvis.now()
        save_storage()
        return rec.liked and ("Добавил «" .. rec.title .. "» в избранное.") or ("Убрал «" .. rec.title .. "» из избранного.")
      end
      return "Неизвестное действие с библиотекой."
    end,
  },
  {
    name = "knigavuhe_control",
    description = "Управляет текущей аудиокнигой: статус, пауза, продолжение, стоп, переключение глав, перемотка и таймер сна.",
    parameters = {
      type = "object",
      properties = {
        action = {
          type = "string",
          enum = { "status", "pause", "resume", "stop", "next_chapter", "prev_chapter", "goto_chapter", "seek_forward", "seek_backward", "sleep_minutes", "sleep_chapter", "sleep_cancel" },
          description = "Команда управления",
        },
        value = { type = "integer", description = "Номер главы, секунды перемотки или минуты таймера сна" },
      },
      required = { "action" },
    },
    handler = function(args, ctx)
      args = type(args) == "table" and args or {}
      local sid, sname = extract_speaker(ctx)
      local act = trim(args.action)
      local val = tonumber(args.value)
      if act == "status" then
        return status_speech(sid)
      elseif act == "pause" then
        halt(true)
        return "Поставил аудиокнигу на паузу."
      elseif act == "resume" then
        local ok, r
        if state.phase == "paused" and state.book_id ~= ""
          and (not cfg.speaker_bookmarks or not sid or state.active_speaker_id == sid)
        then
          ok, r = pcall(music, { op = "resume" })
        elseif cfg.speaker_bookmarks and sid then
          local target, is_personal = last_book_id_for_speaker(sid)
          if target == "" then return "Нет книги для продолжения." end
          ok, r = pcall(open_and_play_book, target, nil, nil, false, sid, sname, not is_personal)
        else
          ok, r = pcall(music, { op = "resume" })
        end
        if not ok then return tostring(r) end
        close_dialog_after_reply()
        return "Продолжаю аудиокнигу."
      elseif act == "stop" then
        halt(false)
        return "Остановил аудиокнигу."
      elseif act == "next_chapter" then
        local ok, tr
        if state.book_id == "" and cfg.speaker_bookmarks and sid then
          local target, is_personal = last_book_id_for_speaker(sid)
          if target == "" then return "Сейчас книга не играет." end
          ok, tr = pcall(open_and_play_book, target, nil, nil, false, sid, sname, not is_personal)
        else
          ok, tr = pcall(advance_chapter, 1, true)
        end
        if not ok then return tostring(tr) end
        if tr then close_dialog_after_reply() end
        return tr and ("Включил: " .. tr.Title .. ".") or "Книга дослушана."
      elseif act == "prev_chapter" then
        local ok, tr
        if state.book_id == "" and cfg.speaker_bookmarks and sid then
          local target, is_personal = last_book_id_for_speaker(sid)
          if target == "" then return "Сейчас книга не играет." end
          ok, tr = pcall(open_and_play_book, target, nil, nil, false, sid, sname, not is_personal)
        else
          ok, tr = pcall(advance_chapter, -1, true)
        end
        if not ok then return tostring(tr) end
        if tr then close_dialog_after_reply() end
        return tr and ("Включил: " .. tr.Title .. ".") or "Это первая глава."
      elseif act == "goto_chapter" then
        local target = state.book_id ~= "" and state.book_id or (last_book_id_for_speaker(sid))
        if target == "" then return "Сначала выберите книгу." end
        if not val or val < 1 then return "Укажите номер главы начиная с 1." end
        local ok, tr = pcall(open_and_play_book, target, val, 0, false, sid, sname, false)
        if not ok then return tostring(tr) end
        close_dialog_after_reply()
        return "Включил: " .. tr.Title .. "."
      elseif act == "seek_forward" or act == "seek_backward" then
        local step = (val and val > 0) and val or cfg.seek_step_sec
        local delta = act == "seek_backward" and -step or step
        local ok, tr = pcall(seek_relative, delta)
        if not ok then return tostring(tr) end
        close_dialog_after_reply()
        return (delta < 0 and "Отмотал назад на " or "Перемотал вперёд на ") .. format_duration(math.abs(delta)) .. "."
      elseif act == "sleep_minutes" then
        if not is_active() then return "Сейчас книга не играет." end
        local mins = (val and val > 0) and val or 15
        state.sleep_end_of_chapter = false
        state.sleep_until_ms = jarvis.now() + mins * 60 * 1000
        state.sleep_is_auto = false
        return "Выключу книгу через " .. format_duration(mins * 60) .. "."
      elseif act == "sleep_chapter" then
        if not is_active() then return "Сейчас книга не играет." end
        state.sleep_until_ms = 0
        state.sleep_end_of_chapter = true
        state.sleep_is_auto = false
        return "Остановлю книгу в конце этой главы."
      elseif act == "sleep_cancel" then
        state.sleep_until_ms = 0
        state.sleep_end_of_chapter = false
        state.sleep_is_auto = false
        return "Таймер сна отменён."
      end
      return "Неизвестная команда управления."
    end,
  },
}

return {
  init = init,
  configure = configure,
  stop = stop,
  music = music,
  volume = volume,
  command = command,
  panel_action = panel_action,
  page_render = page_render,
  widget_render = widget_render,
  widget_action = widget_action,
  tools = tools,
}
