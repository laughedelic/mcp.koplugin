--[[
    MCP Server Plugin for KOReader
    Provides a Model Context Protocol (MCP) server that allows AI assistants
    to interact with book content on the e-reader device
--]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local NetworkMgr = require("ui/network/manager")
local Device = require("device")
local SpinWidget = require("ui/widget/spinwidget")
local InputDialog = require("ui/widget/inputdialog")
local ButtonDialog = require("ui/widget/buttondialog")
local TextWidget = require("ui/widget/textwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local CenterContainer = require("ui/widget/container/centercontainer")
local Font = require("ui/font")
local Size = require("ui/size")
local Screen = Device.screen
local _ = require("gettext")
local T = require("ffi/util").template

local MCPServer = require("mcp_server")
local MCPProtocol = require("mcp_protocol")
local MCPResources = require("mcp_resources")
local MCPTools = require("mcp_tools")
local MCPPrompts = require("mcp_prompts")
local MCPRelay = require("mcp_relay")
local MCPMemory = require("mcp_memory")
local MCPZenOS = require("mcp_zenos")
local Dispatcher = require("dispatcher")

-- Module-level state to persist across plugin instance recreation
-- (when switching between file browser and reader)
local shared_state = {
    server = nil,         -- shared HTTP server instance
    protocol = nil,       -- shared protocol instance
    resources = nil,      -- shared resources instance
    tools = nil,          -- shared tools instance
    prompts = nil,        -- shared prompts instance
    relay = nil,          -- shared relay instance
    -- MCP server state (for UI - true when MCP is active in any mode)
    server_running = false,
    -- Internal state for cleanup
    local_http_running = false, -- local HTTP server active (local mode)
    relay_running = false,      -- cloud relay active (remote mode)
    relay_connected = false,
    relay_url = nil,
    poll_task = nil,
    relay_poll_task = nil,
    last_interaction_time = nil, -- timestamp of last MCP interaction
    idle_check_task = nil,       -- scheduled idle check function
    idle_warning_widget = nil,   -- reference to the warning notification widget
    resource_check_task = nil,   -- scheduled resource change check
}

local MCP = WidgetContainer:extend {
    name = "mcp",
    is_doc_only = false,
}

-- Default settings
local DEFAULT_IDLE_TIMEOUT_MINUTES = 0 -- 0 = disabled
local IDLE_WARNING_SECONDS = 5         -- Show warning 5 seconds before stopping
local DEFAULT_RELAY_URL = "https://mcp-relay.laughedelic.workers.dev"

function MCP:init()
    logger.info("Initializing MCP Plugin instance")

    -- Initialize shared MCP components if not already created
    if not shared_state.server then
        logger.info("Creating new shared MCP components")
        shared_state.server = MCPServer:new()
        shared_state.protocol = MCPProtocol:new()
        shared_state.resources = MCPResources:new()
        shared_state.tools = MCPTools:new()
        shared_state.prompts = MCPPrompts:new()
        shared_state.relay = MCPRelay:new()

        -- Wire up components
        shared_state.protocol:setResources(shared_state.resources)
        shared_state.protocol:setTools(shared_state.tools)
        shared_state.protocol:setPrompts(shared_state.prompts)
        shared_state.tools:setResources(shared_state.resources)
        shared_state.prompts:setResources(shared_state.resources)

        -- Resource change tracking stays wired up for a future
        -- subscriptions/listen stream (MCP 2026-07-28); nothing can deliver
        -- change notifications to clients yet.
        shared_state.resources:setNotifyCallback(function(notification_type, uri)
            logger.dbg("MCP: Resource change", notification_type, uri)
        end)

        -- Configure relay
        shared_state.relay:setRelayUrl(G_reader_settings:readSetting("mcp_relay_url", DEFAULT_RELAY_URL))
        local saved_device_id = G_reader_settings:readSetting("mcp_relay_device_id")
        if saved_device_id then
            saved_device_id = tostring(saved_device_id):lower()
            G_reader_settings:saveSetting("mcp_relay_device_id", saved_device_id)
            shared_state.relay:setDeviceId(saved_device_id)
        end
        shared_state.relay:setDeviceName(G_reader_settings:readSetting("mcp_relay_device_name", "KOReader"))

        -- Restore saved passcode hash for re-registration
        -- Note: The plaintext passcode is stored locally for on-demand display
        local saved_passcode_hash = G_reader_settings:readSetting("mcp_relay_passcode_hash")
        if saved_passcode_hash then
            shared_state.relay:setPasscodeHash(saved_passcode_hash)
        end

        -- Also restore passcode if user hasn't had a chance to write it down yet
        local saved_passcode = G_reader_settings:readSetting("mcp_relay_passcode")
        if saved_passcode then
            shared_state.relay:setPasscode(saved_passcode)
        end

        -- Restore the device secret that authenticates polling
        local saved_device_secret = G_reader_settings:readSetting("mcp_relay_device_secret")
        if saved_device_secret then
            shared_state.relay:setDeviceSecret(saved_device_secret)
        end
        shared_state.relay.onDeviceSecret = function(secret)
            G_reader_settings:saveSetting("mcp_relay_device_secret", secret)
            G_reader_settings:flush()
        end
        shared_state.relay.tls_verify = G_reader_settings:nilOrTrue("mcp_relay_tls_verify")
        shared_state.relay.onFatalError = function(message)
            -- The relay client has stopped retrying, so stop the server too:
            -- status and menus then say "stopped" instead of "connecting".
            -- Deferred, because this can fire from inside relay:start().
            UIManager:nextTick(function()
                MCP:stopServer()
                MCP:refreshSettingsMenu(shared_state.settings_menu_instance)
            end)
            UIManager:show(InfoMessage:new {
                text = T(_("The cloud relay connection stopped:\n%1\n\nIf the relay rejected the credentials, reset the device ID in the MCP server settings (Settings → Network → MCP server) to register again."), message),
            })
        end
        -- The relay gets the tool list at registration, so it can keep
        -- answering ("the reader is offline") while this device sleeps
        shared_state.relay.getManifest = function()
            return shared_state.protocol:manifest()
        end

        -- Offline memory (optional): keeps a saved copy on the relay up to date
        MCPMemory:setup {
            relay = shared_state.relay,
            tools = shared_state.tools,
            is_remote_mode = function()
                return G_reader_settings:readSetting("mcp_server_mode", "remote") == "remote"
            end,
            on_change = function()
                MCP:refreshSettingsMenu(shared_state.settings_menu_instance)
            end,
        }
        shared_state.relay.onOfflineMemory = function(limits)
            MCPMemory:onRegistered(limits)
        end

        shared_state.relay.onEvent = function(event)
            if event.event ~= "app_connected" then
                return
            end
            logger.info("MCP: app connected:", event.name)
            -- The new app can only read a copy saved after it connected
            MCPMemory:onAppConnected()
            -- The code is single use, so the pairing dialog has done its job
            if shared_state.pairing_dialog then
                UIManager:close(shared_state.pairing_dialog)
                shared_state.pairing_dialog = nil
            end
            local name = type(event.name) == "string" and event.name ~= "" and event.name or _("An AI app")
            UIManager:show(InfoMessage:new {
                text = T(_("%1 is now connected to your reader.\n\nYou can disconnect it any time in MCP server → Connected apps."), name),
            })
        end
        shared_state.relay.onWarning = function(message)
            -- Each distinct warning once per run: every reconnect would repeat it
            shared_state.relay_warnings_shown = shared_state.relay_warnings_shown or {}
            if shared_state.relay_warnings_shown[message] then
                return
            end
            shared_state.relay_warnings_shown[message] = true
            UIManager:show(InfoMessage:new { text = message })
        end

        -- Set up relay callbacks
        shared_state.relay:setStatusCallback(function(connected, url)
            shared_state.relay_connected = connected
            shared_state.relay_url = url
            if connected then
                -- Save the device ID for reconnection
                local device_id = shared_state.relay:getDeviceId()
                if device_id then
                    device_id = tostring(device_id):lower()
                    shared_state.relay:setDeviceId(device_id)
                    G_reader_settings:saveSetting("mcp_relay_device_id", device_id)
                end
            end
            MCP:refreshSettingsMenu(shared_state.settings_menu_instance)
        end)

        -- Callback for first registration (when credentials are generated locally)
        shared_state.relay:setFirstRegistrationCallback(function(device_id, passcode, public_url, token_endpoint)
            -- Save credentials for future re-registrations
            device_id = tostring(device_id):lower()
            G_reader_settings:saveSetting("mcp_relay_device_id", device_id)
            G_reader_settings:saveSetting("mcp_relay_passcode", passcode) -- Keep temporarily for display
            G_reader_settings:saveSetting("mcp_relay_passcode_hash", shared_state.relay:getPasscodeHash())

            MCP:refreshSettingsMenu(shared_state.settings_menu_instance)

            -- Started from the menu: skip the legacy credentials popup, but
            -- still show a pairing code, since that's the next step
            local suppressed = shared_state.suppress_first_registration_dialog
            shared_state.suppress_first_registration_dialog = false
            if suppressed and not shared_state.relay.pairing_codes_supported then
                return
            end

            -- Show how to connect an AI app: a one-time pairing code where
            -- the relay supports it, otherwise the device ID and passcode
            UIManager:scheduleIn(0.5, function()
                if shared_state.relay.pairing_codes_supported then
                    MCP:showPairingCode()
                else
                    MCP:showFirstRegistrationInfo(device_id, passcode, public_url, token_endpoint)
                end
            end)
        end)
    end

    -- Always update UI reference when plugin instance is created
    -- This ensures the tools/resources have access to the current UI
    shared_state.resources:setUI(self.ui)
    shared_state.tools:setUI(self.ui)
    shared_state.prompts:setUI(self.ui)

    -- If server is running, ensure polling continues with new instance
    if shared_state.server_running and not shared_state.poll_task then
        self:schedulePoll()
    end

    -- Add menu item
    self.ui.menu:registerToMainMenu(self)

    -- Actions for gestures (and, under ZenOS, Controls, Launcher and Navbar)
    self:onDispatcherRegisterActions()

    -- ZenOS status bar item (no-op on plain KOReader)
    MCPZenOS.registerStatusItem(function()
        local text = MCP:getStatusText()
        if text then
            return nil, text -- ZenOS expects icon, label
        end
    end)
end

function MCP:onDispatcherRegisterActions()
    Dispatcher:registerAction("mcp_toggle_server", {
        category = "none",
        event = "ToggleMCPServer",
        title = _("Toggle MCP server"),
        general = true,
    })
    Dispatcher:registerAction("mcp_server_details", {
        category = "none",
        event = "ShowMCPServerDetails",
        title = _("MCP server details"),
        general = true,
    })
end

function MCP:onToggleMCPServer()
    if shared_state.server_running then
        self:stopServer()
    else
        self:startServer()
    end
    return true
end

function MCP:onShowMCPServerDetails()
    self:showServerDetails()
    return true
end

-- Short server state for status bars, or nil when the server is stopped
function MCP:getStatusText()
    if not shared_state.server_running then
        return nil
    end
    if self:getServerMode() == "remote" then
        if shared_state.relay_connected then
            return _("MCP ☁")
        end
        return _("MCP …")
    end
    return _("MCP")
end

function MCP:addToMainMenu(menu_items)
    -- Simple start/stop toggle in Tools menu for easy access
    menu_items.mcp = {
        text_func = function()
            local mode = self:getServerMode()
            if shared_state.server_running then
                if mode == "remote" then
                    if shared_state.relay_connected then
                        return _("MCP server: ☁ remote")
                    else
                        return _("MCP server: ☁ connecting...")
                    end
                else
                    return _("MCP server: local")
                end
            else
                -- Show configured mode when not running
                if mode == "remote" then
                    return _("MCP server (☁ remote)")
                else
                    return _("MCP server (local)")
                end
            end
        end,
        sorting_hint = "tools",
        checked_func = function()
            return shared_state.server_running
        end,
        callback = function(touchmenu_instance)
            if shared_state.server_running then
                self:stopServer()
            else
                self:startServer()
                -- Close menu when server starts successfully
                if shared_state.server_running and touchmenu_instance then
                    touchmenu_instance:closeMenu()
                end
            end
        end,
        hold_callback = function(touchmenu_instance)
            if shared_state.server_running then
                self:showServerDetails()
                if touchmenu_instance then
                    touchmenu_instance:closeMenu()
                end
            else
                -- Toggle between local/remote mode when server is not running
                local current_mode = self:getServerMode()
                local new_mode = current_mode == "remote" and "local" or "remote"
                self:setServerMode(new_mode)
                UIManager:show(Notification:new {
                    text = new_mode == "remote" and _("Switched to remote mode (via cloud relay)") or _("Switched to local network mode"),
                    timeout = 2,
                })
                if touchmenu_instance then
                    touchmenu_instance:updateItems()
                end
            end
        end,
    }

    -- Settings sub-menu in Network section
    self.settings_menu_items = self.settings_menu_items or {}
    -- Relay callbacks refresh the menu without an instance at hand
    shared_state.menu_owner = self
    self:buildSettingsMenu(self.settings_menu_items)
    menu_items.mcp_settings = {
        text = _("MCP server"),
        sorting_hint = "network",
        sub_item_table = self.settings_menu_items,
    }
end

-- Get the current server mode setting
function MCP:getServerMode()
    return G_reader_settings:readSetting("mcp_server_mode", "remote")
end

-- Set the server mode
function MCP:setServerMode(mode)
    G_reader_settings:saveSetting("mcp_server_mode", mode)
end

-- Ensure a device ID exists for relay settings display/registration
function MCP:ensureRelayDeviceId()
    local device_id = G_reader_settings:readSetting("mcp_relay_device_id")
    if not device_id or device_id == "" then
        device_id = shared_state.relay:generateDeviceId()
        device_id = tostring(device_id):lower()
        G_reader_settings:saveSetting("mcp_relay_device_id", device_id)
        shared_state.relay:setDeviceId(device_id)
    end
    return device_id
end

function MCP:refreshSettingsMenu(touchmenu_instance)
    MCPZenOS.refresh()
    if touchmenu_instance then
        shared_state.settings_menu_instance = touchmenu_instance
    end
    local owner = self.settings_menu_items and self or shared_state.menu_owner
    if owner and owner.settings_menu_items then
        owner:buildSettingsMenu(owner.settings_menu_items)
    end
    if touchmenu_instance then
        touchmenu_instance:updateItems()
    end
end

-- Build the settings menu dynamically
function MCP:buildSettingsMenu(existing_items)
    local items = existing_items or {}
    for i = #items, 1, -1 do
        items[i] = nil
    end

    -- Auto-start
    table.insert(items, {
        -- Auto-start
        text = _("Start server automatically"),
        help_text = _("Start the MCP server automatically when KOReader starts (requires network)."),
        checked_func = function()
            return G_reader_settings:isTrue("mcp_server_autostart")
        end,
        callback = function(touchmenu_instance)
            G_reader_settings:flipNilOrFalse("mcp_server_autostart")
            self:refreshSettingsMenu(touchmenu_instance)
        end,
        keep_menu_open = true,
    })

    -- Idle timeout (checkbox, long-hold to edit)
    table.insert(items, {
        text_func = function()
            local timeout = G_reader_settings:readSetting("mcp_server_idle_timeout_minutes",
                DEFAULT_IDLE_TIMEOUT_MINUTES)
            if timeout > 0 then
                return T(_("Idle timeout: %1 min"), timeout)
            else
                return _("Idle timeout: off")
            end
        end,
        help_text = _(
            "Automatically stop the server after inactivity. Tap to enable/disable; long-press to edit the time."),
        checked_func = function()
            local timeout = G_reader_settings:readSetting("mcp_server_idle_timeout_minutes",
                DEFAULT_IDLE_TIMEOUT_MINUTES)
            return timeout > 0
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local timeout = G_reader_settings:readSetting("mcp_server_idle_timeout_minutes",
                DEFAULT_IDLE_TIMEOUT_MINUTES)
            if timeout > 0 then
                G_reader_settings:saveSetting("mcp_server_idle_timeout_last", timeout)
                G_reader_settings:saveSetting("mcp_server_idle_timeout_minutes", 0)
            else
                local last = G_reader_settings:readSetting("mcp_server_idle_timeout_last", 15)
                if last <= 0 then
                    last = 15
                end
                G_reader_settings:saveSetting("mcp_server_idle_timeout_minutes", last)
            end
            if shared_state.server_running then
                self:scheduleIdleCheck()
            end
            self:refreshSettingsMenu(touchmenu_instance)
        end,
        hold_callback = function(touchmenu_instance)
            local timeout = G_reader_settings:readSetting("mcp_server_idle_timeout_minutes",
                DEFAULT_IDLE_TIMEOUT_MINUTES)
            if timeout <= 0 then
                timeout = G_reader_settings:readSetting("mcp_server_idle_timeout_last", 15)
            end
            local idle_dialog = SpinWidget:new {
                title_text = _("MCP server idle timeout"),
                info_text = _("Stop the server after this period of inactivity. Set to 0 to disable."),
                value = timeout,
                default_value = G_reader_settings:readSetting("mcp_server_idle_timeout_last", 15),
                value_min = 0,
                value_max = 120,
                value_step = 1,
                value_hold_step = 5,
                unit = _("min"),
                ok_text = _("Set"),
                callback = function(spin)
                    G_reader_settings:saveSetting("mcp_server_idle_timeout_minutes", spin.value)
                    if spin.value > 0 then
                        G_reader_settings:saveSetting("mcp_server_idle_timeout_last", spin.value)
                    end
                    -- Reschedule idle check if server is running
                    if shared_state.server_running then
                        self:scheduleIdleCheck()
                    end
                    self:refreshSettingsMenu(touchmenu_instance)
                end,
            }
            UIManager:show(idle_dialog)
        end,
        separator = true,
    })

    -- Connection status (checkbox toggle)
    table.insert(items, {
        text_func = function()
            local mode = self:getServerMode()
            local status
            if shared_state.server_running then
                if mode == "remote" then
                    if shared_state.relay_connected then
                        status = _("Connected")
                    elseif shared_state.relay_running then
                        status = _("Connecting…")
                    else
                        status = _("Offline")
                    end
                else
                    status = _("Local")
                end
            else
                status = _("Stopped")
            end
            return T(_("· Status: %1 ·"), status)
        end,
        help_text = _("Tap to connect or disconnect."),
        checked_func = function()
            return shared_state.server_running
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            if not shared_state.server_running then
                shared_state.suppress_first_registration_dialog = true
                self:startServer()
            else
                self:stopServer()
            end
            self:refreshSettingsMenu(touchmenu_instance)
        end,
        separator = true,
    })

    -- Server Mode as radio buttons (local first)
    table.insert(items, {
        text = _("Local network only"),
        help_text = _("Run MCP server on local network only. Clients must be on the same WiFi network."),
        checked_func = function()
            return self:getServerMode() == "local"
        end,
        radio = true,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            -- If server is running, restart with new mode. It stops in the
            -- mode it was started in (offline memory says goodbye to the relay)
            local was_running = shared_state.server_running
            if was_running then
                self:stopServer()
            end
            self:setServerMode("local")
            if was_running then
                self:startServer()
            end
            self:refreshSettingsMenu(touchmenu_instance)
        end,
    })

    table.insert(items, {
        text = _("Remote (via cloud relay)"),
        help_text = _(
            "Connect via cloud relay for access from anywhere (Claude Desktop, Claude Mobile, etc.) without complex network setup."),
        checked_func = function()
            return self:getServerMode() == "remote"
        end,
        radio = true,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            -- If server is running, restart with new mode. It stops in the
            -- mode it was started in (offline memory says goodbye to the relay)
            local was_running = shared_state.server_running
            if was_running then
                self:stopServer()
            end
            self:setServerMode("remote")
            if was_running then
                self:startServer()
            end
            self:refreshSettingsMenu(touchmenu_instance)
        end,
        separator = true,
    })

    local mode = self:getServerMode()
    if mode == "remote" then
        -- Cloud Relay Settings (only in remote mode)
        table.insert(items, {
            text_func = function()
                local relay_url = G_reader_settings:readSetting("mcp_relay_url", DEFAULT_RELAY_URL)
                -- Show just the domain name
                local domain = relay_url:match("://([^/]+)")
                return T(_("Relay server: %1"), domain or relay_url)
            end,
            help_text = _("The cloud relay server URL. Change this only if you're running your own relay."),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local relay_url = G_reader_settings:readSetting("mcp_relay_url", DEFAULT_RELAY_URL)
                local input_dialog
                input_dialog = InputDialog:new {
                    title = _("Cloud relay server URL"),
                    input = relay_url,
                    input_hint = DEFAULT_RELAY_URL,
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(input_dialog)
                                end,
                            },
                            {
                                text = _("Reset"),
                                callback = function()
                                    input_dialog:setInputText(DEFAULT_RELAY_URL)
                                end,
                            },
                            {
                                text = _("Save"),
                                is_enter_default = true,
                                callback = function()
                                    local new_url = input_dialog:getInputText()
                                    if new_url and new_url ~= "" then
                                        local old_url = G_reader_settings:readSetting("mcp_relay_url", DEFAULT_RELAY_URL)
                                        if new_url ~= old_url then
                                            -- A copy saved on the old relay must not be left behind
                                            MCPMemory:forget()
                                            G_reader_settings:delSetting("mcp_memory_limits")
                                        end
                                        G_reader_settings:saveSetting("mcp_relay_url", new_url)
                                        shared_state.relay:setRelayUrl(new_url)
                                        -- Restart server if running in remote mode and URL changed
                                        if shared_state.relay_running and new_url ~= old_url then
                                            self:stopServer()
                                            self:startServer()
                                        end
                                    end
                                    UIManager:close(input_dialog)
                                    if touchmenu_instance then
                                        self:refreshSettingsMenu(touchmenu_instance)
                                    end
                                end,
                            },
                        },
                    },
                }
                UIManager:show(input_dialog)
                input_dialog:onShowKeyboard()
            end,
        })

        table.insert(items, {
            text_func = function()
                local device_id = self:ensureRelayDeviceId()
                return T(_("Device ID: %1"), device_id)
            end,
            help_text = _("Your unique device identifier. Reset to get new credentials."),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local device_id = G_reader_settings:readSetting("mcp_relay_device_id")
                local message = device_id
                    and
                    T(
                        _(
                            "Current device ID:\n%1\n\nDo you want to reset it? This will generate new credentials and change your relay URL."),
                        device_id)
                    or _("No device ID set yet. It will be generated when you first connect to the cloud relay.")

                local ConfirmBox = require("ui/widget/confirmbox")
                local mcp_self = self
                UIManager:show(ConfirmBox:new {
                    text = message,
                    ok_text = _("Reset"),
                    ok_callback = function()
                        -- A copy saved under the old ID is deleted with the
                        -- old credentials (now, or when next online)
                        MCPMemory:forget()
                        -- Clear all credentials
                        G_reader_settings:delSetting("mcp_relay_device_id")
                        G_reader_settings:delSetting("mcp_relay_passcode")
                        G_reader_settings:delSetting("mcp_relay_passcode_hash")
                        G_reader_settings:delSetting("mcp_relay_device_secret")
                        shared_state.relay:setDeviceId(nil)
                        shared_state.relay:setPasscode(nil)
                        shared_state.relay:setPasscodeHash(nil)
                        shared_state.relay:setDeviceSecret(nil)
                        shared_state.relay_warnings_shown = nil
                        -- Restart server if running in remote mode
                        if shared_state.relay_running then
                            mcp_self:stopServer()
                            mcp_self:startServer()
                            UIManager:show(Notification:new {
                                text = _("Server restarting with new credentials"),
                                timeout = 3,
                            })
                        else
                            UIManager:show(Notification:new {
                                text = _("New credentials will be generated on next connect"),
                                timeout = 3,
                            })
                        end
                        if touchmenu_instance then
                            self:refreshSettingsMenu(touchmenu_instance)
                        end
                    end,
                })
            end,
        })

        local relay_connected = function()
            return shared_state.relay_running and shared_state.relay_connected
        end

        table.insert(items, {
            text = _("Connect an AI app"),
            help_text_func = function()
                if shared_state.relay and shared_state.relay.pairing_codes_supported then
                    return _("Shows a one-time 6-digit code. Add the relay URL as a connector in your AI app (Claude, Gemini, …) and enter the code when it asks you to sign in.")
                end
                return _("Shows the device ID and passcode to enter when your AI app asks you to sign in. This relay doesn't support one-time codes, so they keep working until you reset the device ID.")
            end,
            enabled_func = relay_connected,
            keep_menu_open = true,
            callback = function()
                self:showPairingCode()
            end,
        })

        table.insert(items, {
            text = _("Connected apps"),
            help_text = _("AI apps that can read your books through the relay. Tap one to disconnect it."),
            enabled_func = function()
                return relay_connected() and shared_state.relay.pairing_codes_supported
            end,
            keep_menu_open = true,
            callback = function()
                self:showConnectedApps()
            end,
            separator = not (shared_state.relay and shared_state.relay.pairing_codes_supported),
        })

        -- The permanent passcode only matters for relays without pairing codes
        if shared_state.relay and shared_state.relay.pairing_codes_supported then
            items[#items].separator = true
        else
        table.insert(items, {
            text_func = function()
                local passcode = G_reader_settings:readSetting("mcp_relay_passcode")
                if passcode then
                    return T(_("Passcode: %1"), passcode)
                end
                return _("Passcode: (not registered yet)")
            end,
            help_text = _("Your passcode for MCP client authentication. Stored on this device; view it anytime."),
            enabled_func = function()
                local passcode = G_reader_settings:readSetting("mcp_relay_passcode")
                return passcode ~= nil
            end,
            keep_menu_open = true,
            callback = function()
                local passcode = G_reader_settings:readSetting("mcp_relay_passcode")
                local device_id = G_reader_settings:readSetting("mcp_relay_device_id")
                local relay_url = G_reader_settings:readSetting("mcp_relay_url", DEFAULT_RELAY_URL)
                local public_url = relay_url .. "/mcp"
                local token_endpoint = relay_url .. "/oauth/token"

                if passcode and device_id then
                    self:showFirstRegistrationInfo(device_id, passcode, public_url, token_endpoint)
                end
            end,
            separator = true,
        })
        end
    end

    -- Offline memory: only where the relay offers it (or it is already on)
    if mode == "remote" and (MCPMemory:getLimits() or MCPMemory:isOn()) then
        table.insert(items, {
            text_func = function()
                return MCPMemory:isOn() and _("Offline memory: on") or _("Offline memory: off")
            end,
            help_text = _("Lets connected AI apps answer questions about your book while the reader is asleep or away, from a copy saved on the relay. Off unless you turn it on."),
            sub_item_table_func = function()
                return self:buildMemoryMenu()
            end,
            separator = true,
        })
    end

    table.insert(items, {
        text = _("About MCP server"),
        keep_menu_open = true,
        callback = function()
            self:showAbout()
        end,
    })

    return items
end

-- "5 min ago", for the offline memory status line
local function agoText(timestamp)
    local seconds = math.max(0, os.time() - timestamp)
    if seconds < 90 then
        return _("just now")
    elseif seconds < 3600 then
        return T(_("%1 min ago"), math.floor(seconds / 60 + 0.5))
    elseif seconds < 36 * 3600 then
        return T(_("%1 h ago"), math.floor(seconds / 3600 + 0.5))
    end
    return T(_("%1 days ago"), math.floor(seconds / 86400 + 0.5))
end

-- One line on what is saved on the relay right now
function MCP:memoryStatusText()
    local status = MCPMemory:getStatus()
    if status and status.result == "delete_pending" then
        return _("The saved copy is deleted when the reader is next online")
    end
    if not MCPMemory:isOn() then
        return _("Nothing is saved")
    end
    if not MCPMemory:getLimits() then
        return _("This relay doesn't offer offline memory")
    end
    if not status then
        return _("Nothing saved yet")
    end
    if status.result == "stored" and status.saved_at then
        return T(_("Saved %1 (page %2)"), agoText(status.saved_at), status.page or "?")
    elseif status.result == "no_apps" then
        return _("Nothing saved yet: connect an AI app first")
    elseif status.result == "error" and status.message then
        return T(_("Not saved: %1"), status.message)
    end
    return _("Nothing saved yet")
end

-- The offline memory sub-menu
function MCP:buildMemoryMenu()
    local Snapshot = require("mcp_snapshot")
    local items = {}

    table.insert(items, {
        text_func = function()
            return self:memoryStatusText()
        end,
        enabled_func = function()
            return false
        end,
        separator = true,
    })

    -- Turning it on, or adding the page text, asks first and says what is sent where
    local function choose(scope, touchmenu_instance)
        local function apply()
            MCPMemory:setScope(scope)
            self:refreshSettingsMenu(touchmenu_instance)
        end
        -- No question when nothing more than before will be sent: turning
        -- it off, keeping the choice, or dropping the page text
        local current = MCPMemory:getScope()
        if scope == nil or scope == current or (scope == "position" and current == "pages") then
            apply()
            return
        end
        local what = scope == "pages"
            and T(_("the title and author of the book you're reading, your place in it, its table of contents, your highlights and notes, and the text of the pages around your place (%1 before, %2 after)"),
                Snapshot.PAGES_BEFORE, Snapshot.PAGES_AFTER)
            or _("the title and author of the book you're reading, your place in it, its table of contents, and your highlights and notes")
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new {
            text = T(_("%1\n\nYour reader will send the relay %2. Connected AI apps can then answer from that copy while the reader is asleep or away.\n\nThe copy is stored encrypted, and opening it takes one of your connected AI apps. It is replaced as you read and deleted %3 days after its last update. Choose Off to delete it."),
                current and _("Also save the text of the pages around your place?") or _("Save a copy for when the reader is offline?"),
                what, MCPMemory:getRetentionDays()),
            ok_text = current and _("Save pages") or _("Turn on"),
            ok_callback = apply,
        })
    end

    table.insert(items, {
        text = _("Off"),
        help_text = _("Nothing is saved on the relay. Choosing this deletes a copy saved earlier."),
        radio = true,
        checked_func = function()
            return MCPMemory:getScope() == nil
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            choose(nil, touchmenu_instance)
        end,
    })
    table.insert(items, {
        text = _("Save my place, highlights and notes"),
        help_text = _("Saves the book's title and author, where you are, the table of contents, and your highlights and notes. No text of the book itself."),
        radio = true,
        checked_func = function()
            return MCPMemory:getScope() == "position"
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            choose("position", touchmenu_instance)
        end,
    })
    table.insert(items, {
        text = _("Also save the pages around my place"),
        help_text = T(_("Also saves the text of the page you're on, %1 pages before it and %2 after, so AI apps can discuss what you just read."),
            Snapshot.PAGES_BEFORE, Snapshot.PAGES_AFTER),
        radio = true,
        checked_func = function()
            return MCPMemory:getScope() == "pages"
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            choose("pages", touchmenu_instance)
        end,
        separator = true,
    })

    -- How long the relay keeps a copy that is no longer updated
    local retention_items = {}
    local limits = MCPMemory:getLimits()
    local max_days = limits and limits.maxRetentionDays or MCPMemory.DEFAULT_RETENTION_DAYS
    for _i, days in ipairs(MCPMemory.RETENTION_CHOICES) do
        if days <= max_days then
            table.insert(retention_items, {
                text = days == 1 and _("1 day") or T(_("%1 days"), days),
                radio = true,
                checked_func = function()
                    return MCPMemory:getRetentionDays() == days
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    MCPMemory:setRetentionDays(days)
                    if touchmenu_instance then
                        touchmenu_instance:updateItems()
                    end
                end,
            })
        end
    end
    table.insert(items, {
        text_func = function()
            local days = MCPMemory:getRetentionDays()
            return days == 1 and _("Keep the copy for: 1 day") or T(_("Keep the copy for: %1 days"), days)
        end,
        help_text = _("The relay deletes the saved copy this long after its last update, for example when you stop reading the book or turn WiFi off for good."),
        enabled_func = function()
            return MCPMemory:isOn()
        end,
        sub_item_table = retention_items,
    })

    return items
