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
        if file_exists(join_path(candidate, "wled.lua")) then
            return candidate
        end
    end

    return candidates[1]
end

local PLUGIN_DIR = detect_plugin_dir()
local CONFIG_PATH = join_path(PLUGIN_DIR, "wled_config.json")
local DEBUG_LOG_PATH = join_path(PLUGIN_DIR, "wled_debug.log")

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

local function ok_payload(message, extra)
    local payload = extra or {}
    payload.ok = true
    payload.message = message
    return payload
end

local function error_payload(message, extra)
    local payload = extra or {}
    payload.ok = false
    payload.message = message
    return payload
end

local function trim(value)
    local text = tostring(value or "")
    text = string.gsub(text, "^%s+", "")
    text = string.gsub(text, "%s+$", "")
    return text
end

local function sort_devices(devices)
    table.sort(devices, function(left, right)
        return string.lower(left.name) < string.lower(right.name)
    end)
    return devices
end

local function normalize_segment(value)
    if value == nil or value == "" or value == "-1" or value == -1 then
        return nil
    end
    local segment = tonumber(value)
    if segment == nil then
        error("Segment must be a number")
    end
    if segment < 0 then
        error("Segment must be >= 0")
    end
    return math.floor(segment)
end

local function normalize_device(data)
    local host = trim(data.host or data.url or data.ip or data.address)
    if host == "" then
        return nil
    end
    local name = trim(data.name or data.label or host)
    if name == "" then
        return nil
    end
    local device = {
        name = name,
        host = host,
    }
    local segment = normalize_segment(data.segment or data.default_segment)
    if segment ~= nil then
        device.segment = segment
    end
    return device
end

local function dedupe_devices(devices)
    local merged = {}
    for _, device in ipairs(devices) do
        merged[string.lower(device.name)] = device
    end

    local deduped = {}
    for _, device in pairs(merged) do
        table.insert(deduped, device)
    end
    return sort_devices(deduped)
end

local function normalize_base_url(host)
    local text = trim(host)
    if text == "" then
        error("Device host is empty")
    end
    if not string.find(text, "://", 1, true) then
        text = "http://" .. text
    end
    while string.len(text) > 0 and string.sub(text, -1) == "/" do
        text = string.sub(text, 1, -2)
    end
    return text
end

local function endpoint_url(device, path)
    return normalize_base_url(device.host) .. path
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

local function http_json_request(method, url, payload, timeout)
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
        url = url,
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
        return nil, "Request failed"
    end
    if raw == "" then
        return nil, "Empty response"
    end

    local ok_json, response_payload = pcall(json.decode, raw)
    if not ok_json or type(response_payload) ~= "table" then
        return nil, "Non-JSON response: " .. tostring(raw)
    end

    if status_code < 200 or status_code >= 300 then
        return nil, "HTTP " .. tostring(status_code) .. " from " .. url
    end

    return response_payload
end

local function request_timeout_for(command)
    if command == "choices" or command == "status" then
        return 3
    end
    return 1.5
end

local function request_json(config, device, method, path, payload, timeout)
    local timeout_ms = tonumber(config.settings.timeout_ms) or 3000
    local timeout_seconds = timeout or math.max(timeout_ms / 1000.0, 0.2)
    local response_payload, err = http_json_request(method, endpoint_url(device, path), payload, timeout_seconds)
    if not response_payload then
        error("Unable to communicate with " .. device.name .. " at " .. device.host .. ": " .. tostring(err))
    end
    return response_payload
end

local function find_device(config, selector)
    local target = trim(selector or config.active_device)
    if target == "" then
        error("No active device is configured")
    end
    local wanted = string.lower(target)
    for _, device in ipairs(config.devices or {}) do
        if string.lower(device.name) == wanted or string.lower(device.host) == wanted then
            return device
        end
    end
    error("Device not found: " .. target)
end

local function resolve_devices(config, selector)
    local text = trim(selector)
    if text == "*" or string.lower(text) == "all" then
        if not config.devices or #config.devices == 0 then
            error("No devices are configured")
        end
        return config.devices
    end
    return { find_device(config, selector) }
end

local function selected_segment(device, override)
    if override ~= nil and override ~= "" then
        return normalize_segment(override)
    end
    return normalize_segment(device.segment)
end

local function target_segment(state, segment_id)
    local segments = state.seg or {}
    if type(segments) ~= "table" or #segments == 0 then
        return nil
    end
    if segment_id ~= nil then
        for _, segment in ipairs(segments) do
            if segment.id == segment_id then
                return segment
            end
        end
        error("Segment " .. tostring(segment_id) .. " was not found on the device")
    end
    local mainseg = state.mainseg
    if type(mainseg) == "number" then
        for _, segment in ipairs(segments) do
            if segment.id == mainseg then
                return segment
            end
        end
    end
    for _, segment in ipairs(segments) do
        if segment.sel == true then
            return segment
        end
    end
    return segments[1]
