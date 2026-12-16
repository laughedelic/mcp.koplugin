--[[
    MCP Cloud Relay Client

    Connects to a cloud relay server to enable remote access to the MCP server
    from anywhere. Uses HTTP long-polling since KOReader doesn't have native
    WebSocket support.

    The relay flow:
    1. Device generates credentials locally (deviceId from device type + suffix, random passcode)
    2. Device registers with relay, sending deviceId + SHA-256 hash of passcode
    3. Relay stores the hash, returns public MCP URL
    4. Device shows passcode to user (who enters it in Claude Desktop / other MCP clients)
     5. MCP client authenticates via OAuth 2.1 Authorization Code + PKCE
         (user enters device ID + passcode at /authorize; client exchanges code at /oauth/token)
    6. Device polls for incoming requests, forwards to local MCP server

    Implementation notes:
    - Uses non-blocking LuaSocket with settimeout(0) for truly async networking
    - Polls sockets via UIManager:scheduleIn for seamless UI integration
    - socket.select checks readability without blocking the main loop
    - Request guards prevent duplicate in-flight requests
    - SHA-256 hashing uses KOReader's ffi/sha2.lua (pure Lua implementation)
--]]

local json = require("json")
local rapidjson = require("rapidjson")
local logger = require("logger")
local socket = require("socket")
local ssl = require("ssl")
local url = require("socket.url")
local sha2 = require("ffi/sha2")
local Device = require("device")

local PLUGIN_VERSION = require("mcp_version")

local MCPRelay = {
    -- Configuration
    relay_url = "https://mcp-relay.laughedelic.workers.dev", -- Default relay URL
    device_id = nil,
    device_name = nil,
    public_url = nil,

    -- OAuth credentials (device-generated)
    passcode = nil,       -- 6-digit passcode (generated locally, shown to user)
    passcode_hash = nil,  -- SHA-256 hash of passcode (sent to relay for storage)
    device_secret = nil,  -- random secret that authenticates polling (sent once at registration)
    token_endpoint = nil, -- OAuth token endpoint URL

    -- State
    connected = false,
    running = false,
    poll_scheduled = false,
    reconnect_scheduled = false,
    reconnect_attempts = 0,      -- Failed attempts in a row, for the reconnect backoff
    last_activity_at = 0,        -- When the relay last handed over a request or event
    consecutive_empty_polls = 0, -- Track empty polls for adaptive polling

    -- Request guards (prevent duplicate in-flight requests)
    _registering = false,
    _polling = false,
    _sending_response = false,

    -- Active async requests (for non-blocking HTTP)
    _active_requests = {},

    -- Callbacks
    onRequest = nil,           -- function(request) -> response
    onStatusChange = nil,      -- function(connected, public_url)
    onFirstRegistration = nil, -- function(device_id, passcode, public_url) - called only on first registration with new passcode
    onDeviceSecret = nil,      -- function(secret) - called when a new device secret is generated, to persist it
    onFatalError = nil,        -- function(message) - the relay client stopped retrying (rejected credentials, no secure randomness, insecure URL)
    onWarning = nil,           -- function(message) - something the user should know, but the connection still works
    onEvent = nil,             -- function(event) - a notice from the relay, e.g. {event = "app_connected", name = "Claude"}
    getManifest = nil,         -- function() -> table - tool list, prompts and instructions, sent at registration so the relay can keep answering while the reader is offline
    onOfflineMemory = nil,     -- function(limits_or_nil) - what the relay offers for offline memory ({maxBytes, maxRetentionDays}), after each registration

    -- Offline memory limits reported by the relay at registration (nil: not offered)
    offline_memory = nil,

    -- TLS: verify the relay's certificate chain and host name (setting
    -- mcp_relay_tls_verify = false turns this off, e.g. for a self-signed
    -- development relay)
    tls_verify = true,

    -- Set when retrying can't help until the credentials or settings change
    halted = nil,

    -- Timing (tuned for battery/responsiveness balance)
    poll_interval_min = 0.5,    -- minimum seconds between polls (when active)
    poll_interval_max = 5,      -- maximum seconds between polls (when idle)
    reconnect_delay = 5,        -- seconds before the first reconnect attempt
    reconnect_delay_max = 30,   -- ceiling for the reconnect backoff (doubles after each failure); kept short
                                -- because Wi-Fi can come back without KOReader saying so
    request_timeout = 35,       -- seconds to wait for HTTP response (> server's 30s poll timeout)
    connect_timeout = 10,       -- seconds to wait for connection
    socket_poll_interval = 0.1, -- seconds between socket readability checks
    -- A long poll mostly waits for nothing: once no request has come in for
    -- a while, check its socket less often. Each check wakes the CPU.
    socket_poll_interval_idle = 0.5, -- seconds between checks of an idle long poll
    active_window = 60,              -- seconds after a request during which checks stay fast
}

function MCPRelay:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    -- Initialize instance-specific tables
    o._active_requests = {}
    return o
end