end

function MCP:startServer()
    if shared_state.server_running then
        -- Already running, nothing to do
        return
    end

    -- Check if WiFi is on and connected
    if NetworkMgr:isWifiOn() and NetworkMgr:isConnected() then
        -- Already connected, start directly
        self:doStartServer()
        return
    end

    -- WiFi is off or not connected - turn it on and wait for connection
    logger.info("MCP: WiFi not connected, turning it on...")
    NetworkMgr:turnOnWifiAndWaitForConnection(function()
        logger.info("MCP: WiFi connected, continuing server start")
        self:doStartServer()
    end)
end

-- Internal function to actually start the server (called after WiFi is ready)
function MCP:doStartServer()
    -- Double-check network is available
    if not NetworkMgr:isConnected() then
        UIManager:show(Notification:new {
            text = _("Failed to start: network not available"),
            timeout = 3,
        })
        return
    end

    -- Update UI reference for resources and tools
    shared_state.resources:setUI(self.ui)
    shared_state.tools:setUI(self.ui)

    local mode = self:getServerMode()

    if mode == "remote" then
        -- Remote mode: only start cloud relay (no local server needed)
        self:startRelay(true)
    else
        -- Local mode: start local HTTP server only
        self:startLocalServer(false)
    end
end

-- Start the local HTTP server
-- @param silent boolean: if true, don't show notification (used when relay will show it)
-- @return boolean: true if started successfully
function MCP:startLocalServer(silent)
    -- Start HTTP server
    local port = 8788

    -- On Kindle devices, open firewall port
    if Device:isKindle() then
        logger.info("MCP: Opening firewall port on Kindle")
        os.execute(string.format("%s %s %s",
            "iptables -A INPUT -p tcp --dport", port,
            "-m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT"))
        os.execute(string.format("%s %s %s",
            "iptables -A OUTPUT -p tcp --sport", port,
            "-m conntrack --ctstate ESTABLISHED -j ACCEPT"))
    end

    local success = shared_state.server:start(port, function(request)
        -- Update last interaction time on each request
        shared_state.last_interaction_time = os.time()
        -- Cancel any pending warning
        self:cancelIdleWarning()
        return shared_state.protocol:handleRequest(request)
    end)

    if not success then
        UIManager:show(Notification:new {
            text = _("Failed to start MCP server"),
            timeout = 3,
        })
        return false
    end

    shared_state.server_running = true
    shared_state.local_http_running = true
    MCPZenOS.refresh()
    shared_state.last_interaction_time = os.time()

    -- Start polling for requests
    self:schedulePoll()

    -- Start idle timeout checking
    self:scheduleIdleCheck()

    -- Start resource change checking
    self:scheduleResourceCheck()

    -- Note: Local mode doesn't currently support server-initiated notifications
    -- as HTTP is request/response only. Notifications would require SSE or WebSocket.
    -- For now, resource changes are tracked but notifications are only sent in remote mode.

    -- Show notification only if not in silent mode
    if not silent then
        local ip = shared_state.server:getLocalIP()
        UIManager:show(Notification:new {
            text = T(_("MCP server started (local): %1:%2"), ip, port),
            timeout = 4,
        })
    end

    logger.info("MCP Server started on port", port)
    return true
