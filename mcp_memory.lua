--[[
    Offline memory: keeping the relay's saved copy up to date

    Optional, and off by default. When the user turns it on, the reader sends
    the relay a snapshot of the open book (see mcp_snapshot.lua), so connected
    AI apps can still answer questions while the reader is asleep or away. The
    relay encrypts the snapshot for the connected apps and deletes it after
    the retention time.

    This module decides when to send:
    - a little after the user turns a page or changes a highlight, at most
      once a minute;
    - when the book is closed, and just before the reader sleeps or the MCP
      server stops;
    - when WiFi comes back, if something changed meanwhile.
    It also runs while the MCP server is off, as long as the device has
    registered with the relay once. It never turns WiFi on.

    One instance is shared by all plugin instances (reader and file browser).
--]]

local logger = require("logger")
local socket = require("socket")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local Snapshot = require("mcp_snapshot")

local Memory = {
    -- Timing, in seconds
    SETTLE_DELAY = 20,       -- from the first change to the save (page flipping settles)
    OPEN_DELAY = 3,          -- from opening a book to its first save
    WARM_DELAY = 2,          -- from the last change to reading the pages around the place
    WARM_STEP = 1,           -- between two rounds of that, when one was not enough
    PUSH_INTERVAL = 60,      -- least time between two saves while reading
    QUICK_INTERVAL = 16,     -- least time between two saves at all (the relay asks for 15)
    RETRY_INTERVAL = 300,    -- after a failed save
    NETWORK_RECHECK = 600,   -- while offline, look for a connection at most this often
    BLOCKING_TIMEOUT = 4,    -- for the whole request, when saving just before sleep
    EXTRACT_BUDGET = 0.4,    -- no new page is read for a save after this long (a page
                             -- that has been started is finished, so it is a soft limit)
    DELETE_RETRIES = { 60, 300, 1800 }, -- after a failed deletion; after these, the next
                                        -- network or relay event tries again

    DEFAULT_RETENTION_DAYS = 30,
    RETENTION_CHOICES = { 1, 7, 30 },

    -- Wiring (see setup)
    relay = nil,
    tools = nil,
    is_remote_mode = nil,
    on_change = nil,

    -- State
    dirty = false,            -- something changed since the last save
    generation = 0,           -- counts changes, to notice ones made during a save
    in_flight = false,        -- a save is on its way (not counting the one sent before sleep)
    push_task = nil,
    warm_task = nil,
    push_due = 0,             -- when push_task runs (os.time)
    push_seq = 0,             -- counts saves sent, to tell a late answer from the latest
    applied_seq = 0,
    last_push_at = 0,
    last_fingerprint = nil,
    held = nil,               -- snapshot of a book that has been closed, still to be sent
    blocked = nil,            -- message: saving can't work until the device registers again
    waiting_for_network = false,
    network_checked_at = 0,
    page_cache = nil,         -- { key = "<file>|<pages>", pages = { [n] = plain text or false } }
    delete_in_flight = {},    -- [key] = true while a deletion request is on its way
    delete_requeued = {},     -- [key] = true if it was asked for again meanwhile
    delete_attempts = 0,
    delete_task = nil,
}

-- Names one registration: a saved copy belongs to a device ID on a relay
local function keyOf(credentials)
    return tostring(credentials.relay_url) .. "|" .. tostring(credentials.device_id)
end

--------------------------------------------------------------------------------
-- Setup and settings
--------------------------------------------------------------------------------

-- @param o table: relay (MCPRelay), tools (MCPTools), is_remote_mode (function),
--        on_change (function, called when the status shown in the menu changes)
function Memory:setup(o)
    self.relay = o.relay
    self.tools = o.tools
    self.is_remote_mode = o.is_remote_mode
    self.on_change = o.on_change
    -- A deletion that was still owed when KOReader last quit
    if not self.resumed then
        self.resumed = true
        if next(self:pendingDeletes()) then
            UIManager:scheduleIn(10, function()
                self:processPendingDeletes()
            end)
        end
    end
end

-- "position", "pages", or nil when offline memory is off
function Memory:getScope()
    local scope = G_reader_settings:readSetting("mcp_memory_scope")
    if scope == "position" or scope == "pages" then
        return scope
    end
    return nil
