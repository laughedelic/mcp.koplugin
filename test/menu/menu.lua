-- Builds the plugin's menus without KOReader and walks through every entry:
-- each label, check mark and "enabled" state is worked out the way KOReader
-- would when it draws the menu, so a mistake that only shows when a menu is
-- opened fails here. Then it uses the Offline memory choices and checks
-- when the reader asks before sending.
--
--   luajit test/menu/menu.lua        (from the plugin folder)
--
-- KOReader's own modules are replaced by stand-ins that accept anything.

package.path = "./?.lua;" .. package.path

-- A stand-in for any KOReader module or widget: every field is another
-- stand-in, and calling it gives one too
local function standin(name)
    local t = {}
    return setmetatable(t, {
        __index = function(self, key)
            local v = standin(name .. "." .. tostring(key))
            rawset(self, key, v)
            return v
        end,
        __call = function() return standin(name .. "()") end,
        __tostring = function() return name end,
        __concat = function(a, b) return tostring(a) .. tostring(b) end,
        __add = function() return 1 end, __sub = function() return 1 end,
        __mul = function() return 1 end, __div = function() return 1 end,
        __unm = function() return 1 end, __len = function() return 0 end,
    })
end

local shown = {}
local known = {
    gettext = function(s) return s end,
    ["ffi/util"] = { template = function(s, ...)
        local args = { ... }
        return (s:gsub("%%(%d)", function(n) return tostring(args[tonumber(n)]) end))
    end },
    logger = { dbg = function() end, info = function() end, warn = function() end, err = function() end },
    ["ui/widget/container/widgetcontainer"] = { extend = function(self, o)
        o = o or {}
        self.__index = self
        return setmetatable(o, self)
    end },
    ["ui/uimanager"] = {
        show = function(_, widget) table.insert(shown, widget) end,
        close = function() end, scheduleIn = function() end, unschedule = function() end,
        nextTick = function() end, setDirty = function() end,
    },
    ["ui/widget/confirmbox"] = { new = function(_, o) o.is_confirm = true; return o end },
    ["ui/network/manager"] = { isWifiOn = function() return false end, isConnected = function() return false end },
}
table.insert(package.loaders, 2, function(name)
    if known[name] ~= nil then
        return function() return known[name] end
    end
end)
table.insert(package.loaders, function(name)
    return function() return standin(name) end
end)

local settings = {}
G_reader_settings = {
    readSetting = function(_, k, default) if settings[k] == nil then return default end return settings[k] end,
    saveSetting = function(_, k, v) settings[k] = v end,
    delSetting = function(_, k) settings[k] = nil end,
    has = function(_, k) return settings[k] ~= nil end,
    isTrue = function(_, k) return settings[k] == true end,
    isFalse = function(_, k) return settings[k] == false end,
    nilOrTrue = function(_, k) return settings[k] ~= false end,
    nilOrFalse = function(_, k) return settings[k] ~= true end,
    flush = function() end,
}

local MCP = require("main")
local MCPMemory = require("mcp_memory")
local plugin = MCP:extend { ui = { menu = { registerToMainMenu = function() end } } }
plugin:init()

-- Work out everything KOReader shows for a menu, sub-menus included
local count = 0
local function walk(items, path)
    assert(type(items) == "table", path .. ": not a list of entries")
    for i, item in ipairs(items) do
        local label = item.text
        if item.text_func then label = item.text_func() end
        local where = path .. " > " .. tostring(label or i)
        assert(type(label) == "string" and label ~= "", where .. ": no label")
        if item.checked_func then item.checked_func() end
        if item.enabled_func then item.enabled_func() end
        if item.help_text_func then item.help_text_func() end
        count = count + 1
        local sub = item.sub_item_table
        if item.sub_item_table_func then sub = item.sub_item_table_func() end
        if sub then walk(sub, where) end
    end
end

local function find(items, text)
    for _, item in ipairs(items) do
        if item.text == text then return item end
    end
    error("no menu entry '" .. text .. "'")
end

-- 1. Every menu builds, for a relay with and without offline memory, on and off
for _, case in ipairs({
    { name = "remote, relay without offline memory" },
    { name = "remote, offline memory off", limits = { maxBytes = 262144, maxRetentionDays = 30 } },
    { name = "remote, saving place and notes", limits = { maxBytes = 262144, maxRetentionDays = 30 }, scope = "position" },
    { name = "remote, saving pages, short retention", limits = { maxBytes = 262144, maxRetentionDays = 7 }, scope = "pages",
      status = { result = "stored", saved_at = os.time() - 600, page = 12, scope = "pages" } },
    { name = "local mode", mode = "local" },
}) do
    settings = {
        mcp_server_mode = case.mode or "remote",
        mcp_memory_limits = case.limits,
        mcp_memory_scope = case.scope,
        mcp_memory_status = case.status,
    }
    local before = count
    walk(plugin:buildSettingsMenu({}), case.name)
    walk(plugin:buildMemoryMenu(), case.name .. " > Offline memory")
    print(string.format("ok    %s (%d entries)", case.name, count - before))
end

-- 2. The reader asks before it sends more than before, and only then
settings = { mcp_server_mode = "remote", mcp_memory_limits = { maxBytes = 262144, maxRetentionDays = 30 } }
local function choose(text)
    shown = {}
    find(plugin:buildMemoryMenu(), text).callback(nil)
    local box = shown[1]
    return box and box.is_confirm and box or nil
end
local PLACE, PAGES = "Save my place, highlights and notes", "Also save the pages around my place"

local box = assert(choose(PLACE), "turning offline memory on asks first")
assert(MCPMemory:getScope() == nil, "nothing is turned on before the answer")
assert(box.text:find("highlights and notes", 1, true) and not box.text:find("text of the pages", 1, true))
box.ok_callback()
assert(MCPMemory:getScope() == "position")
print("ok    turning it on asks first")

box = assert(choose(PAGES), "adding the page text asks first")
assert(MCPMemory:getScope() == "position", "page text is not sent before the answer")
assert(box.text:find("text of the pages around your place", 1, true))
box.ok_callback()
assert(MCPMemory:getScope() == "pages")
print("ok    adding the page text asks first")

assert(not choose(PAGES) and MCPMemory:getScope() == "pages", "keeping the choice asks nothing")
assert(not choose(PLACE) and MCPMemory:getScope() == "position", "dropping the page text asks nothing")
assert(not choose("Off") and MCPMemory:getScope() == nil, "turning it off asks nothing")
print("ok    sending less, or nothing, asks nothing")

settings = { mcp_server_mode = "remote", mcp_memory_limits = { maxBytes = 262144, maxRetentionDays = 30 } }
box = assert(choose(PAGES), "turning it on with page text asks first")
assert(box.text:find("Save a copy for when the reader is offline?", 1, true))
print("ok    turning it on with page text asks first")
print("All menu checks passed")
