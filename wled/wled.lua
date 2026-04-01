local pluginName = select(1, ...)
local componentName = select(2, ...)
local signalTable = select(3, ...)
local my_handle = select(4, ...)

local json = require("json")
local http = require("http")
local ltn12 = require("ltn12")
local HOST_OS = string.lower(tostring(HostOS() or ""))
local IS_WINDOWS = string.find(HOST_OS, "windows", 1, true) ~= nil
local PATH_SEP = IS_WINDOWS and "\\" or "/"

local function join_path(base, leaf)
    return tostring(base) .. PATH_SEP .. tostring(leaf)
end

local function file_exists(path)
    return FileExists(path) == true
end

local function detect_plugin_dir()
    local candidates = {
        join_path(GetPath(Enums.PathType.Library), "datapools/plugins/wled"),
        join_path(GetPath(Enums.PathType.PluginLibrary), "wled"),
    }

    for _, candidate in ipairs(candidates) do
        if file_exists(join_path(candidate, "wled_bridge.py")) then
            return candidate
        end
    end

    return candidates[1]
end

local PLUGIN_DIR = detect_plugin_dir()
local CONFIG_PATH = join_path(PLUGIN_DIR, "wled_config.json")
local BRIDGE_PATH = join_path(PLUGIN_DIR, "wled_bridge.py")
local DEBUG_LOG_PATH = join_path(PLUGIN_DIR, "wled_debug.log")
local SERVER_LOG_PATH = join_path(PLUGIN_DIR, "wled_bridge_server.log")

local function ensure_plugin_dir()
    CreateDirectoryRecursive(PLUGIN_DIR)
end

local function read_file(path)
    local handle = io.open(path, "r")
    if not handle then
        return nil
    end
    local content = handle:read("*a")
    handle:close()
    return content
end

local function write_file(path, content)
    local handle = assert(io.open(path, "w"))
    handle:write(content)
    handle:close()
end

local function append_debug_log(message)
    ensure_plugin_dir()
    local handle = io.open(DEBUG_LOG_PATH, "a")
    if not handle then
        return
    end
    handle:write(os.date("%Y-%m-%d %H:%M:%S") .. " | " .. tostring(message) .. "\n")
    handle:close()
end

local function load_config()
    ensure_plugin_dir()
    if not file_exists(CONFIG_PATH) then
        return {
            settings = {
                python = IS_WINDOWS and "python" or "python3",
                timeout_ms = 3000,
                server_host = "127.0.0.1",
                server_port = 9124,
            },
            devices = {},
            active_device = nil,
        }
    end
    local content = read_file(CONFIG_PATH)
    if not content or content == "" then
        return {
            settings = {
                python = IS_WINDOWS and "python" or "python3",
                timeout_ms = 3000,
                server_host = "127.0.0.1",
                server_port = 9124,
            },
            devices = {},
            active_device = nil,
        }
    end
    local ok, data = pcall(json.decode, content)
    if not ok or type(data) ~= "table" then
        ErrEcho("WLED: invalid config JSON, resetting defaults")
        return {
            settings = {
                python = IS_WINDOWS and "python" or "python3",
                timeout_ms = 3000,
                server_host = "127.0.0.1",
                server_port = 9124,
            },
            devices = {},
            active_device = nil,
        }
    end
    data.settings = data.settings or {}
    if not data.settings.python or data.settings.python == "" then
        data.settings.python = IS_WINDOWS and "python" or "python3"
    end
    if not data.settings.timeout_ms or tonumber(data.settings.timeout_ms) == nil then
        data.settings.timeout_ms = 3000
    end
    if not data.settings.server_host or data.settings.server_host == "" then
        data.settings.server_host = "127.0.0.1"
    end
    if not data.settings.server_port or tonumber(data.settings.server_port) == nil then
        data.settings.server_port = 9124
    end
    data.devices = data.devices or {}
    return data
end

local function save_config(data)
    ensure_plugin_dir()
    write_file(CONFIG_PATH, json.encode(data))
end