end

function MCP:stopServer()
    if not shared_state.server_running then
        return
    end

    -- Stop relay if running (remote mode)
    if shared_state.relay_running then
        -- Offline memory: save what changed and tell the relay the reader is
        -- going (a short wait, and only if it is turned on)
        if not shared_state.relay.halted then
            MCPMemory:leave(true)
        end
        self:stopRelay(true) -- silent mode
    end

    -- Stop local HTTP server if running (local mode)
    if shared_state.local_http_running then
        -- Stop polling
        if shared_state.poll_task then
            UIManager:unschedule(shared_state.poll_task)
            shared_state.poll_task = nil
        end

        -- Stop server
        shared_state.server:stop()
        shared_state.local_http_running = false

        -- On Kindle devices, close firewall port
        local port = shared_state.server.port
        if Device:isKindle() then
            logger.info("MCP: Closing firewall port on Kindle")
            os.execute(string.format("%s %s %s",
                "iptables -D INPUT -p tcp --dport", port,
                "-m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT"))
            os.execute(string.format("%s %s %s",
                "iptables -D OUTPUT -p tcp --sport", port,
                "-m conntrack --ctstate ESTABLISHED -j ACCEPT"))
        end
    end

    -- Mark MCP server as stopped
    shared_state.server_running = false


    -- Stop idle checking
    self:cancelIdleCheck()
    self:cancelIdleWarning()
    self:cancelResourceCheck()
    shared_state.last_interaction_time = nil

    MCPZenOS.refresh()

    UIManager:show(Notification:new {
        text = _("MCP server stopped"),
        timeout = 2,
    })

    logger.info("MCP Server stopped")
