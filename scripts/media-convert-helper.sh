#!/usr/bin/env bash
#
# Convert & Compress — helper script used by Thunar custom actions.
#
# Usage: media-convert-helper.sh <action> <file> [file...]
#
# Action syntax (colon separated):
#   img:convert:<fmt>              convert to fmt (jpeg png webp avif heic jxl tiff bmp gif ico pdf)
#   img:compress:<fmt>:<size>      convert to fmt and compress under <size> (250KB 500KB 1MB 2MB 5MB custom)
#   img:resize:<fmt>:<key>         convert to fmt and resize (3840 2560 1920 1280 800 50 25 custom)
#   video:convert:<target>         convert to target (mp4 mp4-hevc webm-vp9 webm-av1 mkv mov avi gif)
#   video:compress:<target>:<size> convert to target and compress under <size> MB (5 10 20 custom)
#   audio:<fmt>                    convert/extract audio (mp3 ogg opus flac wav m4a aac wma aiff)
#
# Set MEDIA_CONVERT_NO_GUI=1 to disable notifications/dialogs (for testing).

set -u

APP_NAME="Convert & Compress"
ACTION="${1:-}"
if [[ -z "$ACTION" || $# -lt 2 ]]; then
    echo "Usage: $0 <action> <file> [file...]" >&2
    exit 2
fi
shift
FILES=("$@")
TOTAL=${#FILES[@]}

IFS=':' read -r -a APARTS <<< "$ACTION"
ACT_KIND="${APARTS[0]:-}"
ACT_SUB="${APARTS[1]:-}"
ACT_ARG1="${APARTS[2]:-}"
ACT_ARG2="${APARTS[3]:-}"

# Detect available tools portably across distributions.
MAGICK=()
IDENTIFY=()
HAS_MAGICK=0
if command -v magick >/dev/null 2>&1; then
    MAGICK=(magick)
    IDENTIFY=(magick identify)
    HAS_MAGICK=1
elif command -v convert >/dev/null 2>&1; then
    MAGICK=(convert)
    IDENTIFY=(identify)
    HAS_MAGICK=1
fi

# Hardware video encoder selection (filled by hw_detect).
HW_H264=""
HW_HEVC=""
HW_VP9=""
HW_AV1=""
HW_VAAPI_DEVICE=""
HW_ENC_LIST=""

# Progress bar state (zenity reads percentages from a FIFO).
PROG_ACTIVE=0
PROG_FD=""
PROG_PID=""
PROG_FIFO=""

# Anime 2x upscaler backend (waifu2x-ncnn-vulkan with the anime style model).
ANIME2X_BIN=""
ANIME2X_MODEL=""

# ---------------------------------------------------------------------------
# GUI helpers (notifications, error dialogs, progress bar)
# ---------------------------------------------------------------------------

have_gui() {
    [[ -z "${MEDIA_CONVERT_NO_GUI:-}" ]] || return 1
    [[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] || return 1
    command -v zenity >/dev/null 2>&1 || command -v kdialog >/dev/null 2>&1
}

notify() { # notify <icon> <summary> [body]
    local icon="$1" summary="$2" body="${3:-}"
    if ! have_gui; then
        if [[ -n "$body" ]]; then
            printf '%s: %s\n' "$summary" "$body"
        else
            printf '%s\n' "$summary"
        fi
        return 0
    fi
    if command -v notify-send >/dev/null 2>&1; then
        notify-send -a "$APP_NAME" -i "$icon" "$summary" "$body" 2>/dev/null || true
    elif command -v zenity >/dev/null 2>&1; then
        zenity --notification --text="$summary${body:+ — $body}" >/dev/null 2>&1 &
    else
        kdialog --title "$APP_NAME" --passivepopup "$summary${body:+ — $body}" 5 >/dev/null 2>&1 &
    fi
}

show_error() {
    local msg="$1"
    if have_gui; then
        if command -v zenity >/dev/null 2>&1; then
            zenity --error --title="$APP_NAME" --no-markup --width=520 --text="$msg" >/dev/null 2>&1 || true
        else
            kdialog --title "$APP_NAME" --icon dialog-error --error "$msg" >/dev/null 2>&1 || true
        fi
    else
        printf '%s: %s\n' "$APP_NAME" "$msg" >&2
    fi
}

ask_text() { # ask_text <title> <message> <default>
    if command -v zenity >/dev/null 2>&1; then
        zenity --entry --title="$1" --no-markup --text="$2" --entry-text="$3" --width=520 2>/dev/null
    else
        kdialog --title "$1" --inputbox "$2" "$3" 2>/dev/null
    fi
}

# A single zenity progress window is fed with percentages through a FIFO.
progress_start() { # progress_start [initial text]
    local text="${1:-Preparing…}"
    have_gui || return 0
    command -v zenity >/dev/null 2>&1 || return 0

    PROG_FIFO=$(mktemp -u "${TMPDIR:-/tmp}/cc-prog.XXXXXX") || return 0
    mkfifo "$PROG_FIFO" || { PROG_FIFO=""; return 0; }
    zenity --progress --title="$APP_NAME" --no-markup --text="$text" --percentage=0 \
        --auto-close --width=460 <"$PROG_FIFO" >/dev/null 2>&1 &
    PROG_PID=$!
    # Open read-write so opening the FIFO never blocks waiting for the reader.
    exec {PROG_FD}<>"$PROG_FIFO"
    PROG_ACTIVE=1
}

progress_update() { # progress_update <percent> [label]
    local pct="$1"
    [[ "$PROG_ACTIVE" == 1 ]] || return 0
    [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    printf '%s\n' "$pct" >&"$PROG_FD" 2>/dev/null || true
}

progress_close() {
    if [[ "$PROG_ACTIVE" == 1 ]]; then
        printf '100\n' >&"$PROG_FD" 2>/dev/null || true
        exec {PROG_FD}>&-
        wait "$PROG_PID" 2>/dev/null || true
        PROG_PID=""
        PROG_ACTIVE=0
    fi
    if [[ -n "${PROG_PID:-}" ]]; then
        kill "$PROG_PID" 2>/dev/null || true
        PROG_PID=""
    fi
    if [[ -n "${PROG_FIFO:-}" ]]; then
        rm -f "$PROG_FIFO"
        PROG_FIFO=""
    fi
}

trap progress_close EXIT

# ---------------------------------------------------------------------------
# Misc helpers
# ---------------------------------------------------------------------------

LAST_ERROR=""
LAST_OUT_PATH=""

split_name() { # split_name <path> -> sets DIR, BASE, STEM, EXT
    DIR=$(dirname -- "$1")
    BASE=$(basename -- "$1")
    if [[ "$BASE" == ?*.* ]]; then
        STEM="${BASE%.*}"
        EXT="${BASE##*.}"
    else
        STEM="$BASE"
        EXT=""
    fi
}

unique_output() { # unique_output <dir> <stem> <suffix> <ext> -> prints path
    local dir="$1" stem="$2" suffix="$3" ext="$4" cand n=1
    if [[ -n "$ext" ]]; then
        cand="$dir/${stem}${suffix}.${ext}"
    else
        cand="$dir/${stem}${suffix}"
    fi
    while [[ -e "$cand" ]]; do
        if [[ -n "$ext" ]]; then
            cand="$dir/${stem}${suffix} (${n}).${ext}"
        else
            cand="$dir/${stem}${suffix} (${n})"
        fi
        n=$((n + 1))
    done
    printf '%s\n' "$cand"
}

format_bytes() {
    awk -v b="${1:-0}" 'BEGIN {
        if (b >= 1073741824) printf "%.2f GB", b / 1073741824;
        else if (b >= 1048576) printf "%.2f MB", b / 1048576;
        else if (b >= 1024) printf "%.1f KB", b / 1024;
        else printf "%d B", b;
    }'
}

parse_size_bytes() { # "500KB" "1.5MB" "2GB" plain number = MB -> bytes, or -1
    awk -v s="$1" 'BEGIN {
        t = toupper(s); gsub(/[[:space:]]/, "", t);
        unit = 1048576; v = t;
        if (t ~ /KB$/) { unit = 1024; sub(/KB$/, "", v) }
        else if (t ~ /MB$/) { unit = 1048576; sub(/MB$/, "", v) }
        else if (t ~ /GB$/) { unit = 1073741824; sub(/GB$/, "", v) }
        else if (t ~ /K$/) { unit = 1024; sub(/K$/, "", v) }
        else if (t ~ /M$/) { unit = 1048576; sub(/M$/, "", v) }
        if (v !~ /^[0-9]+(\.[0-9]+)?$/ || v + 0 <= 0) { print -1; exit }
        printf "%.0f\n", v * unit
    }'
}

size_label_from_bytes() { # canonical short label, e.g. 1MB / 500KB
    awk -v b="$1" 'BEGIN {
        if (b >= 1048576) {
            v = b / 1048576;
            if (v == int(v)) printf "%dMB\n", v;
            else { s = sprintf("%.2f", v); sub(/0+$/, "", s); sub(/\.$/, "", s); printf "%sMB\n", s }
        } else if (b >= 1024) {
            v = b / 1024;
            if (v == int(v)) printf "%dKB\n", v;
            else { s = sprintf("%.1f", v); sub(/0+$/, "", s); sub(/\.$/, "", s); printf "%sKB\n", s }
        } else printf "%dB\n", b;
    }'
}

fmt_ext() {
    case "$1" in
        jpeg) printf 'jpg' ;;
        *) printf '%s' "$1" ;;
    esac
}

fmt_name() {
    case "$1" in
        jpeg) printf 'JPEG' ;;
        png) printf 'PNG' ;;
        webp) printf 'WebP' ;;
        avif) printf 'AVIF' ;;
        heic) printf 'HEIC' ;;
        jxl) printf 'JXL' ;;
        tiff) printf 'TIFF' ;;
        bmp) printf 'BMP' ;;
        gif) printf 'GIF' ;;
        ico) printf 'ICO' ;;
        pdf) printf 'PDF' ;;
        mp3) printf 'MP3' ;;
        ogg) printf 'OGG (Vorbis)' ;;
        opus) printf 'Opus' ;;
        flac) printf 'FLAC' ;;
        wav) printf 'WAV' ;;
        m4a) printf 'M4A (AAC)' ;;
        aac) printf 'AAC' ;;
        wma) printf 'WMA' ;;
        aiff) printf 'AIFF' ;;
        *) printf '%s' "$1" ;;
    esac
}

video_target_ext() {
    case "$1" in
        mp4|mp4-hevc) printf 'mp4' ;;
        webm-vp9|webm-av1) printf 'webm' ;;
        mkv|mov|avi|gif) printf '%s' "$1" ;;
        *) printf '' ;;
    esac
}

video_target_name() {
    case "$1" in
        mp4) printf 'MP4 (H.264)' ;;
        mp4-hevc) printf 'MP4 (H.265 / HEVC)' ;;
        webm-vp9) printf 'WebM (VP9)' ;;
        webm-av1) printf 'WebM (AV1)' ;;
        mkv) printf 'MKV' ;;
        mov) printf 'MOV' ;;
        avi) printf 'AVI' ;;
        gif) printf 'GIF' ;;
        *) printf '%s' "$1" ;;
    esac
}