local function shell_quote(value)
    local text = tostring(value or "")
    if IS_WINDOWS then
        text = string.gsub(text, "\"", "\"\"")
        return "\"" .. text .. "\""
    end
    text = string.gsub(text, "'", "'\"'\"'")
    return "'" .. text .. "'"
end

local function server_python_candidates()
    local config = load_config()
    local python_path = tostring(config.settings.python or (IS_WINDOWS and "python" or "python3"))
    local candidates = {}
    if IS_WINDOWS then
        local pythonw_path = string.gsub(python_path, "python%.exe$", "pythonw.exe")
        if pythonw_path ~= python_path and file_exists(pythonw_path) then
            table.insert(candidates, pythonw_path)
        end
    end
    table.insert(candidates, python_path)
    return candidates
end

local function show_message(title, message)
    MessageBox({
        title = title,
        message = message,
        commands = {
            { value = 1, name = "Ok" },
        },
    })
end

local function show_error(message)
    ErrEcho("WLED: " .. tostring(message))
    show_message("WLED Error", tostring(message))
end

local function show_success(message)
    Printf("WLED: " .. tostring(message))
end

local function parse_cli_string(input)
    local tokens = {}
    local buffer = {}
    local quote = nil
    local i = 1
    local len = string.len(input or "")

    while i <= len do
        local ch = string.sub(input, i, i)
        if quote then
            if ch == quote then
                quote = nil
            else
                table.insert(buffer, ch)
            end
        else
            if ch == "'" or ch == "\"" then
                quote = ch
            elseif ch == " " or ch == "\t" or ch == "\n" then
                if #buffer > 0 then
                    table.insert(tokens, table.concat(buffer))
                    buffer = {}
                end
            else
                table.insert(buffer, ch)
            end
        end
        i = i + 1
    end

    if #buffer > 0 then
        table.insert(tokens, table.concat(buffer))
    end

    local command = tokens[1]
    local params = {}
    for index = 2, #tokens do
        local token = tokens[index]
        local key, value = string.match(token, "^([^=]+)=(.*)$")
        if key then
            params[key] = value
        else
            params["arg" .. tostring(index - 1)] = token
        end
    end
    return command, params
end

local function run_shell_command(command, is_async)
    if IS_WINDOWS then
        if is_async then
            local wrapped = "cmd /c start \"\" /b cmd /c " .. shell_quote(command)
            append_debug_log("shell async windows: " .. wrapped)
            os.execute(wrapped)
        else
            local wrapped = "cmd /c " .. shell_quote(command)
            append_debug_log("shell sync windows: " .. wrapped)
            os.execute(wrapped)
        end
        return
    end

    if is_async then
        local wrapped = "(" .. command .. ") >/dev/null 2>&1 &"
        append_debug_log("shell async: " .. wrapped)
        os.execute(wrapped)
    else
        append_debug_log("shell sync: " .. command)
        os.execute(command)
    end
end

local function run_server_start_command(command, mode)
    if IS_WINDOWS then
        if mode == "direct" then
            append_debug_log("shell server-start windows direct: " .. command)
            os.execute(command)
            return
        end
        if mode == "cmd" then
            local wrapped = "cmd /c " .. shell_quote(command)
            append_debug_log("shell server-start windows cmd: " .. wrapped)
            os.execute(wrapped)
            return
        end
        if mode == "start" then
            local wrapped = "cmd /c start \"\" /b cmd /c " .. shell_quote(command)
            append_debug_log("shell server-start windows start: " .. wrapped)
            os.execute(wrapped)
            return
        end
    end
    run_shell_command(command, false)
end

local function get_server_settings()
    local config = load_config()
    return tostring(config.settings.server_host or "127.0.0.1"), tonumber(config.settings.server_port) or 9124
end

local function build_server_url(path)
    local host, port = get_server_settings()
    return "http://" .. host .. ":" .. tostring(port) .. path
end