end

function MCP:schedulePoll()
    if not shared_state.local_http_running then
        return
    end

    shared_state.poll_task = function()
        -- Poll for incoming requests
        shared_state.server:pollOnce()

        -- Schedule next poll (poll more frequently for better responsiveness)
        if shared_state.local_http_running then
            UIManager:scheduleIn(0.05, shared_state.poll_task)
        end
    end

    UIManager:scheduleIn(0.05, shared_state.poll_task)
end

-- Schedule periodic resource change checking (for subscriptions)
function MCP:scheduleResourceCheck()
    -- Cancel any existing resource check
    self:cancelResourceCheck()

    if not shared_state.server_running then
        return
    end

    local check_interval = 1 -- Check every second

    shared_state.resource_check_task = function()
        if not shared_state.server_running then
            return
        end

        -- Only check if there are subscriptions
        if shared_state.resources and shared_state.resources:hasSubscriptions() then
            shared_state.resources:checkForChanges()
        end

        -- Schedule next check
        UIManager:scheduleIn(check_interval, shared_state.resource_check_task)
    end

    UIManager:scheduleIn(check_interval, shared_state.resource_check_task)
end

function MCP:cancelResourceCheck()
    if shared_state.resource_check_task then
        UIManager:unschedule(shared_state.resource_check_task)
        shared_state.resource_check_task = nil
    end
