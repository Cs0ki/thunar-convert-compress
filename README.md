# Thunar Convert & Compress

A port of [Cs0ki/dolphin-convert-compress](https://github.com/Cs0ki/dolphin-convert-compress)
to **Thunar** on XFCE.

Right-click a file in Thunar → **Convert** → choose the target format and action:

- **Convert** to another format (keeps the original resolution)
- **Compress / Destroy** to a target file size (images, audio, video)
- **Resize** images and videos (keeps the aspect ratio)
- **Extract audio** from videos
- **Upscale 2x (anime2x)** with waifu2x-ncnn-vulkan, if installed

The conversion engine is the upstream `media-convert-helper.sh`, adapted to use
**zenity** (preinstalled on XFCE) instead of KDE's `kdialog` for custom-size
entries, errors and the progress bar.

## How it works on Thunar

Thunar has no dynamic file-item-action plugin API like Dolphin. Thunar 4.20+
supports nested **custom actions** (submenu paths separated by `/`), so the
installer writes one custom action per menu leaf into
`~/.config/Thunar/uca.xml`, using the `image-files` / `video-files` /
`audio-files` filters. Only the relevant category is shown for the selected
files.

## Requirements

- Thunar 4.20 or newer (nested custom actions)
- `bash`, `ffmpeg` / `ffprobe` for audio and video
- `zenity` and `notify-send` for dialogs and progress
- `imagemagick` for image conversion (`sudo pacman -S imagemagick` on Arch)
- optional: waifu2x-ncnn-vulkan for **Upscale 2x (anime2x)**:
  `./scripts/install-anime2x.sh`

## Install

```bash
./scripts/install.sh
```

Then close all Thunar windows and reopen Thunar (or `pkill -x thunar; thunar &`).
The helper is installed to `~/.local/bin/media-convert-helper`. A backup of the
original `uca.xml` is saved as `uca.xml.media-convert.bak`.

## Uninstall

```bash
./scripts/uninstall.sh
```

## Notes / differences from the Dolphin plugin

- Thunar custom actions are static, so format entries already matching the
  source format (e.g. "Convert to JPEG" for a JPEG) are still shown. The helper
  never overwrites files and adds a suffix (`name (1).jpg`) instead.
- XFCE's zenity progress bar only shows the percentage and the job title, not
  the per-file / pass label that the KDE progress dialog shows.
- The video HEVC submenu is labelled **MP4 (HEVC)** because Thunar uses `/` as
  the submenu separator; the leaf action keeps the full `H.265 / HEVC` name.

## License

MIT (same as upstream). See `LICENSE`.
