#!/usr/bin/env python3
"""Install/remove Convert & Compress actions in Thunar's uca.xml.

Thunar has no dynamic file-item-action plugin API like Dolphin. Instead it
supports nested custom actions (Thunar 4.20+), so this script generates one
custom action per leaf of the Dolphin menu and groups them with <submenu>.
"""

from __future__ import annotations

import argparse
import os
import shlex
import shutil
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from xml.sax.saxutils import escape

ID_PREFIX = "thunar-media-convert-"
ROOT_SUBMENU = "Convert"

# ---------------------------------------------------------------------------
# Menu definition (mirrors src/media_convert_plugin.cpp)
# ---------------------------------------------------------------------------

IMAGE_TARGETS = [
    # key, label, submenu label, icon, compress, resize, upscale
    ("jpeg", "JPEG", "JPEG", "image-jpeg", True, True, True),
    ("png", "PNG", "PNG", "image-png", True, True, True),
    ("webp", "WebP", "WebP", "image-x-generic", True, True, True),
    ("avif", "AVIF", "AVIF", "image-x-generic", True, True, True),
    ("heic", "HEIC", "HEIC", "image-x-generic", True, True, True),
    ("jxl", "JXL", "JXL", "image-x-generic", True, True, True),
    ("tiff", "TIFF", "TIFF", "image-x-generic", False, True, True),
    ("bmp", "BMP", "BMP", "image-x-generic", False, True, True),
    ("gif", "GIF", "GIF", "image-x-generic", False, True, True),
    ("ico", "ICO", "ICO", "image-x-generic", False, False, False),
    ("pdf", "PDF", "PDF", "application-pdf", False, True, False),
]

IMAGE_COMPRESS_SPECS = [
    ("250KB", "Compress to 250 KB"),
    ("500KB", "Compress to 500 KB"),
    ("1MB", "Compress to 1 MB"),
    ("2MB", "Compress to 2 MB"),
    ("5MB", "Compress to 5 MB"),
    ("custom", "Compress to custom size…"),
]

IMAGE_RESIZE_SPECS = [
    ("3840", "Resize to max 3840 px"),
    ("2560", "Resize to max 2560 px"),
    ("1920", "Resize to max 1920 px"),
    ("1280", "Resize to max 1280 px"),
    ("800", "Resize to max 800 px"),
    ("50", "Resize to 50%"),
    ("25", "Resize to 25%"),
    ("custom", "Resize to custom size…"),
]

VIDEO_TARGETS = [
    # key, label, submenu label, compress, resize, upscale
    # The submenu label cannot contain "/" because Thunar uses it as the
    # nested-submenu separator.
    ("mp4", "MP4 (H.264)", "MP4 (H.264)", True, True, True),
    ("mp4-hevc", "MP4 (H.265 / HEVC)", "MP4 (HEVC)", True, True, True),
    ("webm-vp9", "WebM (VP9)", "WebM (VP9)", True, True, True),
    ("webm-av1", "WebM (AV1)", "WebM (AV1)", True, True, True),
    ("mkv", "MKV", "MKV", True, True, True),
    ("mov", "MOV", "MOV", True, True, True),
    ("avi", "AVI", "AVI", True, True, True),
    ("gif", "GIF", "GIF", False, False, False),
]

VIDEO_COMPRESS_SPECS = [
    ("5", "Compress to 5 MB"),
    ("10", "Compress to 10 MB"),
    ("20", "Compress to 20 MB"),
    ("custom", "Compress to custom size…"),
]

VIDEO_DESTROY_SPECS = [
    ("1", "Destroy video to 1 MB"),
    ("2", "Destroy video to 2 MB"),
    ("custom", "Destroy video to custom size…"),
]

VIDEO_RESIZE_SPECS = [
    ("2160", "Resize to max 2160p"),
    ("1440", "Resize to max 1440p"),
    ("1080", "Resize to max 1080p"),
    ("720", "Resize to max 720p"),
    ("480", "Resize to max 480p"),
    ("360", "Resize to max 360p"),
    ("50", "Resize to 50%"),
    ("25", "Resize to 25%"),
    ("custom", "Resize to custom size…"),
]

