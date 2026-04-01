#!/usr/bin/env python3
"""Dependency-free WLED helper and local HTTP server for the grandMA3 onPC plugin."""

from __future__ import annotations

import argparse
import json
import queue
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib import error, parse, request

DEFAULT_SERVER_HOST = "127.0.0.1"
DEFAULT_SERVER_PORT = 9124
ASYNC_COMMANDS = {"on", "off", "toggle", "brightness", "rgb", "preset", "effect"}

DEFAULT_CONFIG = {
    "settings": {
        "python": "python3",
        "timeout_ms": 3000,
        "server_host": DEFAULT_SERVER_HOST,
        "server_port": DEFAULT_SERVER_PORT,
    },
    "devices": [],
    "active_device": None,
}


def ok_payload(message: str, **extra: Any) -> dict[str, Any]:
    payload = {"ok": True, "message": message}
    payload.update(extra)
    return payload


def error_payload(message: str, **extra: Any) -> dict[str, Any]:
    payload = {"ok": False, "message": message}
    payload.update(extra)
    return payload


def print_payload(payload: dict[str, Any]) -> int:
    try:
        if sys.stdout is not None and not sys.stdout.closed:
            sys.stdout.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
            sys.stdout.flush()
    except Exception:
        pass
    return 0 if payload.get("ok") else 1


def load_json_file(path: Path) -> dict[str, Any]:
    if not path.exists():
        return json.loads(json.dumps(DEFAULT_CONFIG))
    with path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError("Config file must contain a JSON object")
    data.setdefault("settings", {})
    data["settings"].setdefault("python", DEFAULT_CONFIG["settings"]["python"])
    data["settings"].setdefault("timeout_ms", DEFAULT_CONFIG["settings"]["timeout_ms"])
    data["settings"].setdefault("server_host", DEFAULT_SERVER_HOST)
    data["settings"].setdefault("server_port", DEFAULT_SERVER_PORT)
    data.setdefault("devices", [])
    data.setdefault("active_device", None)
    return data


def save_json_file(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2, sort_keys=True)
        handle.write("\n")


def first_value(data: dict[str, Any], *keys: str) -> Any:
    for key in keys:
        value = data.get(key)
        if value not in (None, ""):
            return value
    return None


def normalize_segment(value: Any) -> int | None:
    if value in (None, "", -1, "-1"):
        return None
    segment = int(value)
    if segment < 0:
        raise ValueError("Segment must be >= 0")
    return segment


def normalize_device(data: dict[str, Any]) -> dict[str, Any] | None:
    host = first_value(data, "host", "url", "ip", "address")
    if not host:
        return None
    name = str(first_value(data, "name", "label") or host).strip()
    if not name:
        return None
    device = {
        "name": name,
        "host": str(host).strip(),
    }
    segment = first_value(data, "segment", "default_segment")
    if segment not in (None, ""):
        device["segment"] = normalize_segment(segment)
    return device


def dedupe_devices(devices: list[dict[str, Any]]) -> list[dict[str, Any]]:
    merged: dict[str, dict[str, Any]] = {}
    for device in devices:
        merged[device["name"].strip().lower()] = device
    return sorted(merged.values(), key=lambda item: item["name"].lower())


def normalize_base_url(host: str) -> str:
    text = str(host).strip()
    if not text:
        raise ValueError("Device host is empty")
    if "://" not in text:
        text = f"http://{text}"
    parsed = parse.urlparse(text)
    if not parsed.scheme or not parsed.netloc:
        raise ValueError(f"Invalid WLED host: {host}")
    path = parsed.path.rstrip("/")
    return parse.urlunparse((parsed.scheme, parsed.netloc, path, "", "", ""))


def endpoint_url(device: dict[str, Any], path: str) -> str:
    return f"{normalize_base_url(device['host'])}{path}"