-- Generate a device ID using the device type + 4-char suffix
-- Example: "Kobo-a7b2" or "Kindle-px9c"
-- Read n cryptographically secure random bytes from /dev/urandom (available
-- on every KOReader platform: Kindle, Kobo, PocketBook, Android, desktop).
-- Raises an error if it can't be read, so credentials are never made from
-- guessable values. Only `allow_weak` callers (the device ID, which is not
-- a secret) fall back to a hash of time and memory state.
function MCPRelay:randomBytes(n, allow_weak)
    local f = io.open("/dev/urandom", "rb")
    if f then
        local bytes = f:read(n)
        f:close()
        if bytes and #bytes == n then
            return bytes
        end
    end
    if not allow_weak then
        error("secure random source (/dev/urandom) is not available", 0)
    end
    logger.warn("MCP Relay: /dev/urandom unavailable, using weak randomness for a non-secret value")
    local out = {}
    local seed = tostring(os.time()) .. tostring(os.clock()) .. tostring({}) .. tostring(socket.gettime())
    while #table.concat(out) < n do
        seed = sha2.sha256(seed .. #out)
        table.insert(out, (seed:gsub("..", function(h) return string.char(tonumber(h, 16)) end)))
    end
    return table.concat(out):sub(1, n)
end

-- Random integer in [0, max) without modulo bias
function MCPRelay:randomInt(max, allow_weak)
    while true do
        local b = self:randomBytes(4, allow_weak)
        local v = ((b:byte(1) * 256 + b:byte(2)) * 256 + b:byte(3)) * 256 + b:byte(4)
        local limit = 4294967296 - (4294967296 % max)
        if v < limit then
            return v % max
        end
    end
end

-- Random string of `len` characters drawn from `alphabet`
function MCPRelay:randomString(len, alphabet, allow_weak)
    local out = {}
    for i = 1, len do
        local idx = self:randomInt(#alphabet, allow_weak) + 1
        out[i] = alphabet:sub(idx, idx)
    end
    return table.concat(out)
end

function MCPRelay:generateDeviceId()
    local device_model = self:getDeviceTypeLabel()

    -- Clean up the model name: keep letters and digits only (the relay accepts
    -- [a-z0-9-], 6-24 chars), and keep it short enough for the suffix to fit
    local clean_model = device_model:gsub("[^%w]", ""):sub(1, 15)
    if clean_model == "" then
        clean_model = "koreader"
    end

    -- 8-character random suffix (36^8 ~ 2.8e12) so IDs can't be enumerated.
    -- The device ID is not a secret, but it shouldn't be guessable either.
    local suffix = self:randomString(8, "abcdefghijklmnopqrstuvwxyz0123456789", true)

    return (clean_model .. "-" .. suffix):lower()
end

-- Generate a random device secret (64 hex chars = 256 bits)
function MCPRelay:generateDeviceSecret()
    return (self:randomBytes(32):gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

-- Get a generalized device type label (Kindle, Kobo, etc.) when possible
function MCPRelay:getDeviceTypeLabel()
    if type(Device.isKindle) == "function" and Device:isKindle() then
        return "Kindle"
    end
    if type(Device.isKobo) == "function" and Device:isKobo() then
        return "Kobo"
    end
    if type(Device.isPocketBook) == "function" and Device:isPocketBook() then
        return "PocketBook"
    end
    if type(Device.isOnyx) == "function" and Device:isOnyx() then
        return "Onyx"
    end
    if type(Device.isAndroid) == "function" and Device:isAndroid() then
        return "Android"
    end
    if type(Device.isIReader) == "function" and Device:isIReader() then
        return "iReader"
    end
    if type(Device.isBoox) == "function" and Device:isBoox() then
        return "Boox"
    end

    return Device.ota_model or Device.model or "KOReader"
end

-- Generate a random 6-digit numeric passcode
function MCPRelay:generatePasscode()
    return self:randomString(6, "0123456789")
end

-- Hash a passcode using SHA-256 (returns hex string)
function MCPRelay:hashPasscode(passcode)
    return sha2.sha256(passcode)
end

-- Generate new credentials (device ID + passcode + hash)
-- Returns: device_id, passcode, passcode_hash
function MCPRelay:generateCredentials()
    local device_id = self:generateDeviceId()
    local passcode = self:generatePasscode()
    local passcode_hash = self:hashPasscode(passcode)

    return device_id, passcode, passcode_hash
end

-- Set the relay server URL
function MCPRelay:setRelayUrl(relay_url)
    self.relay_url = relay_url
    self.halted = nil
end

-- Set the device ID (for reconnection with same ID)
function MCPRelay:setDeviceId(device_id)
    if device_id ~= self.device_id then
        self.halted = nil
    end
    if device_id then
        self.device_id = tostring(device_id):lower()
    else
        self.device_id = nil
    end
end

-- Set a human-readable device name
function MCPRelay:setDeviceName(name)
    self.device_name = name
end

-- Set the stored passcode (for UI display and re-registration)
function MCPRelay:setPasscode(passcode)
    self.passcode = passcode
    if passcode then
        self.passcode_hash = self:hashPasscode(passcode)
    end
end

-- Set the passcode hash directly (for restoring from saved settings)
function MCPRelay:setPasscodeHash(hash)
    self.passcode_hash = hash
end

-- Set the device secret (restored from saved settings)
function MCPRelay:setDeviceSecret(secret)
    if secret ~= self.device_secret then
        self.halted = nil
    end
    self.device_secret = secret
end

-- Stop retrying until credentials or settings change, and tell the user
function MCPRelay:halt(message)
    logger.err("MCP Relay: Stopped retrying -", message)
    self.halted = message
    if self.onFatalError then
        self.onFatalError(message)
    end
end

-- Whether a relay URL is safe to send device credentials to: HTTPS, or
-- plain HTTP only to this machine (a local development relay)
function MCPRelay:isSecureRelayUrl(relay_url)
    local parsed = url.parse(relay_url or "")
    if parsed.scheme == "https" then
        return parsed.host ~= nil
    end
    if parsed.scheme == "http" then
        local host = (parsed.host or ""):lower()
        return host == "localhost" or host == "127.0.0.1" or host == "::1"
    end
    return false
end

-- Locate a CA certificate bundle for TLS verification. KOReader ships
-- data/ca-bundle.crt (relative to its install directory, which is the working
-- directory); system stores are fallbacks.
-- @return cafile, capath (either may be nil)
local CA_FILES = {
    "data/ca-bundle.crt",
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/cert.pem",
}
local CA_PATHS = {
    "/system/etc/security/cacerts", -- Android
    "/etc/ssl/certs",
}
function MCPRelay:findCACertificates()
    if self._ca_cache then
        return self._ca_cache.file, self._ca_cache.path
    end
    local cafile, capath
    for _, path in ipairs(CA_FILES) do
        local f = io.open(path, "r")
        if f then
            f:close()
            cafile = path
            break
        end
    end
    if not cafile then
        local ok, lfs = pcall(require, "libs/libkoreader-lfs")
        if not ok then ok, lfs = pcall(require, "lfs") end
        for _, path in ipairs(CA_PATHS) do
            if ok and lfs and lfs.attributes(path, "mode") == "directory" then
                capath = path
                break
            end
        end
    end
    self._ca_cache = { file = cafile, path = capath }
    return cafile, capath
end

-- Whether a host is an IPv4 or IPv6 literal
local function isIpLiteral(host)
    return host:match("^%d+%.%d+%.%d+%.%d+$") ~= nil or host:find(":") ~= nil
end

-- Canonical form of an IP address (IPv6 fully expanded, lowercase), so that
-- equivalent spellings compare equal. Returns nil for invalid input.
local function normalizeIp(address)
    if type(address) ~= "string" then return nil end
    address = address:lower()
    if not address:find(":") then
        local a, b, c, d = address:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        if not a then return nil end
        local parts = { tonumber(a), tonumber(b), tonumber(c), tonumber(d) }
        for _, n in ipairs(parts) do
            if n > 255 then return nil end
        end
        return table.concat(parts, ".")
    end
    -- An embedded IPv4 tail (e.g. ::ffff:1.2.3.4) becomes two hex groups
    local head, v4 = address:match("^(.*:)(%d+%.%d+%.%d+%.%d+)$")
    if head then
        local four = normalizeIp(v4)
        if not four then return nil end
        local a, b, c, d = four:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        address = head .. string.format("%x:%x", tonumber(a) * 256 + tonumber(b), tonumber(c) * 256 + tonumber(d))
    end
    local left, right = address:match("^(.-)::(.*)$")
    local groups = {}
    local function split(s, out)
        if s == "" then return true end
        for g in (s .. ":"):gmatch("([^:]*):") do
            if not g:match("^%x%x?%x?%x?$") then return false end
            out[#out + 1] = string.format("%04x", tonumber(g, 16))
        end
        return true
    end
    if left then
        local l, r = {}, {}
        if not split(left, l) or not split(right, r) or #l + #r > 7 then return nil end
        for _, g in ipairs(l) do groups[#groups + 1] = g end
        for _ = 1, 8 - #l - #r do groups[#groups + 1] = "0000" end
        for _, g in ipairs(r) do groups[#groups + 1] = g end
    else
        if not split(address, groups) or #groups ~= 8 then return nil end
    end
    return table.concat(groups, ":")
end
MCPRelay._normalizeIp = normalizeIp

-- RFC 6125 host name match, with a single left-most wildcard label
local function hostMatches(pattern, host)
    if type(pattern) ~= "string" then return false end
    pattern = pattern:lower()
    host = host:lower()
    if pattern == host then
        return true
    end
    local suffix = pattern:match("^%*%.(.+)$")
    if suffix and suffix:find("%.") then
        local rest = host:match("^[^.]+%.(.+)$")
        return rest == suffix
    end
    return false
end

-- Whether a LuaSec peer certificate is valid for `host` (subjectAltName
-- dNSName entries, or the subject CN when there are none)
function MCPRelay.certificateMatchesHost(cert, host)
    if not cert or not host then return false end
    local ok, extensions = pcall(cert.extensions, cert)
    local san = ok and type(extensions) == "table" and extensions["2.5.29.17"]
    -- An IP address only matches an iPAddress SAN (never DNS names or the CN)
    local bare_host = host:gsub("^%[(.*)%]$", "%1")
    if isIpLiteral(bare_host) then
        if type(san) == "table" and type(san.iPAddress) == "table" then
            local wanted = normalizeIp(bare_host)
            for _, address in ipairs(san.iPAddress) do
                if wanted and normalizeIp(address) == wanted then
                    return true
                end
            end
        end
        return false
    end
    if type(san) == "table" and type(san.dNSName) == "table" and #san.dNSName > 0 then
        for _, name in ipairs(san.dNSName) do
            if hostMatches(name, host) then
                return true
            end
        end
        return false
    end
    local ok_subject, subject = pcall(cert.subject, cert)
    if ok_subject and type(subject) == "table" then
        for _, entry in ipairs(subject) do
            if (entry.name == "commonName" or entry.oid == "2.5.4.3") and hostMatches(entry.value, host) then
                return true
            end
        end
    end
    return false
end

function MCPRelay:getDeviceSecret()
    return self.device_secret
end

-- Get the passcode (only available during this session after generation)
function MCPRelay:getPasscode()
    return self.passcode
end

-- Get the passcode hash
function MCPRelay:getPasscodeHash()
    return self.passcode_hash
end

-- Get the token endpoint URL
function MCPRelay:getTokenEndpoint()
    return self.token_endpoint
end

-- Get the public URL for this device
function MCPRelay:getPublicUrl()
    return self.public_url
end

-- Get the current device ID
function MCPRelay:getDeviceId()
    return self.device_id
end

-- Check if connected to relay
function MCPRelay:isConnected()
    return self.connected
end

-- Set request handler callback
function MCPRelay:setRequestHandler(handler)
    self.onRequest = handler
end

-- Set status change callback
function MCPRelay:setStatusCallback(callback)
    self.onStatusChange = callback
end

-- Set first registration callback (called when device gets a new passcode)
function MCPRelay:setFirstRegistrationCallback(callback)
    self.onFirstRegistration = callback
end

--[[
    Non-blocking HTTP Request System

    Uses LuaSocket with settimeout(0) for non-blocking I/O.
    Polls sockets via UIManager:scheduleIn to integrate with KOReader's event loop.

    Flow:
    1. Create TCP socket, set timeout to 0 (non-blocking)
    2. Start async connect (returns immediately with "timeout")
    3. Poll with socket.select until connected
    4. Wrap with SSL and perform async handshake
    5. Send HTTP request
    6. Poll for response data
    7. Parse and return via callback
--]]

-- Parse URL into components
function MCPRelay:parseUrl(request_url)
    local parsed = url.parse(request_url)
    return {
        host = parsed.host,
        port = tonumber(parsed.port) or (parsed.scheme == "https" and 443 or 80),
        path = (parsed.path or "/") .. (parsed.query and ("?" .. parsed.query) or ""),
        scheme = parsed.scheme,
    }
end

-- Create HTTP request string
function MCPRelay:buildHttpRequest(method, parsed_url, body, extra_headers)
    local headers = {
        ["Host"] = parsed_url.host,
        ["User-Agent"] = "KOReader-MCP-Plugin/" .. PLUGIN_VERSION,
        ["Accept"] = "application/json",
        ["Connection"] = "close",
    }

    if body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body)
    end

    -- Merge extra headers
    if extra_headers then
        for k, v in pairs(extra_headers) do
            headers[k] = v
        end
    end

    local request_lines = {
        string.format("%s %s HTTP/1.1", method or "GET", parsed_url.path),
    }

    for name, value in pairs(headers) do
        table.insert(request_lines, string.format("%s: %s", name, value))
    end

    table.insert(request_lines, "") -- Empty line before body
    table.insert(request_lines, body or "")

    return table.concat(request_lines, "\r\n")
end

-- Whether the response received so far has its headers and a body as long
-- as its Content-Length says. Without a Content-Length (e.g. chunked), the
-- end of the response is the connection closing. Keeps its progress in
-- `state` so each chunk costs only its own length once the headers are in.
function MCPRelay:isHttpResponseComplete(state, chunk)
    state.received_bytes = (state.received_bytes or 0) + #chunk
    if state.expected_bytes == nil then
        local raw = table.concat(state.response_buffer)
        local header_end = raw:find("\r\n\r\n", 1, true)
        if not header_end then
            return false
        end
        local headers = raw:sub(1, header_end - 1):lower()
        local length = tonumber(headers:match("\ncontent%-length:%s*(%d+)"))
        if length and not headers:find("\ntransfer%-encoding:") then
            state.expected_bytes = header_end + 3 + length
        else
            state.expected_bytes = false -- wait for the connection to close
        end
    end
    return state.expected_bytes ~= false and state.received_bytes >= state.expected_bytes
end

-- Parse HTTP response
function MCPRelay:parseHttpResponse(raw_response)
    local response = {
        code = nil,
        headers = {},
        body = "",
    }

    -- Split headers and body
    local header_end = raw_response:find("\r\n\r\n")
    if not header_end then
        return response
    end

    local header_part = raw_response:sub(1, header_end - 1)
    response.body = raw_response:sub(header_end + 4)

    -- Parse status line
    local status_line = header_part:match("^([^\r\n]+)")
    if status_line then
        response.code = tonumber(status_line:match("HTTP/%d%.%d (%d+)"))
    end

    -- Parse headers
    for line in header_part:gmatch("[^\r\n]+") do
        local name, value = line:match("^([^:]+):%s*(.+)$")
        if name then
            response.headers[name:lower()] = value
        end
    end

    return response
end

-- The TLS context for relay connections: built (and the CA bundle loaded)
-- once, then reused
-- @return context, or nil and an error message
function MCPRelay:getTlsContext()
    local verify = self.tls_verify and true or false
    if self._ssl_ctx and self._ssl_ctx_verify == verify then
        return self._ssl_ctx
    end
    local ssl_params = {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv3" },
    }
    if verify then
        local cafile, capath = self:findCACertificates()
        if not cafile and not capath then
            return nil, "TLS: no CA certificate bundle found to verify the relay"
        end
        ssl_params.verify = { "peer", "fail_if_no_peer_cert" }
        ssl_params.cafile = cafile
        ssl_params.capath = capath
    else
        ssl_params.verify = "none"
    end
    local ctx, ctx_err = ssl.newcontext(ssl_params)
    if not ctx then
        return nil, "SSL wrap failed: " .. tostring(ctx_err)
    end
    self._ssl_ctx, self._ssl_ctx_verify = ctx, verify
    return ctx
end

-- Non-blocking HTTP request using LuaSocket + UIManager scheduling
-- @param options optional table:
--   detached = true: the request belongs to no relay session, so it also runs
--     (and keeps running) while the relay client is stopped
--   timeout: seconds to wait for the response (default: request_timeout)
--   long_poll = true: the answer may take as long as the relay's long poll;
--     while waiting for it, the socket is checked less often when idle
function MCPRelay:httpRequestAsync(request_url, method, body, callback, extra_headers, options)
    options = options or {}
    local UIManager = require("ui/uimanager")
    local parsed = self:parseUrl(request_url)
    local is_https = parsed.scheme == "https"

    -- Generate unique request ID for tracking
    local request_id = tostring(socket.gettime()) .. "_" .. math.random(1000, 9999)
    local start_time = socket.gettime()

    logger.dbg("MCP Relay: Starting async request", request_id, method or "GET", request_url)

    -- Request state
    local state = {
        id = request_id,
        phase = "connecting", -- connecting, handshake, sending, receiving
        sock = nil,
        ssl_sock = nil,
        response_buffer = {},
        start_time = start_time,
        timeout_at = start_time + (options.timeout or self.request_timeout),
        detached = options.detached,
        connect_timeout_at = start_time + self.connect_timeout,
    }

    -- Store active request
    self._active_requests[request_id] = state

    -- Cleanup function
    local function cleanup(success, response)
        if state.ssl_sock then
            pcall(function() state.ssl_sock:close() end)
        elseif state.sock then
            pcall(function() state.sock:close() end)
        end
        self._active_requests[request_id] = nil

        local elapsed = socket.gettime() - start_time
        if success then
            logger.dbg("MCP Relay: Request completed in", string.format("%.2fs", elapsed), request_id)
        else
            logger.dbg("MCP Relay: Request failed after", string.format("%.2fs", elapsed), request_id)
        end

        if callback then
            callback(response)
        end
    end

    -- Error handler
    local function on_error(err)
        logger.warn("MCP Relay: Request error:", err, "phase:", state.phase)
        cleanup(false, { code = nil, body = "", error = err })
    end

    -- Create TCP socket with non-blocking mode
    local sock = socket.tcp()
    sock:settimeout(0) -- Non-blocking
    state.sock = sock

    -- Start async connect
    local res, err = sock:connect(parsed.host, parsed.port)
    if err and err ~= "timeout" then
        on_error("Connect failed: " .. tostring(err))
        return
    end

    -- Poll function - called repeatedly via UIManager:scheduleIn
    local poll_socket
    poll_socket = function()
        -- Check if relay was stopped
        if not self.running and not state.detached then
            cleanup(false, { code = nil, body = "", error = "Relay stopped" })
            return
        end

        -- Check for timeout
        local now = socket.gettime()
        if now > state.timeout_at then
            on_error("Request timeout")
            return
        end

        if state.phase == "connecting" then
            -- Check connect timeout separately
            if now > state.connect_timeout_at then
                on_error("Connect timeout")
                return
            end

            -- Check if socket is writable (connected)
            local _, writable, err = socket.select(nil, { state.sock }, 0)
            if err then
                on_error("Select error: " .. tostring(err))
                return
            end

            if writable and #writable > 0 then
                -- Connected! Move to handshake or sending
                if is_https then
                    state.phase = "handshake"
                    -- Wrap socket with SSL
                    local ctx, ctx_err = self:getTlsContext()
                    if not ctx then
                        on_error(ctx_err)
                        return
                    end

                    local ssl_sock, wrap_err = ssl.wrap(state.sock, ctx)
                    if not ssl_sock then
                        on_error("SSL wrap failed: " .. tostring(wrap_err))
                        return
                    end

                    -- Set SNI (Server Name Indication) - required for Cloudflare and most modern hosts
                    ssl_sock:sni(parsed.host)

                    ssl_sock:settimeout(0) -- Non-blocking
                    state.ssl_sock = ssl_sock
                else
                    state.phase = "sending"
                end
            end
        end

        if state.phase == "handshake" then
            -- Continue SSL handshake
            local ok, err = state.ssl_sock:dohandshake()
            if ok then
                -- The chain was verified during the handshake; LuaSec doesn't
                -- check the host name, so do it here before sending anything
                if self.tls_verify and not MCPRelay.certificateMatchesHost(state.ssl_sock:getpeercertificate(), parsed.host) then
                    on_error("TLS: the relay's certificate is not valid for " .. tostring(parsed.host))
                    return
                end
                state.phase = "sending"
            elseif err == "wantread" or err == "wantwrite" or err == "timeout" then
                -- Handshake in progress, continue polling
            else
                local hint = ""
                if tostring(err):find("certificate") then
                    hint = " (check that the device's date and time are correct)"
                end
                on_error("SSL handshake failed: " .. tostring(err) .. hint)
                return
            end
        end

        if state.phase == "sending" then
            -- Send HTTP request
            local active_sock = state.ssl_sock or state.sock
            state.request_str = state.request_str or self:buildHttpRequest(method, parsed, body, extra_headers)

            -- A large request may go out in several pieces: continue after
            -- the last byte the socket accepted
            local sent, err, sent_so_far = active_sock:send(state.request_str, (state.sent_bytes or 0) + 1)
            if sent then
                state.phase = "receiving"
                state.request_str = nil
            elseif err == "timeout" or err == "wantwrite" or err == "wantread" then
                -- Would block, continue polling
                if type(sent_so_far) == "number" and sent_so_far > (state.sent_bytes or 0) then
                    state.sent_bytes = sent_so_far
                end
            else
                on_error("Send failed: " .. tostring(err))
                return
            end
        end

        if state.phase == "receiving" then
            -- Poll for readable data
            local active_sock = state.ssl_sock or state.sock
            local readable, _, err = socket.select({ active_sock }, nil, 0)

            if readable and #readable > 0 then
                -- Data available, read it
                local chunk, err, partial = active_sock:receive("*a")
                local data = chunk or partial

                local complete = false
                if data and #data > 0 then
                    table.insert(state.response_buffer, data)
                    complete = self:isHttpResponseComplete(state, data)
                end

                if err == "closed" or complete then
                    -- Connection closed, or the whole body (per Content-Length)
                    -- is in: a server may keep the connection open despite
                    -- our "Connection: close" (wrangler dev holds it ~5 s)
                    local raw_response = table.concat(state.response_buffer)
                    local response = self:parseHttpResponse(raw_response)
                    cleanup(true, response)
                    return
                elseif err and err ~= "timeout" and err ~= "wantread" then
                    on_error("Receive error: " .. tostring(err))
                    return
                end
            end
        end

        -- Schedule next poll. Connecting, sending and ordinary answers are
        -- checked often; an idle long poll, which usually waits its whole
        -- 30 s for nothing, less often.
        local interval = self.socket_poll_interval
        if options.long_poll and state.phase == "receiving"
            and now - self.last_activity_at > self.active_window then
            interval = math.max(interval, self.socket_poll_interval_idle)
        end
        UIManager:scheduleIn(interval, poll_socket)
    end

    -- Start polling
    UIManager:scheduleIn(self.socket_poll_interval, poll_socket)
end

-- HTTP request entry point
function MCPRelay:httpRequest(request_url, method, body, callback, extra_headers, options)
    self:httpRequestAsync(request_url, method, body, callback, extra_headers, options)
end

-- A short, blocking HTTP request, for the moments when nothing scheduled
-- runs any more (the reader is going to sleep). Same TLS checks as the
-- non-blocking path.
-- @param timeout seconds allowed for the whole exchange (keep it small)
-- @return response table ({code, headers, body} or {error})
function MCPRelay:httpRequestBlocking(request_url, method, body, extra_headers, timeout)
    local parsed = self:parseUrl(request_url)
    local deadline = socket.gettime() + (timeout or 4)
    -- Time left for the next step
    local function remaining()
        return math.max(0.05, deadline - socket.gettime())
    end
    local sock = socket.tcp()
    local function fail(err)
        pcall(function() sock:close() end)
        logger.warn("MCP Relay: Blocking request failed:", err)
        return { code = nil, body = "", error = err }
    end
    sock:settimeout(remaining())
    local ok, err = sock:connect(parsed.host, parsed.port)
    if not ok then
        return fail("Connect failed: " .. tostring(err))
    end
    if parsed.scheme == "https" then
        local ctx, ctx_err = self:getTlsContext()
        if not ctx then
            return fail(ctx_err)
        end
        local ssl_sock, wrap_err = ssl.wrap(sock, ctx)
        if not ssl_sock then
            return fail("SSL wrap failed: " .. tostring(wrap_err))
        end
        sock = ssl_sock
        sock:sni(parsed.host)
        sock:settimeout(remaining())
        local handshake_ok, handshake_err = sock:dohandshake()
        if not handshake_ok then
            return fail("SSL handshake failed: " .. tostring(handshake_err))
        end
        if self.tls_verify and not MCPRelay.certificateMatchesHost(sock:getpeercertificate(), parsed.host) then
            return fail("TLS: the relay's certificate is not valid for " .. tostring(parsed.host))
        end
    end
    sock:settimeout(remaining())
    local sent, send_err = sock:send(self:buildHttpRequest(method, parsed, body, extra_headers))
    if not sent then
        return fail("Send failed: " .. tostring(send_err))
    end
    -- Read the headers, then exactly the announced body: waiting for the
    -- server to close the connection could take the whole timeout. Every
    -- read gets only what is left of it, so a slow answer can't add up.
    local lines = {}
    local content_length
    while true do
        if socket.gettime() >= deadline then
            return fail("Receive error: timeout")
        end
        sock:settimeout(remaining())
        local line, line_err = sock:receive("*l")
        if not line then
            return fail("Receive error: " .. tostring(line_err))
        end
        if line == "" then
            break
        end
        table.insert(lines, line)
        local length = line:match("^[Cc]ontent%-[Ll]ength:%s*(%d+)")
        if length then
            content_length = tonumber(length)
        end
    end
    if socket.gettime() >= deadline then
        return fail("Receive error: timeout")
    end
    sock:settimeout(remaining())
    local response_body, body_err, partial
    if content_length then
        response_body, body_err, partial = sock:receive(content_length)
        if not response_body then
            -- Half an answer is no answer: the caller must not read it as success
            return fail("Receive error: answer cut short (" .. tostring(body_err) .. ")")
        end
    else
        response_body, body_err, partial = sock:receive("*a")
    end
    pcall(function() sock:close() end)
    return self:parseHttpResponse(table.concat(lines, "\r\n") .. "\r\n\r\n" .. (response_body or partial or ""))
end

-- HTTP POST helper
function MCPRelay:httpPost(request_url, body, callback, extra_headers)
    self:httpRequest(request_url, "POST", body, callback, extra_headers)
end

-- HTTP GET helper
function MCPRelay:httpGet(request_url, callback, extra_headers, options)
    self:httpRequest(request_url, "GET", nil, callback, extra_headers, options)
end

-- Standard headers for device requests
function MCPRelay:getDeviceHeaders()
    if not self.device_id then
        return {}
    end
    local headers = {
        ["X-Device-Id"] = self.device_id,
    }
    if self.device_secret then
        headers["Authorization"] = "Device " .. self.device_secret
    end
    return headers
end

-- Register with the relay server
-- On first registration: generates credentials locally and sends hash to relay
-- On re-registration: uses stored hash for verification
function MCPRelay:register(callback)
    -- Guard against duplicate registration requests
    if self._registering then
        logger.dbg("MCP Relay: Registration already in progress, skipping")
        return
    end

    if self.halted then
        logger.warn("MCP Relay: Not registering:", self.halted)
        if callback then
            callback(false, self.halted)
        end
        return
    end

    -- Device credentials only ever go over HTTPS
    if not self:isSecureRelayUrl(self.relay_url) then
        self:halt("The relay URL must use https:// (" .. tostring(self.relay_url) .. ")")
        if callback then
            callback(false, self.halted)
        end
        return
    end

    -- Check if this is a first registration (no credentials yet)
    -- (or credentials generated earlier whose registration never succeeded,
    -- e.g. a TLS failure, so the passcode still gets saved and shown)
    local is_first_registration = self.first_registration_pending
        or not self.device_id or not self.passcode_hash

    -- Credentials come only from a secure random source; without one, stop
    -- rather than register guessable credentials
    local ok_credentials, credentials_err = pcall(function()
        if is_first_registration then
            -- Generate new credentials locally (keep existing device_id if pre-generated)
            local device_id = self.device_id or self:generateDeviceId()
            device_id = tostring(device_id):lower()
            local passcode = self:generatePasscode()
            local passcode_hash = self:hashPasscode(passcode)
            self.device_id = device_id
            self.passcode = passcode -- Save for display to user
            self.passcode_hash = passcode_hash
            self.first_registration_pending = true

            logger.info("MCP Relay: Generated new credentials for device:", self.device_id)
        end

        -- Every device gets a secret that authenticates its polling. Devices
        -- registered before secrets existed get one now; the relay accepts it
        -- once, together with the matching passcode hash.
        if not self.device_secret then
            self.device_secret = self:generateDeviceSecret()
            if self.onDeviceSecret then
                self.onDeviceSecret(self.device_secret)
            end
        end
    end)
    if not ok_credentials then
        self:halt("Could not create secure credentials: " .. tostring(credentials_err))
        if callback then
            callback(false, self.halted)
        end
        return
    end

    local register_url = self.relay_url .. "/register"

    local payload_data = {
        deviceId = self.device_id,
        deviceName = self.device_name,
        passcodeHash = self.passcode_hash, -- Always send hash for verification
        deviceSecret = self.device_secret,
        version = PLUGIN_VERSION,
    }

    -- The tool list, so the relay can keep the AI app's tools in place and
    -- say "the reader is offline" while this device sleeps. Encoded like the
    -- MCP responses are, so a relay that replays it sends the same JSON.
    local payload
    local ok_manifest, manifest = pcall(function() return self.getManifest and self.getManifest() end)
    if ok_manifest and type(manifest) == "table" then
        payload_data.manifest = manifest
        local ok_encode, encoded = pcall(rapidjson.encode, payload_data)
        if ok_encode and type(encoded) == "string" then
            payload = encoded
        else
            payload_data.manifest = nil
        end
    end
    payload = payload or json.encode(payload_data)

    logger.info("MCP Relay: Registering with relay at", register_url,
        is_first_registration and "(first time)" or "(reconnection)")
    local register_start_time = socket.gettime()
    self._registering = true

    self:httpPost(register_url, payload, function(response)
        local elapsed = socket.gettime() - register_start_time
        self._registering = false

        if not self.running then
            -- Relay was stopped while registering
            return
        end

        if response and response.code == 401 then
            local ok_err, err_data = pcall(json.decode, response.body or "")
            local message = ok_err and type(err_data) == "table" and err_data.error or "Credentials rejected"
            -- Retrying with the same credentials can't succeed
            self:halt("The relay rejected this device's credentials: " .. tostring(message))
            if callback then
                callback(false, self.halted)
            end
            return
        end

        if not response or response.code ~= 200 then
            local error_msg = response and (response.code or response.error) or "Connection failed"
            -- Certificate problems won't fix themselves on retry the way a
            -- dropped connection does, so tell the user (once) what's wrong
            local transport_error = response and response.error and tostring(response.error)
            -- Only verification failures: a handshake cut short ("closed") is
            -- an ordinary network hiccup and just retries
            local is_verification_error = transport_error and (transport_error:find("^TLS:")
                or transport_error:find("^SSL wrap failed")
                or (transport_error:find("^SSL handshake failed") and transport_error:find("certificate")))
            if is_verification_error and self.onWarning then
                self.onWarning("Can't connect securely to the relay:\n" .. transport_error)
            end
            logger.err("MCP Relay: Registration failed after", string.format("%.2fs", elapsed), "-", error_msg)
            if callback then
                callback(false, "Registration failed: " .. tostring(error_msg))
            end
            return
        end

        local ok, data = pcall(json.decode, response.body)
        if not ok or data.error then
            local error_msg = (data and data.error) or "Invalid response"
            logger.err("MCP Relay: Registration error after", string.format("%.2fs", elapsed), "-", error_msg)
            if callback then
                callback(false, error_msg)
            end
            return
        end

        -- A relay that predates device secrets ignores ours and keeps
        -- polling protected by the device ID alone
        if data.deviceSecretRegistered ~= true then
            logger.warn("MCP Relay: Relay did not confirm the device secret; polling is not authenticated")
            if self.onWarning then
                self.onWarning("This relay doesn't support device secrets yet, so the connection is less protected. Update the relay to the latest version.")
            end
        end

        -- Relays that support one-time pairing codes say so; older ones
        -- still sign clients in with the device ID and passcode
        self.pairing_codes_supported = data.pairingCodesSupported == true

        -- Relays that can keep an encrypted copy of what is being read say so,
        -- with their limits
        local limits = data.offlineMemory
        if type(limits) == "table" and type(limits.maxBytes) == "number" and limits.maxBytes > 0 then
            self.offline_memory = {
                maxBytes = limits.maxBytes,
                maxRetentionDays = type(limits.maxRetentionDays) == "number" and limits.maxRetentionDays or 30,
            }
        else
            self.offline_memory = nil
        end
        if self.onOfflineMemory then
            pcall(self.onOfflineMemory, self.offline_memory)
        end

        -- Save the public URL and token endpoint
        self.public_url = data.relayUrl or (self.relay_url .. "/mcp")
        self.token_endpoint = data.tokenEndpoint or (self.relay_url .. "/oauth/token")
        self.connected = true
        self.reconnect_scheduled = false -- Clear reconnect flag on successful connection
        self.reconnect_attempts = 0

        logger.info("MCP Relay: Registered successfully in", string.format("%.2fs", elapsed), "- public URL:",
            self.public_url)

        -- On first registration, call callback to show passcode to user
        -- (passcode was generated locally, so we have it available)
        if is_first_registration then
            self.first_registration_pending = nil
        end
        if is_first_registration and self.passcode then
            logger.info("MCP Relay: First registration complete, showing credentials to user")

            -- Call first registration callback to show setup info
            if self.onFirstRegistration then
                self.onFirstRegistration(self.device_id, self.passcode, self.public_url, self.token_endpoint)
            end

            -- Clear the plaintext passcode from memory after showing
            -- (keep the hash for re-registration)
            -- Note: We keep it for now so the user can view it in settings
            -- self.passcode = nil
        end

        -- Notify status change
        if self.onStatusChange then
            self.onStatusChange(true, self.public_url)
        end

        if callback then
            callback(true)
        end
    end, self:getDeviceHeaders())
end

-- Call a device endpoint of the relay that answers JSON
-- callback(ok, data_or_error_message)
function MCPRelay:deviceApiRequest(method, path, body, callback)
    if not self.connected or not self.device_id or not self.device_secret then
        callback(false, "The cloud relay is not connected.")
        return
    end
    self:httpRequest(self.relay_url .. path, method, body, function(response)
        if not response or not response.code then
            callback(false, "Couldn't reach the relay: " .. tostring(response and response.error or "no response"))
            return
        end
        local ok, data = pcall(json.decode, response.body or "")
        if not ok or type(data) ~= "table" then
            data = nil
        end
        if response.code ~= 200 then
            local message = data and data.error or ("Relay error " .. tostring(response.code))
            if type(message) == "table" then
                message = message.message or ("Relay error " .. tostring(response.code))
            end
            callback(false, tostring(message))
            return
        end
        if not data then
            callback(false, "Invalid response from the relay")
            return
        end
        callback(true, data)
    end, self:getDeviceHeaders())
end

-- Call a device endpoint without a running relay session: needs only the
-- device's credentials, which the relay keeps between sessions. Used for
-- offline memory, which is also saved while the MCP server is off.
-- @param options optional table:
--   headers: extra request headers
--   blocking = true: wait for the answer (short timeout) instead of scheduling
--   timeout: seconds for the whole request
--   credentials: {relay_url, device_id, device_secret} to use instead of the
--     current ones (to clean up after a device ID reset)
-- callback(ok, data_or_error_message, http_status)
function MCPRelay:detachedDeviceRequest(method, path, body, callback, options)
    options = options or {}
    callback = callback or function() end
    local credentials = options.credentials or {}
    local relay_url = credentials.relay_url or self.relay_url
    local device_id = credentials.device_id or self.device_id
    local device_secret = credentials.device_secret or self.device_secret
    if not device_id or not device_secret then
        callback(false, "This device is not registered with the relay yet.")
        return
    end
    -- The device secret only ever goes over HTTPS
    if not self:isSecureRelayUrl(relay_url) then
        callback(false, "The relay URL must use https://")
        return
    end
    local headers = {
        ["X-Device-Id"] = device_id,
        ["Authorization"] = "Device " .. device_secret,
    }
    for name, value in pairs(options.headers or {}) do
        headers[name] = value
    end
    local function finish(response)
        if not response or not response.code then
            callback(false, "Couldn't reach the relay: " .. tostring(response and response.error or "no response"))
            return
        end
        local ok, data = pcall(json.decode, response.body or "")
        if not ok or type(data) ~= "table" then
            data = nil
        end
        if response.code ~= 200 then
            local message = data and data.error or ("Relay error " .. tostring(response.code))
            if type(message) == "table" then
                message = message.message or ("Relay error " .. tostring(response.code))
            end
            callback(false, tostring(message), response.code)
            return
        end
        callback(true, data or {}, 200)
    end
    if options.blocking then
        finish(self:httpRequestBlocking(relay_url .. path, method, body, headers, options.timeout))
    else
        self:httpRequest(relay_url .. path, method, body, finish, headers,
            { detached = true, timeout = options.timeout or 30 })
    end
end

-- Ask the relay for a one-time pairing code (6 digits, single use, short-lived)
-- callback(ok, {code, expiresIn, relayUrl} or error message)
function MCPRelay:requestPairingCode(callback)
    self:deviceApiRequest("POST", "/pairing-code", "{}", callback)
end

-- List the AI apps (OAuth grants) connected to this device
-- callback(ok, {apps = {{id, name, connectedAt}, ...}} or error message)
function MCPRelay:listConnectedApps(callback)
    self:deviceApiRequest("GET", "/connected-apps", nil, callback)
end

-- Disconnect an AI app: revokes its grant and tokens at the relay
function MCPRelay:disconnectApp(app_id, callback)
    local escaped = tostring(app_id):gsub("[^%w%-_%.~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    self:deviceApiRequest("DELETE", "/connected-apps/" .. escaped, nil, callback)
end

-- Poll for incoming requests
function MCPRelay:pollForRequests()
    -- Guard against duplicate polls
    if self._polling then
        logger.dbg("MCP Relay: Poll already in progress, skipping")
        return
    end

    if not self.connected or not self.running then
        logger.dbg("MCP Relay: Not connected or not running, skipping poll")
        return
    end

    local poll_url = self.relay_url .. "/poll"
    local poll_start_time = socket.gettime()

    self._polling = true
    self.poll_scheduled = false

    self:httpGet(poll_url, function(response)
        local poll_elapsed = socket.gettime() - poll_start_time
        self._polling = false

        if not self.running then
            -- Stopped while waiting for response
            return
        end

        if not response or not response.code then
            -- Connection error - mark as disconnected and try to reconnect
            logger.warn("MCP Relay: Poll failed after", string.format("%.2fs", poll_elapsed), "- no response")
            self:handleDisconnect()
            return
        end

        local status = response.code

        if status == 204 then
            -- No pending requests, track for adaptive polling
            self.consecutive_empty_polls = self.consecutive_empty_polls + 1
            logger.dbg("MCP Relay: Poll returned 204 (no requests) in", string.format("%.2fs", poll_elapsed))
            self:scheduleNextPoll()
            return
        end

        if status == 401 then
            -- Device secret rejected: re-registering will tell us more
            logger.warn("MCP Relay: Poll rejected (401) - re-registering")
            self:handleDisconnect()
            return
        end

        if status == 410 then
            -- Device session expired, need to re-register
            logger.info("MCP Relay: Session expired after", string.format("%.2fs", poll_elapsed), "- re-registering")
            self:handleDisconnect()
            return
        end

        if status ~= 200 then
            logger.warn("MCP Relay: Unexpected poll status:", status, "after", string.format("%.2fs", poll_elapsed))
            self:scheduleNextPoll()
            return
        end

        -- Parse the request
        logger.info("MCP Relay: Poll received request in", string.format("%.2fs", poll_elapsed))
        self:handlePollResponse(response.body)
    end, self:getDeviceHeaders(), { long_poll = true })
end

-- Handle the poll response body
function MCPRelay:handlePollResponse(response_body)
    -- We got a response with content, reset the empty poll counter
    self.consecutive_empty_polls = 0

    -- Parse the request
    local ok, request_data = pcall(json.decode, response_body)
    if not ok then
        logger.err("MCP Relay: Failed to parse poll response")
        self:scheduleNextPoll()
        return
    end

    -- Handle the request
    if request_data.type == "request" and request_data.requestId then
        -- More requests usually follow: keep checking the socket often
        self.last_activity_at = socket.gettime()
        self:handleRelayedRequest(request_data)
    elseif request_data.type == "event" then
        -- An app just signed in: its first requests are on their way
        self.last_activity_at = socket.gettime()
        -- A notice from the relay (such as an AI app finishing sign-in); no reply expected
        logger.info("MCP Relay: Event", request_data.event)
        if self.onEvent then
            local ok_event, err = pcall(self.onEvent, request_data)
            if not ok_event then
                logger.warn("MCP Relay: Event handler failed:", err)
            end
        end
        self:scheduleNextPoll()
    elseif request_data.type == "ping" then
        -- Ping from server means connection is healthy, but no real request
        -- Don't count as "empty" since it's just a keep-alive
        logger.dbg("MCP Relay: Received ping from server")
        self:sendPong()
        self:scheduleNextPoll()
    else
        -- Unknown request type, just schedule next poll
        logger.dbg("MCP Relay: Unknown response type:", request_data.type)
        self:scheduleNextPoll()
    end
end

-- Handle a request relayed from the cloud
function MCPRelay:handleRelayedRequest(request_data)
    local request_start_time = socket.gettime()
    logger.info("MCP Relay: Handling relayed request", request_data.requestId)

    local mcp_request = {
        method = request_data.method or "POST",
        path = request_data.path or "/mcp",
        headers = request_data.headers or {},
        body = request_data.body or "",
    }

    local mcp_response = {
        status = 200,
        body = "",
    }

    -- Call the local MCP handler
    if self.onRequest then
        local ok, result = pcall(self.onRequest, mcp_request)
        if ok and result then
            mcp_response = result
        else
            logger.err("MCP Relay: Error handling request:", result or "unknown")
            mcp_response.status = 500
            mcp_response.body = json.encode({
                jsonrpc = "2.0",
                error = { code = -32000, message = "Internal error" },
                id = nil,
            })
        end
    end

    local process_time = socket.gettime() - request_start_time
    logger.dbg("MCP Relay: Request processed locally in", string.format("%.3fs", process_time))

    -- Send response back to relay
    self:sendResponse(request_data.requestId, mcp_response, request_start_time)
end

-- Send response back to the relay
function MCPRelay:sendResponse(request_id, response, request_start_time)
    local response_url = self.relay_url .. "/response"

    local payload = json.encode({
        type = "response",
        requestId = request_id,
        status = response.status or 200,
        headers = response.headers,
        body = response.body or "",
    })

    self:httpPost(response_url, payload, function(resp)
        local total_time = request_start_time and (socket.gettime() - request_start_time) or 0
        if not resp or resp.code ~= 200 then
            logger.warn("MCP Relay: Failed to send response:", resp and resp.code, "after",
                string.format("%.2fs", total_time))
        else
            logger.info("MCP Relay: Request", request_id, "completed in", string.format("%.2fs", total_time),
                "(total round-trip)")
        end
        -- Schedule next poll after sending response
        self:scheduleNextPoll()
    end, self:getDeviceHeaders())
end

-- Schedule the next poll using UIManager (with adaptive interval)
function MCPRelay:scheduleNextPoll()
    if not self.running or not self.connected then
        return
    end

    -- Prevent duplicate scheduling
    if self.poll_scheduled or self._polling then
        logger.dbg("MCP Relay: Poll already scheduled or in progress")
        return
    end

    -- Adaptive polling: increase interval after consecutive empty polls
    -- This saves battery when there's no activity
    local interval = self.poll_interval_min
    if self.consecutive_empty_polls > 0 then
        -- Exponential backoff: double interval for each empty poll, up to max
        interval = math.min(
            self.poll_interval_min * (2 ^ math.min(self.consecutive_empty_polls, 4)),
            self.poll_interval_max
        )
    end

    self.poll_scheduled = true

    local UIManager = require("ui/uimanager")
    UIManager:scheduleIn(interval, function()
        self:pollForRequests()
    end)
end

-- Send pong in response to ping
function MCPRelay:sendPong()
    local pong_url = self.relay_url .. "/pong"
    self:httpPost(pong_url, json.encode({ type = "pong" }), function(resp)
        -- Pong sent, no need to handle response
    end, self:getDeviceHeaders())
end

-- Handle disconnection
function MCPRelay:handleDisconnect()
    -- Don't trigger reconnect if already reconnecting or registering
    if self._registering or self.reconnect_scheduled then
        logger.dbg("MCP Relay: Already handling reconnection")
        return
    end

    local was_connected = self.connected
    self.connected = false
    self._polling = false
    self.poll_scheduled = false

    if was_connected and self.onStatusChange then
        self.onStatusChange(false, nil)
    end

    -- Schedule reconnect
    if self.running then
        self:scheduleReconnect()
    end
end

-- Schedule a reconnection attempt
-- @param delay seconds to wait; default: reconnect_delay, doubled after each
--        failed attempt in a row up to reconnect_delay_max, so a reader left
--        without network doesn't keep trying every few seconds
function MCPRelay:scheduleReconnect(delay)
    if self.halted then
        logger.info("MCP Relay: Not reconnecting:", self.halted)
        return
    end

    -- Prevent duplicate reconnect scheduling
    if self.reconnect_scheduled or self._registering then
        logger.dbg("MCP Relay: Reconnect already scheduled or registration in progress")
        return
    end

    if not delay then
        delay = math.min(
            self.reconnect_delay * (2 ^ math.min(self.reconnect_attempts, 6)),
            self.reconnect_delay_max
        )
    end
    self.reconnect_attempts = self.reconnect_attempts + 1

    logger.info("MCP Relay: Scheduling reconnect in", delay, "seconds")
    self.reconnect_scheduled = true

    local UIManager = require("ui/uimanager")
    local task
    task = function()
        if self._reconnect_task == task then
            self._reconnect_task = nil
        end

        if not self.running then
            self.reconnect_scheduled = false
            return
        end

        if self.connected then
            -- Already reconnected (maybe via another path)
            self.reconnect_scheduled = false
            return
        end

        self:register(function(success)
            if success then
                -- Start polling after successful reconnection
                self:scheduleNextPoll()
            else
                -- Try again later
                self.reconnect_scheduled = false
                self:scheduleReconnect()
            end
        end)
    end
    self._reconnect_task = task
    UIManager:scheduleIn(delay, task)
end

-- Drop a reconnect attempt that is waiting for its turn
function MCPRelay:cancelReconnect()
    if self._reconnect_task then
        local UIManager = require("ui/uimanager")
        UIManager:unschedule(self._reconnect_task)
        self._reconnect_task = nil
    end
    self.reconnect_scheduled = false
end

-- The network just came back: if a reconnect is waiting out its backoff,
-- try now instead
function MCPRelay:onNetworkAvailable()
    if not self.running or self.connected or self.halted or self._registering then
        return
    end
    if not self._reconnect_task then
        return -- nothing is waiting (an attempt is under way, or none is needed)
    end
    logger.info("MCP Relay: Network is back, reconnecting now")
    self:cancelReconnect()
    self.reconnect_attempts = 0
    self:scheduleReconnect(1)
end

-- Start the relay client
function MCPRelay:start()
    if self.running then
        logger.warn("MCP Relay: Already running")
        return false
    end

    logger.info("MCP Relay: Starting")
    self.running = true
    self.halted = nil

    -- Reset all state flags
    self.consecutive_empty_polls = 0
    self.poll_scheduled = false
    self:cancelReconnect()
    self.reconnect_attempts = 0
    -- A server that was just started is about to be used: check often at first
    self.last_activity_at = socket.gettime()
    self._registering = false
    self._polling = false
    self._sending_response = false
    -- Clear any stale requests, but keep detached ones that are under way
    for id, state in pairs(self._active_requests) do
        if not state.detached then
            self._active_requests[id] = nil
        end
    end

    -- Register with relay
    self:register(function(success, err)
        if success then
            -- Start polling after successful registration
            self:scheduleNextPoll()
        else
            logger.err("MCP Relay: Initial registration failed:", err)
            -- Will retry via reconnect mechanism
            self:scheduleReconnect()
        end
    end)

    return true, self.device_id
end

-- Stop the relay client
function MCPRelay:stop()
    if not self.running then
        return
    end

    logger.info("MCP Relay: Stopping")
    self.running = false
    self.connected = false

    -- Reset all state flags
    self.poll_scheduled = false
    self:cancelReconnect()
    self.reconnect_attempts = 0
    self._registering = false
    self._polling = false
    self._sending_response = false
    self.consecutive_empty_polls = 0

    -- Cancel any active requests (they will clean up on next poll)
    -- Note: The requests will check self.running and clean up gracefully
    -- Detached requests (offline memory) belong to no session and carry on
    local detached = {}
    for id, state in pairs(self._active_requests) do
        if state.detached then
            detached[id] = state
        else
            logger.dbg("MCP Relay: Cancelling active request", id)
            if state.ssl_sock then
                pcall(function() state.ssl_sock:close() end)
            elseif state.sock then
                pcall(function() state.sock:close() end)
            end
        end
    end
    self._active_requests = detached

    -- Notify status change
    if self.onStatusChange then
        self.onStatusChange(false, nil)
    end
end

return MCPRelay