end

-- Cloud Relay management
-- @param show_notification boolean: if true, show startup notification
function MCP:startRelay(show_notification)
    if shared_state.relay_running then
        return true
    end

    logger.info("MCP: Starting cloud relay")

    -- Set up the request handler to forward to the MCP protocol handler
    shared_state.relay:setRequestHandler(function(request)
        -- Update last interaction time for idle timeout
        shared_state.last_interaction_time = os.time()
        self:cancelIdleWarning()
        return shared_state.protocol:handleRequest(request)
    end)

    local success, device_id = shared_state.relay:start()
    if success and shared_state.relay.halted then
        -- Stopped during start (onFatalError already told the user why).
        -- The shared flags were never set, so stop the relay client here;
        -- otherwise the next start would find it "already running".
        shared_state.relay:stop()
        return false
    end
    if success then
        shared_state.server_running = true
        shared_state.relay_running = true
        MCPZenOS.refresh()
        shared_state.last_interaction_time = os.time()

        -- Start idle timeout checking
        self:scheduleIdleCheck()

        -- Start resource change checking
        self:scheduleResourceCheck()

        if show_notification then
            UIManager:show(Notification:new {
                text = _("MCP server started (☁ remote)"),
                timeout = 4,
            })
        end
        return true
    else
        UIManager:show(Notification:new {
            text = _("Failed to start MCP server (relay error)"),
            timeout = 3,
        })
        return false
    end
