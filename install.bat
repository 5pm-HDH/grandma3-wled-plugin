@echo off
setlocal EnableExtensions EnableDelayedExpansion

set "ROOT_DIR=%~dp0"
if "%ROOT_DIR:~-1%"=="\" set "ROOT_DIR=%ROOT_DIR:~0,-1%"

set "PLUGIN_NAME=wled"
set "SOURCE_DIR=%ROOT_DIR%\%PLUGIN_NAME%"

if not defined GMA3_PLUGIN_BASE set "GMA3_PLUGIN_BASE=C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins"
set "TARGET_DIR=%GMA3_PLUGIN_BASE%\%PLUGIN_NAME%"
set "CONFIG_PATH=%TARGET_DIR%\wled_config.json"

echo Installing plugin to: %TARGET_DIR%
if not exist "%TARGET_DIR%" mkdir "%TARGET_DIR%"

copy /Y "%SOURCE_DIR%\wled.lua" "%TARGET_DIR%\" >nul || goto :error
copy /Y "%SOURCE_DIR%\wled.xml" "%TARGET_DIR%\" >nul || goto :error

echo Writing/updating plugin config: %CONFIG_PATH%
set "CONFIG_PATH_PY=%CONFIG_PATH%"
python -c "import json, os; from pathlib import Path; config_path = Path(os.environ['CONFIG_PATH_PY']); data = json.loads(config_path.read_text(encoding='utf-8')) if config_path.exists() else {}; assert isinstance(data, dict), 'Existing config is not a JSON object'; data.setdefault('settings', {}); data['settings'].pop('python', None); data['settings'].pop('server_host', None); data['settings'].pop('server_port', None); data['settings'].setdefault('timeout_ms', 3000); data.setdefault('devices', []); data.setdefault('active_device', None); config_path.write_text(json.dumps(data, indent=2, sort_keys=True) + '\n', encoding='utf-8')" || goto :error

echo.
echo Install complete.
echo Plugin files: %TARGET_DIR%
echo.
echo Next steps:
echo 1. Import %TARGET_DIR%\wled.xml in grandMA3 onPC if needed.
echo 2. Run the plugin and add WLED devices manually or import devices.example.json.
goto :eof

:error
echo.
echo Install failed.
exit /b 1