local function build_server_start_command(python_path)
    local config = load_config()
    local server_host = tostring(config.settings.server_host or "127.0.0.1")
    local server_port = tostring(config.settings.server_port or 9124)
    return shell_quote(python_path)
        .. " "
        .. shell_quote(BRIDGE_PATH)
        .. " --config "
        .. shell_quote(CONFIG_PATH)
        .. " spawn-server --host "
        .. shell_quote(server_host)
        .. " --port "
        .. shell_quote(server_port)
        .. " --log-path "
        .. shell_quote(SERVER_LOG_PATH)
end

local function http_json_request(method, path, payload, timeout)
    local body = payload and json.encode(payload) or ""
    local response_chunks = {}
    local headers = {
        ["Accept"] = "application/json",
    }
    local source = nil
    if method ~= "GET" then
        headers["Content-type"] = "application/json"
        headers["Content-length"] = tostring(string.len(body))
        source = ltn12.source.string(body)
    end

    local old_timeout = http.TIMEOUT
    http.TIMEOUT = timeout or 1
    local ok, req_ok, code = pcall(http.request, {
        url = build_server_url(path),
        method = method,
        headers = headers,
        source = source,
        sink = ltn12.sink.table(response_chunks),
    })
    http.TIMEOUT = old_timeout

    if not ok then
        return { ok = false, message = tostring(req_ok) }
    end

    local status_code = tonumber(code) or 0
    local raw = table.concat(response_chunks)
    if not req_ok and raw == "" then
        return { ok = false, message = "Server request failed", status_code = status_code }
    end
    if raw == "" then
        return { ok = false, message = "Server returned empty response", status_code = status_code }
    end

    local ok_json, response_payload = pcall(json.decode, raw)
    if not ok_json or type(response_payload) ~= "table" then
        return { ok = false, message = raw, status_code = status_code }
    end

    response_payload.status_code = status_code
    return response_payload
end

local function sleep_short(seconds)
    pcall(coroutine.yield, seconds)
end

local function server_is_healthy(timeout)
    local payload = http_json_request("GET", "/health", nil, timeout or 0.15)
    return payload and payload.ok == true
end

local function ensure_server_running()
    if server_is_healthy(0.15) then
        return true
    end

    local candidates = server_python_candidates()
    local candidate_count = #candidates
    local start_modes = IS_WINDOWS and { "direct", "cmd", "start" } or { "direct" }
    for index, python_path in ipairs(candidates) do
        local command = build_server_start_command(python_path)
        for mode_index, mode in ipairs(start_modes) do
            append_debug_log("start server via " .. python_path .. " using " .. mode .. ": " .. command)
            run_server_start_command(command, mode)

            local attempts = 12
            if index == candidate_count and mode_index == #start_modes then
                attempts = 35
            end
            for _ = 1, attempts do
                sleep_short(0.1)
                if server_is_healthy(0.2) then
                    return true
                end
            end
        end
    end

    return false
end

local function dispatch_request(command, request, timeout, mode_label)
    append_debug_log("http " .. mode_label .. " dispatch: " .. json.encode(request))
    local payload = http_json_request("POST", "/dispatch", request, timeout)
    local status_code = tonumber(payload and payload.status_code) or 0
    if status_code ~= 0 then
        return payload
    end

    append_debug_log("http " .. mode_label .. " dispatch failed before health check: " .. tostring(payload and payload.message or "unknown error"))
    if not ensure_server_running() then
        return { ok = false, message = "WLED server failed to start" }
    end

    append_debug_log("http " .. mode_label .. " dispatch retry: " .. json.encode(request))
    return http_json_request("POST", "/dispatch", request, timeout)
end

local function request_timeout_for(command)
    if command == "list" or command == "status" or command == "choices" or command == "import-devices" or command == "add-device" or command == "remove-device" or command == "select" then
        return 3
    end
    return 0.5
end

local function make_request(command, options)
    local request = { command = command }
    for _, entry in ipairs(options or {}) do
        local key = string.gsub(entry.flag, "^%-%-", "")
        request[key] = entry.value
    end
    return request
end