end

-- @param silent boolean: if true, don't show notification
function MCP:stopRelay(silent)
    if not shared_state.relay_running then
        return
    end

    logger.info("MCP: Stopping cloud relay")

    -- Stop polling
    if shared_state.relay_poll_task then
        UIManager:unschedule(shared_state.relay_poll_task)
        shared_state.relay_poll_task = nil
    end

    shared_state.relay:stop()
    shared_state.relay_running = false
    shared_state.relay_connected = false
    shared_state.relay_url = nil

    -- Only show notification if not silent
    if not silent then
        UIManager:show(Notification:new {
            text = _("Cloud relay stopped"),
            timeout = 2,
        })
    end
end

-- Show server details dialog with connection info, QR code (for remote mode), and action buttons
function MCP:showServerDetails()
    local mode = self:getServerMode()

    if not shared_state.server_running then
        UIManager:show(InfoMessage:new {
            text = _("MCP Server is not running.\n\nUse the MCP server toggle in the Tools menu to start it."),
        })
        return
    end

    local mcp_self = self
    local url
    local title
    local is_remote = mode == "remote"

    if is_remote then
        if shared_state.relay_connected and shared_state.relay_url then
            url = shared_state.relay_url
            title = _("MCP Server (☁ Remote)")
        elseif shared_state.relay_running then
            -- Still connecting
            UIManager:show(InfoMessage:new {
                text = _("Cloud relay is connecting...\n\nDevice ID: ") .. (shared_state.relay:getDeviceId() or _("generating...")) ..
                    _("\n\nPlease wait for the connection to be established."),
            })
            return
        else
            UIManager:show(InfoMessage:new {
                text = _("Cloud relay not connected.\n\nCheck your network connection and try restarting the server."),
            })
            return
        end
    else
        local ip = shared_state.server:getLocalIP()
        local port = shared_state.server.port
        url = "http://" .. ip .. ":" .. port
        title = _("MCP Server (Local)")
    end

    -- Create the dialog content
    local dialog_content = VerticalGroup:new { align = "center" }

    -- Add URL text
    local url_widget = TextBoxWidget:new {
        text = url,
        width = Screen:getWidth() * 0.75,
        face = Font:getFace("cfont", 18),
        alignment = "center",
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = url_widget:getSize().h },
        url_widget,
    })

    local pairing = is_remote and shared_state.relay.pairing_codes_supported

    -- Add device credentials for remote mode (relays without pairing codes)
    if is_remote and not pairing then
        local device_id = shared_state.relay:getDeviceId()
        local passcode = G_reader_settings:readSetting("mcp_relay_passcode")

        if device_id then
            table.insert(dialog_content, VerticalSpan:new { width = Size.padding.default })

            local device_label = TextWidget:new {
                text = _("Device ID:"),
                face = Font:getFace("cfont", 14),
            }
            table.insert(dialog_content, CenterContainer:new {
                dimen = { w = Screen:getWidth() * 0.8, h = device_label:getSize().h },
                device_label,
            })

            local device_widget = TextWidget:new {
                text = device_id,
                face = Font:getFace("cfont", 20),
                bold = true,
            }
            table.insert(dialog_content, CenterContainer:new {
                dimen = { w = Screen:getWidth() * 0.8, h = device_widget:getSize().h },
                device_widget,
            })
        end

        if passcode then
            table.insert(dialog_content, VerticalSpan:new { width = Size.padding.default })

            local passcode_label = TextWidget:new {
                text = _("Passcode:"),
                face = Font:getFace("cfont", 14),
            }
            table.insert(dialog_content, CenterContainer:new {
                dimen = { w = Screen:getWidth() * 0.8, h = passcode_label:getSize().h },
                passcode_label,
            })

            local passcode_widget = TextWidget:new {
                text = passcode,
                face = Font:getFace("cfont", 24),
                bold = true,
            }
            table.insert(dialog_content, CenterContainer:new {
                dimen = { w = Screen:getWidth() * 0.8, h = passcode_widget:getSize().h },
                passcode_widget,
            })
        end
    end

    local details_dialog
    local buttons = {}
    if pairing then
        table.insert(buttons, {
            {
                text = _("Connect an AI app"),
                callback = function()
                    UIManager:close(details_dialog)
                    mcp_self:showPairingCode()
                end,
            },
            {
                text = _("Connected apps"),
                callback = function()
                    UIManager:close(details_dialog)
                    mcp_self:showConnectedApps()
                end,
            },
        })
    end
    table.insert(buttons, {
        {
            text = _("Setup Instructions"),
            callback = function()
                UIManager:close(details_dialog)
                mcp_self:showSetupInstructions()
            end,
        },
    })
    table.insert(buttons, {
        {
            text = _("Close"),
            callback = function()
                UIManager:close(details_dialog)
            end,
        },
    })

    details_dialog = ButtonDialog:new {
        title = title,
        width_factor = 0.9,
        buttons = buttons,
    }

    -- Add the details content to the dialog
    details_dialog:addWidget(dialog_content)

    UIManager:show(details_dialog)
end

-- Show setup instructions for MCP clients
function MCP:showSetupInstructions()
    local mode = self:getServerMode()
    local instructions

    if mode == "remote" and shared_state.relay_url then
        local url = shared_state.relay_url
        if shared_state.relay.pairing_codes_supported then
            instructions = T(_("To connect an AI app:\n\n" ..
                "1. In the app, add a custom connector with this URL:\n   %1\n" ..
                "   Claude: Settings → Connectors → Add custom connector\n" ..
                "   Gemini: Settings → Developer mode → Create new\n" ..
                "2. When it asks you to sign in, open MCP server → Connect an AI app here and enter the 6-digit code.\n" ..
                "3. Start chatting about your book."), url)
        else
            local passcode = G_reader_settings:readSetting("mcp_relay_passcode")
            instructions = T(_("To connect an AI app:\n\n" ..
                "1. In the app, add a custom connector with this URL:\n   %1\n" ..
                "2. When it asks you to sign in, enter:\n" ..
                "   • Device ID: %2\n" ..
                "   • Passcode: %3\n" ..
                "3. Start chatting about your book."), url,
                shared_state.relay:getDeviceId() or "?", passcode or "?")
        end
    else
        local ip = shared_state.server:getLocalIP()
        local port = shared_state.server.port
        local url = "http://" .. ip .. ":" .. port
        instructions = _("To connect an MCP client:\n\n" ..
            "1. Ensure your device is on the same WiFi network\n" ..
            "2. Configure your MCP client with URL:\n   ") .. url .. _("\n" ..
            "3. Connect and start chatting!\n\n" ..
            "Note: Local mode requires devices to be on the same network. " ..
            "For remote access, switch to Remote (cloud relay) mode in settings.")
    end

    UIManager:show(InfoMessage:new {
        text = instructions,
    })
end