AUDIO_TARGETS = [
    # key, label, compress
    ("mp3", "MP3", True),
    ("ogg", "OGG (Vorbis)", True),
    ("opus", "Opus", True),
    ("flac", "FLAC", False),
    ("wav", "WAV", False),
    ("m4a", "M4A (AAC)", True),
    ("aac", "AAC", True),
    ("wma", "WMA", True),
    ("aiff", "AIFF", False),
]

AUDIO_COMPRESS_SPECS = [
    ("500KB", "Compress to 500 KB"),
    ("1MB", "Compress to 1 MB"),
    ("2MB", "Compress to 2 MB"),
    ("5MB", "Compress to 5 MB"),
    ("10MB", "Compress to 10 MB"),
    ("custom", "Compress to custom size…"),
]


def build_actions(helper: str) -> list[dict[str, str]]:
    """Build the list of leaf actions in display order."""
    helper_cmd = shlex.quote(helper)
    actions: list[dict[str, str]] = []

    def add(name: str, submenu: str, action: str, icon: str, kind: str) -> None:
        actions.append(
            {
                "name": name,
                "submenu": submenu,
                "command": f"{helper_cmd} {action} %F",
                "icon": icon,
                "kind": kind,
            }
        )

    # Images
    for key, label, sublabel, icon, compress, resize, upscale in IMAGE_TARGETS:
        menu = f"{ROOT_SUBMENU}/{sublabel}"
        add(f"Convert to {label}", menu, f"img:convert:{key}", icon, "image")
        if compress:
            for spec_key, spec_label in IMAGE_COMPRESS_SPECS:
                add(spec_label, menu, f"img:compress:{key}:{spec_key}", icon, "image")
        if resize:
            for spec_key, spec_label in IMAGE_RESIZE_SPECS:
                add(spec_label, menu, f"img:resize:{key}:{spec_key}", "transform-scale", "image")
        if upscale:
            add("Upscale 2x (anime2x)", menu, f"img:upscale:{key}:anime2x",
                "transform-scale", "image")

    # Video
    for key, label, sublabel, compress, resize, upscale in VIDEO_TARGETS:
        menu = f"{ROOT_SUBMENU}/{sublabel}"
        add(f"Convert to {label}", menu, f"video:convert:{key}", "video-x-generic", "video")
        if compress:
            for spec_key, spec_label in VIDEO_COMPRESS_SPECS:
                add(spec_label, menu, f"video:compress:{key}:{spec_key}", "video-x-generic", "video")
            for spec_key, spec_label in VIDEO_DESTROY_SPECS:
                add(spec_label, menu, f"video:destroy:{key}:{spec_key}", "video-x-generic", "video")
        if resize:
            for spec_key, spec_label in VIDEO_RESIZE_SPECS:
                add(spec_label, menu, f"video:resize:{key}:{spec_key}", "transform-scale", "video")
        if upscale:
            add("Upscale 2x (anime2x)", menu, f"video:upscale:{key}:anime2x",
                "transform-scale", "video")

    # Extract audio from video
    for key, label, compress in AUDIO_TARGETS:
        menu = f"{ROOT_SUBMENU}/Extract Audio/{label}"
        add(f"Extract audio as {label}", menu, f"audio:{key}", "audio-x-generic", "video")
        if compress:
            for spec_key, spec_label in AUDIO_COMPRESS_SPECS:
                add(spec_label, menu, f"audio:compress:{key}:{spec_key}", "audio-x-generic", "video")

    # Audio files
    for key, label, compress in AUDIO_TARGETS:
        menu = f"{ROOT_SUBMENU}/{label}"
        add(f"Convert to {label}", menu, f"audio:{key}", "audio-x-generic", "audio")
        if compress:
            for spec_key, spec_label in AUDIO_COMPRESS_SPECS:
                add(spec_label, menu, f"audio:compress:{key}:{spec_key}", "audio-x-generic", "audio")

    return actions


def default_uca_path() -> Path:
    config_home = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    return Path(config_home) / "Thunar" / "uca.xml"


FIELDS = [
    "icon",
    "name",
    "submenu",
    "unique-id",
    "command",
    "description",
    "range",
    "patterns",
]
FLAGS = [
    "startup-notify",
    "directories",
    "audio-files",
    "image-files",
    "other-files",
    "text-files",
    "video-files",
]


