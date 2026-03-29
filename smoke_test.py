import json
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib import request

STATE = {
    "on": False,
    "bri": 64,
    "ps": -1,
    "pl": -1,
    "mainseg": 0,
    "seg": [
        {
            "id": 0,
            "on": True,
            "bri": 64,
            "col": [[255, 0, 0, 0]],
            "fx": 0,
            "sx": 128,
            "ix": 128,
            "pal": 0,
            "sel": True,
        }
    ],
}
INFO = {"name": "Mock WLED", "ver": "0.15.0"}
EFFECTS = ["Solid", "Rainbow", "Blink"]
PALETTES = ["Default", "Party", "Ocean"]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_json(self, payload):
        raw = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == "/json/state":
            self.send_json(STATE)
        elif self.path == "/json/info":
            self.send_json(INFO)
        elif self.path == "/json/eff":
            self.send_json(EFFECTS)
        elif self.path == "/json/pal":
            self.send_json(PALETTES)
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != "/json/state":
            self.send_error(404)
            return

        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length) or b"{}")
        if "on" in payload:
            STATE["on"] = (not STATE["on"]) if payload["on"] == "t" else bool(payload["on"])
        if "bri" in payload:
            STATE["bri"] = int(payload["bri"])
        if "ps" in payload:
            STATE["ps"] = int(payload["ps"])
        if "seg" in payload:
            for seg_update in payload["seg"]:
                segment = STATE["seg"][0]
                for key, value in seg_update.items():
                    if key != "id":
                        segment[key] = value

        self.send_json({"success": True, "state": STATE})


def run_helper(config_path: Path, *args: str) -> dict:
    helper_path = Path("wled/wled_bridge.py").resolve()
    command = ["python3", str(helper_path), "--config", str(config_path), *args]
    output = subprocess.check_output(command, text=True, timeout=5)
    payload = json.loads(output)
    assert payload["ok"], payload
    return payload


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def http_json(method: str, url: str, payload: dict | None = None) -> dict:
    body = None if payload is None else json.dumps(payload).encode("utf-8")
    headers = {"Accept": "application/json"}
    if body is not None:
        headers["Content-Type"] = "application/json"
    req = request.Request(url, method=method, data=body, headers=headers)
    with request.urlopen(req, timeout=5) as handle:
        return json.loads(handle.read().decode("utf-8"))


def main() -> None:
    server = HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    try:
        with tempfile.TemporaryDirectory() as tmpdir:
            config_path = Path(tmpdir) / "config.json"
            host = f"http://127.0.0.1:{server.server_port}"
            bridge_port = find_free_port()
            bridge_log = Path(tmpdir) / "bridge.log"

            print("add-device")
            run_helper(config_path, "add-device", "--name", "Mock", "--host", host, "--segment", "0")
            print("start-bridge")
            bridge = subprocess.Popen(
                [
                    "python3",
                    str(Path("wled/wled_bridge.py").resolve()),
                    "--config",
                    str(config_path),
                    "serve",
                    "--host",
                    "127.0.0.1",
                    "--port",
                    str(bridge_port),
                    "--log-path",
                    str(bridge_log),
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                for _ in range(50):
                    try:
                        health = http_json("GET", f"http://127.0.0.1:{bridge_port}/health")
                        if health.get("ok"):
                            break
                    except Exception:
                        time.sleep(0.1)
                else:
                    raise RuntimeError("Bridge server did not become healthy")

                print("status")
                status = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {"command": "status", "device": "Mock"},
                )
                assert status["summary"]["device_name"] == "Mock WLED"

                print("brightness")
                queued = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {"command": "brightness", "device": "Mock", "value": 120},
                )
                assert queued["ok"] is True
                time.sleep(0.3)
                assert STATE["seg"][0]["bri"] == 120

                print("rgb")
                queued = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {"command": "rgb", "device": "Mock", "r": 1, "g": 2, "b": 3, "w": 4},
                )
                assert queued["ok"] is True
                time.sleep(0.3)
                assert STATE["seg"][0]["col"][0] == [1, 2, 3, 4]

                print("preset")
                queued = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {"command": "preset", "device": "Mock", "id": 7},
                )
                assert queued["ok"] is True
                time.sleep(0.3)
                assert STATE["ps"] == 7

                print("effect")
                queued = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {
                        "command": "effect",
                        "device": "Mock",
                        "effect": "Rainbow",
                        "palette": "Ocean",
                        "speed": 200,
                        "intensity": 111,
                    },
                )
                assert queued["ok"] is True
                time.sleep(0.3)
                assert STATE["seg"][0]["fx"] == 1
                assert STATE["seg"][0]["pal"] == 2
                assert STATE["seg"][0]["sx"] == 200
                assert STATE["seg"][0]["ix"] == 111

                print("toggle")
                queued = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {"command": "toggle", "device": "Mock"},
                )
                assert queued["ok"] is True
                time.sleep(0.3)
                print("choices")
                choices = http_json(
                    "POST",
                    f"http://127.0.0.1:{bridge_port}/dispatch",
                    {"command": "choices", "device": "Mock"},
                )
                assert choices["effects"][1]["name"] == "Rainbow"
                print("smoke-test: ok")
            finally:
                bridge.terminate()
                bridge.wait(timeout=5)
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
