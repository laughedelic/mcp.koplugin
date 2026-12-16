--[[
    MCP Reading Stats
    Reads KOReader's reading statistics (the Statistics plugin's database,
    settings/statistics.sqlite3) and the per-book status and rating
    (sidecar "summary"), so assistants can answer questions like
    "how much did I read this week?" or "when will I finish this book?".
--]]

local logger = require("logger")

local MCPStats = {
    ui = nil,
}

function MCPStats:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function MCPStats:setUI(ui)
    self.ui = ui
end

local DAY = 86400

local function round(n, digits)
    local m = 10 ^ (digits or 0)
    return math.floor(n * m + 0.5) / m
end

-- Runs fn(conn) on the statistics database; returns nil, err when it is
-- missing or unreadable (the Statistics plugin may be disabled or unused)
local function withDb(fn)
    local ok_ds, DataStorage = pcall(require, "datastorage")
    local ok_sq, SQ3 = pcall(require, "lua-ljsqlite3/init")
    if not ok_ds or not ok_sq then
        return nil, "Reading statistics are not available on this device"
    end
    local path = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(path, "mode") ~= "file" then
        return nil, "No reading statistics recorded yet (enable KOReader's Statistics plugin)"
    end
    local ok, conn = pcall(SQ3.open, path, "ro")
    if not ok or not conn then
        return nil, "Could not open the reading statistics database"
    end
    local ok2, result = pcall(fn, conn)
    pcall(conn.close, conn)
    if not ok2 then
        logger.warn("MCP: reading stats query failed:", result)
        return nil, "Could not read the reading statistics"
    end
    return result
end

local function scalar(conn, sql, ...)
    local stmt = conn:prepare(sql)
    if select("#", ...) > 0 then stmt:bind(...) end
    local row = stmt:step()
    stmt:close()
    return row
end

-- Start of today's local day
local function dayStart(now)
    local t = os.date("*t", now)
    t.hour, t.min, t.sec = 0, 0, 0
    return os.time(t)
end

local function periodTotals(conn, since)
    local row = scalar(conn,
        "SELECT sum(duration), count(DISTINCT id_book || ':' || page), count(DISTINCT id_book) " ..
        "FROM page_stat WHERE start_time >= ?", since)
    return {
        seconds = tonumber(row and row[1]) or 0,
        pages = tonumber(row and row[2]) or 0,
        books = tonumber(row and row[3]) or 0,
    }
end

-- Reading time by local day, weekday and hour, in one pass over the whole
-- history: the streak and the habits need nothing more, and every full scan
-- adds up on a slow e-reader with a few years of statistics
local function readingCalendar(conn)
    local LOCAL = "start_time, 'unixepoch', 'localtime'"
    local stmt = conn:prepare(
        "SELECT strftime('%Y-%m-%d', " .. LOCAL .. ") AS d, strftime('%w', " .. LOCAL .. "), " ..
        "strftime('%H', " .. LOCAL .. ") AS h, sum(duration) FROM page_stat_data GROUP BY d, h")
    local cal = { days = {}, weekdays = {}, hours = {}, active_days = 0 }
    local row = stmt:step()
    while row do
        local d, w, h = tostring(row[1]), tonumber(row[2]), tonumber(row[3])
        local seconds = tonumber(row[4]) or 0
        if not cal.days[d] then
            cal.active_days = cal.active_days + 1
        end
        cal.days[d] = (cal.days[d] or 0) + seconds
        cal.weekdays[w] = (cal.weekdays[w] or 0) + seconds
        cal.hours[h] = (cal.hours[h] or 0) + seconds
        row = stmt:step()
    end
    stmt:close()
    return cal
end