probe_duration_us() {
    local d
    d=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 -- "$1" 2>/dev/null)
    awk -v d="$d" 'BEGIN { if (d + 0 > 0) printf "%.0f\n", d * 1000000; else print 0 }'
}

ffmpeg_err() {
    local f="$1" m
    m=$(grep -v '^[[:space:]]*$' -- "$f" 2>/dev/null | tail -n 1 | sed 's/^[[:space:]]*//')
    printf '%s' "${m:-ffmpeg failed}"
}

# Runs ffmpeg with a progress pipe feeding the progress bar.
# Uses globals: PROG_BASE, PROG_SPAN, PROG_LABEL, SRC_DURATION_US.
ffmpeg_job() { # ffmpeg_job <errfile> <ffmpeg args...>
    local errfile="$1"
    shift
    local -a cmd=(ffmpeg -nostdin -hide_banner -loglevel error -y)
    local pct rc

    progress_update "$PROG_BASE" "$PROG_LABEL"

    if [[ "$PROG_ACTIVE" == 1 && "${PROG_SPAN:-0}" -gt 0 && "${SRC_DURATION_US:-0}" -gt 0 ]]; then
        cmd+=(-progress pipe:1)
        "${cmd[@]}" "$@" 2>"$errfile" \
            | awk -v dur="$SRC_DURATION_US" -v base="$PROG_BASE" -v span="$PROG_SPAN" -F= '
                $1 == "out_time_us" || $1 == "out_time_ms" {
                    p = int(($2 * 100) / dur)
                    if (p > 100) p = 100
                    if (p < 0) p = 0
                    if (p != last) {
                        last = p
                        printf "%d\n", base + int((span * p) / 100)
                        fflush()
                    }
                }
                $1 == "progress" && $2 == "end" { printf "%d\n", base + span; fflush() }
            ' \
            | while IFS= read -r pct; do
                progress_update "${pct:-0}" ""
            done
        rc=${PIPESTATUS[0]}
    else
        "${cmd[@]}" "$@" 2>"$errfile"
        rc=$?
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# GPU / hardware video encoding (auto-detected, cached, falls back to CPU)
# ---------------------------------------------------------------------------

hw_probe_encoder() { # hw_probe_encoder <family> <codec> [vaapi_device]
    local family="$1" codec="$2" dev="${3:-}"
    local enc="" pre=() vf=()
    case "$family:$codec" in
        nvenc:h264) enc="h264_nvenc" ;;
        nvenc:hevc) enc="hevc_nvenc" ;;
        nvenc:av1)  enc="av1_nvenc" ;;
        qsv:h264)   enc="h264_qsv" ;;
        qsv:hevc)   enc="hevc_qsv" ;;
        qsv:vp9)    enc="vp9_qsv" ;;
        qsv:av1)    enc="av1_qsv" ;;
        vaapi:h264) enc="h264_vaapi" ;;
        vaapi:hevc) enc="hevc_vaapi" ;;
        vaapi:vp9)  enc="vp9_vaapi" ;;
        vaapi:av1)  enc="av1_vaapi" ;;
        amf:h264)   enc="h264_amf" ;;
        amf:hevc)   enc="hevc_amf" ;;
        amf:av1)    enc="av1_amf" ;;
        *) return 1 ;;
    esac

    if [[ -n "$HW_ENC_LIST" ]] && ! grep -qx -- "$enc" <<< "$HW_ENC_LIST"; then
        return 1
    fi

    case "$family" in
        vaapi)
            [[ -n "$dev" ]] || return 1
            pre=(-vaapi_device "$dev")
            vf=(-vf "format=nv12,hwupload")
            ;;
        qsv)
            vf=(-vf "format=nv12")
            ;;
        nvenc|amf)
            vf=(-vf "format=yuv420p")
            ;;
    esac

    local -a probe=(ffmpeg -nostdin -hide_banner -loglevel error -y
        "${pre[@]}" -f lavfi -i "testsrc2=size=320x240:rate=25:duration=0.4"
        "${vf[@]}" -c:v "$enc" -b:v 500k -f null /dev/null)
    if command -v timeout >/dev/null 2>&1; then
        timeout 15 "${probe[@]}" >/dev/null 2>&1
    else
        "${probe[@]}" >/dev/null 2>&1
    fi
}

hw_detect() {
    HW_H264=""
    HW_HEVC=""
    HW_VP9=""
    HW_AV1=""
    HW_VAAPI_DEVICE=""

    local gpu_pref="${MEDIA_CONVERT_GPU:-1}"
    if [[ "$gpu_pref" == "0" || "$gpu_pref" == "off" || "$gpu_pref" == "false" || "$gpu_pref" == "no" ]]; then
        return 0
    fi

    local families="nvenc qsv vaapi amf"
    if [[ "$gpu_pref" != "1" && "$gpu_pref" != "on" && "$gpu_pref" != "true" && "$gpu_pref" != "yes" && "$gpu_pref" != "auto" ]]; then
        families="$gpu_pref"
    fi

    local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/media-convert"
    local cache_file="$cache_dir/hw-capabilities.env"
    local ffver header k v
    ffver=$(ffmpeg -version 2>/dev/null | head -n 1)
    header="# $ffver gpu=$gpu_pref"

    if [[ -f "$cache_file" ]] && [[ "$(head -n 1 "$cache_file" 2>/dev/null)" == "$header" ]]; then
        while IFS='=' read -r k v; do
            case "$k" in
                HW_H264) HW_H264="$v" ;;
                HW_HEVC) HW_HEVC="$v" ;;
                HW_VP9)  HW_VP9="$v" ;;
                HW_AV1)  HW_AV1="$v" ;;
                HW_VAAPI_DEVICE) HW_VAAPI_DEVICE="$v" ;;
            esac
        done < <(tail -n +2 -- "$cache_file" 2>/dev/null)
        return 0
    fi

    HW_ENC_LIST=$(ffmpeg -hide_banner -encoders 2>/dev/null | awk 'NF >= 2 { print $2 }')

    # Find a working VAAPI render node first (only if VAAPI is allowed)
    case " $families " in
        *" vaapi "*)
            local dev
            for dev in /dev/dri/renderD*; do
                [[ -e "$dev" ]] || continue
                if hw_probe_encoder vaapi h264 "$dev" || hw_probe_encoder vaapi hevc "$dev" \
                    || hw_probe_encoder vaapi vp9 "$dev" || hw_probe_encoder vaapi av1 "$dev"; then
                    HW_VAAPI_DEVICE="$dev"
                    break
                fi
            done
            ;;
    esac

    local codec fam found
    for codec in h264 hevc vp9 av1; do
        found=""
        for fam in $families; do
            case "$fam" in
                nvenc)
                    if [[ ! -e /dev/nvidiactl && ! -e /dev/nvidia0 ]]; then
                        continue
                    fi
                    ;;
                vaapi)
                    [[ -n "$HW_VAAPI_DEVICE" ]] || continue
                    ;;
            esac
            if hw_probe_encoder "$fam" "$codec" "$HW_VAAPI_DEVICE"; then
                found="$fam"
                break
            fi
        done
        case "$codec" in
            h264) HW_H264="$found" ;;
            hevc) HW_HEVC="$found" ;;
            vp9)  HW_VP9="$found" ;;
            av1)  HW_AV1="$found" ;;
        esac
    done

    if mkdir -p "$cache_dir" 2>/dev/null; then
        {
            printf '%s\n' "$header"
            printf 'HW_H264=%s\n' "$HW_H264"
            printf 'HW_HEVC=%s\n' "$HW_HEVC"
            printf 'HW_VP9=%s\n' "$HW_VP9"
            printf 'HW_AV1=%s\n' "$HW_AV1"
            printf 'HW_VAAPI_DEVICE=%s\n' "$HW_VAAPI_DEVICE"
        } > "$cache_file.tmp.$$" 2>/dev/null && mv -f "$cache_file.tmp.$$" "$cache_file" 2>/dev/null || rm -f "$cache_file.tmp.$$"
    fi
}

# Prepares globals for a hardware-encoded ffmpeg command:
#   HW_INPUT_PRE  - options that must come before -i (e.g. -vaapi_device)
#   HW_VF         - video filter chain (software scale + upload/format conversion)
#   HW_VENC_ARGS  - video encoder arguments
prepare_hw_video() { # prepare_hw_video <family> <codec> <quality|bitrate> <value> <scale_width_or_filter>
    local family="$1" codec="$2" mode="$3" value="$4" scale_arg="${5:-0}"
    local enc="" base_vf
    HW_INPUT_PRE=()
    HW_VENC_ARGS=()

    case "$family:$codec" in
        nvenc:h264) enc="h264_nvenc" ;;
        nvenc:hevc) enc="hevc_nvenc" ;;
        nvenc:av1)  enc="av1_nvenc" ;;
        qsv:h264)   enc="h264_qsv" ;;
        qsv:hevc)   enc="hevc_qsv" ;;
        qsv:vp9)    enc="vp9_qsv" ;;
        qsv:av1)    enc="av1_qsv" ;;
        vaapi:h264) enc="h264_vaapi" ;;
        vaapi:hevc) enc="hevc_vaapi" ;;
        vaapi:vp9)  enc="vp9_vaapi" ;;
        vaapi:av1)  enc="av1_vaapi" ;;
        amf:h264)   enc="h264_amf" ;;
        amf:hevc)   enc="hevc_amf" ;;
        amf:av1)    enc="av1_amf" ;;
        *) return 1 ;;
    esac

    if [[ "$scale_arg" =~ ^[0-9]+$ ]]; then
        if (( scale_arg > 0 )); then
            base_vf="scale=${scale_arg}:-2:flags=lanczos"
        else
            base_vf="scale=trunc(iw/2)*2:trunc(ih/2)*2"
        fi
    elif [[ -n "$scale_arg" ]]; then
        base_vf="$scale_arg"
    else
        base_vf="scale=trunc(iw/2)*2:trunc(ih/2)*2"
    fi

    case "$family" in
        vaapi)
            [[ -n "$HW_VAAPI_DEVICE" ]] || return 1
            HW_INPUT_PRE=(-vaapi_device "$HW_VAAPI_DEVICE")
            HW_VF="${base_vf},format=nv12,hwupload"
            if [[ "$mode" == "quality" ]]; then
                HW_VENC_ARGS=(-c:v "$enc" -rc_mode CQP -qp "$value")
            else
                HW_VENC_ARGS=(-c:v "$enc" -rc_mode VBR -b:v "${value}k")
            fi
            ;;
        nvenc)
            HW_VF="${base_vf},format=yuv420p"
            if [[ "$mode" == "quality" ]]; then
                HW_VENC_ARGS=(-c:v "$enc" -rc vbr -cq "$value" -b:v 0)
            else
                HW_VENC_ARGS=(-c:v "$enc" -rc vbr -b:v "${value}k")
            fi
            ;;
        qsv)
            HW_VF="${base_vf},format=nv12"
            if [[ "$mode" == "quality" ]]; then
                HW_VENC_ARGS=(-c:v "$enc" -preset medium -global_quality "$value")
            else
                HW_VENC_ARGS=(-c:v "$enc" -preset medium -b:v "${value}k")
            fi
            ;;
        amf)
            HW_VF="${base_vf},format=nv12"
            if [[ "$mode" == "quality" ]]; then
                HW_VENC_ARGS=(-c:v "$enc" -quality balanced -rc cqp -qp_i "$value" -qp_p "$value")
            else
                HW_VENC_ARGS=(-c:v "$enc" -quality balanced -rc vbr_peak -b:v "${value}k")
            fi
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Anime 2x upscaler backend (waifu2x-ncnn-vulkan, anime style art model)
# ---------------------------------------------------------------------------