local function helper_call(command, options)
    local request = make_request(command, options)
    return dispatch_request(command, request, request_timeout_for(command), "sync")
end

local function helper_call_async(command, options)
    local request = make_request(command, options)
    return dispatch_request(command, request, 0.5, "async")
end

local function require_devices()
    local payload = helper_call("list")
    if not payload.ok then
        return nil, payload.message
    end
    if not payload.devices or #payload.devices == 0 then
        return nil, "No devices configured yet"
    end
    return payload.devices, payload.active_device
end

local function choose_target(display_handle, title, allow_all)
    local devices, active_or_err = require_devices()
    if not devices then
        return nil, active_or_err
    end

    local items = {}
    local lookup = {}
    if allow_all then
        table.insert(items, "All configured devices")
        lookup["All configured devices"] = "*"
    end

    for _, device in ipairs(devices) do
        local label = device.name
        if device.name == active_or_err then
            label = label .. " [active]"
        end
        if device.segment ~= nil then
            label = label .. " [seg " .. tostring(device.segment) .. "]"
        end
        table.insert(items, label)
        lookup[label] = device
    end

    local _, selected = PopupInput({
        title = title or "Select Device",
        caller = display_handle,
        items = items,
    })

    if not selected or selected == "" then
        return nil, "Canceled"
    end
    return lookup[selected]
end

local function set_python_path()
    local config = load_config()
    local current = config.settings.python or (IS_WINDOWS and "python" or "python3")
    local value = TextInput("Python executable path", current)
    if not value or value == "" then
        return
    end
    config.settings.python = value
    save_config(config)
    show_success("Saved Python path: " .. value)
end