-- The key with the largest value (the smallest key on a tie, so the answer
-- doesn't depend on table order)
local function largest(t)
    local best_key, best
    for k, v in pairs(t) do
        if not best or v > best or (v == best and k < best_key) then
            best_key, best = k, v
        end
    end
    return best_key, best
end

-- Current streak of consecutive days with reading (today may still be empty)
local function streak(days, now)
    local count = 0
    local t = dayStart(now)
    if not days[os.date("%Y-%m-%d", t)] then t = t - DAY end
    while days[os.date("%Y-%m-%d", t)] do
        count = count + 1
        t = t - DAY
    end
    return count
end

-- Find the statistics row of the open book
local function currentBookRow(conn, ui)
    local stat = ui and ui.statistics
    local id = stat and stat.id_curr_book
    local cols = "id, title, authors, pages, total_read_time, total_read_pages, last_open"
    if id then
        local row = scalar(conn, "SELECT " .. cols .. " FROM book WHERE id = ?", tonumber(id))
        if row then return row end
    end
    local props = ui and ui.document and ui.document:getProps() or {}
    if props.title then
        return scalar(conn, "SELECT " .. cols .. " FROM book WHERE title = ? ORDER BY last_open DESC LIMIT 1",
            props.title)
    end
end

local function bookStats(conn, ui, now)
    local row = currentBookRow(conn, ui)
    if not row then return nil end
    local id = tonumber(row[1])
    local seconds = tonumber(row[5]) or 0
    local pages_read = tonumber(row[6]) or 0
    local info = {
        total_read_seconds = seconds,
        distinct_pages_read = pages_read,
        last_open = tonumber(row[7]),
    }
    local first = scalar(conn,
        "SELECT min(start_time), count(DISTINCT strftime('%Y-%m-%d', start_time, 'unixepoch', 'localtime')) " ..
        "FROM page_stat_data WHERE id_book = ?", id)
    if first and first[1] then
        info.first_read = tonumber(first[1])
        info.days_read = tonumber(first[2])
    end
    if pages_read > 0 and seconds > 0 then
        local per_page = seconds / pages_read
        info.avg_seconds_per_page = round(per_page, 1)
        local doc = ui and ui.document
        local total = doc and doc:getPageCount() or tonumber(row[4]) or 0
        local current = ui and ui:getCurrentPage() or 0
        if total > 0 and current > 0 then
            info.pages_left = math.max(0, total - current)
            info.estimated_seconds_left = math.floor(per_page * info.pages_left)
        end
    end
    return info
end

-- Reading status and rating the user set on the book (sidecar summary)
function MCPStats:getBookSummary(file)
    local DocSettings = require("docsettings")
    local ok, ds = pcall(DocSettings.open, DocSettings, file)
    if not ok or not ds then return nil end
    local summary = ds:readSetting("summary") or {}
    return {
        status = summary.status, -- "reading" | "complete" | "abandoned" (or nil: new)
        rating = summary.rating,
        review = summary.note,
        modified = summary.modified,
    }
end

-- Highlights, notes and bookmarks in the open book
function MCPStats:countAnnotations()
    local list = self.ui and self.ui.annotation and self.ui.annotation.annotations
    if type(list) ~= "table" then return nil end
    local counts = { highlights = 0, notes = 0, bookmarks = 0 }
    for _, item in ipairs(list) do
        if item.note then
            counts.notes = counts.notes + 1
        elseif item.drawer then
            counts.highlights = counts.highlights + 1
        else
            counts.bookmarks = counts.bookmarks + 1
        end
    end
    return counts
end

-- @param days number: how many recent days to break down (default 7, max 90)
-- @return table|nil, string|nil
function MCPStats:getReadingStats(days)
    days = math.max(1, math.min(90, math.floor(tonumber(days) or 7)))
    local now = os.time()
    local today = dayStart(now)

    -- The Statistics plugin keeps the pages read in this session in memory
    -- and saves them only every 50 page turns, or on close or sleep. Save
    -- them first, as KOReader's own statistics screens do, so today's
    -- reading and the open book include the session in progress.
    local stat = self.ui and self.ui.statistics
    if stat and stat.insertDB and (not stat.isEnabled or stat:isEnabled()) then
        local ok, e = pcall(stat.insertDB, stat)
        if not ok then
            logger.warn("MCP: could not save pending reading statistics:", e)
        end
    end

    local data, err = withDb(function(conn)
        local cal = readingCalendar(conn)
        local out = {
            generated_at = now,
            today = periodTotals(conn, today),
            last_7_days = periodTotals(conn, today - 6 * DAY),
            last_30_days = periodTotals(conn, today - 29 * DAY),
            streak_days = streak(cal.days, now),
        }
        -- KOReader keeps each book's totals up to date (from the same view),
        -- so adding them up avoids another scan of the whole history
        local all = scalar(conn,
            "SELECT sum(total_read_time), sum(total_read_pages), count(*) FROM book WHERE total_read_time > 0")
        out.all_time = {
            seconds = tonumber(all and all[1]) or 0,
            pages = tonumber(all and all[2]) or 0,
            books = tonumber(all and all[3]) or 0,
        }

        local daily = {}
        local stmt = conn:prepare(
            "SELECT strftime('%Y-%m-%d', start_time, 'unixepoch', 'localtime') AS d, sum(duration), " ..
            "count(DISTINCT id_book || ':' || page) FROM page_stat WHERE start_time >= ? " ..
            "GROUP BY d ORDER BY d")
        stmt:bind(today - (days - 1) * DAY)
        local row = stmt:step()
        while row do
            table.insert(daily, { date = tostring(row[1]), seconds = tonumber(row[2]) or 0, pages = tonumber(row[3]) or 0 })
            row = stmt:step()
        end
        stmt:close()
        out.daily = daily

        local recent = {}
        local s2 = conn:prepare(
            "SELECT b.title, b.authors, sum(p.duration), count(DISTINCT p.page) FROM page_stat p " ..
            "JOIN book b ON b.id = p.id_book WHERE p.start_time >= ? GROUP BY b.id ORDER BY sum(p.duration) DESC LIMIT 10")
        s2:bind(today - 29 * DAY)
        row = s2:step()
        while row do
            table.insert(recent, {
                title = tostring(row[1]), authors = row[2] and tostring(row[2]) or nil,
                seconds = tonumber(row[3]) or 0, pages = tonumber(row[4]) or 0,
            })
            row = s2:step()
        end
        s2:close()
        out.top_books_last_30_days = recent

        -- Habits: when and how much the user usually reads
        local active_days = cal.active_days
        local habits = { active_days = active_days }
        if active_days > 0 then
            habits.avg_seconds_per_active_day = math.floor(out.all_time.seconds / active_days)
            habits.avg_pages_per_active_day = round(out.all_time.pages / active_days, 1)
        end
        local best_day, best_seconds = largest(cal.days)
        if best_day then
            habits.longest_day = { date = best_day, seconds = best_seconds }
        end
        local WEEKDAYS = { [0] = "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }
        local weekday = largest(cal.weekdays)
        if weekday then habits.busiest_weekday = WEEKDAYS[weekday] end
        habits.peak_hour = largest(cal.hours)
        out.habits = habits

        if self.ui and self.ui.document then
            out.current_book = bookStats(conn, self.ui, now)
        end
        return out
    end)
    if not data then return nil, err end

    if self.ui and self.ui.document then
        data.current_book = data.current_book or {}
        data.current_book.title = (self.ui.document:getProps() or {}).title
        local summary = self:getBookSummary(self.ui.document.file)
        if summary then
            data.current_book.status = summary.status
            data.current_book.rating = summary.rating
        end
        data.current_book.annotations = self:countAnnotations()
    end
    return data
end

local function duration(seconds)
    seconds = math.floor(seconds or 0)
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    if h > 0 then return string.format("%dh %02dm", h, m) end
    if m > 0 then return string.format("%dm", m) end
    return string.format("%ds", seconds)
end
MCPStats.formatDuration = duration

function MCPStats:formatText(d)
    local lines = { "Reading statistics", string.rep("=", 40), "" }
    local function period(label, p)
        table.insert(lines, string.format("%s: %s, %d pages, %d book(s)", label, duration(p.seconds), p.pages, p.books))
    end
    period("Today", d.today)
    period("Last 7 days", d.last_7_days)
    period("Last 30 days", d.last_30_days)
    period("All time", d.all_time)
    table.insert(lines, "Reading streak: " .. d.streak_days .. " day(s)")

    local cb = d.current_book
    if cb and cb.title then
        table.insert(lines, "")
        table.insert(lines, "Current book: " .. cb.title)
        if cb.status then table.insert(lines, "Status: " .. cb.status) end
        if cb.rating then table.insert(lines, "Rating: " .. cb.rating .. "/5") end
        if cb.total_read_seconds then
            table.insert(lines, string.format("Time spent: %s over %s day(s), %s distinct pages read",
                duration(cb.total_read_seconds), tostring(cb.days_read or "?"), tostring(cb.distinct_pages_read)))
        end
        if cb.annotations then
            table.insert(lines, string.format("Annotations: %d highlights, %d notes, %d bookmarks",
                cb.annotations.highlights, cb.annotations.notes, cb.annotations.bookmarks))
        end
        if cb.avg_seconds_per_page then
            table.insert(lines, "Average: " .. cb.avg_seconds_per_page .. "s per page")
        end
        if cb.estimated_seconds_left then
            table.insert(lines, string.format("Estimated time left: %s (%d pages)",
                duration(cb.estimated_seconds_left), cb.pages_left))
        end
    end

    local h = d.habits
    if h and h.active_days > 0 then
        table.insert(lines, "")
        table.insert(lines, "Habits:")
        table.insert(lines, string.format("  Active reading days: %d (avg %s, %s pages per day)", h.active_days,
            duration(h.avg_seconds_per_active_day), tostring(h.avg_pages_per_active_day)))
        if h.longest_day then
            table.insert(lines, string.format("  Longest day: %s (%s)", h.longest_day.date, duration(h.longest_day.seconds)))
        end
        if h.busiest_weekday then table.insert(lines, "  Most reading on: " .. h.busiest_weekday) end
        if h.peak_hour then table.insert(lines, string.format("  Peak hour: %02d:00", h.peak_hour)) end
    end

    if #d.daily > 0 then
        table.insert(lines, "")
        table.insert(lines, "Daily reading:")
        for _, day in ipairs(d.daily) do
            table.insert(lines, string.format("  %s  %s  %d pages", day.date, duration(day.seconds), day.pages))
        end
    end
    if #d.top_books_last_30_days > 0 then
        table.insert(lines, "")
        table.insert(lines, "Most read in the last 30 days:")
        for _, b in ipairs(d.top_books_last_30_days) do
            table.insert(lines, string.format("  %s%s: %s, %d pages", b.title,
                b.authors and (" (" .. b.authors .. ")") or "", duration(b.seconds), b.pages))
        end
    end
    return table.concat(lines, "\n")
end

return MCPStats