anime2x_detect() {
    ANIME2X_BIN=""
    ANIME2X_MODEL=""
    local bin="" model="" dir bdir
    local data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/media-convert/anime2x"

    if [[ -n "${MEDIA_CONVERT_ANIME2X_BIN:-}" && -x "${MEDIA_CONVERT_ANIME2X_BIN}" ]]; then
        bin="$MEDIA_CONVERT_ANIME2X_BIN"
    elif command -v waifu2x-ncnn-vulkan >/dev/null 2>&1; then
        bin=$(command -v waifu2x-ncnn-vulkan)
    elif [[ -x "$data_dir/waifu2x-ncnn-vulkan" ]]; then
        bin="$data_dir/waifu2x-ncnn-vulkan"
    elif [[ -x "$HOME/.local/share/media-convert/anime2x/waifu2x-ncnn-vulkan" ]]; then
        bin="$HOME/.local/share/media-convert/anime2x/waifu2x-ncnn-vulkan"
    else
        return 1
    fi

    if [[ -n "${MEDIA_CONVERT_ANIME2X_MODEL:-}" && -d "${MEDIA_CONVERT_ANIME2X_MODEL}" ]]; then
        model="$MEDIA_CONVERT_ANIME2X_MODEL"
    else
        bdir=$(cd "$(dirname "$bin")" 2>/dev/null && pwd)
        for dir in \
            "$bdir/models-upconv_7_anime_style_art_rgb" \
            "$bdir/../share/waifu2x-ncnn-vulkan/models-upconv_7_anime_style_art_rgb" \
            "/usr/share/waifu2x-ncnn-vulkan/models-upconv_7_anime_style_art_rgb" \
            "/usr/share/waifu2x/models-upconv_7_anime_style_art_rgb" \
            "/usr/local/share/waifu2x-ncnn-vulkan/models-upconv_7_anime_style_art_rgb" \
            "$data_dir/models-upconv_7_anime_style_art_rgb" \
            "$HOME/.local/share/media-convert/anime2x/models-upconv_7_anime_style_art_rgb"; do
            if [[ -d "$dir" ]]; then
                model="$dir"
                break
            fi
        done
        if [[ -z "$model" ]]; then
            for dir in "$bdir/models-cunet" "/usr/share/waifu2x-ncnn-vulkan/models-cunet" "$data_dir/models-cunet"; do
                if [[ -d "$dir" ]]; then
                    model="$dir"
                    break
                fi
            done
        fi
    fi

    [[ -n "$model" ]] || return 1
    ANIME2X_BIN="$bin"
    ANIME2X_MODEL="$model"
    return 0
}

# ---------------------------------------------------------------------------
# Images (ImageMagick)
# ---------------------------------------------------------------------------

image_format_opts() { # image_format_opts <fmt> -> prints newline-separated options
    case "$1" in
        jpeg) printf '%s\n' -quality 88 -background white -alpha remove -alpha off ;;
        png)  printf '%s\n' -quality 92 ;;
        webp) printf '%s\n' -quality 85 ;;
        avif) printf '%s\n' -quality 55 ;;
        heic) printf '%s\n' -quality 60 ;;
        jxl)  printf '%s\n' -quality 85 ;;
        tiff) printf '%s\n' -compress LZW ;;
        bmp)  printf '' ;;
        gif)  printf '%s\n' -layers Optimize ;;
        ico)  printf '%s\n' -define icon:auto-resize=256,128,64,48,32,16 ;;
        pdf)  printf '%s\n' -quality 90 -background white -alpha remove -alpha off ;;
    esac
}

read_image_opts() { # read_image_opts <fmt> -> fills IMG_FMT_OPTS array
    IMG_FMT_OPTS=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && IMG_FMT_OPTS+=("$line")
    done < <(image_format_opts "$1")
}

process_image_convert() { # process_image_convert <src> <fmt>
    local src="$1" fmt="$2"
    local out in_src errf msg
    local -a mopts=()
    LAST_ERROR=""
    LAST_OUT_PATH=""

    split_name "$src"
    in_src="${src}[0]"
    out=$(unique_output "$DIR" "$STEM" "" "$(fmt_ext "$fmt")")
    read_image_opts "$fmt"
    mopts=("${IMG_FMT_OPTS[@]}")

    errf=$(mktemp "${TMPDIR:-/tmp}/cc-img.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    if "${MAGICK[@]}" "$in_src" -auto-orient -strip "${mopts[@]}" "$out" 2>"$errf"; then
        rm -f "$errf"
        LAST_OUT_PATH="$out"
        return 0
    fi
    msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
    rm -f "$errf" "$out"
    LAST_ERROR="${msg:-ImageMagick failed}"
    return 1
}

process_image_resize() { # process_image_resize <src> <fmt> <key>
    local src="$1" fmt="$2" key="$3"
    local geom="" suffix="" out in_src src_ext errf msg
    local -a mopts=()
    LAST_ERROR=""
    LAST_OUT_PATH=""

    split_name "$src"
    case "$key" in
        3840) suffix="_3840px"; geom="3840x3840>" ;;
        2560) suffix="_2560px"; geom="2560x2560>" ;;
        1920) suffix="_1920px"; geom="1920x1920>" ;;
        1280) suffix="_1280px"; geom="1280x1280>" ;;
        800)  suffix="_800px";  geom="800x800>" ;;
        50)   suffix="_50pct";  geom="50%" ;;
        25)   suffix="_25pct";  geom="25%" ;;
        custom) geom="$CUSTOM_GEOM"; suffix="_${CUSTOM_LABEL}" ;;
        *) LAST_ERROR="Unknown resize option: $key"; return 1 ;;
    esac

    out=$(unique_output "$DIR" "$STEM" "$suffix" "$(fmt_ext "$fmt")")
    src_ext="${EXT,,}"

    if [[ "$fmt" == "gif" && "$src_ext" == "gif" ]]; then
        in_src="$src"
        mopts=(-coalesce -resize "$geom" -layers Optimize)
    else
        in_src="${src}[0]"
        read_image_opts "$fmt"
        mopts=(-resize "$geom" "${IMG_FMT_OPTS[@]}")
    fi

    errf=$(mktemp "${TMPDIR:-/tmp}/cc-rsz.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    if "${MAGICK[@]}" "$in_src" -auto-orient -strip "${mopts[@]}" "$out" 2>"$errf"; then
        rm -f "$errf"
        LAST_OUT_PATH="$out"
        return 0
    fi
    msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
    rm -f "$errf" "$out"
    LAST_ERROR="${msg:-ImageMagick failed}"
    return 1
}

process_image_compress() { # process_image_compress <src> <fmt> <spec>
    local src="$1" fmt="$2" spec="$3"
    local target_bytes target_label out in_src src_lc src_fmt file_size
    local dims w h cur_w new_w sz best_q low high mid
    local -a base_opts=() rargs=()
    local errf tmp tmp_best sz5 copy_ext

    LAST_ERROR=""
    LAST_OUT_PATH=""
    split_name "$src"

    case "$fmt" in
        jpeg|png|webp|avif|heic|jxl) ;;
        *) LAST_ERROR="Compression is not supported for $(fmt_name "$fmt") output"; return 1 ;;
    esac

    if [[ "$spec" == "custom" ]]; then
        target_bytes="$CUSTOM_BYTES"
        target_label="$CUSTOM_LABEL"
    else
        target_label="$spec"
        target_bytes=$(parse_size_bytes "$spec")
    fi
    if (( target_bytes <= 0 )); then
        LAST_ERROR="Invalid target size"
        return 1
    fi

    src_lc="${EXT,,}"
    src_fmt="${src_lc/jpeg/jpg}"
    file_size=$(stat -c%s -- "$src" 2>/dev/null || echo 0)
    copy_ext=$(fmt_ext "$fmt")

    # Same format and already under the target: copy unchanged.
    if [[ "$src_fmt" == "$fmt" && "$file_size" -gt 0 && "$file_size" -le "$target_bytes" ]]; then
        out=$(unique_output "$DIR" "$STEM" "_${target_label}" "$copy_ext")
        if cp -- "$src" "$out"; then
            chmod 0644 -- "$out" 2>/dev/null || true
            LAST_OUT_PATH="$out"
            return 0
        fi
        LAST_ERROR="copy failed"
        return 1
    fi

    in_src="${src}[0]"
    dims=$("${IDENTIFY[@]}" -format "%w %h" "$in_src" 2>/dev/null | head -n 1)
    if [[ -z "$dims" ]]; then
        dims=$("${IDENTIFY[@]}" -format "%w %h" "$src" 2>/dev/null | head -n 1)
        in_src="$src"
    fi
    read -r w h <<< "$dims"
    if [[ -z "${w:-}" || -z "${h:-}" ]]; then
        LAST_ERROR="Could not read image dimensions"
        return 1
    fi

    base_opts=(-auto-orient -strip)
    case "$fmt" in
        jpeg) base_opts+=(-background white -alpha remove -alpha off -interlace Plane -define jpeg:optimize-coding=true) ;;
        png)  base_opts+=(-define png:compression-level=9) ;;
        webp) base_opts+=(-define webp:method=6) ;;
    esac

    out=$(unique_output "$DIR" "$STEM" "_${target_label}" "$copy_ext")
    errf=$(mktemp "${TMPDIR:-/tmp}/cc-icmp.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    tmp=$(mktemp "${TMPDIR:-/tmp}/cc-icmp.XXXXXX.${copy_ext}") || { LAST_ERROR="mktemp failed"; rm -f "$errf"; return 1; }
    tmp_best="${tmp}.best"

    cur_w=$w
    rargs=()
    local attempt

    if [[ "$fmt" == "png" ]]; then
        for attempt in {1..10}; do
            if ! "${MAGICK[@]}" "$in_src" "${base_opts[@]}" "${rargs[@]}" -quality 95 "$tmp" 2>"$errf"; then
                LAST_ERROR=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
                rm -f "$errf" "$tmp" "$tmp_best"
                return 1
            fi
            sz=$(stat -c%s -- "$tmp" 2>/dev/null || echo 0)
            if (( sz > 0 && sz <= target_bytes )); then
                mv -f -- "$tmp" "$out"
                chmod 0644 -- "$out" 2>/dev/null || true
                rm -f "$errf" "$tmp_best"
                LAST_OUT_PATH="$out"
                return 0
            fi
            new_w=$(awk -v cw="$cur_w" -v t="$target_bytes" -v s="$sz" \
                'BEGIN { f = sqrt(t / s) * 0.95; nw = int(cw * f); if (nw >= cw) nw = cw - 1; if (nw < 16) nw = 16; print nw }')
            if (( new_w >= cur_w && cur_w <= 16 )); then break; fi
            cur_w=$new_w
            rargs=(-resize "${cur_w}x")
        done
        LAST_ERROR="Could not reach ${target_label} (image is too complex or target too small)"
        rm -f "$errf" "$tmp" "$tmp_best" "$out"
        return 1
    fi

    for attempt in {1..6}; do
        low=5
        high=98
        best_q=0
        sz5=0
        rm -f "$tmp_best"
        while (( low <= high )); do
            mid=$(( (low + high) / 2 ))
            if ! "${MAGICK[@]}" "$in_src" "${base_opts[@]}" "${rargs[@]}" -quality "$mid" "$tmp" 2>"$errf"; then
                LAST_ERROR=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
                rm -f "$errf" "$tmp" "$tmp_best"
                return 1
            fi
            sz=$(stat -c%s -- "$tmp" 2>/dev/null || echo 0)
            if (( mid <= 5 )); then sz5=$sz; fi
            if (( sz > 0 && sz <= target_bytes )); then
                best_q=$mid
                cp -- "$tmp" "$tmp_best" || true
                low=$(( mid + 1 ))
            else
                high=$(( mid - 1 ))
            fi
        done
        if (( best_q > 0 )); then
            if [[ -s "$tmp_best" ]] && (( $(stat -c%s -- "$tmp_best") <= target_bytes )); then
                mv -f -- "$tmp_best" "$out"
                chmod 0644 -- "$out" 2>/dev/null || true
                rm -f "$errf" "$tmp"
                LAST_OUT_PATH="$out"
                return 0
            fi
        fi
        # Even the lowest quality is too large: downscale and try again.
        if (( sz5 <= 0 )); then
            "${MAGICK[@]}" "$in_src" "${base_opts[@]}" "${rargs[@]}" -quality 5 "$tmp" 2>"$errf"
            sz5=$(stat -c%s -- "$tmp" 2>/dev/null || echo 0)
        fi
        if (( sz5 <= 0 )); then
            LAST_ERROR="ImageMagick failed to encode"
            rm -f "$errf" "$tmp" "$tmp_best"
            return 1
        fi
        new_w=$(awk -v cw="$cur_w" -v t="$target_bytes" -v s="$sz5" \
            'BEGIN { f = sqrt(t / s) * 0.92; nw = int(cw * f); if (nw >= cw) nw = cw - 1; if (nw < 16) nw = 16; print nw }')
        if (( new_w >= cur_w && cur_w <= 16 )); then break; fi
        cur_w=$new_w
        rargs=(-resize "${cur_w}x")
    done

    LAST_ERROR="Could not reach ${target_label} (image is too complex or target too small)"
    rm -f "$errf" "$tmp" "$tmp_best" "$out"
    return 1
}