end

local function filtered_choices(names)
    local output = {}
    for index, item in ipairs(names or {}) do
        local name = tostring(item)
        if name ~= "RSVD" and name ~= "-" then
            table.insert(output, { id = index - 1, name = name })
        end
    end
    return output
end

local function resolve_choice_id(choices, value, label)
    local numeric = tonumber(value)
    if numeric ~= nil then
        return math.floor(numeric)
    end
    local text = trim(value)
    if text == "" then
        error("Missing " .. label)
    end
    local wanted = string.lower(text)
    for _, choice in ipairs(choices or {}) do
        if string.lower(choice.name) == wanted then
            return choice.id
        end
    end
    error("Unknown " .. label .. ": " .. text)
end

local function fetch_choices(config, device)
    local effects = request_json(config, device, "GET", "/json/eff", nil, 3)
    local palettes = request_json(config, device, "GET", "/json/pal", nil, 3)
    return filtered_choices(effects), filtered_choices(palettes)
end

local function apply_state(config, device, root_changes, segment_changes, segment_id)
    local payload = {}
    if root_changes then
        for key, value in pairs(root_changes) do
            payload[key] = value
        end
    end
    if segment_changes then
        local segment_payload = {}
        for key, value in pairs(segment_changes) do
            segment_payload[key] = value
        end
        if segment_id ~= nil then
            segment_payload.id = segment_id
        end
        payload.seg = { segment_payload }
    end
    if next(payload) == nil then
        error("No state changes were provided")
    end
    return request_json(config, device, "POST", "/json/state", payload, request_timeout_for("state"))
end

local function summarize_status(state, info, effects, palettes, segment_id)
    local segment = target_segment(state, segment_id)
    local fx_id = segment and segment.fx or nil
    local pal_id = segment and segment.pal or nil
    local effect_name = (type(fx_id) == "number" and effects[fx_id + 1]) or nil
    local palette_name = (type(pal_id) == "number" and palettes[pal_id + 1]) or nil
    local primary = nil
    if segment and type(segment.col) == "table" and type(segment.col[1]) == "table" then
        primary = segment.col[1]
    end
    return {
        device_name = info.name,
        version = info.ver,
        on = state.on,
        brightness = state.bri,
        preset = state.ps,
        playlist = state.pl,
        segment_id = segment and segment.id or nil,
        segment_on = segment and segment.on or nil,
        segment_brightness = segment and segment.bri or nil,
        effect_id = fx_id,
        effect_name = effect_name,
        palette_id = pal_id,
        palette_name = palette_name,
        speed = segment and segment.sx or nil,
        intensity = segment and segment.ix or nil,
        primary_color = primary,
    }
end