def request_json(
    config: dict[str, Any],
    device: dict[str, Any],
    method: str,
    path: str,
    payload: dict[str, Any] | None = None,
) -> Any:
    timeout = max(float(config["settings"].get("timeout_ms", 3000)) / 1000.0, 0.1)
    body = None
    headers = {"Accept": "application/json"}
    if payload is not None:
        body = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = request.Request(endpoint_url(device, path), method=method, headers=headers, data=body)
    try:
        with request.urlopen(req, timeout=timeout) as handle:
            raw = handle.read().decode("utf-8")
    except error.HTTPError as exc:
        body_text = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"WLED request failed for {device['name']}: HTTP {exc.code} {body_text}") from exc
    except error.URLError as exc:
        raise RuntimeError(f"Unable to reach {device['name']} at {device['host']}: {exc.reason}") from exc
    if not raw:
        return None
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"WLED returned non-JSON data for {device['name']}: {raw[:200]}") from exc


def find_device(config: dict[str, Any], selector: str | None) -> dict[str, Any]:
    target = selector or config.get("active_device")
    if not target:
        raise ValueError("No active device is configured")
    target_lower = str(target).strip().lower()
    for device in config["devices"]:
        if device["name"].strip().lower() == target_lower or device["host"].strip().lower() == target_lower:
            return device
    raise ValueError(f"Device not found: {target}")


def resolve_devices(config: dict[str, Any], selector: str | None) -> list[dict[str, Any]]:
    if selector and str(selector).strip().lower() in {"*", "all"}:
        if not config["devices"]:
            raise ValueError("No devices are configured")
        return config["devices"]
    return [find_device(config, selector)]


def selected_segment(device: dict[str, Any], override: Any) -> int | None:
    if override not in (None, ""):
        return normalize_segment(override)
    return normalize_segment(device.get("segment"))


def target_segment(state: dict[str, Any], segment_id: int | None) -> dict[str, Any] | None:
    segments = state.get("seg") or []
    if not isinstance(segments, list) or not segments:
        return None
    if segment_id is not None:
        for segment in segments:
            if segment.get("id") == segment_id:
                return segment
        raise ValueError(f"Segment {segment_id} was not found on the device")
    mainseg = state.get("mainseg")
    if isinstance(mainseg, int):
        for segment in segments:
            if segment.get("id") == mainseg:
                return segment
    for segment in segments:
        if segment.get("sel") is True:
            return segment
    return segments[0]


def filtered_choices(names: list[Any]) -> list[dict[str, Any]]:
    output = []
    for index, item in enumerate(names):
        name = str(item)
        if name in {"RSVD", "-"}:
            continue
        output.append({"id": index, "name": name})
    return output


def resolve_choice_id(choices: list[dict[str, Any]], value: Any, label: str) -> int:
    if isinstance(value, int):
        return value
    text = str(value).strip()
    if not text:
        raise ValueError(f"Missing {label}")
    try:
        return int(text)
    except ValueError:
        pass
    wanted = text.lower()
    for choice in choices:
        if choice["name"].lower() == wanted:
            return int(choice["id"])
    raise ValueError(f"Unknown {label}: {value}")


