-- Run with luajit test/relay/connect.lua from the plugin folder.
-- Drive the async connect loop without a network or a real clock.
local socket, ui = {}, {}
package.loaded.socket = socket
package.loaded["ui/uimanager"] = ui
package.loaded.logger = { dbg = function() end, warn = function() end }
for _, name in ipairs({ "json", "rapidjson", "ssl", "socket.url", "ffi/sha2", "device" }) do
    package.loaded[name] = {}
end

local MCPRelay = require("mcp_relay")

local function connect(ready_at, select_error)
    local relay = MCPRelay:new{ running = true }
    local now, pending, response = 0
    local sock = {}

    function relay:parseUrl()
        return { scheme = "http", host = "localhost", port = 80, path = "/" }
    end
    function socket.gettime() return now end
    function socket.tcp() return sock end
    function sock:settimeout(t) assert(t == 0) end
    function sock:connect() return nil, "timeout" end
    function sock:close() end
    function sock:send(data) return #data end
    function sock:receive() return "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" end

    function socket.select(read, write, timeout)
        assert(timeout == 0)
        if read then return { sock }, {} end
        assert(write[1] == sock)
        if select_error then return nil, nil, select_error end
        if now < ready_at then return {}, {}, "timeout" end
        return {}, { sock }
    end

    function ui:scheduleIn(delay, callback)
        assert(delay > 0 and not pending)
        pending = function()
            now = now + delay
            assert(now <= relay.request_timeout + delay, "polling past the request deadline")
            callback()
        end
    end

    relay:httpRequestAsync("http://localhost/", "GET", nil, function(result)
        response = result
    end)
    while pending do
        local poll = pending
        pending = nil
        poll()
    end
    return assert(response), now
end

local result, waited = connect(0.5)
assert(result.code == 200 and waited >= 0.5, result.error)
local stalled, elapsed = connect(math.huge)
assert(stalled.error == "Connect timeout" and elapsed >= MCPRelay.connect_timeout)
local failed = connect(0, "select failed")
assert(failed.error == "Select error: select failed")