process_image_upscale() { # process_image_upscale <src> <fmt>
    local src="$1" fmt="$2"
    local out tmpdir in_png up_png errf msg
    local -a opts=()

    LAST_ERROR=""
    LAST_OUT_PATH=""
    split_name "$src"

    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/cc-a2xi.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    in_png="$tmpdir/in.png"
    up_png="$tmpdir/out.png"
    errf="$tmpdir/err.txt"
    out=$(unique_output "$DIR" "$STEM" "_anime2x" "$(fmt_ext "$fmt")")

    if ! "${MAGICK[@]}" "${src}[0]" -auto-orient -strip "$in_png" 2>"$errf"; then
        msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
        LAST_ERROR="${msg:-Could not read image}"
        rm -rf "$tmpdir"
        return 1
    fi

    if ! "$ANIME2X_BIN" -i "$in_png" -o "$up_png" -s 2 -n 1 -m "$ANIME2X_MODEL" -f png >/dev/null 2>"$errf"; then
        msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
        LAST_ERROR="${msg:-anime2x upscaling failed}"
        rm -rf "$tmpdir"
        return 1
    fi

    read_image_opts "$fmt"
    opts=("${IMG_FMT_OPTS[@]}")
    if "${MAGICK[@]}" "$up_png" -strip "${opts[@]}" "$out" 2>"$errf"; then
        rm -rf "$tmpdir"
        LAST_OUT_PATH="$out"
        return 0
    fi
    msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
    rm -rf "$tmpdir" "$out"
    LAST_ERROR="${msg:-ImageMagick failed}"
    return 1
}

# ---------------------------------------------------------------------------
# Audio (ffmpeg)
# ---------------------------------------------------------------------------

process_audio() { # process_audio <src> <fmt>  (also used for video -> audio)
    local src="$1" fmt="$2" out="" errf
    local -a args=(-i "$src" -map 0:a:0)
    LAST_ERROR=""
    LAST_OUT_PATH=""

    split_name "$src"

    case "$fmt" in
        mp3)  out=$(unique_output "$DIR" "$STEM" "" "mp3");  args+=(-c:a libmp3lame -q:a 2) ;;
        ogg)  out=$(unique_output "$DIR" "$STEM" "" "ogg");  args+=(-c:a libvorbis -q:a 5) ;;
        opus) out=$(unique_output "$DIR" "$STEM" "" "opus"); args+=(-c:a libopus -b:a 128k) ;;
        flac) out=$(unique_output "$DIR" "$STEM" "" "flac"); args+=(-c:a flac) ;;
        wav)  out=$(unique_output "$DIR" "$STEM" "" "wav");  args+=(-c:a pcm_s16le) ;;
        m4a)  out=$(unique_output "$DIR" "$STEM" "" "m4a");  args+=(-c:a aac -b:a 192k) ;;
        aac)  out=$(unique_output "$DIR" "$STEM" "" "aac");  args+=(-c:a aac -b:a 192k) ;;
        wma)  out=$(unique_output "$DIR" "$STEM" "" "wma");  args+=(-c:a wmav2 -b:a 192k) ;;
        aiff) out=$(unique_output "$DIR" "$STEM" "" "aiff"); args+=(-c:a pcm_s16be) ;;
        *)
            LAST_ERROR="Unknown audio format: $fmt"
            return 1
            ;;
    esac

    SRC_DURATION_US=$(probe_duration_us "$src")
    errf=$(mktemp "${TMPDIR:-/tmp}/cc-aud.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    if ffmpeg_job "$errf" "${args[@]}" "$out"; then
        rm -f "$errf"
        LAST_OUT_PATH="$out"
        return 0
    fi
    LAST_ERROR=$(ffmpeg_err "$errf")
    rm -f "$errf" "$out"
    return 1
}

process_audio_compress() { # process_audio_compress <src> <fmt> <spec>
    local src="$1" fmt="$2" spec="$3"
    local target_bytes target_label out src_lc src_fmt file_size
    local dur_us dur_s kbps min_kbps cap encoder ext
    local -a args=()
    local errf out_size attempt

    LAST_ERROR=""
    LAST_OUT_PATH=""
    split_name "$src"

    case "$fmt" in
        mp3)  ext=mp3;  encoder=libmp3lame; min_kbps=8;  cap=320 ;;
        ogg)  ext=ogg;  encoder=libvorbis;  min_kbps=32; cap=500 ;;
        opus) ext=opus; encoder=libopus;    min_kbps=6;  cap=510 ;;
        m4a)  ext=m4a;  encoder=aac;        min_kbps=8;  cap=320 ;;
        aac)  ext=aac;  encoder=aac;        min_kbps=8;  cap=320 ;;
        wma)  ext=wma;  encoder=wmav2;      min_kbps=8;  cap=320 ;;
        *) LAST_ERROR="Compression is not supported for $(fmt_name "$fmt") output"; return 1 ;;
    esac

    if [[ "$spec" == "custom" ]]; then
        target_bytes="$CUSTOM_BYTES"
        target_label="$CUSTOM_LABEL"
    else
        target_label="$spec"
        target_bytes=$(parse_size_bytes "$spec")
    fi
    if (( target_bytes <= 0 )); then
        LAST_ERROR="Invalid target size"
        return 1
    fi

    src_lc="${EXT,,}"
    case "$src_lc" in
        mp3) src_fmt=mp3 ;;
        ogg) src_fmt=ogg ;;
        opus) src_fmt=opus ;;
        flac) src_fmt=flac ;;
        wav|wave) src_fmt=wav ;;
        m4a) src_fmt=m4a ;;
        aac) src_fmt=aac ;;
        wma) src_fmt=wma ;;
        aif|aiff) src_fmt=aiff ;;
        *) src_fmt="$src_lc" ;;
    esac

    file_size=$(stat -c%s -- "$src" 2>/dev/null || echo 0)
    # Same format and already under the target: copy unchanged.
    if [[ "$src_fmt" == "$fmt" && "$file_size" -gt 0 && "$file_size" -le "$target_bytes" ]]; then
        out=$(unique_output "$DIR" "$STEM" "_${target_label}" "$ext")
        if cp -- "$src" "$out"; then
            chmod 0644 -- "$out" 2>/dev/null || true
            LAST_OUT_PATH="$out"
            return 0
        fi
        LAST_ERROR="copy failed"
        return 1
    fi

    dur_us=$(probe_duration_us "$src")
    if (( dur_us <= 0 )); then
        LAST_ERROR="Could not determine audio duration"
        return 1
    fi
    dur_s=$(awk -v d="$dur_us" 'BEGIN { printf "%.3f", d / 1000000 }')

    # Codec bitrate limits depend on the channel count.
    local channels
    channels=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels \
        -of csv=p=0 -- "$src" 2>/dev/null | head -n 1)
    [[ "$channels" =~ ^[0-9]+$ ]] || channels=2
    case "$fmt" in
        ogg)  if (( channels <= 1 )); then cap=240; else cap=480; fi ;;
        opus) if (( channels <= 1 )); then cap=256; else cap=510; fi ;;
        wma)  cap=192 ;;
        aac|m4a) cap=256 ;;
    esac

    kbps=$(awk -v bytes="$target_bytes" -v dur="$dur_s" -v lo="$min_kbps" -v hi="$cap" 'BEGIN {
        v = int((bytes * 8 * 0.985) / dur / 1000)
        if (v < lo) v = lo
        if (v > hi) v = hi
        print v
    }')

    out=$(unique_output "$DIR" "$STEM" "_${target_label}" "$ext")
    errf=$(mktemp "${TMPDIR:-/tmp}/cc-acmp.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }

    attempt=1
    out_size=0
    while (( attempt <= 3 )); do
        args=(-i "$src" -map 0:a:0 -vn -c:a "$encoder" -b:a "${kbps}k")
        if (( kbps < 32 )); then
            args+=(-ac 1)
            if [[ "$encoder" == "libmp3lame" ]]; then
                if (( kbps < 16 )); then
                    args+=(-ar 11025)
                else
                    args+=(-ar 22050)
                fi
            fi
        fi
        SRC_DURATION_US=$dur_us
        if ! ffmpeg_job "$errf" "${args[@]}" "$out"; then
            LAST_ERROR=$(ffmpeg_err "$errf")
            rm -f "$errf" "$out"
            return 1
        fi
        out_size=$(stat -c%s -- "$out" 2>/dev/null || echo 0)
        if (( out_size <= target_bytes )) || (( attempt >= 3 )); then
            break
        fi
        kbps=$(awk -v k="$kbps" -v t="$target_bytes" -v s="$out_size" -v lo="$min_kbps" 'BEGIN {
            n = int(k * (t / s) * 0.985)
            if (n >= k) n = k - 1
            if (n < lo) n = lo
            print n
        }')
        attempt=$(( attempt + 1 ))
    done
    rm -f "$errf"

    if (( out_size == 0 )); then
        rm -f "$out"
        LAST_ERROR="Encoding produced no output"
        return 1
    fi
    if (( out_size > target_bytes )); then
        rm -f "$out"
        LAST_ERROR="Could not reach ${target_label} (target size is too small for this audio)"
        return 1
    fi
    chmod 0644 -- "$out" 2>/dev/null || true
    LAST_OUT_PATH="$out"
    return 0
}