-- Format a 6-digit pairing code for reading off the screen: "482 913"
local function formatPairingCode(code)
    code = tostring(code or "")
    if #code == 6 then
        return code:sub(1, 3) .. " " .. code:sub(4)
    end
    return code
end

-- Show a one-time pairing code for connecting an AI app.
-- Older relays without pairing codes get the device ID and passcode instead.
function MCP:showPairingCode()
    local mcp_self = self
    local relay = shared_state.relay
    if not (relay and shared_state.relay_running and shared_state.relay_connected) then
        UIManager:show(InfoMessage:new {
            text = _("Start the MCP server with the cloud relay first, then try again."),
        })
        return
    end
    if not relay.pairing_codes_supported then
        local passcode = G_reader_settings:readSetting("mcp_relay_passcode")
        local relay_url = G_reader_settings:readSetting("mcp_relay_url", DEFAULT_RELAY_URL)
        if passcode then
            self:showFirstRegistrationInfo(relay:getDeviceId(), passcode, relay:getPublicUrl() or (relay_url .. "/mcp"),
                relay_url .. "/oauth/token")
        else
            UIManager:show(InfoMessage:new {
                text = _("This relay doesn't support pairing codes. Reset the device ID to get new credentials."),
            })
        end
        return
    end

    -- A second tap while a request is out would mint a code that replaces
    -- the one about to be shown
    if shared_state.pairing_code_requesting then
        return
    end
    shared_state.pairing_code_requesting = true
    local waiting = InfoMessage:new { text = _("Getting a pairing code…") }
    UIManager:show(waiting)
    relay:requestPairingCode(function(ok, data)
        shared_state.pairing_code_requesting = false
        UIManager:close(waiting)
        if not ok then
            UIManager:show(InfoMessage:new {
                text = T(_("Couldn't get a pairing code:\n%1"), tostring(data)),
            })
            return
        end

        local width = Screen:getWidth() * 0.8
        local content = VerticalGroup:new { align = "center" }
        local function add(widget)
            table.insert(content, CenterContainer:new {
                dimen = { w = width, h = widget:getSize().h },
                widget,
            })
        end

        add(TextBoxWidget:new {
            text = _("In your AI app, add a custom connector with this URL:"),
            width = Screen:getWidth() * 0.75,
            face = Font:getFace("cfont", 16),
            alignment = "center",
        })
        table.insert(content, VerticalSpan:new { width = Size.padding.small })
        add(TextBoxWidget:new {
            text = data.relayUrl or relay:getPublicUrl() or "",
            width = Screen:getWidth() * 0.75,
            face = Font:getFace("cfont", 18),
            bold = true,
            alignment = "center",
        })
        table.insert(content, VerticalSpan:new { width = Size.padding.large })
        add(TextBoxWidget:new {
            text = _("When it asks you to sign in, enter this code:"),
            width = Screen:getWidth() * 0.75,
            face = Font:getFace("cfont", 16),
            alignment = "center",
        })
        table.insert(content, VerticalSpan:new { width = Size.padding.small })
        add(TextWidget:new {
            text = formatPairingCode(data.code),
            face = Font:getFace("cfont", 48),
            bold = true,
        })
        table.insert(content, VerticalSpan:new { width = Size.padding.small })
        local minutes = math.max(1, math.floor((tonumber(data.expiresIn) or 600) / 60))
        add(TextBoxWidget:new {
            text = T(_("Works once, for %1 minutes."), minutes),
            width = Screen:getWidth() * 0.75,
            face = Font:getFace("cfont", 14),
            alignment = "center",
        })

        local dialog
        dialog = ButtonDialog:new {
            title = _("Connect an AI app"),
            width_factor = 0.9,
            tap_close_callback = function()
                shared_state.pairing_dialog = nil
            end,
            buttons = {
                {
                    {
                        text = _("New code"),
                        callback = function()
                            shared_state.pairing_dialog = nil
                            UIManager:close(dialog)
                            mcp_self:showPairingCode()
                        end,
                    },
                    {
                        text = _("Done"),
                        callback = function()
                            shared_state.pairing_dialog = nil
                            UIManager:close(dialog)
                        end,
                    },
                },
            },
        }
        dialog:addWidget(content)
        if shared_state.pairing_dialog then
            UIManager:close(shared_state.pairing_dialog)
        end
        shared_state.pairing_dialog = dialog
        UIManager:show(dialog)
    end)
end

-- List the AI apps connected through the relay, with a way to disconnect each
function MCP:showConnectedApps()
    local mcp_self = self
    local relay = shared_state.relay
    if not (relay and shared_state.relay_running and shared_state.relay_connected) then
        UIManager:show(InfoMessage:new {
            text = _("Start the MCP server with the cloud relay first, then try again."),
        })
        return
    end

    local waiting = InfoMessage:new { text = _("Loading connected apps…") }
    UIManager:show(waiting)
    relay:listConnectedApps(function(ok, data)
        UIManager:close(waiting)
        if not ok then
            UIManager:show(InfoMessage:new {
                text = T(_("Couldn't load connected apps:\n%1"), tostring(data)),
            })
            return
        end
        local apps = type(data.apps) == "table" and data.apps or {}
        if #apps == 0 then
            UIManager:show(InfoMessage:new {
                text = _("No AI apps are connected yet.\n\nUse \"Connect an AI app\" to add one."),
            })
            return
        end

        local dialog
        local buttons = {}
        for _i, app in ipairs(apps) do
            local name = tostring(app.name or _("Unknown app"))
            local when = tonumber(app.connectedAt)
            local label = when and T(_("%1 · since %2"), name, os.date("%Y-%m-%d", when)) or name
            table.insert(buttons, {
                {
                    text = label,
                    callback = function()
                        local ConfirmBox = require("ui/widget/confirmbox")
                        UIManager:show(ConfirmBox:new {
                            text = T(_("Disconnect %1?\n\nIt will lose access to your books until you connect it again."), name),
                            ok_text = _("Disconnect"),
                            ok_callback = function()
                                UIManager:close(dialog)
                                relay:disconnectApp(app.id, function(done, err)
                                    if done then
                                        UIManager:show(Notification:new {
                                            text = T(_("Disconnected %1"), name),
                                            timeout = 3,
                                        })
                                        mcp_self:showConnectedApps()
                                    else
                                        UIManager:show(InfoMessage:new {
                                            text = T(_("Couldn't disconnect %1:\n%2"), name, tostring(err)),
                                        })
                                    end
                                end)
                            end,
                        })
                    end,
                },
            })
        end
        table.insert(buttons, {
            {
                text = _("Close"),
                callback = function()
                    UIManager:close(dialog)
                end,
            },
        })
        dialog = ButtonDialog:new {
            title = _("Connected apps (tap to disconnect)"),
            width_factor = 0.9,
            buttons = buttons,
        }
        UIManager:show(dialog)
    end)
end