local function import_devices_ui()
    local path = TextInput("Path to device JSON", "~/wled_devices.json")
    if not path or path == "" then
        return
    end
    local payload = helper_call("import-devices", {
        { flag = "--path", value = path },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function add_device_ui()
    local name = TextInput("Device name", "")
    if not name or name == "" then
        return
    end

    local host = TextInput("Hostname or IP", "")
    if not host or host == "" then
        return
    end

    local segment = TextInput("Default segment (optional)", "")

    local options = {
        { flag = "--name", value = name },
        { flag = "--host", value = host },
    }
    if segment and segment ~= "" then
        table.insert(options, { flag = "--segment", value = segment })
    end

    local payload = helper_call("add-device", options)
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function remove_device_ui(display_handle)
    local device, err = choose_target(display_handle, "Remove Device", false)
    if not device then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local payload = helper_call("remove-device", {
        { flag = "--device", value = device.name },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function select_device_ui(display_handle)
    local device, err = choose_target(display_handle, "Active Device", false)
    if not device then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end
    local payload = helper_call("select", {
        { flag = "--device", value = device.name },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function list_devices_ui()
    local payload = helper_call("list")
    if not payload.ok then
        show_error(payload.message)
        return
    end

    local lines = {}
    for _, device in ipairs(payload.devices or {}) do
        local prefix = (device.name == payload.active_device) and "* " or "  "
        local line = prefix .. device.name .. " | " .. device.host
        if device.segment ~= nil then
            line = line .. " | seg " .. tostring(device.segment)
        end
        table.insert(lines, line)
    end
    if #lines == 0 then
        table.insert(lines, "No devices configured")
    end
    show_message("WLED Devices", table.concat(lines, "\n"))
end

local function show_status_payload(title, payload)
    local summary = payload.summary or {}
    local primary = summary.primary_color
    local primary_text = "unknown"
    if type(primary) == "table" and #primary >= 3 then
        primary_text = table.concat(primary, ", ")
    end
    local function value_or_unknown(value)
        if value == nil then
            return "unknown"
        end
        return tostring(value)
    end

    local lines = {
        "Configured device: " .. value_or_unknown((payload.device or {}).name),
        "WLED name: " .. value_or_unknown(summary.device_name),
        "Host: " .. value_or_unknown((payload.device or {}).host),
        "Version: " .. value_or_unknown(summary.version),
        "On: " .. value_or_unknown(summary.on),
        "Brightness: " .. value_or_unknown(summary.brightness),
        "Preset: " .. value_or_unknown(summary.preset),
        "Playlist: " .. value_or_unknown(summary.playlist),
        "Segment: " .. value_or_unknown(summary.segment_id),
        "Segment on: " .. value_or_unknown(summary.segment_on),
        "Segment brightness: " .. value_or_unknown(summary.segment_brightness),
        "Effect: " .. value_or_unknown(summary.effect_name or summary.effect_id),
        "Palette: " .. value_or_unknown(summary.palette_name or summary.palette_id),
        "Speed: " .. value_or_unknown(summary.speed),
        "Intensity: " .. value_or_unknown(summary.intensity),
        "Primary color: " .. primary_text,
    }
    show_message(title, table.concat(lines, "\n"))
end

local function status_ui(display_handle)
    local device, err = choose_target(display_handle, "Status Device", false)
    if not device then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end
    local payload = helper_call("status", {
        { flag = "--device", value = device.name },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_status_payload("WLED Status", payload)
end

local function onoff_ui(display_handle, command_name)
    local target, err = choose_target(
        display_handle,
        command_name == "on" and "Turn On" or command_name == "off" and "Turn Off" or "Toggle",
        true
    )
    if not target then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local selector = target == "*" and "*" or target.name
    local payload = helper_call_async(command_name, {
        { flag = "--device", value = selector },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function brightness_ui(display_handle)
    local target, err = choose_target(display_handle, "Brightness Target", true)
    if not target then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local result = MessageBox({
        title = "Set Brightness",
        message = "Brightness is 0-255. Transition is in 100ms steps and optional.",
        commands = {
            { value = 1, name = "Apply" },
            { value = 0, name = "Cancel" },
        },
        inputs = {
            { name = "Value", value = "255", whiteFilter = "0123456789" },
            { name = "Transition", value = "", whiteFilter = "0123456789" },
            { name = "Segment", value = "", whiteFilter = "0123456789" },
        },
    })
    if result.success ~= true or result.result == 0 then
        return
    end

    local options = {
        { flag = "--device", value = target == "*" and "*" or target.name },
        { flag = "--value", value = result.inputs["Value"] or "255" },
    }
    if result.inputs["Transition"] and result.inputs["Transition"] ~= "" then
        table.insert(options, { flag = "--transition", value = result.inputs["Transition"] })
    end
    if result.inputs["Segment"] and result.inputs["Segment"] ~= "" then
        table.insert(options, { flag = "--segment", value = result.inputs["Segment"] })
    end

    local payload = helper_call_async("brightness", options)
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function rgb_ui(display_handle)
    local target, err = choose_target(display_handle, "RGB Target", true)
    if not target then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local result = MessageBox({
        title = "Set RGB",
        message = "RGBW values are 0-255. Transition is optional.",
        commands = {
            { value = 1, name = "Apply" },
            { value = 0, name = "Cancel" },
        },
        inputs = {
            { name = "R", value = "255", whiteFilter = "0123456789" },
            { name = "G", value = "255", whiteFilter = "0123456789" },
            { name = "B", value = "255", whiteFilter = "0123456789" },
            { name = "W", value = "0", whiteFilter = "0123456789" },
            { name = "Transition", value = "", whiteFilter = "0123456789" },
            { name = "Segment", value = "", whiteFilter = "0123456789" },
        },
    })
    if result.success ~= true or result.result == 0 then
        return
    end

    local options = {
        { flag = "--device", value = target == "*" and "*" or target.name },
        { flag = "--r", value = result.inputs["R"] or "0" },
        { flag = "--g", value = result.inputs["G"] or "0" },
        { flag = "--b", value = result.inputs["B"] or "0" },
        { flag = "--w", value = result.inputs["W"] or "0" },
    }
    if result.inputs["Transition"] and result.inputs["Transition"] ~= "" then
        table.insert(options, { flag = "--transition", value = result.inputs["Transition"] })
    end
    if result.inputs["Segment"] and result.inputs["Segment"] ~= "" then
        table.insert(options, { flag = "--segment", value = result.inputs["Segment"] })
    end

    local payload = helper_call_async("rgb", options)
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function preset_ui(display_handle)
    local target, err = choose_target(display_handle, "Preset Target", true)
    if not target then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local preset_id = TextInput("Preset ID", "1")
    if not preset_id or preset_id == "" then
        return
    end

    local payload = helper_call_async("preset", {
        { flag = "--device", value = target == "*" and "*" or target.name },
        { flag = "--id", value = preset_id },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function show_choices_ui(display_handle)
    local device, err = choose_target(display_handle, "Effect/Palette Device", false)
    if not device then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local payload = helper_call("choices", {
        { flag = "--device", value = device.name },
    })
    if not payload.ok then
        show_error(payload.message)
        return
    end

    local effect_lines = {}
    for _, effect in ipairs(payload.effects or {}) do
        table.insert(effect_lines, tostring(effect.id) .. ": " .. effect.name)
    end
    local palette_lines = {}
    for _, palette in ipairs(payload.palettes or {}) do
        table.insert(palette_lines, tostring(palette.id) .. ": " .. palette.name)
    end
    show_message(
        "WLED Choices",
        "Effects:\n"
            .. table.concat(effect_lines, "\n")
            .. "\n\nPalettes:\n"
            .. table.concat(palette_lines, "\n")
    )
end

local function effect_ui(display_handle)
    local device, err = choose_target(display_handle, "Effect Device", false)
    if not device then
        if err ~= "Canceled" then
            show_error(err)
        end
        return
    end

    local choices = helper_call("choices", {
        { flag = "--device", value = device.name },
    })
    if not choices.ok then
        show_error(choices.message)
        return
    end

    local effect_items = {}
    for _, effect in ipairs(choices.effects or {}) do
        table.insert(effect_items, effect.name)
    end
    local _, selected_effect = PopupInput({
        title = "Select Effect",
        caller = display_handle,
        items = effect_items,
    })
    if not selected_effect or selected_effect == "" then
        return
    end

    local palette_items = { "Keep current palette" }
    for _, palette in ipairs(choices.palettes or {}) do
        table.insert(palette_items, palette.name)
    end
    local _, selected_palette = PopupInput({
        title = "Select Palette",
        caller = display_handle,
        items = palette_items,
    })
    if not selected_palette or selected_palette == "" then
        return
    end

    local result = MessageBox({
        title = "Effect Options",
        message = "Speed and intensity are optional values from 0-255.",
        commands = {
            { value = 1, name = "Apply" },
            { value = 0, name = "Cancel" },
        },
        inputs = {
            { name = "Speed", value = "", whiteFilter = "0123456789" },
            { name = "Intensity", value = "", whiteFilter = "0123456789" },
            { name = "Segment", value = "", whiteFilter = "0123456789" },
        },
    })
    if result.success ~= true or result.result == 0 then
        return
    end

    local options = {
        { flag = "--device", value = device.name },
        { flag = "--effect", value = selected_effect },
    }
    if selected_palette ~= "Keep current palette" then
        table.insert(options, { flag = "--palette", value = selected_palette })
    end
    if result.inputs["Speed"] and result.inputs["Speed"] ~= "" then
        table.insert(options, { flag = "--speed", value = result.inputs["Speed"] })
    end
    if result.inputs["Intensity"] and result.inputs["Intensity"] ~= "" then
        table.insert(options, { flag = "--intensity", value = result.inputs["Intensity"] })
    end
    if result.inputs["Segment"] and result.inputs["Segment"] ~= "" then
        table.insert(options, { flag = "--segment", value = result.inputs["Segment"] })
    end

    local payload = helper_call_async("effect", options)
    if not payload.ok then
        show_error(payload.message)
        return
    end
    show_success(payload.message)
end

local function show_help()
    local text = [[Interactive actions:
- Add or import WLED devices
- Select the active device
- Turn devices on/off or toggle
- Set brightness, RGBW, presets, and effects
- Inspect effect/palette IDs and current device status

Command-line examples:
Plugin "WLED" "list"
Plugin "WLED" "add_device name='Stage Strip' host='192.168.1.60' segment=0"
Plugin "WLED" "import_devices path='/Users/me/wled_devices.json'"
Plugin "WLED" "select device='Stage Strip'"
Plugin "WLED" "on"
Plugin "WLED" "off device='*'"
Plugin "WLED" "toggle device='Stage Strip'"
Plugin "WLED" "brightness device='Stage Strip' value=128 transition=4"
Plugin "WLED" "rgb device='Stage Strip' r=255 g=80 b=0 w=0 segment=0"
Plugin "WLED" "preset device='Stage Strip' id=5"
Plugin "WLED" "effect device='Stage Strip' effect='Rainbow' palette='Default' speed=180 intensity=140"
Plugin "WLED" "status device='Stage Strip'"
Plugin "WLED" "set_python path='/opt/homebrew/bin/python3'"]]
    show_message("WLED Help", text)
end

local function handle_cli(display_handle, arguments)
    local command, params = parse_cli_string(arguments or "")
    if not command or command == "" then
        return false
    end

    if command == "help" then
        show_help()
        return true
    end
    if command == "set_python" then
        local path = params.path
        if not path or path == "" then
            show_error("Missing path=...")
            return true
        end
        local config = load_config()
        config.settings.python = path
        save_config(config)
        show_success("Saved Python path: " .. path)
        return true
    end
    if command == "list" then
        list_devices_ui()
        return true
    end
    if command == "import_devices" then
        if not params.path or params.path == "" then
            show_error("Missing path=...")
            return true
        end
        local payload = helper_call("import-devices", {
            { flag = "--path", value = params.path },
        })
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "add_device" then
        local options = {
            { flag = "--name", value = params.name or "" },
            { flag = "--host", value = params.host or params.ip or params.url or "" },
        }
        if params.segment and params.segment ~= "" then
            table.insert(options, { flag = "--segment", value = params.segment })
        end
        local payload = helper_call("add-device", options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "remove" or command == "remove_device" then
        local selector = params.device or params.name or params.host
        if not selector or selector == "" then
            show_error("Missing device=...")
            return true
        end
        local payload = helper_call("remove-device", {
            { flag = "--device", value = selector },
        })
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "select" then
        local selector = params.device or params.name or params.host
        if not selector or selector == "" then
            show_error("Missing device=...")
            return true
        end
        local payload = helper_call("select", {
            { flag = "--device", value = selector },
        })
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "choices" then
        local options = {}
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, { flag = "--device", value = selector })
        end
        local payload = helper_call("choices", options)
        if not payload.ok then
            show_error(payload.message)
        else
            local effect_count = payload.effects and #payload.effects or 0
            local palette_count = payload.palettes and #payload.palettes or 0
            show_message(
                "WLED Choices",
                "Effects: " .. tostring(effect_count) .. "\nPalettes: " .. tostring(palette_count)
            )
        end
        return true
    end
    if command == "status" then
        local options = {}
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, { flag = "--device", value = selector })
        end
        if params.segment and params.segment ~= "" then
            table.insert(options, { flag = "--segment", value = params.segment })
        end
        local payload = helper_call("status", options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_status_payload("WLED Status", payload)
        end
        return true
    end
    if command == "on" or command == "off" or command == "toggle" then
        local options = {}
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, { flag = "--device", value = selector })
        end
        local payload = helper_call_async(command, options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "brightness" then
        if not params.value or params.value == "" then
            show_error("Missing value=...")
            return true
        end
        local options = {
            { flag = "--value", value = params.value },
        }
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, 1, { flag = "--device", value = selector })
        end
        if params.segment and params.segment ~= "" then
            table.insert(options, { flag = "--segment", value = params.segment })
        end
        if params.transition and params.transition ~= "" then
            table.insert(options, { flag = "--transition", value = params.transition })
        end
        local payload = helper_call_async("brightness", options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "rgb" then
        local options = {
            { flag = "--r", value = params.r or "" },
            { flag = "--g", value = params.g or "" },
            { flag = "--b", value = params.b or "" },
            { flag = "--w", value = params.w or "0" },
        }
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, 1, { flag = "--device", value = selector })
        end
        if params.segment and params.segment ~= "" then
            table.insert(options, { flag = "--segment", value = params.segment })
        end
        if params.transition and params.transition ~= "" then
            table.insert(options, { flag = "--transition", value = params.transition })
        end
        local payload = helper_call_async("rgb", options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "preset" then
        if not params.id or params.id == "" then
            show_error("Missing id=...")
            return true
        end
        local options = {
            { flag = "--id", value = params.id },
        }
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, 1, { flag = "--device", value = selector })
        end
        local payload = helper_call_async("preset", options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end
    if command == "effect" then
        if not params.effect or params.effect == "" then
            show_error("Missing effect=...")
            return true
        end
        local options = {
            { flag = "--effect", value = params.effect },
        }
        local selector = params.device or params.name or params.host
        if selector and selector ~= "" then
            table.insert(options, 1, { flag = "--device", value = selector })
        end
        if params.palette and params.palette ~= "" then
            table.insert(options, { flag = "--palette", value = params.palette })
        end
        if params.speed and params.speed ~= "" then
            table.insert(options, { flag = "--speed", value = params.speed })
        end
        if params.intensity and params.intensity ~= "" then
            table.insert(options, { flag = "--intensity", value = params.intensity })
        end
        if params.segment and params.segment ~= "" then
            table.insert(options, { flag = "--segment", value = params.segment })
        end
        local payload = helper_call_async("effect", options)
        if not payload.ok then
            show_error(payload.message)
        else
            show_success(payload.message)
        end
        return true
    end

    show_error("Unknown command: " .. tostring(command))
    return true
end

local function interactive_menu(display_handle)
    local items = {
        "List devices",
        "Import devices JSON",
        "Add device",
        "Remove device",
        "Select active device",
        "Turn on",
        "Turn off",
        "Toggle",
        "Set brightness",
        "Set RGBW",
        "Apply preset",
        "Apply effect",
        "Show effects/palettes",
        "Show status",
        "Set Python path",
        "Help",
    }

    local _, selected = PopupInput({
        title = "WLED",
        caller = display_handle,
        items = items,
    })

    if not selected or selected == "" then
        return
    end

    if selected == "List devices" then
        list_devices_ui()
    elseif selected == "Import devices JSON" then
        import_devices_ui()
    elseif selected == "Add device" then
        add_device_ui()
    elseif selected == "Remove device" then
        remove_device_ui(display_handle)
    elseif selected == "Select active device" then
        select_device_ui(display_handle)
    elseif selected == "Turn on" then
        onoff_ui(display_handle, "on")
    elseif selected == "Turn off" then
        onoff_ui(display_handle, "off")
    elseif selected == "Toggle" then
        onoff_ui(display_handle, "toggle")
    elseif selected == "Set brightness" then
        brightness_ui(display_handle)
    elseif selected == "Set RGBW" then
        rgb_ui(display_handle)
    elseif selected == "Apply preset" then
        preset_ui(display_handle)
    elseif selected == "Apply effect" then
        effect_ui(display_handle)
    elseif selected == "Show effects/palettes" then
        show_choices_ui(display_handle)
    elseif selected == "Show status" then
        status_ui(display_handle)
    elseif selected == "Set Python path" then
        set_python_path()
    elseif selected == "Help" then
        show_help()
    end
end

local function main(display_handle, arguments)
    if not file_exists(BRIDGE_PATH) then
        show_error("Helper script not found at " .. BRIDGE_PATH)
        return
    end
    if arguments and arguments ~= "" then
        handle_cli(display_handle, arguments)
        return
    end
    interactive_menu(display_handle)
end

return main