# ---------------------------------------------------------------------------
# Video conversion (ffmpeg)
# ---------------------------------------------------------------------------

process_video_convert() { # process_video_convert <src> <target> [suffix] [resize_filter]
    local src="$1" target="$2" suffix="${3:-}" resize_filter="${4:-}"
    local out="" errf
    local -a args=()
    local vf="scale=trunc(iw/2)*2:trunc(ih/2)*2"
    if [[ -n "$resize_filter" ]]; then
        vf="$resize_filter"
    fi
    LAST_ERROR=""
    LAST_OUT_PATH=""

    split_name "$src"

    case "$target" in
        mp4)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "mp4")
            args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                -c:v libx264 -preset medium -crf 23 -pix_fmt yuv420p
                -c:a aac -b:a 160k -ac 2 -movflags +faststart)
            ;;
        mp4-hevc)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "mp4")
            args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                -c:v libx265 -preset medium -crf 28 -pix_fmt yuv420p
                -tag:v hvc1 -x265-params log-level=error
                -c:a aac -b:a 160k -ac 2 -movflags +faststart)
            ;;
        webm-vp9)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "webm")
            args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                -c:v libvpx-vp9 -crf 32 -b:v 0 -row-mt 1 -cpu-used 3 -pix_fmt yuv420p
                -c:a libopus -b:a 128k -ac 2)
            ;;
        webm-av1)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "webm")
            args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                -c:v libsvtav1 -preset 8 -crf 35 -pix_fmt yuv420p
                -c:a libopus -b:a 128k -ac 2)
            ;;
        mkv)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "mkv")
            if [[ -n "$resize_filter" ]]; then
                args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                    -c:v libx264 -preset medium -crf 23 -pix_fmt yuv420p
                    -c:a aac -b:a 160k -ac 2)
            else
                args=(-i "$src" -map 0:v:0 -map 0:a:0? -c copy -sn)
            fi
            ;;
        mov)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "mov")
            args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                -c:v libx264 -preset medium -crf 23 -pix_fmt yuv420p
                -c:a aac -b:a 160k -ac 2)
            ;;
        avi)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "avi")
            args=(-i "$src" -map 0:v:0 -map 0:a:0? -vf "$vf"
                -c:v mpeg4 -qscale:v 4
                -c:a libmp3lame -q:a 4 -ac 2)
            ;;
        gif)
            out=$(unique_output "$DIR" "$STEM" "$suffix" "gif")
            args=(-i "$src" -an
                -filter_complex "fps=12,split[s0][s1];[s0]palettegen=max_colors=256:stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=5"
                -loop 0)
            ;;
        *)
            LAST_ERROR="Unknown video target: $target"
            return 1
            ;;
    esac

    SRC_DURATION_US=$(probe_duration_us "$src")
    errf=$(mktemp "${TMPDIR:-/tmp}/cc-vid.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }

    # Try the GPU encoder first when one is available for this codec.
    local codec="" hw_family="" hw_cq="23"
    case "$target" in
        mp4)      codec="h264"; hw_cq=23 ;;
        mov)      codec="h264"; hw_cq=23 ;;
        mkv)      if [[ -n "$resize_filter" ]]; then codec="h264"; hw_cq=23; fi ;;
        mp4-hevc) codec="hevc"; hw_cq=28 ;;
        webm-vp9) codec="vp9";  hw_cq=32 ;;
        webm-av1) codec="av1";  hw_cq=35 ;;
    esac
    if [[ -n "$codec" ]]; then
        case "$codec" in
            h264) hw_family="$HW_H264" ;;
            hevc) hw_family="$HW_HEVC" ;;
            vp9)  hw_family="$HW_VP9" ;;
            av1)  hw_family="$HW_AV1" ;;
        esac
    fi

    if [[ -n "$hw_family" ]] && prepare_hw_video "$hw_family" "$codec" quality "$hw_cq" "$vf"; then
        local -a hwargs=() hwaudio=() hwcont=()
        case "$target" in
            mp4)
                hwaudio=(-c:a aac -b:a 160k -ac 2)
                hwcont=(-movflags +faststart)
                ;;
            mp4-hevc)
                # Note: no -tag:v hvc1 here; VAAPI HEVC produces corrupted
                # frames when the hvc1 tag is forced, so hardware HEVC uses
                # the default hev1 tag.
                hwaudio=(-c:a aac -b:a 160k -ac 2)
                hwcont=(-movflags +faststart)
                ;;
            mov|mkv)
                hwaudio=(-c:a aac -b:a 160k -ac 2)
                ;;
            webm-vp9|webm-av1)
                hwaudio=(-c:a libopus -b:a 128k -ac 2)
                ;;
        esac
        hwargs=("${HW_INPUT_PRE[@]}" -i "$src" -map 0:v:0 -map 0:a:0?
            -vf "$HW_VF" "${HW_VENC_ARGS[@]}" "${hwaudio[@]}" "${hwcont[@]}" "$out")
        if ffmpeg_job "$errf" "${hwargs[@]}"; then
            if [[ -s "$out" ]]; then
                rm -f "$errf"
                LAST_OUT_PATH="$out"
                return 0
            fi
        fi
        rm -f "$out"
    fi

    # CPU fallback (or primary when no GPU encoder is available).
    if ffmpeg_job "$errf" "${args[@]}" "$out"; then
        rm -f "$errf"
        LAST_OUT_PATH="$out"
        return 0
    fi
    LAST_ERROR=$(ffmpeg_err "$errf")
    rm -f "$errf" "$out"
    return 1
}

# ---------------------------------------------------------------------------
# Video resizing (converts to the chosen target format at the same time)
# ---------------------------------------------------------------------------

process_video_resize() { # process_video_resize <src> <target> <key>
    local src="$1" target="$2" key="$3"
    local filter="" label=""
    LAST_ERROR=""
    LAST_OUT_PATH=""

    if [[ "$target" == "gif" ]]; then
        LAST_ERROR="Resizing is not supported for GIF output"
        return 1
    fi

    case "$key" in
        2160|1440|1080|720|480|360)
            filter="scale=-2:'trunc(min(ih,${key})/2)*2'"
            label="${key}p"
            ;;
        50|25)
            filter="scale='trunc(iw*${key}/100/2)*2':'trunc(ih*${key}/100/2)*2'"
            label="${key}pct"
            ;;
        custom)
            filter="$CUSTOM_VIDEO_FILTER"
            label="$CUSTOM_VIDEO_LABEL"
            ;;
        *)
            LAST_ERROR="Unknown video resize option: $key"
            return 1
            ;;
    esac

    if [[ -z "$filter" || -z "$label" ]]; then
        LAST_ERROR="Resize filter is empty"
        return 1
    fi

    process_video_convert "$src" "$target" "_${label}" "$filter"
}

# ---------------------------------------------------------------------------
# Anime 2x video upscaling: extract frames -> waifu2x anime model -> encode
# ---------------------------------------------------------------------------