def read_actions(path: Path) -> list[ET.Element]:
    if not path.exists() or path.stat().st_size == 0:
        return []
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as exc:
        sys.exit(f"error: cannot parse {path}: {exc}")
    if root.tag != "actions":
        sys.exit(f"error: unexpected root element <{root.tag}> in {path}")
    return [child for child in root if child.tag == "action"]


def serialize_action(action: ET.Element) -> str:
    lines = ["<action>"]
    for field in FIELDS:
        child = action.find(field)
        text = (child.text or "") if child is not None else ""
        lines.append(f"\t<{field}>{escape(text)}</{field}>")
    for flag in FLAGS:
        if action.find(flag) is not None:
            lines.append(f"\t<{flag}/>")
    lines.append("</action>")
    return "\n".join(lines)


def write_actions(path: Path, actions: list[ET.Element]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    parts = ['<?xml version="1.0" encoding="UTF-8"?>', "<actions>"]
    parts.extend(serialize_action(action) for action in actions)
    parts.append("</actions>")
    data = "\n".join(parts) + "\n"

    tmp = path.with_name(path.name + f".tmp.{os.getpid()}")
    tmp.write_text(data, encoding="utf-8")
    if path.exists():
        shutil.copymode(path, tmp)
    else:
        os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def make_element(index: int, action: dict[str, str], helper: str) -> ET.Element:
    elem = ET.Element("action")
    values = {
        "icon": action["icon"],
        "name": action["name"],
        "submenu": action["submenu"],
        "unique-id": f"{ID_PREFIX}{index:04d}",
        "command": action["command"],
        "description": "Convert & Compress",
        "range": "",
        "patterns": "*",
    }
    for key, value in values.items():
        child = ET.SubElement(elem, key)
        child.text = value
    flags = {
        "image": "image-files",
        "video": "video-files",
        "audio": "audio-files",
    }
    ET.SubElement(elem, flags[action["kind"]])
    return elem


def cmd_install(uca_path: Path, helper: str) -> int:
    if not Path(helper).is_file():
        print(f"warning: helper not found yet at {helper} (Thunar will call it when present)",
              file=sys.stderr)
    existing = read_actions(uca_path)
    kept = [
        action
        for action in existing
        if not (action.findtext("unique-id") or "").startswith(ID_PREFIX)
    ]
    removed = len(existing) - len(kept)

    actions = build_actions(helper)
    new_elements = [make_element(i + 1, action, helper) for i, action in enumerate(actions)]

    if uca_path.exists():
        backup = uca_path.with_name(uca_path.name + ".media-convert.bak")
        if not backup.exists():
            shutil.copy2(uca_path, backup)
            print(f"Backed up {uca_path} to {backup}")

    write_actions(uca_path, kept + new_elements)
    print(
        f"Installed {len(new_elements)} Convert & Compress actions in {uca_path}"
        + (f" (replaced {removed} old ones)" if removed else "")
    )
    return 0


def cmd_remove(uca_path: Path) -> int:
    if not uca_path.exists():
        print(f"No {uca_path} found; nothing to remove.")
        return 0
    existing = read_actions(uca_path)
    kept = [
        action
        for action in existing
        if not (action.findtext("unique-id") or "").startswith(ID_PREFIX)
    ]
    removed = len(existing) - len(kept)
    if removed:
        write_actions(uca_path, kept)
    print(f"Removed {removed} Convert & Compress actions from {uca_path}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", nargs="?", default="install", choices=["install", "remove"])
    parser.add_argument(
        "--helper",
        default=os.environ.get("MEDIA_CONVERT_HELPER")
        or os.path.expanduser("~/.local/bin/media-convert-helper"),
        help="absolute path to media-convert-helper",
    )
    parser.add_argument("--uca", type=Path, default=default_uca_path(),
                        help="path to Thunar's uca.xml")
    args = parser.parse_args()

    uca_path = args.uca.expanduser()
    if args.command == "install":
        helper = str(Path(args.helper).expanduser().resolve())
        return cmd_install(uca_path, helper)
    return cmd_remove(uca_path)


if __name__ == "__main__":
    raise SystemExit(main())
