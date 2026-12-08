#!/usr/bin/env bash
set -euo pipefail

if ! command -v kpackagetool6 >/dev/null 2>&1; then
    echo "Error: kpackagetool6 not found" >&2
    exit 1
fi

SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
ID="m3expressivetasks"
LOCAL_PKG_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/plasma/plasmoids/$ID"

if [ -d "$LOCAL_PKG_DIR" ]; then
    kpackagetool6 --type Plasma/Applet --upgrade "$DIR"
else
    kpackagetool6 --type Plasma/Applet --install "$DIR"
fi