end

function Memory:isOn()
    return self:getScope() ~= nil
end

-- What the relay offers ({maxBytes, maxRetentionDays}), as of the last registration
function Memory:getLimits()
    local limits = G_reader_settings:readSetting("mcp_memory_limits")
    if type(limits) == "table" and type(limits.maxBytes) == "number" and limits.maxBytes > 0 then
        return limits
    end
    return nil
end

function Memory:getRetentionDays()
    local days = G_reader_settings:readSetting("mcp_memory_retention_days", self.DEFAULT_RETENTION_DAYS)
    if type(days) ~= "number" or days <= 0 then
        days = self.DEFAULT_RETENTION_DAYS
    end
    local limits = self:getLimits()
    if limits and type(limits.maxRetentionDays) == "number" then
        days = math.min(days, limits.maxRetentionDays)
    end
    return days
end

function Memory:setRetentionDays(days)
    G_reader_settings:saveSetting("mcp_memory_retention_days", days)
    self:markChanged()
end

-- { saved_at, page, scope, result = "stored" | "no_apps" | "error" | "delete_pending", message }
function Memory:getStatus()
    local status = G_reader_settings:readSetting("mcp_memory_status")
    return type(status) == "table" and status or nil
end

function Memory:setStatus(status)
    if status then
        G_reader_settings:saveSetting("mcp_memory_status", status)
    else
        G_reader_settings:delSetting("mcp_memory_status")
    end
    if self.on_change then
        pcall(self.on_change)
    end
end

function Memory:credentials()
    local relay = self.relay
    if not relay or not relay.device_id or not relay.device_secret then
        return nil
    end
    return { relay_url = relay.relay_url, device_id = relay.device_id, device_secret = relay.device_secret }
end

-- On, offered by the relay, and the device has credentials to save with
function Memory:isActive()
    return self:isOn()
        and self:getLimits() ~= nil
        and (not self.is_remote_mode or self.is_remote_mode())
        and self:credentials() ~= nil
end

-- Whether the network is up. Never turns WiFi on.
function Memory:online()
    self.network_checked_at = os.time()
    local ok, connected = pcall(function()
        return NetworkMgr:isWifiOn() and NetworkMgr:isConnected()
    end)
    self.waiting_for_network = not (ok and connected)
    return ok and connected and true or false
end

-- Whether the relay may hold a copy for this registration: something was
-- sent to it (whatever became of the answer) and no deletion was confirmed since
function Memory:mayExist(credentials)
    return credentials ~= nil and G_reader_settings:readSetting("mcp_memory_may_exist") == keyOf(credentials)
end

--------------------------------------------------------------------------------
-- When to save
--------------------------------------------------------------------------------

-- Something a snapshot holds has changed (page turned, highlight edited, book opened)
function Memory:markChanged()
    if not self:isOn() then
        return
    end
    self.dirty = true
    self.generation = self.generation + 1
    -- While offline, the "network connected" event brings us back; this is
    -- only a slow fallback for platforms that don't send it
    if self.waiting_for_network and os.time() - self.network_checked_at < self.NETWORK_RECHECK then
        return
    end
    self:scheduleWarm()
    self:schedule(self.SETTLE_DELAY)
end

-- Highlights changed: the next save goes out even if it looks the same from
-- outside (an edited note can keep its length and its timestamp, which
-- counts seconds). Page text carries highlights inline, but they are marked
-- when a snapshot is built, so the text that was read stays good.
function Memory:annotationsChanged()
    self.last_fingerprint = nil
    self:markChanged()
end

-- The book was laid out again (font, margins): a page number can mean other
-- text now, even where the page count stayed the same
function Memory:layoutChanged()
    self.page_cache = nil
    self.last_fingerprint = nil
    self:markChanged()
end

function Memory:cancelScheduled()
    if self.push_task then
        UIManager:unschedule(self.push_task)
        self.push_task = nil
    end
    self:cancelWarm()
end

function Memory:cancelWarm()
    if self.warm_task then
        UIManager:unschedule(self.warm_task)
        self.warm_task = nil
    end
end

