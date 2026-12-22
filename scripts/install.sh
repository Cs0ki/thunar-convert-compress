#!/usr/bin/env bash
#
# Install the Thunar "Convert & Compress" custom actions for the current user.
# No root privileges are required.
#

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
HELPER="$BIN_DIR/media-convert-helper"

say() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || die "python3 is required to generate the Thunar actions."

mkdir -p "$BIN_DIR"
install -m 755 "$REPO_DIR/scripts/media-convert-helper.sh" "$HELPER"
say "Installed helper: $HELPER"

chmod +x "$REPO_DIR/scripts/thunar-actions.py"
python3 "$REPO_DIR/scripts/thunar-actions.py" install --helper "$HELPER"

# Runtime tools (warn only; the menu is installed regardless)
command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1 \
    || warn "ffmpeg/ffprobe not found: audio/video conversion will not work."
if ! command -v magick >/dev/null 2>&1 && ! command -v convert >/dev/null 2>&1; then
    warn "ImageMagick not found: image conversion will not work (Arch: sudo pacman -S imagemagick)."
fi
command -v zenity >/dev/null 2>&1 \
    || warn "zenity not found: custom size dialogs and the progress bar will not be shown."
command -v notify-send >/dev/null 2>&1 \
    || warn "notify-send not found: completion notifications will not be shown."

ANIME2X_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/media-convert/anime2x"
if ! command -v waifu2x-ncnn-vulkan >/dev/null 2>&1 \
    && [[ ! -x "$ANIME2X_DIR/waifu2x-ncnn-vulkan" ]]; then
    warn "anime2x upscaler not found: 'Upscale 2x (anime2x)' needs it (run scripts/install-anime2x.sh)."
fi

say ""
say "Done. Close and reopen all Thunar windows to load the new actions."
say "You can also run: pkill -x thunar; thunar &"
