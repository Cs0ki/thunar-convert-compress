#!/usr/bin/env bash
#
# Remove the Thunar "Convert & Compress" custom actions for the current user.
#

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
HELPER="$BIN_DIR/media-convert-helper"

say() { printf '%s\n' "$*"; }

python3 "$REPO_DIR/scripts/thunar-actions.py" remove

if [[ -f "$HELPER" ]]; then
    rm -f "$HELPER"
    say "Removed $HELPER"
fi

ANIME2X_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/media-convert/anime2x"
if [[ -d "$ANIME2X_DIR" ]]; then
    rm -rf "$ANIME2X_DIR"
    say "Removed $ANIME2X_DIR"
fi

say ""
say "Done. Close and reopen all Thunar windows."
