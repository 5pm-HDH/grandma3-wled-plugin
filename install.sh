#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_NAME="wled"
SOURCE_DIR="$ROOT_DIR/$PLUGIN_NAME"
TARGET_BASE="${GMA3_PLUGIN_BASE:-$HOME/MALightingTechnology/gma3_library/datapools/plugins}"
TARGET_DIR="$TARGET_BASE/$PLUGIN_NAME"
CONFIG_PATH="$TARGET_DIR/wled_config.json"

echo "Installing plugin to: $TARGET_DIR"
mkdir -p "$TARGET_DIR"

cp -f "$SOURCE_DIR/wled.lua" "$TARGET_DIR/"
cp -f "$SOURCE_DIR/wled.xml" "$TARGET_DIR/"

echo "Writing/updating plugin config: $CONFIG_PATH"
CONFIG_PATH="$CONFIG_PATH" python3 - <<'PY'
import json
import os
from pathlib import Path

config_path = Path(os.environ["CONFIG_PATH"])

if config_path.exists():
    data = json.loads(config_path.read_text(encoding="utf-8"))
else:
    data = {}

if not isinstance(data, dict):
    raise SystemExit("Existing config is not a JSON object")

data.setdefault("settings", {})
data["settings"].pop("python", None)
data["settings"].pop("server_host", None)
data["settings"].pop("server_port", None)
data["settings"].setdefault("timeout_ms", 3000)
data.setdefault("devices", [])
data.setdefault("active_device", None)

config_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

echo
echo "Install complete."
echo "Plugin files: $TARGET_DIR"
echo
echo "Next steps:"
echo "1. Import $TARGET_DIR/wled.xml in grandMA3 onPC if needed."
echo "2. Run the plugin and add WLED devices manually or import devices.example.json."
