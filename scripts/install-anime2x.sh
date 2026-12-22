#!/usr/bin/env bash
#
# Install the anime upscaler backend used by "Upscale 2x (anime2x)".
#
# The original ebiiim/anime2x program is a Windows-only, archived wrapper around
# waifu2x. On Linux this installs nihui/waifu2x-ncnn-vulkan (Vulkan GPU) together
# with its anime-style-art model; the plugin uses it the same way anime2x did:
# frame/image -> waifu2x anime-style 2x model -> reassemble.
#
# Usage: ./scripts/install-anime2x.sh

set -euo pipefail

VERSION="20250915"
URL="https://github.com/nihui/waifu2x-ncnn-vulkan/releases/download/${VERSION}/waifu2x-ncnn-vulkan-${VERSION}-linux.zip"
DEST="${XDG_DATA_HOME:-$HOME/.local/share}/media-convert/anime2x"

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || die "curl or wget is required"
command -v python3 >/dev/null 2>&1 || command -v unzip >/dev/null 2>&1 || die "python3 or unzip is required to extract the archive"

TMPDIR_DL=$(mktemp -d "${TMPDIR:-/tmp}/anime2x-install.XXXXXX")
trap 'rm -rf "$TMPDIR_DL"' EXIT

say "Downloading waifu2x-ncnn-vulkan ${VERSION}..."
if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 -o "$TMPDIR_DL/waifu2x.zip" "$URL"
else
    wget -q -O "$TMPDIR_DL/waifu2x.zip" "$URL"
fi

mkdir -p "$TMPDIR_DL/extract"
if command -v unzip >/dev/null 2>&1; then
    unzip -q "$TMPDIR_DL/waifu2x.zip" -d "$TMPDIR_DL/extract"
else
    python3 - "$TMPDIR_DL/waifu2x.zip" "$TMPDIR_DL/extract" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    z.extractall(sys.argv[2])
PY
fi

SRC_DIR=$(find "$TMPDIR_DL/extract" -maxdepth 2 -type f -name 'waifu2x-ncnn-vulkan' -printf '%h\n' | head -n 1)
[[ -n "$SRC_DIR" && -d "$SRC_DIR/models-upconv_7_anime_style_art_rgb" ]] || die "Unexpected archive layout (anime model not found)"

mkdir -p "$DEST"
rm -rf "$DEST"
mkdir -p "$DEST"
cp -a "$SRC_DIR"/. "$DEST"/
chmod +x "$DEST/waifu2x-ncnn-vulkan"

say "Installed anime2x upscaler backend to $DEST"
say "The 'Upscale 2x (anime2x)' menu options are now available (no Thunar restart needed)."