-- Show first registration info with credentials
-- Called only when a device gets a new passcode (first time registration)
function MCP:showFirstRegistrationInfo(device_id, passcode, public_url, token_endpoint)
    local mcp_self = self

    -- Create the dialog content
    local dialog_content = VerticalGroup:new { align = "center" }

    -- Title text
    local title_widget = TextWidget:new {
        text = _("Device Registered!"),
        face = Font:getFace("cfont", 24),
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = title_widget:getSize().h },
        title_widget,
    })
    table.insert(dialog_content, VerticalSpan:new { width = Size.padding.large })

    -- Connection URL
    local url_label = TextWidget:new {
        text = _("Relay URL:"),
        face = Font:getFace("cfont", 16),
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = url_label:getSize().h },
        url_label,
    })

    local url_widget = TextBoxWidget:new {
        text = public_url,
        width = Screen:getWidth() * 0.75,
        face = Font:getFace("cfont", 16),
        alignment = "center",
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = url_widget:getSize().h },
        url_widget,
    })
    table.insert(dialog_content, VerticalSpan:new { width = Size.padding.default })

    -- Device ID
    local device_label = TextWidget:new {
        text = _("Device ID:"),
        face = Font:getFace("cfont", 16),
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = device_label:getSize().h },
        device_label,
    })

    local device_widget = TextWidget:new {
        text = device_id,
        face = Font:getFace("cfont", 22),
        bold = true,
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = device_widget:getSize().h },
        device_widget,
    })
    table.insert(dialog_content, VerticalSpan:new { width = Size.padding.default })

    -- Passcode display (large and prominent)
    local passcode_label = TextWidget:new {
        text = _("Passcode:"),
        face = Font:getFace("cfont", 16),
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = passcode_label:getSize().h },
        passcode_label,
    })

    local passcode_widget = TextWidget:new {
        text = passcode,
        face = Font:getFace("cfont", 36),
        bold = true,
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = passcode_widget:getSize().h },
        passcode_widget,
    })
    table.insert(dialog_content, VerticalSpan:new { width = Size.padding.default })

    -- Warning text
    local warning_widget = TextBoxWidget:new {
        text = _("Use these credentials to authenticate your AI assistant"),
        width = Screen:getWidth() * 0.75,
        face = Font:getFace("cfont", 14),
        alignment = "center",
    }
    table.insert(dialog_content, CenterContainer:new {
        dimen = { w = Screen:getWidth() * 0.8, h = warning_widget:getSize().h },
        warning_widget,
    })

    -- Create the dialog with buttons
    local details_dialog
    details_dialog = ButtonDialog:new {
        title = _("MCP Server Setup"),
        width_factor = 0.9,
        buttons = {
            {
                {
                    text = _("Show Setup Instructions"),
                    callback = function()
                        UIManager:close(details_dialog)
                        mcp_self:showSetupInstructions()
                    end,
                },
            },
            {
                {
                    text = _("Got it"),
                    callback = function()
                        UIManager:close(details_dialog)
                    end,
                },
            },
        },
    }

    -- Add the content to the dialog
    details_dialog:addWidget(dialog_content)

    UIManager:show(details_dialog)
end

-- Idle timeout management
function MCP:scheduleIdleCheck()
    -- Cancel any existing idle check
    self:cancelIdleCheck()

    local timeout_minutes = G_reader_settings:readSetting("mcp_server_idle_timeout_minutes", DEFAULT_IDLE_TIMEOUT_MINUTES)
    if timeout_minutes <= 0 or not shared_state.server_running then
        return -- Idle timeout disabled or server not running
    end

    local timeout_seconds = timeout_minutes * 60
    local check_interval = math.min(30, timeout_seconds / 4) -- Check at least every 30 seconds

    shared_state.idle_check_task = function()
        if not shared_state.server_running or not shared_state.last_interaction_time then
            return
        end

        local idle_time = os.time() - shared_state.last_interaction_time
        local time_until_stop = timeout_seconds - idle_time

        if time_until_stop <= 0 then
            -- Time's up, stop the server
            logger.info("MCP: Stopping server due to idle timeout")
            self:stopServer()
        elseif time_until_stop <= IDLE_WARNING_SECONDS and not shared_state.idle_warning_widget then
            -- Show warning notification
            self:showIdleWarning(time_until_stop)
            -- Schedule final check for when timeout expires
            UIManager:scheduleIn(time_until_stop + 1, shared_state.idle_check_task)
        else
            -- Schedule next check
            local next_check = math.min(check_interval, time_until_stop - IDLE_WARNING_SECONDS + 1)
            UIManager:scheduleIn(next_check, shared_state.idle_check_task)
        end
    end

    UIManager:scheduleIn(check_interval, shared_state.idle_check_task)
end

function MCP:cancelIdleCheck()
    if shared_state.idle_check_task then
        UIManager:unschedule(shared_state.idle_check_task)
        shared_state.idle_check_task = nil
    end
end

function MCP:showIdleWarning(seconds_remaining)
    -- Create a notification that can be tapped to keep the server alive
    shared_state.idle_warning_widget = Notification:new {
        text = _("MCP will be stopped (tap to keep alive)"),
        timeout = seconds_remaining,
        toast = false, -- Not a toast, so it captures the tap event
    }

    -- Override the tap handler to reset the idle timer
    local original_onTapClose = shared_state.idle_warning_widget.onTapClose
    shared_state.idle_warning_widget.onTapClose = function(widget)
        -- Reset the interaction time
        shared_state.last_interaction_time = os.time()
        logger.info("MCP: Idle timeout reset by user tap")

        -- Show confirmation
        UIManager:show(Notification:new {
            text = _("MCP server kept alive"),
            timeout = 2,
        })

        -- Reschedule idle checking
        self:scheduleIdleCheck()

        -- Close the warning widget
        shared_state.idle_warning_widget = nil
        if original_onTapClose then
            return original_onTapClose(widget)
        else
            UIManager:close(widget)
            return true
        end
    end

    UIManager:show(shared_state.idle_warning_widget)
end

function MCP:cancelIdleWarning()
    if shared_state.idle_warning_widget then
        UIManager:close(shared_state.idle_warning_widget)
        shared_state.idle_warning_widget = nil
    end
end

-- Auto-start handler
function MCP:onReaderReady()
    MCPMemory:onBookOpened()
    if G_reader_settings:isTrue("mcp_server_autostart") and not shared_state.server_running then
        -- Small delay to let the UI settle
        UIManager:scheduleIn(1, function()
            if NetworkMgr:isNetworkInfoAvailable() then
                logger.info("MCP: Auto-starting server")
                self:startServer()
            else
                logger.info("MCP: Auto-start skipped, network not available")
            end
        end)
    end
end

function MCP:showStatus()
    -- Redirect to the new details popup
    self:showServerDetails()
end

function MCP:showAbout()
    local about_text = _([[MCP Server Plugin

This plugin provides a Model Context Protocol (MCP) server that allows AI assistants to interact with your books.

Features:
• Access book content and metadata
• Search within books
• Navigate to specific pages
• Get table of contents
• Reading statistics

To use:
1. Start the MCP server
2. Connect your AI assistant (e.g., Claude Desktop) to the displayed URL
3. Chat about your book!

Version: 1.0.0
Protocol: MCP 2025-03-26]])

    UIManager:show(InfoMessage:new {
        text = about_text,
    })
end

-- Offline memory: things that change what a saved copy would hold
function MCP:onPageUpdate()
    MCPMemory:markChanged()
end

function MCP:onPosUpdate()
    MCPMemory:markChanged()
end

function MCP:onAnnotationsModified()
    MCPMemory:annotationsChanged()
end

function MCP:onDocumentRerendered()
    MCPMemory:layoutChanged()
end

-- Offline memory: a chance to save what changed while the reader was offline
function MCP:onNetworkConnected()
    MCPMemory:onNetworkAvailable()
end

function MCP:onResume()
    MCPMemory:onNetworkAvailable()
end

-- WiFi is being turned off from KOReader (it is still up for a moment):
-- save where the user is while that is possible
function MCP:onNetworkDisconnecting()
    MCPMemory:leave(shared_state.server_running)
end

function MCP:onCloseDocument()
    -- Offline memory: save where the user stopped
    MCPMemory:onBookClosing()
    -- Update UI reference when document changes
    -- The server keeps running, but tools/resources need the new UI
    if shared_state.server_running then
        logger.info("MCP: Document closed, UI reference will be updated on next init")
    end
end

function MCP:onSuspend()
    -- Stop server when device suspends to save battery
    if shared_state.server_running then
        self:stopServer()
    else
        -- Offline memory also works with the server off: save where the
        -- user stopped before the reader sleeps
        MCPMemory:leave(false)
    end
end

function MCP:onCloseWidget()
    -- Don't stop the server when widget closes (UI changes)
    -- Just log for debugging
    logger.dbg("MCP: onCloseWidget, server_running:", shared_state.server_running)
end

return MCP
