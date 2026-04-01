#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_NAME="wled"
SOURCE_DIR="$ROOT_DIR/$PLUGIN_NAME"
TARGET_BASE="${GMA3_PLUGIN_BASE:-$HOME/MALightingTechnology/gma3_library/datapools/plugins}"
TARGET_DIR="$TARGET_BASE/$PLUGIN_NAME"
PYTHON_BIN="${PYTHON_BIN:-python3}"
CONFIG_PATH="$TARGET_DIR/wled_config.json"

echo "Installing plugin to: $TARGET_DIR"
mkdir -p "$TARGET_DIR"

cp -f "$SOURCE_DIR/wled.lua" "$TARGET_DIR/"
cp -f "$SOURCE_DIR/wled.xml" "$TARGET_DIR/"
cp -f "$SOURCE_DIR/wled_bridge.py" "$TARGET_DIR/"

echo "Writing/updating plugin config: $CONFIG_PATH"
CONFIG_PATH="$CONFIG_PATH" PYTHON_BIN="$PYTHON_BIN" "$PYTHON_BIN" - <<'PY'
import json
import os
from pathlib import Path

config_path = Path(os.environ["CONFIG_PATH"])
python_bin = os.environ["PYTHON_BIN"]
resolved_python = str(Path(__import__("sys").executable).resolve())

if config_path.exists():
    data = json.loads(config_path.read_text(encoding="utf-8"))
else:
    data = {}

if not isinstance(data, dict):
    raise SystemExit("Existing config is not a JSON object")

data.setdefault("settings", {})
data["settings"]["python"] = resolved_python or python_bin
data["settings"].setdefault("timeout_ms", 3000)
data["settings"].setdefault("server_host", "127.0.0.1")
data["settings"].setdefault("server_port", 9124)
data.setdefault("devices", [])
data.setdefault("active_device", None)

config_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

echo
echo "Install complete."
echo "Plugin files: $TARGET_DIR"
echo "Python: $("${PYTHON_BIN}" -c 'import sys; print(sys.executable)')"
echo
echo "Next steps:"
echo "1. Import $TARGET_DIR/wled.xml in grandMA3 onPC if needed."
echo "2. Run the plugin and add WLED devices manually or import devices.example.json."