-- Read the pages around the place ahead of the next save, once the reader
-- has been still for a moment. A save that has no time to read (just before
-- sleep, or before WiFi goes off) then still carries them. A page turn needs
-- one new page; more are read in short rounds (see warmPageCache).
function Memory:scheduleWarm(delay)
    self:cancelWarm()
    if self:getScope() ~= "pages" or not self:isActive() or self.blocked then
        return
    end
    self.warm_task = function()
        self.warm_task = nil
        local ui = self.tools and self.tools.ui
        if not ui or not ui.document or self:getScope() ~= "pages" then
            return
        end
        local ok, complete = pcall(function()
            return self:warmPageCache(ui, ui:getCurrentPage(), ui.document:getPageCount())
        end)
        if not ok then
            logger.warn("MCP Memory: Could not read the pages around the current one:", complete)
        elseif not complete then
            self:scheduleWarm(self.WARM_STEP)
        end
    end
    UIManager:scheduleIn(delay or self.WARM_DELAY, self.warm_task)
end

-- Save in `delay` seconds, but no sooner than `gap` seconds after the last save.
-- @param bring_forward if a save is already scheduled for later (say, the
--        retry after a failure), move it up; without it the earlier plan stands
function Memory:schedule(delay, gap, bring_forward)
    if not self:isActive() or self.blocked then
        return
    end
    local since_last = os.time() - self.last_push_at
    local wait = math.max(delay or 0, (gap or self.PUSH_INTERVAL) - since_last, 1)
    local due = os.time() + wait
    if self.push_task then
        if not bring_forward or due >= self.push_due then
            return
        end
        UIManager:unschedule(self.push_task)
    end
    self.push_due = due
    self.push_task = function()
        self.push_task = nil
        if self.held then
            self:sendHeld()
        elseif self.dirty then
            self:push()
        end
    end
    UIManager:scheduleIn(wait, self.push_task)
end

--------------------------------------------------------------------------------
-- Saving
--------------------------------------------------------------------------------

-- Read the text of the pages around `page` into the cache, nearest first.
-- Scanned books can take a while per page, and this runs on the UI thread,
-- so no new page is started once `budget` seconds have passed (the first
-- missing page is always read); what doesn't fit is read next time.
-- @return true if every page in the window is in the cache
function Memory:warmPageCache(ui, page, page_count, budget)
    local key = tostring(ui.document.file) .. "|" .. tostring(page_count)
    if not self.page_cache or self.page_cache.key ~= key then
        self.page_cache = { key = key, pages = {} }
    end
    local pages = self.page_cache.pages
    local first = math.max(1, page - Snapshot.PAGES_BEFORE)
    local last = math.min(page_count, page + Snapshot.PAGES_AFTER)

    -- Forget pages well outside the window
    for number in pairs(pages) do
        if number < first - 5 or number > last + 5 then
            pages[number] = nil
        end
    end

    -- Nearest first: the current page, then alternating ahead and behind
    local order = { page }
    for distance = 1, math.max(Snapshot.PAGES_BEFORE, Snapshot.PAGES_AFTER) do
        if page + distance <= last then table.insert(order, page + distance) end
        if page - distance >= first then table.insert(order, page - distance) end
    end

    local started = socket.gettime()
    local complete = true
    local read_one = false
    for _, number in ipairs(order) do
        if pages[number] == nil then
            if read_one and socket.gettime() - started > (budget or self.EXTRACT_BUDGET) then
                complete = false
                break
            end
            read_one = true
            -- The plain text: highlights are marked in prepare()
            local ok, text = pcall(function()
                return self.tools.resources:extractPageText(number)
            end)
            if not ok then
                logger.warn("MCP Memory: Could not read page", number, text)
            end
            pages[number] = ok and type(text) == "string" and text ~= "" and text or false
        end
    end
    return complete
end