def fetch_choices(config: dict[str, Any], device: dict[str, Any]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    effects = request_json(config, device, "GET", "/json/eff")
    palettes = request_json(config, device, "GET", "/json/pal")
    if not isinstance(effects, list) or not isinstance(palettes, list):
        raise RuntimeError(f"Unexpected choices payload returned by {device['name']}")
    return filtered_choices(effects), filtered_choices(palettes)


def apply_state(
    config: dict[str, Any],
    device: dict[str, Any],
    root_changes: dict[str, Any] | None = None,
    segment_changes: dict[str, Any] | None = None,
    segment_id: int | None = None,
) -> Any:
    payload: dict[str, Any] = {}
    if root_changes:
        payload.update(root_changes)
    if segment_changes:
        segment_payload = dict(segment_changes)
        if segment_id is not None:
            segment_payload["id"] = segment_id
        payload["seg"] = [segment_payload]
    if not payload:
        raise ValueError("No state changes were provided")
    return request_json(config, device, "POST", "/json/state", payload)


def summarize_status(
    state: dict[str, Any],
    info: dict[str, Any],
    effects: list[Any],
    palettes: list[Any],
    segment_id: int | None,
) -> dict[str, Any]:
    segment = target_segment(state, segment_id)
    fx_id = segment.get("fx") if isinstance(segment, dict) else None
    pal_id = segment.get("pal") if isinstance(segment, dict) else None
    effect_name = effects[fx_id] if isinstance(fx_id, int) and 0 <= fx_id < len(effects) else None
    palette_name = palettes[pal_id] if isinstance(pal_id, int) and 0 <= pal_id < len(palettes) else None
    primary = None
    if isinstance(segment, dict):
        colors = segment.get("col") or []
        if isinstance(colors, list) and colors:
            primary = colors[0]
    return {
        "device_name": info.get("name"),
        "version": info.get("ver"),
        "on": state.get("on"),
        "brightness": state.get("bri"),
        "preset": state.get("ps"),
        "playlist": state.get("pl"),
        "segment_id": segment.get("id") if isinstance(segment, dict) else None,
        "segment_on": segment.get("on") if isinstance(segment, dict) else None,
        "segment_brightness": segment.get("bri") if isinstance(segment, dict) else None,
        "effect_id": fx_id,
        "effect_name": effect_name,
        "palette_id": pal_id,
        "palette_name": palette_name,
        "speed": segment.get("sx") if isinstance(segment, dict) else None,
        "intensity": segment.get("ix") if isinstance(segment, dict) else None,
        "primary_color": primary,
    }


def command_list(config: dict[str, Any]) -> dict[str, Any]:
    return ok_payload(
        f"{len(config['devices'])} device(s) configured",
        active_device=config.get("active_device"),
        devices=config["devices"],
    )


def command_import(config_path: Path, config: dict[str, Any], import_path: str) -> dict[str, Any]:
    path = Path(import_path).expanduser()
    with path.open("r", encoding="utf-8") as handle:
        payload = json.load(handle)

    entries = payload.get("devices") if isinstance(payload, dict) else payload
    if not isinstance(entries, list):
        return error_payload(f"{path} must contain either an array or a {{\"devices\": [...]}} object")

    devices = []
    for item in entries:
        if not isinstance(item, dict):
            continue
        device = normalize_device(item)
        if device:
            devices.append(device)
    if not devices:
        return error_payload(f"No WLED devices were found in {path}")

    config["devices"] = dedupe_devices(devices)
    if not config.get("active_device") or not any(
        device["name"] == config["active_device"] for device in config["devices"]
    ):
        config["active_device"] = config["devices"][0]["name"]
    save_json_file(config_path, config)
    return ok_payload(
        f"Imported {len(config['devices'])} device(s) from {path}",
        active_device=config["active_device"],
        devices=config["devices"],
    )


def command_add_device(config_path: Path, config: dict[str, Any], name: str, host: str, segment: Any) -> dict[str, Any]:
    device = normalize_device({"name": name, "host": host, "segment": segment})
    if not device:
        return error_payload("Unable to parse device details")

    existing = []
    wanted_name = device["name"].strip().lower()
    wanted_host = device["host"].strip().lower()
    for entry in config["devices"]:
        if entry["name"].strip().lower() == wanted_name:
            continue
        if entry["host"].strip().lower() == wanted_host:
            continue
        existing.append(entry)
    existing.append(device)
    config["devices"] = dedupe_devices(existing)
    config["active_device"] = device["name"]
    save_json_file(config_path, config)
    return ok_payload(f"Saved device {device['name']}", active_device=device["name"], device=device)


def command_remove_device(config_path: Path, config: dict[str, Any], selector: str) -> dict[str, Any]:
    device = find_device(config, selector)
    remaining = [entry for entry in config["devices"] if entry["name"] != device["name"]]
    config["devices"] = remaining
    if config.get("active_device") == device["name"]:
        config["active_device"] = remaining[0]["name"] if remaining else None
    save_json_file(config_path, config)
    return ok_payload(f"Removed device {device['name']}", active_device=config.get("active_device"))


def command_select(config_path: Path, config: dict[str, Any], selector: str) -> dict[str, Any]:
    device = find_device(config, selector)
    config["active_device"] = device["name"]
    save_json_file(config_path, config)
    return ok_payload(f"Selected {device['name']}", active_device=device["name"], device=device)


def command_choices(config: dict[str, Any], selector: str | None) -> dict[str, Any]:
    device = find_device(config, selector)
    effects, palettes = fetch_choices(config, device)
    return ok_payload(
        f"Fetched effects and palettes from {device['name']}",
        device=device,
        effects=effects,
        palettes=palettes,
    )


def command_status(config: dict[str, Any], selector: str | None, segment: Any) -> dict[str, Any]:
    device = find_device(config, selector)
    state = request_json(config, device, "GET", "/json/state")
    info = request_json(config, device, "GET", "/json/info")
    effects = request_json(config, device, "GET", "/json/eff")
    palettes = request_json(config, device, "GET", "/json/pal")
    if not isinstance(state, dict) or not isinstance(info, dict):
        return error_payload(f"Unexpected status payload returned by {device['name']}")
    summary = summarize_status(state, info, effects or [], palettes or [], selected_segment(device, segment))
    return ok_payload(f"Fetched status for {device['name']}", device=device, state=state, info=info, summary=summary)


def command_onoff(config: dict[str, Any], selector: str | None, turn_on: bool, toggle: bool = False) -> dict[str, Any]:
    devices = resolve_devices(config, selector)
    results = []
    for device in devices:
        root_changes = {"on": "t"} if toggle else {"on": turn_on}
        result = apply_state(config, device, root_changes=root_changes)
        results.append({"device": device, "result": result})
    if toggle:
        message = f"Toggled {len(results)} device(s)"
    else:
        message = f"{'Turned on' if turn_on else 'Turned off'} {len(results)} device(s)"
    return ok_payload(message, results=results)


def command_brightness(config: dict[str, Any], selector: str | None, value: int, segment: Any, transition: Any) -> dict[str, Any]:
    if not 0 <= value <= 255:
        raise ValueError("Brightness must be between 0 and 255")
    devices = resolve_devices(config, selector)
    results = []
    for device in devices:
        seg_id = selected_segment(device, segment)
        root_changes: dict[str, Any] = {}
        if transition not in (None, ""):
            root_changes["tt"] = int(transition)
        if seg_id is None:
            root_changes["bri"] = value
            result = apply_state(config, device, root_changes=root_changes)
        else:
            result = apply_state(
                config,
                device,
                root_changes=root_changes,
                segment_changes={"bri": value},
                segment_id=seg_id,
            )
        results.append({"device": device, "result": result, "segment_id": seg_id})
    return ok_payload(f"Set brightness on {len(results)} device(s)", results=results)


def command_rgb(
    config: dict[str, Any],
    selector: str | None,
    r: int,
    g: int,
    b: int,
    w: int,
    segment: Any,
    transition: Any,
) -> dict[str, Any]:
    for value, label in ((r, "r"), (g, "g"), (b, "b"), (w, "w")):
        if not 0 <= value <= 255:
            raise ValueError(f"{label} must be between 0 and 255")
    devices = resolve_devices(config, selector)
    results = []
    color = [r, g, b, w]
    for device in devices:
        seg_id = selected_segment(device, segment)
        root_changes: dict[str, Any] = {"on": True}
        if transition not in (None, ""):
            root_changes["tt"] = int(transition)
        result = apply_state(
            config,
            device,
            root_changes=root_changes,
            segment_changes={"col": [color]},
            segment_id=seg_id,
        )
        results.append({"device": device, "result": result, "segment_id": seg_id})
    return ok_payload(f"Set RGB on {len(results)} device(s)", results=results)


def command_preset(config: dict[str, Any], selector: str | None, preset_id: int) -> dict[str, Any]:
    devices = resolve_devices(config, selector)
    results = []
    for device in devices:
        result = apply_state(config, device, root_changes={"ps": preset_id})
        results.append({"device": device, "result": result})
    return ok_payload(f"Applied preset {preset_id} to {len(results)} device(s)", results=results)


def command_effect(
    config: dict[str, Any],
    selector: str | None,
    effect: Any,
    palette: Any,
    speed: Any,
    intensity: Any,
    segment: Any,
) -> dict[str, Any]:
    devices = resolve_devices(config, selector)
    results = []
    for device in devices:
        seg_id = selected_segment(device, segment)
        effects, palettes = fetch_choices(config, device)
        segment_changes: dict[str, Any] = {"fx": resolve_choice_id(effects, effect, "effect")}
        if palette not in (None, ""):
            segment_changes["pal"] = resolve_choice_id(palettes, palette, "palette")
        if speed not in (None, ""):
            segment_changes["sx"] = int(speed)
        if intensity not in (None, ""):
            segment_changes["ix"] = int(intensity)
        result = apply_state(
            config,
            device,
            root_changes={"on": True},
            segment_changes=segment_changes,
            segment_id=seg_id,
        )
        results.append({"device": device, "result": result, "segment_id": seg_id, "changes": segment_changes})
    return ok_payload(f"Applied effect to {len(results)} device(s)", results=results)


def perform_request(config_path: Path, payload: dict[str, Any]) -> dict[str, Any]:
    config = load_json_file(config_path)
    command = str(payload.get("command") or "")
    if not command:
        return error_payload("Missing command")
    if command == "list":
        return command_list(config)
    if command == "import-devices":
        return command_import(config_path, config, str(payload["path"]))
    if command == "add-device":
        return command_add_device(config_path, config, str(payload["name"]), str(payload["host"]), payload.get("segment"))
    if command == "remove-device":
        return command_remove_device(config_path, config, str(payload["device"]))
    if command == "select":
        return command_select(config_path, config, str(payload["device"]))
    if command == "choices":
        return command_choices(config, payload.get("device"))
    if command == "status":
        return command_status(config, payload.get("device"), payload.get("segment"))
    if command == "on":
        return command_onoff(config, payload.get("device"), True)
    if command == "off":
        return command_onoff(config, payload.get("device"), False)
    if command == "toggle":
        return command_onoff(config, payload.get("device"), False, toggle=True)
    if command == "brightness":
        return command_brightness(config, payload.get("device"), int(payload["value"]), payload.get("segment"), payload.get("transition"))
    if command == "rgb":
        return command_rgb(
            config,
            payload.get("device"),
            int(payload["r"]),
            int(payload["g"]),
            int(payload["b"]),
            int(payload.get("w", 0)),
            payload.get("segment"),
            payload.get("transition"),
        )
    if command == "preset":
        return command_preset(config, payload.get("device"), int(payload["id"]))
    if command == "effect":
        return command_effect(
            config,
            payload.get("device"),
            payload["effect"],
            payload.get("palette"),
            payload.get("speed"),
            payload.get("intensity"),
            payload.get("segment"),
        )
    return error_payload(f"Unknown command: {command}")


class BridgeApp:
    def __init__(self, config_path: Path, log_path: Path):
        self.config_path = config_path
        self.log_path = log_path
        self.lock = threading.Lock()
        self.action_queue: queue.Queue[dict[str, Any]] = queue.Queue()
        self.worker = threading.Thread(target=self.worker_loop, daemon=True, name="wled-bridge-worker")
        self.worker.start()

    def log(self, message: str) -> None:
        self.log_path.parent.mkdir(parents=True, exist_ok=True)
        with self.log_path.open("a", encoding="utf-8") as handle:
            handle.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} | {message}\n")

    def dispatch(self, payload: dict[str, Any], allow_async: bool = True) -> tuple[int, dict[str, Any]]:
        command = str(payload.get("command") or "")
        if allow_async and command in ASYNC_COMMANDS:
            self.action_queue.put(dict(payload))
            return 202, ok_payload("Command queued")
        with self.lock:
            try:
                return 200, perform_request(self.config_path, payload)
            except Exception as exc:
                self.log(f"sync error: {exc}")
                return 500, error_payload(str(exc), error_type=exc.__class__.__name__)

    def worker_loop(self) -> None:
        while True:
            payload = self.action_queue.get()
            try:
                with self.lock:
                    result = perform_request(self.config_path, payload)
                if not result.get("ok"):
                    self.log(f"async failure: {json.dumps(result, sort_keys=True)}")
            except Exception as exc:
                self.log(f"async exception: {exc}")
            finally:
                self.action_queue.task_done()


class BridgeHttpServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def __init__(self, server_address, handler_cls, app: BridgeApp):
        super().__init__(server_address, handler_cls)
        self.app = app


class BridgeHandler(BaseHTTPRequestHandler):
    server: BridgeHttpServer

    def do_GET(self) -> None:
        if self.path == "/health":
            self.send_json(200, ok_payload("ok"))
            return
        self.send_json(404, error_payload("Not found"))

    def do_POST(self) -> None:
        if self.path != "/dispatch":
            self.send_json(404, error_payload("Not found"))
            return
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(raw.decode("utf-8"))
        except Exception as exc:
            self.send_json(400, error_payload(f"Invalid JSON: {exc}"))
            return
        if not isinstance(payload, dict):
            self.send_json(400, error_payload("Payload must be a JSON object"))
            return
        status, response_payload = self.server.app.dispatch(payload, allow_async=True)
        self.send_json(status, response_payload)

    def log_message(self, format: str, *args) -> None:
        return

    def send_json(self, status_code: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def run_server(config_path: Path, host: str, port: int, log_path: Path) -> int:
    app = BridgeApp(config_path, log_path)
    app.log(f"server start {host}:{port}")
    server = BridgeHttpServer((host, port), BridgeHandler, app)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        app.log("server stop")
    return 0


def spawn_server(config_path: Path, host: str, port: int, log_path: Path) -> dict[str, Any]:
    script_path = Path(__file__).resolve()
    python_path = Path(sys.executable).resolve()
    command = [
        str(python_path),
        str(script_path),
        "--config",
        str(config_path),
        "serve",
        "--host",
        host,
        "--port",
        str(port),
        "--log-path",
        str(log_path),
    ]

    log_path.parent.mkdir(parents=True, exist_ok=True)
    stdout_handle = log_path.open("a", encoding="utf-8")
    stderr_handle = stdout_handle

    kwargs: dict[str, Any] = {
        "stdout": stdout_handle,
        "stderr": stderr_handle,
        "stdin": subprocess.DEVNULL,
        "close_fds": True,
    }
    if sys.platform == "win32":
        creationflags = 0
        creationflags |= getattr(subprocess, "DETACHED_PROCESS", 0)
        creationflags |= getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        creationflags |= getattr(subprocess, "CREATE_NO_WINDOW", 0)
        kwargs["creationflags"] = creationflags
    else:
        kwargs["start_new_session"] = True

    try:
        process = subprocess.Popen(command, **kwargs)
    finally:
        stdout_handle.close()

    return ok_payload("Server spawned", pid=process.pid, host=host, port=port)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="WLED helper for grandMA3")
    parser.add_argument("--config", required=True, help="Path to plugin config JSON")

    subparsers = parser.add_subparsers(dest="command", required=False)
    subparsers.add_parser("list")

    import_devices = subparsers.add_parser("import-devices")
    import_devices.add_argument("--path", required=True)

    add_device = subparsers.add_parser("add-device")
    add_device.add_argument("--name", required=True)
    add_device.add_argument("--host", required=True)
    add_device.add_argument("--segment")

    remove_device = subparsers.add_parser("remove-device")
    remove_device.add_argument("--device", required=True)

    select_device = subparsers.add_parser("select")
    select_device.add_argument("--device", required=True)

    choices = subparsers.add_parser("choices")
    choices.add_argument("--device")

    status = subparsers.add_parser("status")
    status.add_argument("--device")
    status.add_argument("--segment")

    turn_on = subparsers.add_parser("on")
    turn_on.add_argument("--device")

    turn_off = subparsers.add_parser("off")
    turn_off.add_argument("--device")

    toggle = subparsers.add_parser("toggle")
    toggle.add_argument("--device")

    brightness = subparsers.add_parser("brightness")
    brightness.add_argument("--device")
    brightness.add_argument("--value", type=int, required=True)
    brightness.add_argument("--segment")
    brightness.add_argument("--transition")

    rgb = subparsers.add_parser("rgb")
    rgb.add_argument("--device")
    rgb.add_argument("--r", type=int, required=True)
    rgb.add_argument("--g", type=int, required=True)
    rgb.add_argument("--b", type=int, required=True)
    rgb.add_argument("--w", type=int, default=0)
    rgb.add_argument("--segment")
    rgb.add_argument("--transition")

    preset = subparsers.add_parser("preset")
    preset.add_argument("--device")
    preset.add_argument("--id", type=int, required=True)

    effect = subparsers.add_parser("effect")
    effect.add_argument("--device")
    effect.add_argument("--effect", required=True)
    effect.add_argument("--palette")
    effect.add_argument("--speed")
    effect.add_argument("--intensity")
    effect.add_argument("--segment")

    serve = subparsers.add_parser("serve")
    serve.add_argument("--host", dest="listen_host", default=DEFAULT_SERVER_HOST)
    serve.add_argument("--port", dest="listen_port", type=int, default=DEFAULT_SERVER_PORT)
    serve.add_argument("--log-path")

    spawn = subparsers.add_parser("spawn-server")
    spawn.add_argument("--host", dest="listen_host", default=DEFAULT_SERVER_HOST)
    spawn.add_argument("--port", dest="listen_port", type=int, default=DEFAULT_SERVER_PORT)
    spawn.add_argument("--log-path")

    return parser


def request_payload_from_args(args: argparse.Namespace) -> dict[str, Any]:
    if not args.command:
        return {}
    payload: dict[str, Any] = {"command": args.command}
    for key, value in vars(args).items():
        if key in {"config", "command", "listen_host", "listen_port", "log_path"}:
            continue
        if value is not None:
            payload[key] = value
    return payload


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    config_path = Path(args.config).expanduser()

    if args.command == "serve":
        log_path = Path(args.log_path).expanduser() if args.log_path else config_path.with_name("wled_bridge_server.log")
        return run_server(config_path, args.listen_host, args.listen_port, log_path)
    if args.command == "spawn-server":
        log_path = Path(args.log_path).expanduser() if args.log_path else config_path.with_name("wled_bridge_server.log")
        return print_payload(spawn_server(config_path, args.listen_host, args.listen_port, log_path))

    payload = request_payload_from_args(args)
    if not payload.get("command"):
        return print_payload(error_payload("No command provided"))

    try:
        return print_payload(perform_request(config_path, payload))
    except Exception as exc:
        return print_payload(error_payload(str(exc), error_type=exc.__class__.__name__))


if __name__ == "__main__":
    sys.exit(main())
