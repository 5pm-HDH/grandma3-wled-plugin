# WLED grandMA3 onPC Plugin

This repository contains a `grandMA3 onPC` plugin that controls [WLED](https://github.com/Aircoookie/WLED) devices over their built-in HTTP/JSON API.

The plugin uses:

- `wled/wled.lua` for the grandMA3 UI, macro command parsing, and localhost bridge communication
- `wled/wled_bridge.py` for WLED HTTP requests, config management, and the local bridge server
- `wled/wled.xml` as the importable grandMA3 plugin definition

No third-party Python packages are required.

The Lua plugin talks to the helper over a local HTTP bridge on `127.0.0.1:9124` by default. If the bridge is not running, the plugin starts it automatically.

## Features

- manage multiple WLED devices
- select an active device for quick commands
- turn devices on, off, or toggle them
- set brightness
- set RGBW color
- apply presets
- apply effects and palettes by name or ID
- inspect device status, effect list, and palette list
- target a default segment per device, or override per command
- broadcast control commands to all configured devices with `device='*'`

## Files

- `wled/wled.lua`
- `wled/wled.xml`
- `wled/wled_bridge.py`
- `install.sh`
- `install.bat`
- `devices.example.json`

## Install

macOS / Linux:

```bash
./install.sh
```

Windows:

```bat
install.bat
```

Default macOS target:

`$HOME/MALightingTechnology/gma3_library/datapools/plugins/wled/`

Default Windows target:

`C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins\wled\`

If needed, override the target base or Python executable.

macOS / Linux:

```bash
GMA3_PLUGIN_BASE="$HOME/MALightingTechnology/gma3_library/datapools/plugins" ./install.sh
PYTHON_BIN=/opt/homebrew/bin/python3 ./install.sh
```

Windows:

```bat
set GMA3_PLUGIN_BASE=C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins
set PYTHON_BIN=python
install.bat
```

Then import `wled/wled.xml` from grandMA3 onPC if it is not already present.

## Device Config

You can either:

- add devices interactively inside the plugin
- import a JSON file using `devices.example.json` as the shape

Each configured device supports:

- `name`: friendly label used inside grandMA3
- `host`: IP, hostname, mDNS hostname, or full base URL
- `segment`: optional default segment ID

Example:

```json
{
  "devices": [
    {
      "name": "Stage Strip Left",
      "host": "192.168.1.60",
      "segment": 0
    }
  ]
}
```

## Interactive Use

Run the plugin without arguments to open a menu for:

- listing devices
- importing devices JSON
- adding, removing, and selecting devices
- switching power
- setting brightness
- setting RGBW
- applying presets
- applying effects and palettes
- inspecting current status

## Macro / Command Line Use

Examples:

```text
Plugin "WLED" "list"
Plugin "WLED" "add_device name='Stage Strip' host='192.168.1.60' segment=0"
Plugin "WLED" "import_devices path='/Users/me/wled_devices.json'"
Plugin "WLED" "remove_device device='Stage Strip'"
Plugin "WLED" "select device='Stage Strip'"
Plugin "WLED" "on"
Plugin "WLED" "off device='*'"
Plugin "WLED" "toggle device='Stage Strip'"
Plugin "WLED" "brightness device='Stage Strip' value=128 transition=4"
Plugin "WLED" "rgb device='Stage Strip' r=255 g=80 b=0 w=0 segment=0"
Plugin "WLED" "preset device='Stage Strip' id=5"
Plugin "WLED" "effect device='Stage Strip' effect='Rainbow' palette='Default' speed=180 intensity=140"
Plugin "WLED" "status device='Stage Strip'"
Plugin "WLED" "choices device='Stage Strip'"
```

Notes:

- omit `device=...` to use the active device
- use `device='*'` to target all configured devices for `on`, `off`, `toggle`, `brightness`, `rgb`, and `preset`
- `transition` uses WLED's `tt` units, where `1` is `100ms`
- `effect` and `palette` may be passed as numeric IDs or exact names

## How It Maps To WLED

The helper exposes a local HTTP bridge for grandMA3 and talks directly to WLED's JSON API behind that:

- `GET /json/state`, `GET /json/info`, `GET /json/eff`, `GET /json/pal`
- `POST /json/state` for on/off, brightness, color, preset, and effect changes

Local bridge endpoints:

- `GET /health`
- `POST /dispatch`

WLED's older `/win` HTTP API still exists, but WLED recommends the JSON API for new integrations because it handles newer features like segments, presets, and playlists more cleanly.

## Verification

The Python helper is designed to be testable outside grandMA3. This repository includes a mock-WLED plus bridge smoke test:

```bash
python3 smoke_test.py
```