--[[
    Build the snapshot of the open book, ready to send.
    @param budget seconds for reading page text (default EXTRACT_BUDGET)
    @return a table for send(), or nil: no book is open, nothing changed
            since the last save, or the snapshot can't be built
--]]
function Memory:prepare(budget)
    local ui = self.tools and self.tools.ui
    if not ui or not ui.document then
        return nil
    end
    local limits = self:getLimits()
    local scope = self:getScope()
    local build_options = { scope = scope, retention_days = self:getRetentionDays() }

    local complete = true
    if scope == "pages" then
        local doc = ui.document
        local ok, result = pcall(function()
            return self:warmPageCache(ui, ui:getCurrentPage(), doc:getPageCount(), budget)
        end)
        if not ok then
            logger.warn("MCP Memory: Could not read the pages around the current one:", result)
        end
        complete = ok and result or false
        local cached = self.page_cache and self.page_cache.pages or {}
        build_options.page_text = function(number)
            local text = cached[number]
            return text and self.tools:markHighlights(text, number) or nil
        end
    end

    local fingerprint = Snapshot.fingerprint(ui, build_options)
    if complete and fingerprint == self.last_fingerprint then
        self.dirty = false
        return nil
    end

    local ok_build, snapshot = pcall(Snapshot.build, ui, build_options)
    if not ok_build or not snapshot then
        logger.warn("MCP Memory: Could not build a snapshot:", snapshot)
        return nil
    end
    local body = Snapshot.encode(snapshot, limits.maxBytes)
    if not body then
        self:setStatus({ result = "error", message = "The book's details don't fit into the relay's size limit." })
        self.dirty = false
        return nil
    end
    return {
        body = body,
        page = snapshot.position.page,
        scope = scope,
        fingerprint = complete and fingerprint or nil,
        generation = self.generation,
        credentials = self:credentials(),
    }
end

