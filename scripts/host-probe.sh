#!/usr/bin/env bash
XDOTOOL_PATH="$(command -v xdotool || true)"
WMCTRL_PATH="$(command -v wmctrl || true)"
ATSPI_OK=0
if python3 -c 'import gi; gi.require_version("Atspi", "2.0"); from gi.repository import Atspi'; then
  ATSPI_OK=1
fi
python3 - "${XDOTOOL_PATH}" "${WMCTRL_PATH}" "${ATSPI_OK}" "${DISPLAY:-}" <<'PY'
import json, sys
print(json.dumps({
    "xdotool_path": sys.argv[1],
    "wmctrl_path": sys.argv[2],
    "atspi_ok": sys.argv[3] == "1",
    "display": sys.argv[4],
}))
PY