process_video_upscale() { # process_video_upscale <src> <target>
    local src="$1" target="$2"
    local ext="" out="" tmpdir="" errf="" msg=""
    local dur_us fps afps rfps
    local -a enc_args=()
    local base_pct=$PROG_BASE span=$PROG_SPAN label_base="$PROG_LABEL"
    local -a frames=() chunk_files=()
    local total=0 chunk_start=0 chunk_end=0 idx f name processed pct
    local chunk_size=16
    local -a vf=()

    LAST_ERROR=""
    LAST_OUT_PATH=""

    case "$target" in
        mp4)      ext="mp4";  enc_args=(-c:v libx264 -preset medium -crf 23 -pix_fmt yuv420p -c:a aac -b:a 160k -ac 2 -movflags +faststart) ;;
        mp4-hevc) ext="mp4";  enc_args=(-c:v libx265 -preset medium -crf 28 -pix_fmt yuv420p -tag:v hvc1 -x265-params log-level=error -c:a aac -b:a 160k -ac 2 -movflags +faststart) ;;
        webm-vp9) ext="webm"; enc_args=(-c:v libvpx-vp9 -crf 32 -b:v 0 -row-mt 1 -cpu-used 3 -pix_fmt yuv420p -c:a libopus -b:a 128k -ac 2) ;;
        webm-av1) ext="webm"; enc_args=(-c:v libsvtav1 -preset 8 -crf 35 -pix_fmt yuv420p -c:a libopus -b:a 128k -ac 2) ;;
        mkv)      ext="mkv";  enc_args=(-c:v libx264 -preset medium -crf 23 -pix_fmt yuv420p -c:a aac -b:a 160k -ac 2) ;;
        mov)      ext="mov";  enc_args=(-c:v libx264 -preset medium -crf 23 -pix_fmt yuv420p -c:a aac -b:a 160k -ac 2) ;;
        avi)      ext="avi";  enc_args=(-c:v mpeg4 -qscale:v 4 -c:a libmp3lame -q:a 4 -ac 2) ;;
        *)
            LAST_ERROR="Upscaling is not supported for target: $target"
            return 1
            ;;
    esac

    split_name "$src"
    out=$(unique_output "$DIR" "$STEM" "_anime2x" "$ext")

    dur_us=$(probe_duration_us "$src")
    afps="" rfps=""
    IFS=, read -r afps rfps <<< "$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=avg_frame_rate,r_frame_rate -of csv=p=0 -- "$src" 2>/dev/null | head -n 1)"
    fps=$(awk -v a="${afps:-}" -v b="${rfps:-}" '
        function to_num(x,   t, n) { n = split(x, t, "/"); return (n > 1 && t[2] + 0 > 0) ? t[1] / t[2] : x + 0 }
        BEGIN {
            v = to_num(a); if (v <= 0) v = to_num(b); if (v <= 0) v = 30
            printf "%.6f\n", v
        }')

    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/cc-a2xv.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    mkdir -p "$tmpdir/frames" "$tmpdir/up" "$tmpdir/chunk_in" "$tmpdir/chunk_out"
    errf="$tmpdir/err.txt"

    progress_update "$base_pct" "${label_base} — extracting frames"
    if ! ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" -map 0:v:0 \
        -fps_mode passthrough "$tmpdir/frames/%08d.png" 2>"$errf"; then
        # Older ffmpeg versions do not have -fps_mode
        rm -f "$tmpdir"/frames/*.png
        if ! ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" -map 0:v:0 \
            -vsync 0 "$tmpdir/frames/%08d.png" 2>"$errf"; then
            msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
            LAST_ERROR="${msg:-Could not extract frames}"
            rm -rf "$tmpdir"
            PROG_BASE=$base_pct; PROG_SPAN=$span; PROG_LABEL="$label_base"
            return 1
        fi
    fi

    frames=( "$tmpdir"/frames/*.png )
    if [[ ! -f "${frames[0]:-}" ]]; then
        LAST_ERROR="No video frames were extracted"
        rm -rf "$tmpdir"
        PROG_BASE=$base_pct; PROG_SPAN=$span; PROG_LABEL="$label_base"
        return 1
    fi
    total=${#frames[@]}

    # Upscale frames in small chunks so the progress bar keeps updating.
    chunk_start=0
    while (( chunk_start < total )); do
        chunk_end=$(( chunk_start + chunk_size ))
        (( chunk_end > total )) && chunk_end=$total
        rm -rf "$tmpdir/chunk_in" "$tmpdir/chunk_out"
        mkdir -p "$tmpdir/chunk_in" "$tmpdir/chunk_out"
        for (( idx = chunk_start; idx < chunk_end; idx++ )); do
            name=$(basename -- "${frames[$idx]}")
            ln -s "${frames[$idx]}" "$tmpdir/chunk_in/$name"
        done

        if ! "$ANIME2X_BIN" -i "$tmpdir/chunk_in" -o "$tmpdir/chunk_out" -s 2 -n 1 \
            -m "$ANIME2X_MODEL" -f png >/dev/null 2>"$errf"; then
            msg=$(grep -v '^[[:space:]]*$' "$errf" | tail -n 1)
            LAST_ERROR="${msg:-anime2x upscaling failed}"
            rm -rf "$tmpdir"
            PROG_BASE=$base_pct; PROG_SPAN=$span; PROG_LABEL="$label_base"
            return 1
        fi
        for f in "$tmpdir/chunk_out"/*.png; do
            [[ -e "$f" ]] || continue
            mv -f -- "$f" "$tmpdir/up/"
        done
        chunk_start=$chunk_end
        processed=$chunk_start
        pct=$(awk -v base="$base_pct" -v span="$span" -v done="$processed" -v total="$total" \
            'BEGIN { printf "%d", base + int(span * (0.05 + 0.78 * done / total)) }')
        progress_update "$pct" "${label_base} — upscaling frames with anime2x (${processed}/${total})"
    done

    # Assemble upscaled frames with the original audio into the target format.
    local used=$(( span * 83 / 100 ))
    PROG_BASE=$(( base_pct + used ))
    PROG_SPAN=$(( span - used ))
    PROG_LABEL="${label_base} — encoding"
    SRC_DURATION_US=$dur_us
    if ffmpeg_job "$errf" -framerate "$fps" -start_number 1 -i "$tmpdir/up/%08d.png" -i "$src" \
        -map 0:v:0 -map 1:a:0? -shortest "${enc_args[@]}" "$out"; then
        rm -rf "$tmpdir"
        PROG_BASE=$base_pct; PROG_SPAN=$span; PROG_LABEL="$label_base"
        LAST_OUT_PATH="$out"
        return 0
    fi
    LAST_ERROR=$(ffmpeg_err "$errf")
    rm -rf "$tmpdir" "$out"
    PROG_BASE=$base_pct; PROG_SPAN=$span; PROG_LABEL="$label_base"
    return 1
}

# ---------------------------------------------------------------------------
# Video compression to a target size (two-pass, adaptive downscale)
# ---------------------------------------------------------------------------

process_video_compress() { # process_video_compress <src> <target> <spec|MB> [normal|destroy]
    local src="$1" target="$2" spec="$3" mode="${4:-normal}"
    local mb ext vcodec aenc
    local is_destroy=0
    [[ "$mode" == "destroy" ]] && is_destroy=1
    local -a vopts=() v2opts=()
    local dir base stem src_ext out file_size target_bytes out_suffix
    local dur_us dur_s w h afps rfps fps has_audio
    local video_kbps audio_kbps scale_w vf
    local -a aargs=()
    local passdir passlog errf rc out_size attempt

    LAST_ERROR=""
    LAST_OUT_PATH=""

    if [[ "$spec" == "custom" ]]; then
        mb="$CUSTOM_MB"
    else
        mb="$spec"
    fi
    mb="${mb%MB}"
    mb="${mb%mb}"

    case "$target" in
        mp4)
            ext="mp4"; vcodec="libx264"; vopts=(-preset slow)
            v2opts=(-pix_fmt yuv420p -movflags +faststart); aenc="aac"
            ;;
        mp4-hevc)
            ext="mp4"; vcodec="libx265"
            vopts=(-preset medium -tag:v hvc1 -x265-params log-level=error)
            v2opts=(-pix_fmt yuv420p -movflags +faststart); aenc="aac"
            ;;
        webm-vp9)
            ext="webm"; vcodec="libvpx-vp9"; vopts=(-row-mt 1 -cpu-used 2)
            v2opts=(-pix_fmt yuv420p); aenc="libopus"
            ;;
        webm-av1)
            ext="webm"; vcodec="libsvtav1"; vopts=(-preset 6)
            v2opts=(-pix_fmt yuv420p); aenc="libopus"
            ;;
        mkv)
            ext="mkv"; vcodec="libx264"; vopts=(-preset slow)
            v2opts=(-pix_fmt yuv420p); aenc="aac"
            ;;
        mov)
            ext="mov"; vcodec="libx264"; vopts=(-preset slow)
            v2opts=(-pix_fmt yuv420p -movflags +faststart); aenc="aac"
            ;;
        avi)
            ext="avi"; vcodec="mpeg4"; vopts=()
            v2opts=(); aenc="libmp3lame"
            ;;
        *)
            LAST_ERROR="Size compression is not supported for target: $target"
            return 1
            ;;
    esac

    if (( is_destroy )); then
        case "$target" in
            mp4|mkv|mov) vopts=(-preset fast) ;;
            mp4-hevc)    vopts=(-preset fast -tag:v hvc1 -x265-params log-level=error) ;;
            webm-vp9)    vopts=(-row-mt 1 -cpu-used 5) ;;
            webm-av1)    vopts=(-preset 10) ;;
            avi)         vopts=() ;;
        esac
    fi

    local codec="" hw_family=""
    case "$target" in
        mp4|mkv|mov) codec="h264" ;;
        mp4-hevc)    codec="hevc" ;;
        webm-vp9)    codec="vp9" ;;
        webm-av1)    codec="av1" ;;
    esac
    if [[ -n "$codec" ]]; then
        case "$codec" in
            h264) hw_family="$HW_H264" ;;
            hevc) hw_family="$HW_HEVC" ;;
            vp9)  hw_family="$HW_VP9" ;;
            av1)  hw_family="$HW_AV1" ;;
        esac
    fi

    dir=$(dirname -- "$src")
    base=$(basename -- "$src")
    if [[ "$base" == ?*.* ]]; then
        stem="${base%.*}"
        src_ext="${base##*.}"
    else
        stem="$base"
        src_ext=""
    fi

    target_bytes=$(awk -v mb="$mb" 'BEGIN { printf "%.0f\n", mb * 1048576 }')
    if (( target_bytes <= 0 )); then
        LAST_ERROR="Invalid target size"
        return 1
    fi
    out_suffix="_${mb}MB"
    (( is_destroy )) && out_suffix="_destroyed_${mb}MB"
    file_size=$(stat -c%s -- "$src" 2>/dev/null || echo 0)

    # Already under the target: just convert to the requested format.
    if (( file_size > 0 && file_size <= target_bytes )); then
        if process_video_convert "$src" "$target" "$out_suffix"; then
            out="$LAST_OUT_PATH"
            out_size=$(stat -c%s -- "$out" 2>/dev/null || echo 0)
            if (( out_size <= target_bytes )); then
                return 0
            fi
            rm -f -- "$out"
        else
            return 1
        fi
    fi

    dur_us=$(probe_duration_us "$src")
    if (( dur_us <= 0 )); then
        LAST_ERROR="Could not determine video duration"
        return 1
    fi
    dur_s=$(awk -v d="$dur_us" 'BEGIN { printf "%.3f", d / 1000000 }')

    w="" h="" afps="" rfps=""
    IFS=, read -r w h afps rfps <<< "$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=width,height,avg_frame_rate,r_frame_rate \
        -of csv=p=0 -- "$src" 2>/dev/null | head -n 1)"
    if [[ -z "${w:-}" || -z "${h:-}" ]]; then
        LAST_ERROR="No video stream found"
        return 1
    fi

    fps=$(awk -v a="${afps:-}" -v b="${rfps:-}" '
        function to_num(x,   t, n) { n = split(x, t, "/"); return (n > 1 && t[2] + 0 > 0) ? t[1] / t[2] : x + 0 }
        BEGIN {
            v = to_num(a); if (v <= 0) v = to_num(b); if (v <= 0) v = 30
            printf "%.3f\n", v
        }')

    has_audio=0
    if [[ -n "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_type \
        -of csv=p=0 -- "$src" 2>/dev/null)" ]]; then
        has_audio=1
    fi

    local destroy_audio_kbps=8
    if (( is_destroy )); then
        case "$aenc" in
            libopus)    destroy_audio_kbps=6 ;;
            libmp3lame) destroy_audio_kbps=8 ;;
            *)          destroy_audio_kbps=10 ;;
        esac
    fi

    read -r video_kbps audio_kbps scale_w < <(awk \
        -v dur="$dur_s" -v bytes="$target_bytes" -v w="$w" -v h="$h" -v fps="$fps" -v has_audio="$has_audio" -v destroy="$is_destroy" -v destroy_audio="$destroy_audio_kbps" '
        BEGIN {
            # keep ~1% headroom for container overhead so the first pass
            # lands just under the target (and almost all of the budget is used)
            total = (bytes * 8 * 0.99) / dur / 1000

            audio = 0
            if (has_audio) {
                if (destroy) {
                    # Destroy mode: crush audio to a very low bitrate mono track.
                    audio = destroy_audio + 0
                } else if (total >= 640) audio = 128
                else if (total >= 400) audio = 96
                else if (total >= 220) audio = 64
                else audio = 48
            }
            video = total - audio
            if (video < 16) { print "0 0 0"; exit }

            # Downscale when the video bitrate would be too low for the resolution.
            # Normal mode aims for 0.06 bits per pixel per frame; destroy mode
            # downscales much more aggressively.
            if (destroy) {
                bpp = 0.15
                min_w = 160
            } else {
                bpp = 0.06
                min_w = 256
            }
            need_w = sqrt((video * 1000) / (fps * bpp * (h / w)))
            sw = 0
            if (need_w < w * 0.95) {
                sw = int(need_w / 2) * 2
                if (sw < min_w) sw = min_w
                if (sw >= w) sw = 0
            }
            printf "%d %d %d\n", int(video), audio, sw
        }')

    if (( video_kbps < 16 )); then
        LAST_ERROR="Target ${mb} MB is too small for a ${dur_s} second video"
        return 1
    fi

    if (( scale_w > 0 )); then
        vf="scale=${scale_w}:-2:flags=lanczos"
    else
        vf="scale=trunc(iw/2)*2:trunc(ih/2)*2"
    fi

    if (( is_destroy )); then
        if awk -v f="$fps" 'BEGIN { exit !(f > 15) }'; then
            vf="${vf},fps=15"
        fi
    fi

    if (( has_audio )); then
        if (( is_destroy )); then
            case "$aenc" in
                libopus)    aargs=(-map 0:a:0 -c:a libopus -b:a 6k -ac 1) ;;
                libmp3lame) aargs=(-map 0:a:0 -c:a libmp3lame -b:a 8k -ac 1 -ar 8000) ;;
                *)          aargs=(-map 0:a:0 -c:a aac -b:a 8k -ac 1 -ar 16000) ;;
            esac
        else
            case "$aenc" in
                libopus)    aargs=(-map 0:a:0 -c:a libopus -b:a "${audio_kbps}k" -ac 2) ;;
                libmp3lame) aargs=(-map 0:a:0 -c:a libmp3lame -b:a "${audio_kbps}k" -ac 2) ;;
                *)          aargs=(-map 0:a:0 -c:a aac -b:a "${audio_kbps}k" -ac 2) ;;
            esac
        fi
    fi

    out=$(unique_output "$dir" "$stem" "$out_suffix" "$ext")
    passdir=$(mktemp -d "${TMPDIR:-/tmp}/cc-pass.XXXXXX") || { LAST_ERROR="mktemp failed"; return 1; }
    passlog="$passdir/ffpass"
    errf=$(mktemp "${TMPDIR:-/tmp}/cc-enc.XXXXXX") || { LAST_ERROR="mktemp failed"; rm -rf "$passdir"; return 1; }

    local base_pct=$PROG_BASE
    local span=$PROG_SPAN
    local span1=$(( span / 2 ))
    local span2=$(( span - span1 ))
    local label_base="$PROG_LABEL"

    # Try the GPU encoder first (single-pass ABR). Fall back to CPU two-pass
    # if it fails or if the result is still over the target size.
    # Quality-first default: target-size compression uses CPU two-pass.
    # Set MEDIA_CONVERT_GPU_COMPRESS=1 to prefer faster GPU single-pass ABR.
    if [[ -n "$hw_family" && "${MEDIA_CONVERT_GPU_COMPRESS:-0}" == "1" ]] && (( is_destroy == 0 )); then
        local hw_kbps="$video_kbps"
        local hw_try=1 hw_rc=0 hw_size=0
        local -a hwargs=() hwcont=()
        case "$target" in
            mp4|mp4-hevc|mov) hwcont=(-movflags +faststart) ;;
            *) hwcont=() ;;
        esac

        while (( hw_try <= 2 )); do
            if prepare_hw_video "$hw_family" "$codec" bitrate "$hw_kbps" "$scale_w"; then
                # No forced hvc1 tag for hardware HEVC (breaks VAAPI output).
                hwargs=("${HW_INPUT_PRE[@]}" -i "$src" -map 0:v:0 "${aargs[@]}"
                    -vf "$HW_VF" "${HW_VENC_ARGS[@]}" "${hwcont[@]}" "$out")
                PROG_BASE=$base_pct
                PROG_SPAN=$span
                PROG_LABEL="${label_base} (GPU)"
                ffmpeg_job "$errf" "${hwargs[@]}"
                hw_rc=$?
                hw_size=$(stat -c%s -- "$out" 2>/dev/null || echo 0)
                if (( hw_rc == 0 && hw_size > 0 && hw_size <= target_bytes )); then
                    rm -f "$errf"
                    rm -rf "$passdir"
                    chmod 0644 -- "$out" 2>/dev/null || true
                    LAST_OUT_PATH="$out"
                    return 0
                fi
                rm -f -- "$out"
                if (( hw_rc == 0 && hw_size > target_bytes && hw_try < 2 )); then
                    hw_kbps=$(awk -v k="$hw_kbps" -v t="$target_bytes" -v s="$hw_size"                         'BEGIN { n = int(k * (t / s) * 0.94); if (n < 16) n = 16; print n }')
                    hw_try=$(( hw_try + 1 ))
                    continue
                fi
            else
                rm -f -- "$out"
            fi
            break
        done
        rm -f -- "$out"
        PROG_BASE=$base_pct
        PROG_SPAN=$span
        PROG_LABEL="${label_base}"
    fi

    attempt=1
    out_size=0
    while (( attempt <= 4 )); do
        PROG_BASE=$base_pct
        PROG_SPAN=$span1
        PROG_LABEL="${label_base} — pass 1/2"
        ffmpeg_job "$errf" -i "$src" -map 0:v:0 -vf "$vf" \
            -c:v "$vcodec" "${vopts[@]}" -b:v "${video_kbps}k" \
            -pass 1 -passlogfile "$passlog" -an -f null /dev/null
        rc=$?
        if (( rc != 0 )); then
            LAST_ERROR=$(ffmpeg_err "$errf")
            rm -f "$errf" "$out"
            rm -rf "$passdir"
            return 1
        fi

        PROG_BASE=$(( base_pct + span1 ))
        PROG_SPAN=$span2
        PROG_LABEL="${label_base} — pass 2/2"
        ffmpeg_job "$errf" -i "$src" -map 0:v:0 "${aargs[@]}" -vf "$vf" \
            -c:v "$vcodec" "${vopts[@]}" -b:v "${video_kbps}k" \
            -pass 2 -passlogfile "$passlog" "${v2opts[@]}" "$out"
        rc=$?
        if (( rc != 0 )); then
            LAST_ERROR=$(ffmpeg_err "$errf")
            rm -f "$errf" "$out"
            rm -rf "$passdir"
            return 1
        fi

        out_size=$(stat -c%s -- "$out" 2>/dev/null || echo 0)
        if (( out_size <= target_bytes )) || (( attempt >= 4 )); then
            break
        fi

        # Slightly over target: trim the bitrate just enough and retry.
        video_kbps=$(awk -v v="$video_kbps" -v t="$target_bytes" -v s="$out_size" \
            'BEGIN { r = int(v * (t / s) * 0.995); if (r >= v) r = v - 1; if (r < 16) r = 16; print r }')
        attempt=$(( attempt + 1 ))
    done

    rm -f "$errf"
    rm -rf "$passdir"
    PROG_BASE=$base_pct
    PROG_SPAN=$span

    if (( out_size == 0 )); then
        rm -f "$out"
        LAST_ERROR="Encoding produced no output"
        return 1
    fi
    chmod 0644 -- "$out" 2>/dev/null || true
    LAST_OUT_PATH="$out"
    return 0
}

# ---------------------------------------------------------------------------
# Custom inputs (dialogs)
# ---------------------------------------------------------------------------

CUSTOM_MB=""
CUSTOM_BYTES=0
CUSTOM_LABEL=""
CUSTOM_GEOM=""
CUSTOM_VIDEO_FILTER=""
CUSTOM_VIDEO_LABEL=""

resolve_custom_inputs() {
    local first size ans dims w h num

    if [[ "$ACT_KIND" == "img" && "$ACT_SUB" == "compress" && "$ACT_ARG2" == "custom" ]]; then
        if ! have_gui; then
            show_error "Custom compression requires the graphical dialog"
            exit 1
        fi
        first="${FILES[0]}"
        size=$(stat -c%s -- "$first" 2>/dev/null || echo 0)
        ans=$(ask_text "$APP_NAME" "Target size for the $(fmt_name "$ACT_ARG1") file (e.g. 500KB, 1MB, 1.5MB)

File: $(basename -- "$first")
Current size: $(format_bytes "$size")

Maximum size:" "500KB") || exit 0
        ans=$(printf '%s' "$ans" | tr -d '[:space:]')
        CUSTOM_BYTES=$(parse_size_bytes "$ans")
        if (( CUSTOM_BYTES <= 0 )); then
            show_error "Invalid target size: ${ans:-<empty>}"
            exit 1
        fi
        CUSTOM_LABEL=$(size_label_from_bytes "$CUSTOM_BYTES")
    elif [[ "$ACT_KIND" == "img" && "$ACT_SUB" == "resize" && "$ACT_ARG2" == "custom" ]]; then
        if ! have_gui; then
            show_error "Custom resizing requires the graphical dialog"
            exit 1
        fi
        first="${FILES[0]}"
        dims=$("${IDENTIFY[@]}" -format "%wx%h" "${first}[0]" 2>/dev/null | head -n 1)
        [[ -z "$dims" ]] && dims=$("${IDENTIFY[@]}" -format "%wx%h" "$first" 2>/dev/null | head -n 1)
        ans=$(ask_text "$APP_NAME" "Resize image ($(fmt_name "$ACT_ARG1") output)

File: $(basename -- "$first")
Current size: ${dims:-unknown}

Enter a maximum dimension in pixels, WxH, or a percentage:
  e.g. 1920   1920x1080   50%" "1920") || exit 0
        ans=$(printf '%s' "$ans" | tr -d '[:space:]')
        if [[ "$ans" =~ ^([0-9]+)%$ ]]; then
            num="${BASH_REMATCH[1]}"
            if (( num < 1 || num > 1000 )); then show_error "Invalid percentage: $ans"; exit 1; fi
            CUSTOM_GEOM="${num}%"
            CUSTOM_LABEL="${num}pct"
        elif [[ "$ans" =~ ^([0-9]+)x([0-9]+)$ ]]; then
            w="${BASH_REMATCH[1]}"; h="${BASH_REMATCH[2]}"
            if (( w < 1 || h < 1 )); then show_error "Invalid size: $ans"; exit 1; fi
            CUSTOM_GEOM="${w}x${h}>"
            CUSTOM_LABEL="${w}x${h}"
        elif [[ "$ans" =~ ^([0-9]+)$ ]]; then
            num="${BASH_REMATCH[1]}"
            if (( num < 1 )); then show_error "Invalid size: $ans"; exit 1; fi
            CUSTOM_GEOM="${num}x${num}>"
            CUSTOM_LABEL="${num}px"
        else
            show_error "Invalid resize value: ${ans:-<empty>} (use e.g. 1920, 1920x1080 or 50%)"
            exit 1
        fi
    elif [[ "$ACT_KIND" == "audio" && "$ACT_SUB" == "compress" && "$ACT_ARG2" == "custom" ]]; then
        if ! have_gui; then
            show_error "Custom compression requires the graphical dialog"
            exit 1
        fi
        first="${FILES[0]}"
        size=$(stat -c%s -- "$first" 2>/dev/null || echo 0)
        ans=$(ask_text "$APP_NAME" "Target size for the $(fmt_name "$ACT_ARG1") file (e.g. 500KB, 1MB, 2MB)

File: $(basename -- "$first")
Current size: $(format_bytes "$size")

Maximum size:" "2MB") || exit 0
        ans=$(printf '%s' "$ans" | tr -d '[:space:]')
        CUSTOM_BYTES=$(parse_size_bytes "$ans")
        if (( CUSTOM_BYTES <= 0 )); then
            show_error "Invalid target size: ${ans:-<empty>}"
            exit 1
        fi
        CUSTOM_LABEL=$(size_label_from_bytes "$CUSTOM_BYTES")
    elif [[ "$ACT_KIND" == "video" && ( "$ACT_SUB" == "compress" || "$ACT_SUB" == "destroy" ) && "$ACT_ARG2" == "custom" ]]; then
        if ! have_gui; then
            show_error "Custom compression requires the graphical dialog"
            exit 1
        fi
        first="${FILES[0]}"
        size=$(stat -c%s -- "$first" 2>/dev/null || echo 0)
        local default_mb="5" mode_line=""
        if [[ "$ACT_SUB" == "destroy" ]]; then
            default_mb="1"
            mode_line="Destroy mode: heavy video + audio compression.

"
        fi
        ans=$(ask_text "$APP_NAME" "Target size for the $(video_target_name "$ACT_ARG1") file in MB

${mode_line}File: $(basename -- "$first")
Current size: $(format_bytes "$size")

Enter the maximum size in MB (e.g. 5, 7.5, 15):" "$default_mb") || exit 0
        ans=$(printf '%s' "$ans" | tr ',' '.' | tr -d '[:space:]')
        if ! awk -v v="$ans" 'BEGIN { exit !(v ~ /^[0-9]+(\.[0-9]+)?$/ && v + 0 > 0) }'; then
            show_error "Invalid target size: ${ans:-<empty>}"
            exit 1
        fi
        CUSTOM_MB=$(awk -v v="$ans" 'BEGIN { s = sprintf("%.2f", v); sub(/0+$/, "", s); sub(/\.$/, "", s); print s }')
    elif [[ "$ACT_KIND" == "video" && "$ACT_SUB" == "resize" && "$ACT_ARG2" == "custom" ]]; then
        if ! have_gui; then
            show_error "Custom resizing requires the graphical dialog"
            exit 1
        fi
        first="${FILES[0]}"
        dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
            -of csv=p=0 -- "$first" 2>/dev/null | head -n 1 | tr ',' 'x')
        ans=$(ask_text "$APP_NAME" "Resize video ($(video_target_name "$ACT_ARG1") output)

File: $(basename -- "$first")
Current resolution: ${dims:-unknown}

Enter a maximum height in pixels (e.g. 720) or a percentage (e.g. 50%):" "720") || exit 0
        ans=$(printf '%s' "$ans" | tr -d '[:space:]')
        if [[ "$ans" =~ ^([0-9]+)%$ ]]; then
            num="${BASH_REMATCH[1]}"
            if (( num < 1 || num > 1000 )); then show_error "Invalid percentage: $ans"; exit 1; fi
            CUSTOM_VIDEO_FILTER="scale='trunc(iw*${num}/100/2)*2':'trunc(ih*${num}/100/2)*2'"
            CUSTOM_VIDEO_LABEL="${num}pct"
        elif [[ "$ans" =~ ^([0-9]+)[pP]?$ ]]; then
            num="${BASH_REMATCH[1]}"
            if (( num < 16 )); then show_error "Invalid height: $ans"; exit 1; fi
            CUSTOM_VIDEO_FILTER="scale=-2:'trunc(min(ih,${num})/2)*2'"
            CUSTOM_VIDEO_LABEL="${num}p"
        else
            show_error "Invalid resize value: ${ans:-<empty>} (use e.g. 720 or 50%)"
            exit 1
        fi
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

check_dependencies() {
    if [[ "$ACT_KIND" == "img" ]] && (( HAS_MAGICK == 0 )); then
        show_error "ImageMagick is required for image conversion (install 'magick' or 'convert')."
        exit 1
    fi
    if [[ "$ACT_KIND" == "video" || "$ACT_KIND" == "audio" ]]; then
        if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
            show_error "ffmpeg and ffprobe are required for audio/video conversion."
            exit 1
        fi
    fi
    if [[ "$ACT_SUB" == "upscale" ]]; then
        if ! anime2x_detect; then
            show_error "The anime2x upscaler backend is not installed. Run scripts/install-anime2x.sh (installs waifu2x-ncnn-vulkan with anime models) or install waifu2x-ncnn-vulkan."
            exit 1
        fi
    fi
}

check_dependencies
resolve_custom_inputs

if [[ "$ACT_KIND" == "video" ]]; then
    hw_detect
fi

declare -a ERRORS=()
OK=0
FAIL=0

VERB="Converted"
JOB_TITLE="Processing"

if [[ "$ACT_KIND" == "img" ]]; then
    case "$ACT_SUB" in
        convert)
            VERB="Converted"
            JOB_TITLE="Converting to $(fmt_name "$ACT_ARG1")"
            ;;
        compress)
            VERB="Compressed"
            if [[ "$ACT_ARG2" == "custom" ]]; then
                JOB_TITLE="Compressing $(fmt_name "$ACT_ARG1") to ${CUSTOM_LABEL}"
            else
                JOB_TITLE="Compressing $(fmt_name "$ACT_ARG1") to ${ACT_ARG2}"
            fi
            ;;
        resize)
            VERB="Resized"
            JOB_TITLE="Resizing to $(fmt_name "$ACT_ARG1")"
            ;;
        upscale)
            VERB="Upscaled"
            JOB_TITLE="Upscaling to $(fmt_name "$ACT_ARG1") 2x (anime2x)"
            ;;
    esac
elif [[ "$ACT_KIND" == "video" ]]; then
    case "$ACT_SUB" in
        convert)
            VERB="Converted"
            JOB_TITLE="Converting to $(video_target_name "$ACT_ARG1")"
            ;;
        compress)
            VERB="Compressed"
            if [[ "$ACT_ARG2" == "custom" ]]; then
                JOB_TITLE="Compressing $(video_target_name "$ACT_ARG1") to ${CUSTOM_MB} MB"
            else
                JOB_TITLE="Compressing $(video_target_name "$ACT_ARG1") to ${ACT_ARG2} MB"
            fi
            ;;
        destroy)
            VERB="Destroyed"
            if [[ "$ACT_ARG2" == "custom" ]]; then
                JOB_TITLE="Destroying $(video_target_name "$ACT_ARG1") to ${CUSTOM_MB} MB"
            else
                JOB_TITLE="Destroying $(video_target_name "$ACT_ARG1") to ${ACT_ARG2} MB"
            fi
            ;;
        resize)
            VERB="Resized"
            JOB_TITLE="Resizing to $(video_target_name "$ACT_ARG1")"
            ;;
        upscale)
            VERB="Upscaled"
            JOB_TITLE="Upscaling to $(video_target_name "$ACT_ARG1") 2x (anime2x)"
            ;;
    esac
elif [[ "$ACT_KIND" == "audio" ]]; then
    if [[ "$ACT_SUB" == "compress" ]]; then
        VERB="Compressed"
        if [[ "$ACT_ARG2" == "custom" ]]; then
            JOB_TITLE="Compressing $(fmt_name "$ACT_ARG1") to ${CUSTOM_LABEL}"
        else
            JOB_TITLE="Compressing $(fmt_name "$ACT_ARG1") to ${ACT_ARG2}"
        fi
    else
        VERB="Converted"
        JOB_TITLE="Converting audio to $(fmt_name "$ACT_SUB")"
    fi
fi

# Progress dialog only makes sense for the potentially slow ffmpeg jobs.
if [[ "$ACT_KIND" == "video" || "$ACT_KIND" == "audio" ]]; then
    progress_start "$JOB_TITLE"
fi

idx=0
for src in "${FILES[@]}"; do
    idx=$((idx + 1))
    PROG_BASE=$(( (idx - 1) * 100 / TOTAL ))
    PROG_SPAN=$(( idx * 100 / TOTAL - PROG_BASE ))
    PROG_LABEL="${JOB_TITLE}: $(basename -- "$src") (${idx}/${TOTAL})"
    LAST_ERROR=""
    LAST_OUT_PATH=""
    ok=0

    if [[ ! -f "$src" ]]; then
        LAST_ERROR="Not a regular file"
    elif [[ "$ACT_KIND" == "img" ]]; then
        case "$ACT_SUB" in
            convert)
                [[ -n "$ACT_ARG1" ]] && process_image_convert "$src" "$ACT_ARG1" && ok=1
                ;;
            compress)
                if [[ -n "$ACT_ARG1" && -n "$ACT_ARG2" ]]; then
                    process_image_compress "$src" "$ACT_ARG1" "$ACT_ARG2" && ok=1
                fi
                ;;
            resize)
                if [[ -n "$ACT_ARG1" && -n "$ACT_ARG2" ]]; then
                    process_image_resize "$src" "$ACT_ARG1" "$ACT_ARG2" && ok=1
                fi
                ;;
            upscale)
                [[ -n "$ACT_ARG1" ]] && process_image_upscale "$src" "$ACT_ARG1" && ok=1
                ;;
        esac
    elif [[ "$ACT_KIND" == "video" ]]; then
        case "$ACT_SUB" in
            convert)
                [[ -n "$ACT_ARG1" ]] && process_video_convert "$src" "$ACT_ARG1" && ok=1
                ;;
            compress)
                if [[ -n "$ACT_ARG1" && -n "$ACT_ARG2" ]]; then
                    process_video_compress "$src" "$ACT_ARG1" "$ACT_ARG2" normal && ok=1
                fi
                ;;
            destroy)
                if [[ -n "$ACT_ARG1" && -n "$ACT_ARG2" ]]; then
                    process_video_compress "$src" "$ACT_ARG1" "$ACT_ARG2" destroy && ok=1
                fi
                ;;
            resize)
                if [[ -n "$ACT_ARG1" && -n "$ACT_ARG2" ]]; then
                    process_video_resize "$src" "$ACT_ARG1" "$ACT_ARG2" && ok=1
                fi
                ;;
            upscale)
                [[ -n "$ACT_ARG1" ]] && process_video_upscale "$src" "$ACT_ARG1" && ok=1
                ;;
        esac
    elif [[ "$ACT_KIND" == "audio" ]]; then
        if [[ "$ACT_SUB" == "compress" ]]; then
            if [[ -n "$ACT_ARG1" && -n "$ACT_ARG2" ]]; then
                process_audio_compress "$src" "$ACT_ARG1" "$ACT_ARG2" && ok=1
            fi
        else
            [[ -n "$ACT_SUB" ]] && process_audio "$src" "$ACT_SUB" && ok=1
        fi
    fi

    if (( ok )); then
        OK=$((OK + 1))
    else
        FAIL=$((FAIL + 1))
        ERRORS+=("$(basename -- "$src"): ${LAST_ERROR:-failed}")
    fi
    progress_update $(( idx * 100 / TOTAL )) ""
done

progress_update 100 ""
progress_close

if (( FAIL == 0 )); then
    notify "dialog-ok-apply" "$APP_NAME" "${VERB} ${OK} file(s)."
elif (( OK > 0 )); then
    notify "dialog-warning" "$APP_NAME" "${VERB} ${OK} file(s); ${FAIL} failed."
fi

if (( FAIL > 0 )); then
    msg=""
    for e in "${ERRORS[@]}"; do
        msg+="$e"$'\n'
    done
    show_error "Some files could not be processed:"$'\n'"$msg"
    exit 1
fi
exit 0