--[[
    Send a prepared snapshot.
    @param options optional table:
      blocking: wait for the relay (short timeout), for use right before sleep
      leaving: tell the relay the reader is going away after this
--]]
function Memory:send(prepared, options)
    options = options or {}
    self.push_seq = self.push_seq + 1
    local info = { seq = self.push_seq, final = options.blocking }
    self.last_push_at = os.time()
    if not options.blocking then
        self.in_flight = true
    end
    -- From here on the relay may hold a copy, whatever becomes of the answer
    if not self:mayExist(prepared.credentials) then
        G_reader_settings:saveSetting("mcp_memory_may_exist", keyOf(prepared.credentials))
    end
    logger.dbg("MCP Memory: Saving a snapshot,", #prepared.body, "bytes, page", prepared.page)

    self.relay:detachedDeviceRequest("PUT", "/snapshot", prepared.body, function(ok, data, code)
        if not options.blocking then
            self.in_flight = false
        end
        local waiting = self.held
        self:onPushResult(ok, data, code, prepared, info)
        -- What waited for this save to finish (a snapshot that was just
        -- put back after a failure has its retry scheduled instead)
        self:processPendingDeletes()
        if waiting and self.held == waiting then
            self:sendHeld()
        end
    end, {
        credentials = prepared.credentials,
        blocking = options.blocking,
        timeout = options.blocking and self.BLOCKING_TIMEOUT or 30,
        headers = options.leaving and { ["X-Reader-Leaving"] = "1" } or nil,
    })
end

--[[
    Build and send a snapshot now.
    @param options see send()
    @return true if a snapshot was sent (or is on its way)
--]]
function Memory:push(options)
    options = options or {}
    if not self:isActive() or self.blocked then
        return false
    end
    if self:deleteIsPending() then
        -- A copy is still to be deleted: the new one goes out after that,
        -- so the deletion can't land on it
        self:processPendingDeletes()
        return false
    end
    if self.in_flight and not options.blocking then
        -- The save under way looks at `dirty` when it finishes
        return false
    end
    if not self:online() then
        return false
    end
    -- Just before sleep there is no time to read more than the current page
    local prepared = self:prepare(options.blocking and 0 or nil)
    if not prepared then
        return false
    end
    self.held = nil -- this one is newer
    self:send(prepared, options)
    return true
end

-- Send the snapshot of a book that has been closed, as soon as that is possible
function Memory:sendHeld()
    local held = self.held
    if not held then
        return false
    end
    if not self:isActive() or self.blocked then
        self.held = nil
        return false
    end
    if self.in_flight then
        return false -- its answer brings us back here
    end
    if self:deleteIsPending() then
        self:processPendingDeletes() -- and so does this
        return false
    end
    local wait = self.QUICK_INTERVAL - (os.time() - self.last_push_at)
    if wait > 0 then
        self:schedule(wait, self.QUICK_INTERVAL, true)
        return false
    end
    if not self:online() then
        return false -- sent when the network is back
    end
    self.held = nil
    self:send(held)
    return true
end

function Memory:onPushResult(ok, data, code, prepared, info)
    if info.seq < self.applied_seq then
        return -- a later save has answered already
    end
    self.applied_seq = info.seq

    -- Turned off, or the device ID was reset, while this save was under way:
    -- whatever became of it (the relay may have stored it even if no answer
    -- came back), it must go
    local current = self:credentials()
    if not self:isOn() or not current or keyOf(current) ~= keyOf(prepared.credentials) then
        self:queueDelete(prepared.credentials)
        return
    end

    if ok and (type(data) ~= "table" or type(data.stored) ~= "boolean") then
        ok, data, code = false, "The relay's answer could not be read.", nil
    end
    -- Nothing changed while it was on its way
    local latest = prepared.generation == self.generation

    if ok then
        local stored = data.stored
        if stored then
            -- After a change during the save, the next one goes out whatever
            -- it looks like (a newly connected app can't read this one)
            self.last_fingerprint = latest and prepared.fingerprint or nil
            if latest and prepared.fingerprint then
                self.dirty = false
            end
        else
            -- No connected app could read it yet, so the relay kept nothing.
            -- Sent again once an app connects (or on the next change).
            self.last_fingerprint = nil
            if latest then
                self.dirty = false
            end
            if self:mayExist(prepared.credentials) then
                G_reader_settings:delSetting("mcp_memory_may_exist")
            end
        end
        self:setStatus({
            saved_at = os.time(),
            page = prepared.page,
            scope = prepared.scope,
            result = stored and "stored" or "no_apps",
        })
        if not info.final and (self.dirty or (stored and not prepared.fingerprint and not prepared.closed)) then
            -- Changed during the save, or some page text is still to be read
            self.dirty = true
            self:schedule(0)
        end
        return
    end

    logger.warn("MCP Memory: Saving failed:", data, code)
    local retry
    if code == 401 or code == 410 then
        -- The relay doesn't know this device or its secret (any more).
        -- Registering again (starting the MCP server) sorts that out.
        self.blocked = "Start the MCP server once to set up the saved copy."
        self:setStatus({ result = "error", message = self.blocked })
    elseif code == 403 then
        -- The relay has turned offline memory off
        G_reader_settings:delSetting("mcp_memory_limits")
        self:setStatus({ result = "error", message = "This relay no longer offers offline memory." })
    elseif code == 413 or code == 400 then
        self:setStatus({ result = "error", message = tostring(data) })
        if latest then
            self.dirty = false
        end
    else
        -- Too soon after the last one (429), or a network problem: try later
        retry = code == 429 and self.QUICK_INTERVAL or self.RETRY_INTERVAL
    end
    if retry and prepared.closed and not self.held and info.seq == self.push_seq then
        -- The book is closed and can't be read again: keep what was built
        self.held = prepared
    end
    if retry and not info.final then
        self:schedule(retry)
    end
end

--[[
    The reader is going to sleep, or the MCP server is stopping (by hand or
    on idle). Save what changed and tell the relay the reader is going, so
    that AI apps get the saved copy right away instead of waiting for a
    reader that won't answer. Waits for the relay for a moment
    (BLOCKING_TIMEOUT at worst), which is why it only happens with offline
    memory on.
    @param connected the MCP server was running, so the relay expects the
           reader to answer: say goodbye even if there is nothing to save
--]]
function Memory:leave(connected)
    self:cancelScheduled()
    if not self:isActive() or self.blocked or not self:online() then
        return
    end
    local options = { blocking = true, leaving = true }
    local sent = self.dirty and self:push(options)
    if not sent and self.held and not self:deleteIsPending() then
        local held = self.held
        self.held = nil
        self:send(held, options)
        sent = true
    end
    if not sent and connected then
        self.relay:detachedDeviceRequest("POST", "/bye", "{}", nil,
            { blocking = true, timeout = self.BLOCKING_TIMEOUT })
    end
end

--------------------------------------------------------------------------------
-- Deleting
--------------------------------------------------------------------------------

-- Deletions still owed, by registration: { [key] = {relay_url, device_id, device_secret} }.
-- Kept in the settings until the relay has confirmed each one.
function Memory:pendingDeletes()
    local pending = G_reader_settings:readSetting("mcp_memory_pending_delete")
    if type(pending) ~= "table" then
        return {}
    end
    if pending.device_id then
        -- Written by an earlier build, which remembered one registration
        return { [keyOf(pending)] = pending }
    end
    return pending
end

function Memory:savePendingDeletes(pending)
    if next(pending) == nil then
        G_reader_settings:delSetting("mcp_memory_pending_delete")
    else
        G_reader_settings:saveSetting("mcp_memory_pending_delete", pending)
    end
end

-- Whether the copy of this registration (default: the current one) is to be deleted
function Memory:deleteIsPending(credentials)
    credentials = credentials or self:credentials()
    return credentials ~= nil and self:pendingDeletes()[keyOf(credentials)] ~= nil
end

function Memory:queueDelete(credentials)
    local key = keyOf(credentials)
    local pending = self:pendingDeletes()
    pending[key] = {
        relay_url = credentials.relay_url,
        device_id = credentials.device_id,
        device_secret = credentials.device_secret,
    }
    self:savePendingDeletes(pending)
    if self.delete_in_flight[key] then
        -- The request on its way may reach the relay before the save this
        -- one is about: delete once more after it
        self.delete_requeued[key] = true
    end
end

--[[
    Delete the copy saved on the relay.
    @param credentials optional {relay_url, device_id, device_secret} of the
           registration to clean up (default: the current one)
--]]
function Memory:forget(credentials)
    self:cancelScheduled()
    self.dirty = false
    self.last_fingerprint = nil
    self.page_cache = nil
    self.held = nil

    credentials = credentials or self:credentials()
    if not credentials or not (self:mayExist(credentials) or self:deleteIsPending(credentials)) then
        -- Never registered, or nothing was ever sent
        self:setStatus(nil)
        return
    end
    self:queueDelete(credentials)
    self:setStatus({ result = "delete_pending" })
    self:processPendingDeletes()
end

-- Carry out the deletions that are owed. Safe to call at any time: it does
-- nothing while offline or while a save is on its way (a deletion must not
-- overtake it), and both of those come back here.
function Memory:processPendingDeletes()
    local pending = self:pendingDeletes()
    if next(pending) == nil or self.in_flight then
        return
    end
    if not self:online() then
        return
    end
    for key, credentials in pairs(pending) do
        if not self.delete_in_flight[key] then
            self:sendDelete(key, credentials)
        end
    end
end

function Memory:sendDelete(key, credentials)
    self.delete_in_flight[key] = true
    self.relay:detachedDeviceRequest("DELETE", "/snapshot", nil, function(ok, data, code)
        self.delete_in_flight[key] = nil
        local again = self.delete_requeued[key]
        self.delete_requeued[key] = nil
        -- 401/410: the relay no longer knows that device, so nothing is left.
        -- 404/405: a relay without offline memory never stored anything.
        local gone = ok or code == 401 or code == 410 or code == 404 or code == 405
        if again then
            self:processPendingDeletes()
            return
        end
        if not gone then
            logger.warn("MCP Memory: Could not delete the saved copy yet:", data, code)
            self:retryDeletesLater()
            return
        end

        local pending = self:pendingDeletes()
        pending[key] = nil
        self:savePendingDeletes(pending)
        self.delete_attempts = 0
        if G_reader_settings:readSetting("mcp_memory_may_exist") == key then
            G_reader_settings:delSetting("mcp_memory_may_exist")
        end
        -- The menu no longer shows a copy that is gone
        local status = self:getStatus()
        local current = self:credentials()
        local was_current = not current or keyOf(current) == key
        if status and status.result ~= "error"
            and (was_current or (status.result == "delete_pending" and next(pending) == nil)) then
            self:setStatus(nil)
        end
        -- A save that waited for this deletion (offline memory was turned
        -- back on, or narrowed to "no page text")
        if self:isOn() and (self.dirty or self.held) then
            self:schedule(1, self.QUICK_INTERVAL, true)
        end
    end, { credentials = credentials })
end

-- After a failed deletion: a few more tries, further and further apart
function Memory:retryDeletesLater()
    self.delete_attempts = self.delete_attempts + 1
    local wait = self.DELETE_RETRIES[self.delete_attempts]
    if not wait or self.delete_task then
        return
    end
    self.delete_task = function()
        self.delete_task = nil
        self:processPendingDeletes()
    end
    UIManager:scheduleIn(wait, self.delete_task)
end

-- Turn offline memory on ("position" or "pages") or off (nil)
function Memory:setScope(scope)
    if scope ~= "position" and scope ~= "pages" then
        G_reader_settings:delSetting("mcp_memory_scope")
        self:forget()
        return
    end
    local previous = self:getScope()
    G_reader_settings:saveSetting("mcp_memory_scope", scope)
    local current = self:credentials()
    if previous == "pages" and scope == "position" and current and self:mayExist(current) then
        -- The copy with page text must not outlive this choice, even if no
        -- new one can be sent now (no book open, or offline): delete it
        -- first. The next save waits for that.
        self.held = nil
        self:queueDelete(current)
    end
    -- A deletion that is still owed (offline memory was off for a moment)
    -- stays owed, and the next save waits for it too
    local status = self:getStatus()
    if self:deleteIsPending() then
        self:setStatus({ result = "delete_pending" })
    elseif status and (status.result == "delete_pending" or status.result == "error") then
        self:setStatus(nil)
    end
    self.last_fingerprint = nil
    self.dirty = true
    self.generation = self.generation + 1
    self.waiting_for_network = false
    self:processPendingDeletes()
    self:schedule(2, self.QUICK_INTERVAL, true)
end

--------------------------------------------------------------------------------
-- Events from the plugin
--------------------------------------------------------------------------------

-- The device registered with the relay; `limits` is what it offers (or nil)
function Memory:onRegistered(limits)
    if limits then
        G_reader_settings:saveSetting("mcp_memory_limits", limits)
    else
        G_reader_settings:delSetting("mcp_memory_limits")
    end
    self.blocked = nil
    self.waiting_for_network = false
    local status = self:getStatus()
    if status and status.result == "error" then
        self:setStatus(nil)
    elseif self.on_change then
        pcall(self.on_change)
    end
    self.delete_attempts = 0
    self:processPendingDeletes()
    if self:isOn() then
        local saved = status and status.result == "stored"
        if self.dirty or self.held or not saved then
            self.dirty = self.dirty or not saved
            self:schedule(3, self.QUICK_INTERVAL, true)
        end
    end
end

-- An AI app finished connecting: save again so that it can read the copy too
function Memory:onAppConnected()
    if not self:isOn() then
        return
    end
    self.last_fingerprint = nil
    self.dirty = true
    self.generation = self.generation + 1
    self:schedule(3, self.QUICK_INTERVAL, true)
end

-- WiFi came up (or the device woke up and may be online again)
function Memory:onNetworkAvailable()
    self.waiting_for_network = false
    self.delete_attempts = 0
    if next(self:pendingDeletes()) then
        -- Give the connection a moment to settle
        UIManager:scheduleIn(5, function()
            self:processPendingDeletes()
        end)
    end
    if self.dirty or self.held then
        self:schedule(5, self.QUICK_INTERVAL, true)
    end
end

-- A book was opened. Which book is open is the first thing an AI app asks,
-- so this save doesn't wait for the reading pace: it goes out as soon as the
-- relay takes another one.
function Memory:onBookOpened()
    self.page_cache = nil
    self.waiting_for_network = false
    if not self:isOn() then
        return
    end
    -- The place in the book that was closed before, if it is still waiting
    -- to be sent: the copy holds one book, and that is this one now
    self.held = nil
    self:markChanged()
    self:schedule(self.OPEN_DELAY, self.QUICK_INTERVAL, true)
end

-- The open book is closing: take the snapshot of where the user stopped
-- while the book can still be read, and send it as soon as that is possible
-- (right away, or after a save that is on its way, or when the network is back)
function Memory:onBookClosing()
    self:cancelScheduled()
    if self.dirty and self:isActive() and not self.blocked then
        local prepared = self:prepare()
        if prepared then
            prepared.closed = true
            self.held = prepared
            self.dirty = false
            self:sendHeld()
        end
    end
    self.page_cache = nil
end

return Memory