local function command_list(config)
    return ok_payload(
        tostring(#(config.devices or {})) .. " device(s) configured",
        { active_device = config.active_device, devices = config.devices or {} }
    )
end

local function command_import_devices(config_path, config, import_path)
    local raw = read_file(import_path)
    if not raw or raw == "" then
        return error_payload("Could not read " .. tostring(import_path))
    end
    local ok, payload = pcall(json.decode, raw)
    if not ok or type(payload) ~= "table" then
        return error_payload("Invalid JSON in " .. tostring(import_path))
    end

    local entries = payload.devices or payload
    local devices = {}
    for _, item in ipairs(entries) do
        if type(item) == "table" then
            local device = normalize_device(item)
            if device ~= nil then
                table.insert(devices, device)
            end
        end
    end
    if #devices == 0 then
        return error_payload("No WLED devices were found in " .. tostring(import_path))
    end

    config.devices = dedupe_devices(devices)
    if config.active_device == nil or config.active_device == "" then
        config.active_device = config.devices[1].name
    end
    save_config(config)
    return ok_payload(
        "Imported " .. tostring(#config.devices) .. " device(s) from " .. tostring(import_path),
        { active_device = config.active_device, devices = config.devices }
    )
end

local function command_add_device(config, name, host, segment)
    local device = normalize_device({ name = name, host = host, segment = segment })
    if device == nil then
        return error_payload("Unable to parse device details")
    end

    local devices = {}
    local wanted_name = string.lower(device.name)
    local wanted_host = string.lower(device.host)
    for _, entry in ipairs(config.devices or {}) do
        if string.lower(entry.name) ~= wanted_name and string.lower(entry.host) ~= wanted_host then
            table.insert(devices, entry)
        end
    end
    table.insert(devices, device)
    config.devices = dedupe_devices(devices)
    config.active_device = device.name
    save_config(config)
    return ok_payload("Saved device " .. device.name, { active_device = device.name, device = device })
end

local function command_remove_device(config, selector)
    local device = find_device(config, selector)
    local remaining = {}
    for _, entry in ipairs(config.devices or {}) do
        if entry.name ~= device.name then
            table.insert(remaining, entry)
        end
    end
    config.devices = remaining
    if config.active_device == device.name then
        config.active_device = (#remaining > 0) and remaining[1].name or nil
    end
    save_config(config)
    return ok_payload("Removed device " .. device.name, { active_device = config.active_device })
end

local function command_select(config, selector)
    local device = find_device(config, selector)
    config.active_device = device.name
    save_config(config)
    return ok_payload("Selected " .. device.name, { active_device = device.name, device = device })
end

local function command_choices(config, selector)
    local device = find_device(config, selector)
    local effects, palettes = fetch_choices(config, device)
    return ok_payload(
        "Fetched effects and palettes from " .. device.name,
        { device = device, effects = effects, palettes = palettes }
    )
end

local function command_status(config, selector, segment)
    local device = find_device(config, selector)
    local state = request_json(config, device, "GET", "/json/state", nil, 3)
    local info = request_json(config, device, "GET", "/json/info", nil, 3)
    local effects = request_json(config, device, "GET", "/json/eff", nil, 3)
    local palettes = request_json(config, device, "GET", "/json/pal", nil, 3)
    return ok_payload(
        "Fetched status for " .. device.name,
        {
            device = device,
            state = state,
            info = info,
            summary = summarize_status(state, info, effects or {}, palettes or {}, selected_segment(device, segment)),
        }
    )
end

local function command_onoff(config, selector, turn_on, toggle)
    local devices = resolve_devices(config, selector)
    local results = {}
    for _, device in ipairs(devices) do
        local root_changes = toggle and { on = "t" } or { on = turn_on }
        local result = apply_state(config, device, root_changes, nil, nil)
        table.insert(results, { device = device, result = result })
    end
    if toggle then
        return ok_payload("Toggled " .. tostring(#results) .. " device(s)", { results = results })
    end
    return ok_payload((turn_on and "Turned on " or "Turned off ") .. tostring(#results) .. " device(s)", { results = results })
end

local function command_brightness(config, selector, value, segment, transition)
    local brightness = tonumber(value)
    if brightness == nil or brightness < 0 or brightness > 255 then
        error("Brightness must be between 0 and 255")
    end
    local devices = resolve_devices(config, selector)
    local results = {}
    for _, device in ipairs(devices) do
        local seg_id = selected_segment(device, segment)
        local root_changes = {}
        if transition ~= nil and transition ~= "" then
            root_changes.tt = math.floor(tonumber(transition) or 0)
        end
        local result
        if seg_id == nil then
            root_changes.bri = math.floor(brightness)
            result = apply_state(config, device, root_changes, nil, nil)
        else
            result = apply_state(config, device, root_changes, { bri = math.floor(brightness) }, seg_id)
        end
        table.insert(results, { device = device, result = result, segment_id = seg_id })
    end
    return ok_payload("Set brightness on " .. tostring(#results) .. " device(s)", { results = results })
end

local function command_rgb(config, selector, r, g, b, w, segment, transition)
    local values = {
        r = tonumber(r),
        g = tonumber(g),
        b = tonumber(b),
        w = tonumber(w) or 0,
    }
    for label, value in pairs(values) do
        if value == nil or value < 0 or value > 255 then
            error(label .. " must be between 0 and 255")
        end
    end
    local devices = resolve_devices(config, selector)
    local results = {}
    local color = { math.floor(values.r), math.floor(values.g), math.floor(values.b), math.floor(values.w) }
    for _, device in ipairs(devices) do
        local seg_id = selected_segment(device, segment)
        local root_changes = { on = true }
        if transition ~= nil and transition ~= "" then
            root_changes.tt = math.floor(tonumber(transition) or 0)
        end
        local result = apply_state(config, device, root_changes, { col = { color } }, seg_id)
        table.insert(results, { device = device, result = result, segment_id = seg_id })
    end
    return ok_payload("Set RGB on " .. tostring(#results) .. " device(s)", { results = results })
end

local function command_preset(config, selector, preset_id)
    local preset = tonumber(preset_id)
    if preset == nil then
        error("Preset ID must be numeric")
    end
    local devices = resolve_devices(config, selector)
    local results = {}
    for _, device in ipairs(devices) do
        local result = apply_state(config, device, { ps = math.floor(preset) }, nil, nil)
        table.insert(results, { device = device, result = result })
    end
    return ok_payload("Applied preset " .. tostring(math.floor(preset)) .. " to " .. tostring(#results) .. " device(s)", { results = results })
end

local function command_effect(config, selector, effect, palette, speed, intensity, segment)
    local devices = resolve_devices(config, selector)
    local results = {}
    for _, device in ipairs(devices) do
        local seg_id = selected_segment(device, segment)
        local effects, palettes = fetch_choices(config, device)
        local segment_changes = { fx = resolve_choice_id(effects, effect, "effect") }
        if palette ~= nil and palette ~= "" then
            segment_changes.pal = resolve_choice_id(palettes, palette, "palette")
        end
        if speed ~= nil and speed ~= "" then
            segment_changes.sx = math.floor(tonumber(speed) or 0)
        end
        if intensity ~= nil and intensity ~= "" then
            segment_changes.ix = math.floor(tonumber(intensity) or 0)
        end
        local result = apply_state(config, device, { on = true }, segment_changes, seg_id)
        table.insert(results, { device = device, result = result, segment_id = seg_id, changes = segment_changes })
    end
    return ok_payload("Applied effect to " .. tostring(#results) .. " device(s)", { results = results })
end

local function make_request(command, options)
    local request = { command = command }
    for _, entry in ipairs(options or {}) do
        local key = string.gsub(entry.flag, "^%-%-", "")
        request[key] = entry.value
    end
    return request
end

local function perform_request(request)
    local config = load_config()
    local command = request.command
    if command == "list" then
        return command_list(config)
    end
    if command == "import-devices" then
        return command_import_devices(CONFIG_PATH, config, request.path)
    end
    if command == "add-device" then
        return command_add_device(config, request.name, request.host, request.segment)
    end
    if command == "remove-device" then
        return command_remove_device(config, request.device)
    end
    if command == "select" then
        return command_select(config, request.device)
    end
    if command == "choices" then
        return command_choices(config, request.device)
    end
    if command == "status" then
        return command_status(config, request.device, request.segment)
    end
    if command == "on" then
        return command_onoff(config, request.device, true, false)
    end
    if command == "off" then
        return command_onoff(config, request.device, false, false)
    end
    if command == "toggle" then
        return command_onoff(config, request.device, false, true)
    end
    if command == "brightness" then
        return command_brightness(config, request.device, request.value, request.segment, request.transition)
    end
    if command == "rgb" then
        return command_rgb(config, request.device, request.r, request.g, request.b, request.w, request.segment, request.transition)
    end
    if command == "preset" then
        return command_preset(config, request.device, request.id)
    end
    if command == "effect" then
        return command_effect(config, request.device, request.effect, request.palette, request.speed, request.intensity, request.segment)
    end
    return error_payload("Unknown command: " .. tostring(command))
end

local function helper_call(command, options)
    local request = make_request(command, options)
    append_debug_log("direct sync dispatch: " .. json.encode(request))
    local ok, payload = pcall(perform_request, request)
    if not ok then
        return error_payload(tostring(payload))
    end
    return payload
end

local function helper_call_async(command, options)
    return helper_call(command, options)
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

local function set_timeout_ms()
    local config = load_config()
    local current = tostring(config.settings.timeout_ms or 3000)
    local value = TextInput("HTTP timeout in ms", current)
    if not value or value == "" then
        return
    end
    local timeout_ms = tonumber(value)
    if timeout_ms == nil or timeout_ms <= 0 then
        show_error("Timeout must be a positive number")
        return
    end
    config.settings.timeout_ms = math.floor(timeout_ms)
    save_config(config)
    show_success("Saved timeout: " .. tostring(config.settings.timeout_ms) .. "ms")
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
Plugin "WLED" "set_timeout ms=3000"]]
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
    if command == "set_timeout" then
        local value = params.ms or params.value
        if not value or value == "" then
            show_error("Missing ms=...")
            return true
        end
        local config = load_config()
        local timeout_ms = tonumber(value)
        if timeout_ms == nil or timeout_ms <= 0 then
            show_error("Timeout must be a positive number")
            return true
        end
        config.settings.timeout_ms = math.floor(timeout_ms)
        save_config(config)
        show_success("Saved timeout: " .. tostring(config.settings.timeout_ms) .. "ms")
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
        "Set timeout",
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
    elseif selected == "Set timeout" then
        set_timeout_ms()
    elseif selected == "Help" then
        show_help()
    end
end

local function main(display_handle, arguments)
    if arguments and arguments ~= "" then
        handle_cli(display_handle, arguments)
        return
    end
    interactive_menu(display_handle)
end

return main
