#!/bin/bash

# ==============================================================================
# Title: ViCo - Recursive Video Compressor (Stable Edition)
# Description: Robust video optimizer with interactive TUI.
#              Fixes MP4 subtitle incompatibilities and path handling.
# Dependencies: bash, ffmpeg, ffprobe, dialog
# ==============================================================================

# --- 1. ENVIRONMENT SETUP & SANITIZATION ---

# Immediately capture the directory the user called the script from
USER_INVOCATION_DIR="$PWD"

# Prevent "shell-init" errors by moving to a safe directory if the current one is unstable
if ! pwd >/dev/null 2>&1; then
    cd "${HOME:-/tmp}" || exit 1
fi

# Determine absolute path to defaults
if command -v realpath &> /dev/null; then
    DEFAULT_START_DIR=$(realpath "$USER_INVOCATION_DIR")
else
    DEFAULT_START_DIR="$USER_INVOCATION_DIR"
fi

# --- 2. CONFIGURATION DEFAULTS ---
CFG_DIR="$DEFAULT_START_DIR"
CFG_RES="1080"
CFG_CODEC="264"
CFG_CRF="23"
CFG_AUDIO="copy"       # 'copy' or 'downmix'
CFG_HW="auto"          # 'auto', 'cpu', 'nvenc', 'qsv', 'vaapi'
CFG_SUBS="false"       # 'true' or 'false'
CFG_OVERWRITE="true"   # 'true' or 'false'
CFG_RECURSIVE="true"   # 'true' or 'false'
CFG_HTML="false"       # 'true' or 'false'
CFG_DEBUG="false"      # 'true' or 'false'
CFG_REPROBE_HW="false" # 'true' or 'false'

# Internal Global Variables
STATS_QUEUE_TOTAL=0
STATS_TOTAL=0
STATS_ENCODED=0
STATS_SKIPPED=0
STATS_FAILED=0
STATS_START=0
TOTAL_BYTES_BEFORE=0
TOTAL_BYTES_AFTER=0
TOTAL_BYTES_SAVED=0
CURRENT_TEMP=""
REPORT_DATA=()
HW_DEVICE=""
HW_LIBVA_DRIVER=""
HW_QSV_MODE=""
HW_PROBE_LAST_ERR=""
PROFILE_DIR="${VICO_PROFILE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/vico/profiles}"
HW_CACHE_DIR="${VICO_HW_CACHE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/vico}"
ACTIVE_PROFILE=""

# --- 3. CLEANUP & TRAPS ---

cleanup_exit() {
    echo ""
    echo "!!! Process Interrupted !!!"
    if [ -n "$CURRENT_TEMP" ] && [ -f "$CURRENT_TEMP" ]; then
        echo "Removing incomplete file: $CURRENT_TEMP"
        rm -f "$CURRENT_TEMP"
    fi
    # Restore cursor if dialog messed it up
    clear
    echo "Exited."
    exit 1
}
trap cleanup_exit SIGINT SIGTERM

# --- 4. HARDWARE DETECTION ENGINE ---

get_hw_cache_file() {
    echo "${HW_CACHE_DIR}/hw_cache_h${CFG_CODEC}.conf"
}

save_hw_cache() {
    local cache_file
    cache_file=$(get_hw_cache_file)
    mkdir -p "$HW_CACHE_DIR" 2>/dev/null || return 1
    cat <<EOF > "$cache_file"
CFG_HW=$CFG_HW
HW_DEVICE=$HW_DEVICE
HW_LIBVA_DRIVER=$HW_LIBVA_DRIVER
HW_QSV_MODE=$HW_QSV_MODE
EOF
}

load_hw_cache() {
    local cache_file
    cache_file=$(get_hw_cache_file)
    [ -f "$cache_file" ] || return 1

    local c_hw="" c_dev="" c_drv="" c_qmode=""
    local key val
    while IFS='=' read -r key val; do
        case "$key" in
            CFG_HW)          c_hw="$val" ;;
            HW_DEVICE)       c_dev="$val" ;;
            HW_LIBVA_DRIVER) c_drv="$val" ;;
            HW_QSV_MODE)     c_qmode="$val" ;;
        esac
    done < "$cache_file"

    case "$c_hw" in
        nvenc|qsv|vaapi) ;;
        *) return 1 ;;
    esac

    # If a DRM device path was cached, ensure it still exists
    if [ -n "$c_dev" ] && [ ! -e "$c_dev" ]; then
        return 1
    fi

    CFG_HW="$c_hw"
    HW_DEVICE="$c_dev"
    HW_LIBVA_DRIVER="$c_drv"
    HW_QSV_MODE="$c_qmode"
    return 0
}

# Return the FFmpeg video encoder name for a given hardware backend and CFG_CODEC
get_hw_encoder_name() {
    local hw="$1"
    case "$hw" in
        nvenc)
            [ "$CFG_CODEC" == "265" ] && echo "hevc_nvenc" || echo "h264_nvenc"
            ;;
        qsv)
            [ "$CFG_CODEC" == "265" ] && echo "hevc_qsv" || echo "h264_qsv"
            ;;
        vaapi)
            [ "$CFG_CODEC" == "265" ] && echo "hevc_vaapi" || echo "h264_vaapi"
            ;;
        *)
            echo ""
            ;;
    esac
}

# Verify a hardware path actually works by running a tiny 1-frame encode
# through it. ffmpeg -encoders only proves the encoder was compiled in, not
# that the GPU/driver is present and usable, so probe before committing.
# Captures stderr into HW_PROBE_LAST_ERR for diagnostics if all probes fail.
probe_hardware() {
    local hw="$1"
    local dev="${2:-}"
    local driver="${3:-}"
    local qsv_mode="${4:-vaapi}"
    local v_enc
    v_enc=$(get_hw_encoder_name "$hw")
    local cmd=()

    case "$hw" in
        nvenc)
            cmd=(timeout 15s ffmpeg -hide_banner -nostdin -v warning -hwaccel cuda -hwaccel_output_format cuda
                 -f lavfi -i "testsrc2=size=320x240:rate=25" -frames:v 1
                 -c:v "$v_enc" -f null -)
            ;;
        qsv)
            local init_args=()
            if [ "$qsv_mode" == "direct" ]; then
                init_args=(-init_hw_device "qsv=hw,child_device=$dev" -filter_hw_device "hw")
            else
                init_args=(-init_hw_device "vaapi=va:$dev" -init_hw_device "qsv=hw@va" -filter_hw_device "hw")
            fi
            cmd=(timeout 15s ffmpeg -hide_banner -nostdin -v warning
                 "${init_args[@]}"
                 -f lavfi -i "testsrc2=size=320x240:rate=25" -frames:v 1
                 -vf "format=nv12,hwupload=extra_hw_frames=64,format=qsv"
                 -c:v "$v_enc" -f null -)
            if [ -n "$driver" ]; then
                cmd=(env "LIBVA_DRIVER_NAME=$driver" "${cmd[@]}")
            fi
            ;;
        vaapi)
            cmd=(timeout 15s ffmpeg -hide_banner -nostdin -v warning -vaapi_device "$dev"
                 -f lavfi -i "testsrc2=size=320x240:rate=25" -frames:v 1
                 -vf "format=nv12,hwupload" -c:v "$v_enc" -f null -)
            if [ -n "$driver" ]; then
                cmd=(env "LIBVA_DRIVER_NAME=$driver" "${cmd[@]}")
            fi
            ;;
        *)
            HW_PROBE_LAST_ERR="Unsupported hardware backend: $hw"
            return 1
            ;;
    esac

    local out rc
    out=$("${cmd[@]}" 2>&1 >/dev/null)
    rc=$?
    if [ $rc -ne 0 ]; then
        if [ $rc -eq 124 ]; then
            HW_PROBE_LAST_ERR="${out:+$out | }timed out after 15s (exit 124)"
        elif [ -n "$out" ]; then
            HW_PROBE_LAST_ERR="$out (exit $rc)"
        else
            HW_PROBE_LAST_ERR="exit code $rc"
        fi
    else
        HW_PROBE_LAST_ERR=""
    fi
    return $rc
}

detect_hardware() {
    # If manually set to CPU (--no-hw or Force CPU in menu), skip hardware detection
    if [ "$CFG_HW" == "cpu" ]; then return; fi

    # Reuse cached hardware config if present (skip probing for fast startup)
    if [ "$CFG_HW" == "auto" ] && [ "$CFG_REPROBE_HW" != "true" ]; then
        if load_hw_cache; then
            if [ "$CFG_DEBUG" == "true" ]; then
                echo "Loaded cached HW config: $(get_hw_cache_file)"
            fi
            return
        fi
    fi

    local ffmpeg_encoders
    ffmpeg_encoders=$(ffmpeg -hide_banner -encoders 2>/dev/null)

    # Collect all available DRM render nodes (a system with multiple GPUs may
    # expose the Intel iGPU on renderD129 instead of renderD128).
    local render_nodes=()
    local dev
    for dev in /dev/dri/renderD*; do
        if [ -e "$dev" ]; then
            render_nodes+=("$dev")
        fi
    done
    if [ ${#render_nodes[@]} -eq 0 ] && [ -e "/dev/dri/card0" ]; then
        render_nodes+=("/dev/dri/card0")
    fi

    # Build candidate list in preference order, checking that the target codec's
    # encoder (H.264 or H.265) is actually compiled into ffmpeg.
    local candidates=()
    local requested_hw="$CFG_HW"
    local hw v_enc
    for hw in nvenc qsv vaapi; do
        if [ "$requested_hw" != "auto" ] && [ "$requested_hw" != "$hw" ]; then
            continue
        fi
        v_enc=$(get_hw_encoder_name "$hw")
        if echo "$ffmpeg_encoders" | grep -qw "$v_enc"; then
            candidates+=("$hw")
        fi
    done

    local probe_errors=()

    for hw in "${candidates[@]}"; do
        if [ "$hw" == "nvenc" ]; then
            if probe_hardware "nvenc"; then
                CFG_HW="nvenc"
                HW_DEVICE=""
                HW_LIBVA_DRIVER=""
                HW_QSV_MODE=""
                save_hw_cache
                return
            fi
            probe_errors+=("  [nvenc] ${HW_PROBE_LAST_ERR:-probe failed}")
        elif [ "$hw" == "qsv" ]; then
            if [ ${#render_nodes[@]} -eq 0 ]; then
                probe_errors+=("  [qsv] no DRM render node found under /dev/dri/")
                continue
            fi
            for dev in "${render_nodes[@]}"; do
                local qmode drv
                for qmode in direct vaapi; do
                    for drv in "iHD" ""; do
                        if probe_hardware "qsv" "$dev" "$drv" "$qmode"; then
                            CFG_HW="qsv"
                            HW_DEVICE="$dev"
                            HW_LIBVA_DRIVER="$drv"
                            HW_QSV_MODE="$qmode"
                            save_hw_cache
                            return
                        fi
                        local drv_lbl="${drv:-auto}"
                        probe_errors+=("  [qsv:$qmode dev=$dev driver=$drv_lbl] ${HW_PROBE_LAST_ERR:-probe failed}")
                    done
                done
            done
        elif [ "$hw" == "vaapi" ]; then
            if [ ${#render_nodes[@]} -eq 0 ]; then
                probe_errors+=("  [vaapi] no DRM render node found under /dev/dri/")
                continue
            fi
            for dev in "${render_nodes[@]}"; do
                local drv
                for drv in "" "iHD"; do
                    if probe_hardware "vaapi" "$dev" "$drv"; then
                        CFG_HW="vaapi"
                        HW_DEVICE="$dev"
                        HW_LIBVA_DRIVER="$drv"
                        HW_QSV_MODE=""
                        save_hw_cache
                        return
                    fi
                    local drv_lbl="${drv:-auto}"
                    probe_errors+=("  [vaapi dev=$dev driver=$drv_lbl] ${HW_PROBE_LAST_ERR:-probe failed}")
                done
            done
        fi
    done

    # Hardware encoding was requested/expected, but no hardware encoder works.
    # Stop immediately and print full diagnostics instead of silently falling back to CPU.
    echo "" >&2
    echo "!!! ERROR: Unable to initialize any hardware video encoder (H.$CFG_CODEC). Stopping. !!!" >&2
    if [ ${#candidates[@]} -eq 0 ]; then
        echo "No supported hardware encoders (nvenc/qsv/vaapi) for H.$CFG_CODEC were found in ffmpeg." >&2
    else
        echo "--- Hardware probe diagnostics ---" >&2
        local err_line
        for err_line in "${probe_errors[@]}"; do
            echo "$err_line" >&2
        done
        echo "----------------------------------" >&2
    fi
    echo "If you want to run software (CPU) encoding instead, pass --no-hw (or select 'Force CPU' in the menu)." >&2
    exit 1
}



# --- 5. DEPENDENCY CHECK ---

check_dependencies() {
    local missing=()
    for cmd in ffmpeg ffprobe dialog; do
        if ! command -v "$cmd" &> /dev/null; then missing+=("$cmd"); fi
    done

    if [ ${#missing[@]} -gt 0 ]; then
        echo "Missing dependencies: ${missing[*]}"
        # ffprobe ships inside the ffmpeg package on all distros - map it so we
        # never ask apt/dnf/pacman for a nonexistent "ffprobe" package, which
        # aborts the whole install (e.g. "E: Unable to locate package ffprobe")
        local pkgs=()
        for m in "${missing[@]}"; do
            local pkg="$m"
            [ "$m" == "ffprobe" ] && pkg="ffmpeg"
            local dup=false
            for p in "${pkgs[@]}"; do
                [ "$p" == "$pkg" ] && dup=true
            done
            [ "$dup" == "false" ] && pkgs+=("$pkg")
        done
        if [ -f /etc/os-release ]; then
            . /etc/os-release
            case "$ID" in
                ubuntu|debian|pop|kali) sudo apt-get update && sudo apt-get install -y "${pkgs[@]}" ;;
                fedora|centos|rhel)     sudo dnf install -y "${pkgs[@]}" ;;
                arch|manjaro)           sudo pacman -S --noconfirm "${pkgs[@]}" ;;
                *) echo "Install manually."; exit 1 ;;
            esac
        else
            exit 1
        fi
    fi
}

# --- 5b. USAGE & SETTINGS PROFILES ---

usage() {
    cat <<EOF
Usage: $(basename "$0") [FLAGS] [DIRECTORY] [CRF]

Flags:
  -h, --help                Show this help message
  --menu                    Launch interactive TUI menu
  -r, --res VAL             Max vertical resolution (480, 720, 1080, 2160; never upscales)
  -c, --codec VAL           Video codec: 264 (H.264) or 265 (H.265)
  --no-hw                   Force software CPU encoding
  --reprobe-hw              Ignore cached hardware config and re-probe encoders
  --downmix                 Downmix audio to Stereo AAC (default: copy)
  --no-recursive            Process only the target folder
  --html                    Generate live HTML report (vico_report.html)
  --debug                   Show verbose target/hardware/libva diagnostic output
  -k, --keep                Keep original files (save as *_optimized.mp4)
  -s, --subs                Download subtitles if missing
  -p, --profile NAME        Load a saved settings profile
  --save-profile NAME       Save current settings as a profile
  --list-profiles           List saved settings profiles
  --delete-profile NAME     Delete a saved settings profile
EOF
    exit 0
}

validate_profile_name() {
    local name="$1"
    [[ -n "$name" && "$name" =~ ^[A-Za-z0-9._-]+$ ]]
}

save_profile() {
    local name="$1"
    if ! validate_profile_name "$name"; then
        echo "Error: Invalid profile name '$name'. Use only letters, numbers, '.', '_', or '-'." >&2
        return 1
    fi
    mkdir -p "$PROFILE_DIR" || return 1
    local pfile="$PROFILE_DIR/${name}.profile"
    cat <<EOF > "$pfile"
CFG_RES=$CFG_RES
CFG_CODEC=$CFG_CODEC
CFG_CRF=$CFG_CRF
CFG_AUDIO=$CFG_AUDIO
CFG_HW=$CFG_HW
CFG_SUBS=$CFG_SUBS
CFG_OVERWRITE=$CFG_OVERWRITE
CFG_RECURSIVE=$CFG_RECURSIVE
CFG_HTML=$CFG_HTML
EOF
    ACTIVE_PROFILE="$name"
    return 0
}

load_profile() {
    local name="$1"
    if ! validate_profile_name "$name"; then
        echo "Error: Invalid profile name '$name'." >&2
        return 1
    fi
    local pfile="$PROFILE_DIR/${name}.profile"
    if [ ! -f "$pfile" ]; then
        echo "Error: Profile '$name' not found in $PROFILE_DIR." >&2
        return 1
    fi
    local key val
    while IFS='=' read -r key val; do
        case "$key" in
            CFG_RES)       CFG_RES="$val" ;;
            CFG_CODEC)     CFG_CODEC="$val" ;;
            CFG_CRF)       CFG_CRF="$val" ;;
            CFG_AUDIO)     CFG_AUDIO="$val" ;;
            CFG_HW)        CFG_HW="$val" ;;
            CFG_SUBS)      CFG_SUBS="$val" ;;
            CFG_OVERWRITE) CFG_OVERWRITE="$val" ;;
            CFG_RECURSIVE) CFG_RECURSIVE="$val" ;;
            CFG_HTML)      CFG_HTML="$val" ;;
        esac
    done < "$pfile"
    ACTIVE_PROFILE="$name"
    return 0
}

delete_profile() {
    local name="$1"
    if ! validate_profile_name "$name"; then
        echo "Error: Invalid profile name '$name'." >&2
        return 1
    fi
    local pfile="$PROFILE_DIR/${name}.profile"
    if [ ! -f "$pfile" ]; then
        echo "Error: Profile '$name' not found." >&2
        return 1
    fi
    rm -f "$pfile" || return 1
    [ "$ACTIVE_PROFILE" == "$name" ] && ACTIVE_PROFILE=""
    return 0
}

list_profiles() {
    if [ ! -d "$PROFILE_DIR" ]; then
        echo "No profiles saved yet ($PROFILE_DIR)."
        return 0
    fi
    local found=false
    local pfile
    for pfile in "$PROFILE_DIR"/*.profile; do
        [ -f "$pfile" ] || continue
        found=true
        local pname
        pname=$(basename "$pfile" .profile)
        local summary
        summary=$(tr '\n' ' ' < "$pfile" | sed 's/CFG_//g; s/ $//')
        echo "  $pname: $summary"
    done
    if [ "$found" == "false" ]; then
        echo "No profiles saved yet ($PROFILE_DIR)."
    fi
}

manage_profiles_menu() {
    while true; do
        local p_choice
        p_choice=$(dialog --stdout --clear --backtitle "ViCo - Video Compressor" \
            --title "Settings Profiles" \
            --menu "Profile directory: $PROFILE_DIR" 15 65 5 \
            "1" "Load Profile" \
            "2" "Save Current Settings as Profile" \
            "3" "Delete Profile" \
            "0" "Back to Main Menu") || return

        case "$p_choice" in
            1)
                local items=()
                local pfile
                if [ -d "$PROFILE_DIR" ]; then
                    for pfile in "$PROFILE_DIR"/*.profile; do
                        [ -f "$pfile" ] || continue
                        local pname desc
                        pname=$(basename "$pfile" .profile)
                        desc=$(awk -F= '/^CFG_RES=/{r=$2} /^CFG_CODEC=/{c=$2} /^CFG_CRF=/{q=$2} /^CFG_HW=/{h=$2} END{printf "%sp H.%s CRF:%s HW:%s", r, c, q, h}' "$pfile")
                        items+=("$pname" "$desc")
                    done
                fi
                if [ ${#items[@]} -eq 0 ]; then
                    dialog --msgbox "No saved profiles found." 7 45
                    continue
                fi
                local chosen
                chosen=$(dialog --stdout --title "Load Profile" --menu "Select a profile to load:" 16 65 8 "${items[@]}") || continue
                if load_profile "$chosen"; then
                    dialog --msgbox "Loaded profile '$chosen'." 7 45
                fi
                ;;
            2)
                local pname
                pname=$(dialog --stdout --inputbox "Enter profile name (letters, numbers, ., _, -):" 9 60 "$ACTIVE_PROFILE") || continue
                if save_profile "$pname"; then
                    dialog --msgbox "Saved profile '$pname'." 7 45
                else
                    dialog --msgbox "Invalid profile name '$pname'.\nUse only letters, numbers, '.', '_', or '-'." 8 55
                fi
                ;;
            3)
                local items=()
                local pfile
                if [ -d "$PROFILE_DIR" ]; then
                    for pfile in "$PROFILE_DIR"/*.profile; do
                        [ -f "$pfile" ] || continue
                        local pname
                        pname=$(basename "$pfile" .profile)
                        items+=("$pname" "Delete this profile")
                    done
                fi
                if [ ${#items[@]} -eq 0 ]; then
                    dialog --msgbox "No saved profiles to delete." 7 45
                    continue
                fi
                local chosen
                chosen=$(dialog --stdout --title "Delete Profile" --menu "Select a profile to delete:" 16 60 8 "${items[@]}") || continue
                if dialog --yesno "Delete profile '$chosen'?" 7 45; then
                    delete_profile "$chosen"
                    dialog --msgbox "Deleted profile '$chosen'." 7 45
                fi
                ;;
            0) return ;;
        esac
    done
}

# --- 6. INTERACTIVE MENU SYSTEM ---

show_menu() {
    # Validate initial directory
    if [ ! -d "$CFG_DIR" ]; then CFG_DIR="$DEFAULT_START_DIR"; fi

    local selection="1"

    while true; do
        # Dynamic labels
        local lbl_audio="Copy Audio (Intact)"
        [ "$CFG_AUDIO" == "downmix" ] && lbl_audio="Stereo AAC (Re-encode)"
        
        local lbl_hw="Auto-Detect"
        [ "$CFG_HW" == "cpu" ] && lbl_hw="Force CPU"

        local lbl_rec="Yes"
        [ "$CFG_RECURSIVE" == "false" ] && lbl_rec="No (Current Folder)"

        local lbl_subs="Skip"
        [ "$CFG_SUBS" == "true" ] && lbl_subs="Download"

        local lbl_html="No"
        [ "$CFG_HTML" == "true" ] && lbl_html="Yes"

        local lbl_profile="${ACTIVE_PROFILE:-None}"

        local choice
        choice=$(dialog --stdout --clear --backtitle "ViCo - Video Compressor" \
            --title "Main Menu" \
            --default-item "$selection" \
            --menu "Target: $CFG_DIR" 23 70 13 \
            "1" "START PROCESSING" \
            "2" "Directory Select" \
            "3" "Max Resolution [${CFG_RES}p]" \
            "4" "Codec [H.$CFG_CODEC]" \
            "5" "Quality CRF [$CFG_CRF]" \
            "6" "Audio [$lbl_audio]" \
            "7" "Hardware [$lbl_hw]" \
            "8" "Recursion [$lbl_rec]" \
            "9" "Subtitles [$lbl_subs]" \
            "10" "HTML Report [$lbl_html]" \
            "11" "Profiles [$lbl_profile]" \
            "0" "Exit") || exit 0

        selection="$choice"

        case $choice in
            1) break ;;
            2)
                # File Browser
                # Ensure trailing slash to force directory entry
                local start_browse="${CFG_DIR%/}/"
                local new_dir
                new_dir=$(dialog --stdout --title "Choose Directory" --dselect "$start_browse" 14 70)
                if [ -n "$new_dir" ]; then
                    CFG_DIR="${new_dir%/}"
                    [ -z "$CFG_DIR" ] && CFG_DIR="/"
                fi
                ;;
            3)
                local s480="off" s720="off" s1080="off" s2160="off"
                case "$CFG_RES" in
                    480) s480="on" ;;
                    720) s720="on" ;;
                    2160) s2160="on" ;;
                    *) s1080="on" ;;
                esac
                local res_sel
                res_sel=$(dialog --stdout --radiolist "Max Vertical Resolution (never upscales)" 15 55 5 \
                    "480" "480p (SD)" "$s480" \
                    "720" "720p (HD)" "$s720" \
                    "1080" "1080p (FHD)" "$s1080" \
                    "2160" "2160p (4K)" "$s2160")
                [ -n "$res_sel" ] && CFG_RES="$res_sel"
                ;;
            4)
                local s264="off" s265="off"
                [ "$CFG_CODEC" == "265" ] && s265="on" || s264="on"
                local codec_sel
                codec_sel=$(dialog --stdout --radiolist "Video Codec" 15 50 5 \
                    "264" "H.264 (AVC)" "$s264" \
                    "265" "H.265 (HEVC)" "$s265")
                [ -n "$codec_sel" ] && CFG_CODEC="$codec_sel"
                ;;
            5)
                local crf_sel
                crf_sel=$(dialog --stdout --inputbox "CRF Value (18-28).\nLower = Better Quality, Larger File." 10 60 "$CFG_CRF")
                [ -n "$crf_sel" ] && CFG_CRF="$crf_sel"
                ;;
            6)
                local scopy="off" sdown="off"
                [ "$CFG_AUDIO" == "downmix" ] && sdown="on" || scopy="on"
                local aud_res
                aud_res=$(dialog --stdout --radiolist "Audio Strategy" 15 60 5 \
                    "copy" "Copy Streams (Best Quality)" "$scopy" \
                    "downmix" "Downmix to Stereo AAC" "$sdown")
                [ -n "$aud_res" ] && CFG_AUDIO="$aud_res"
                ;;
            7)
                local sauto="off" scpu="off"
                [ "$CFG_HW" == "cpu" ] && scpu="on" || sauto="on"
                local hw_res
                hw_res=$(dialog --stdout --radiolist "Hardware Acceleration" 15 60 5 \
                    "auto" "Auto-Detect Best" "$sauto" \
                    "cpu" "Force CPU" "$scpu")
                [ -n "$hw_res" ] && CFG_HW="$hw_res"
                ;;
            8)
                [ "$CFG_RECURSIVE" == "true" ] && CFG_RECURSIVE="false" || CFG_RECURSIVE="true"
                ;;
            9)
                [ "$CFG_SUBS" == "true" ] && CFG_SUBS="false" || CFG_SUBS="true"
                ;;
            10)
                [ "$CFG_HTML" == "true" ] && CFG_HTML="false" || CFG_HTML="true"
                ;;
            11)
                manage_profiles_menu
                ;;
            0) clear; exit 0 ;;
        esac
    done
    clear
}

# --- 7. CORE PROCESSING ENGINE ---

format_bytes() {
    local bytes="$1"
    local sign=""
    if [ "$bytes" -lt 0 ]; then
        sign="-"
        bytes=$(( -bytes ))
    fi
    if command -v numfmt >/dev/null 2>&1; then
        echo "${sign}$(numfmt --to=iec-i --suffix=B "$bytes")"
    else
        awk -v b="$bytes" -v s="$sign" 'BEGIN {
            if (b >= 1073741824) printf "%s%.2fGiB", s, b/1073741824;
            else if (b >= 1048576) printf "%s%.2fMiB", s, b/1048576;
            else if (b >= 1024) printf "%s%.1fKiB", s, b/1024;
            else printf "%s%dB", s, b;
        }'
    fi
}

format_duration() {
    local dur="$1"
    printf "%02d:%02d:%02d" $((dur/3600)) $(((dur%3600)/60)) $((dur%60))
}

print_ongoing_stats() {
    local elapsed=$((SECONDS - STATS_START))
    local elapsed_str
    elapsed_str=$(format_duration "$elapsed")
    local saved_str
    saved_str=$(format_bytes "$TOTAL_BYTES_SAVED")
    local pct_str=""
    if [ "$TOTAL_BYTES_BEFORE" -gt 0 ]; then
        local total_pct
        total_pct=$(awk "BEGIN {printf \"%.1f\", ($TOTAL_BYTES_SAVED / $TOTAL_BYTES_BEFORE) * 100}")
        pct_str=" (${total_pct}%)"
    fi
    local progress="${STATS_TOTAL}"
    if [ "$STATS_QUEUE_TOTAL" -gt 0 ]; then
        progress="${STATS_TOTAL}/${STATS_QUEUE_TOTAL}"
    fi
    echo "  [Stats ${progress}] Encoded: ${STATS_ENCODED} | Skipped: ${STATS_SKIPPED} | Failed: ${STATS_FAILED} | Elapsed: ${elapsed_str} | Space Saved: ${saved_str}${pct_str}"
}

process_video_file() {
    local input_file="$1"
    
    # Skip logic
    if [[ "$input_file" == *"_optimized.mp4" ]]; then return; fi
    if [[ "$input_file" == *".temp_vico.mp4" ]]; then return; fi

    STATS_TOTAL=$((STATS_TOTAL + 1))
    local basename=$(basename "$input_file")
    local dirname=$(dirname "$input_file")
    local name_no_ext="${basename%.*}"
    local temp_file="$dirname/${name_no_ext}.temp_vico.mp4"
    
    # Set global for trap
    CURRENT_TEMP="$temp_file"

    # Destination
    local final_file
    if [ "$CFG_OVERWRITE" == "true" ]; then
        final_file="$dirname/${name_no_ext}.mp4"
    else
        final_file="$dirname/${name_no_ext}_optimized.mp4"
    fi

    if [ "$STATS_QUEUE_TOTAL" -gt 0 ]; then
        echo "[$STATS_TOTAL/$STATS_QUEUE_TOTAL] $basename"
    else
        echo "[$STATS_TOTAL] $basename"
    fi

    # 1. Validation
    if ! ffprobe -v error -select_streams v:0 -show_entries stream=codec_type "$input_file" < /dev/null 2>/dev/null | grep -q "video"; then
        echo "    > Invalid video. Skipping."
        return
    fi

    local start_size=$(stat -c%s "$input_file")

    # 1b. Probe resolution - skip if already within target parameters (+/-10%),
    #     and never upscale when source resolution is lower than CFG_RES.
    local probe_h
    probe_h=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of default=noprint_wrappers=1:nokey=1 "$input_file" < /dev/null 2>/dev/null)
    local target_h="$CFG_RES"
    local effective_h="$CFG_RES"
    if [[ "$probe_h" =~ ^[0-9]+$ ]] && [[ "$target_h" =~ ^[0-9]+$ ]]; then
        # Skip when the current height is within 10% of the configured resolution
        if awk "BEGIN { exit !(($probe_h >= 0.90 * $target_h) && ($probe_h <= 1.10 * $target_h)) }"; then
            echo "    > Within required parameters: ${probe_h}p is within 10% of target ${target_h}p. Skipping."
            STATS_SKIPPED=$((STATS_SKIPPED + 1))
            print_ongoing_stats
            return
        fi
        # Never upscale: if source height is below configured target, encode at source height
        if [ "$probe_h" -lt "$target_h" ] && [ "$probe_h" -ge 2 ]; then
            effective_h=$(( probe_h - (probe_h % 2) ))
            echo "    > Source (${probe_h}p) is lower than target (${target_h}p); converting at ${effective_h}p (no upscaling)."
        fi
    fi

    # 2. Subtitles (Optional)
    if [ "$CFG_SUBS" == "true" ]; then
        # Check for embedded subs
        if ! ffprobe -v error -select_streams s -show_entries stream=index -of csv=p=0 "$input_file" < /dev/null 2>/dev/null | grep -q .; then
            local slang="${LANG%%_*}"
            [ -z "$slang" ] && slang="en"
            # Run in background with timeout to avoid hanging
            timeout 20s subliminal download -l "$slang" "$input_file" < /dev/null >/dev/null 2>&1
        fi
    fi

    # 3. Construct FFmpeg Arguments (Using Arrays for Safety)
    local cmd_args=()
    local video_args=()
    local audio_args=()
    
    # Standard Flags
    cmd_args+=("-y" "-nostdin" "-v" "error" "-stats")

    # --- Hardware Setup ---
    local scale_filter="scale=-2:${effective_h}"

    if [ "$CFG_HW" == "nvenc" ]; then
        cmd_args+=("-hwaccel" "cuda" "-hwaccel_output_format" "cuda")
        local v_enc="h${CFG_CODEC}_nvenc"
        [ "$CFG_CODEC" == "265" ] && v_enc="hevc_nvenc"
        video_args+=("-c:v" "$v_enc" "-preset" "p4" "-cq" "$CFG_CRF" "-vf" "$scale_filter")

    elif [ "$CFG_HW" == "qsv" ]; then
        # QSV device init (matching the mode that passed probe_hardware)
        if [ "$HW_QSV_MODE" == "direct" ]; then
            cmd_args+=("-init_hw_device" "qsv=hw,child_device=$HW_DEVICE" "-filter_hw_device" "hw")
        else
            cmd_args+=("-init_hw_device" "vaapi=va:$HW_DEVICE" "-init_hw_device" "qsv=hw@va" "-filter_hw_device" "hw")
        fi
        local v_enc="h${CFG_CODEC}_qsv"
        [ "$CFG_CODEC" == "265" ] && v_enc="hevc_qsv"
        # QSV filter chain
        local qsv_vf="${scale_filter},format=nv12,hwupload=extra_hw_frames=64,format=qsv"
        video_args+=("-vf" "$qsv_vf" "-c:v" "$v_enc" "-global_quality" "$CFG_CRF" "-preset" "medium")

    elif [ "$CFG_HW" == "vaapi" ]; then
        cmd_args+=("-vaapi_device" "$HW_DEVICE")
        local v_enc="h${CFG_CODEC}_vaapi"
        [ "$CFG_CODEC" == "265" ] && v_enc="hevc_vaapi"
        local vaapi_vf="${scale_filter},format=nv12,hwupload"
        video_args+=("-vf" "$vaapi_vf" "-c:v" "$v_enc" "-qp" "$CFG_CRF")

    else
        # CPU
        local v_enc="libx${CFG_CODEC}"
        video_args+=("-c:v" "$v_enc" "-crf" "$CFG_CRF" "-preset" "medium" "-vf" "$scale_filter")
    fi

    # --- Audio & Subtitle Logic ---
    # Map everything first
    cmd_args+=("-i" "$input_file" "-map" "0:v:0" "-map" "0:a?" "-map" "0:s?")

    # Handle Audio
    if [ "$CFG_AUDIO" == "downmix" ]; then
        # Check channel count
        local ch=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of default=noprint_wrappers=1:nokey=1 "$input_file" < /dev/null 2>/dev/null)
        if [[ "$ch" -gt 2 ]]; then
            audio_args+=("-c:a" "aac" "-b:a" "128k" "-ac" "2")
        else
            audio_args+=("-c:a" "aac" "-b:a" "128k")
        fi
    else
        # Copy is default
        audio_args+=("-c:a" "copy")
    fi

    # Handle Subtitles (Convert to mov_text for MP4 compatibility)
    # This fixes the [mp4] error with ASS subtitles
    audio_args+=("-c:s" "mov_text")

    # --- Execution ---
    # Combine all args
    local full_cmd=("ffmpeg" "${cmd_args[@]}" "${video_args[@]}" "${audio_args[@]}" "-movflags" "+faststart" "$temp_file")
    
    local log_file=$(mktemp)
    
    # Execute with detected LIBVA_DRIVER_NAME when needed (QSV / VAAPI).
    # Unless --debug is enabled, set LIBVA_MESSAGING_LEVEL=1 to suppress
    # noisy 'libva info:' lines while still keeping libva errors visible.
    local run_env=()
    if [ -n "$HW_LIBVA_DRIVER" ]; then
        run_env+=("LIBVA_DRIVER_NAME=$HW_LIBVA_DRIVER")
    fi
    if [ "$CFG_DEBUG" != "true" ]; then
        run_env+=("LIBVA_MESSAGING_LEVEL=1")
    fi

    if [ ${#run_env[@]} -gt 0 ]; then
        env "${run_env[@]}" "${full_cmd[@]}" 2>&1 | tee "$log_file"
    else
        "${full_cmd[@]}" 2>&1 | tee "$log_file"
    fi
    
    local ret=${PIPESTATUS[0]}

    # --- Hardware failure handling ---
    # If ffmpeg failed while a hardware encoder was in use, the detected
    # hardware is unusable: stop the whole process and show the full error.
    if [ $ret -ne 0 ] && [ "$CFG_HW" != "cpu" ]; then
        # Clear cached hardware config so the next run re-probes
        rm -f "$(get_hw_cache_file)"
        echo ""
        echo "!!! Error using detected hardware ('$CFG_HW'). Stopping process. !!!"
        echo "--- Full error output ---"
        cat "$log_file"
        echo "-------------------------"
        echo "Stopped after $STATS_TOTAL file(s) processed."
        rm -f "$log_file"
        [ -f "$temp_file" ] && rm "$temp_file"
        CURRENT_TEMP=""
        exit 1
    fi

    # --- Stats & Cleanup ---
    local fps=$(grep -oE "fps=[[:space:]]*[0-9.]+" "$log_file" | tail -1 | sed 's/fps=//' | tr -d ' ')
    rm "$log_file"
    [ -z "$fps" ] && fps="N/A"

    if [ $ret -eq 0 ] && [ -s "$temp_file" ]; then
        local end_size=$(stat -c%s "$temp_file")
        local bytes_saved=$((start_size - end_size))
        
        # Replace/Move
        mv "$temp_file" "$final_file"
        
        # Handle Overwrite (if names differed)
        if [ "$CFG_OVERWRITE" == "true" ] && [ "$input_file" != "$final_file" ]; then
            rm "$input_file"
        fi

        # Update running totals
        STATS_ENCODED=$((STATS_ENCODED + 1))
        TOTAL_BYTES_BEFORE=$((TOTAL_BYTES_BEFORE + start_size))
        TOTAL_BYTES_AFTER=$((TOTAL_BYTES_AFTER + end_size))
        TOTAL_BYTES_SAVED=$((TOTAL_BYTES_SAVED + bytes_saved))

        # Calc percentage
        local pct=0
        if [ $start_size -gt 0 ]; then
             pct=$(awk "BEGIN {printf \"%.2f\", (($start_size - $end_size) / $start_size) * 100}")
        fi

        local h_s h_e h_saved
        h_s=$(format_bytes "$start_size")
        h_e=$(format_bytes "$end_size")
        h_saved=$(format_bytes "$bytes_saved")
        
        echo "    > Done: $h_s -> $h_e | Saved: $h_saved ($pct%) | $fps fps"
        print_ongoing_stats
        
        if [ "$CFG_HTML" == "true" ]; then
             REPORT_DATA+=("<tr><td>$basename</td><td>$h_s</td><td>$h_e</td><td class='good'>$pct%</td><td>$fps</td><td>OK</td></tr>")
        fi
    else
        echo "    > Failed."
        STATS_FAILED=$((STATS_FAILED + 1))
        [ -f "$temp_file" ] && rm "$temp_file"
        print_ongoing_stats
        if [ "$CFG_HTML" == "true" ]; then
             local h_s
             h_s=$(format_bytes "$start_size")
             REPORT_DATA+=("<tr><td>$basename</td><td>$h_s</td><td>-</td><td>-</td><td>-</td><td class='bad'>Error</td></tr>")
        fi
    fi
    
    CURRENT_TEMP=""
}

run_batch() {
    # Verify Directory
    if [ ! -d "$CFG_DIR" ]; then
        echo "Error: Directory $CFG_DIR does not exist."
        exit 1
    fi

    # Detect HW
    detect_hardware
    if [ "$CFG_HW" == "cpu" ]; then
        echo "Encoding: CPU (software)"
    else
        echo "Encoding: GPU ($CFG_HW)"
    fi
    if [ "$CFG_DEBUG" == "true" ]; then
        echo "Target: $CFG_DIR"
        if [ -n "$HW_DEVICE" ]; then
            echo "HW:     $CFG_HW (device=$HW_DEVICE${HW_QSV_MODE:+, mode=$HW_QSV_MODE}${HW_LIBVA_DRIVER:+, driver=$HW_LIBVA_DRIVER})"
        else
            echo "HW:     $CFG_HW"
        fi
    fi
    
    STATS_START=$SECONDS
    STATS_QUEUE_TOTAL=0
    STATS_TOTAL=0
    STATS_ENCODED=0
    STATS_SKIPPED=0
    STATS_FAILED=0
    TOTAL_BYTES_BEFORE=0
    TOTAL_BYTES_AFTER=0
    TOTAL_BYTES_SAVED=0
    
    # HTML Header
    local r_path="$CFG_DIR/vico_report.html"
    if [ "$CFG_HTML" == "true" ]; then
        # Start report with refresh
        cat <<EOF > "$r_path"
<!DOCTYPE html><html><head><meta http-equiv="refresh" content="5">
<style>body{font-family:sans-serif;padding:20px;background:#f0f0f0}table{width:100%;background:#fff;border-collapse:collapse}th,td{padding:10px;border:1px solid #ddd}th{background:#333;color:#fff}.good{color:green}.bad{color:red}</style>
</head><body><h2>ViCo Report</h2><p>$(date)</p><table>
<tr><th>File</th><th>Old</th><th>New</th><th>Red.</th><th>FPS</th><th>Stat</th></tr>
EOF
    fi

    # Find files
    local find_args=("$CFG_DIR" -type f \( -iname "*.mp4" -o -iname "*.mkv" -o -iname "*.mov" -o -iname "*.avi" \))
    if [ "$CFG_RECURSIVE" == "false" ]; then find_args+=(-maxdepth 1); fi

    # Pre-count files to show progress (X/N) in ongoing stats
    local f
    while IFS= read -r -d '' -u 8 f; do
        if [[ "$f" == *"_optimized.mp4" ]] || [[ "$f" == *".temp_vico.mp4" ]]; then continue; fi
        STATS_QUEUE_TOTAL=$((STATS_QUEUE_TOTAL + 1))
    done 8< <(find "${find_args[@]}" -print0)
    echo "Queued: $STATS_QUEUE_TOTAL video file(s)"
    echo ""

    # Loop safely using FD 9
    while IFS= read -r -d '' -u 9 f; do
        local prev_report_len=${#REPORT_DATA[@]}
        process_video_file "$f"
        
        # Update HTML incrementally only when a new row was recorded
        if [ "$CFG_HTML" == "true" ] && [ ${#REPORT_DATA[@]} -gt $prev_report_len ]; then
            # Append latest row to file
            echo "${REPORT_DATA[-1]}" >> "$r_path"
        fi
    done 9< <(find "${find_args[@]}" -print0)

    # Finalize HTML
    local mb gb
    mb=$(awk "BEGIN {printf \"%.2f\", $TOTAL_BYTES_SAVED / 1048576}")
    gb=$(awk "BEGIN {printf \"%.2f\", $TOTAL_BYTES_SAVED / 1073741824}")
    if [ "$CFG_HTML" == "true" ]; then
        echo "</table><div style='margin-top:20px;padding:10px;background:#e0e0e0'><b>Total Saved:</b> $mb MB ($gb GB)</div></body></html>" >> "$r_path"
        # Remove refresh
        sed -i '/http-equiv="refresh"/d' "$r_path"
    fi

    local duration=$((SECONDS - STATS_START))
    local dur_str h_before h_after h_saved total_pct
    dur_str=$(format_duration "$duration")
    h_before=$(format_bytes "$TOTAL_BYTES_BEFORE")
    h_after=$(format_bytes "$TOTAL_BYTES_AFTER")
    h_saved=$(format_bytes "$TOTAL_BYTES_SAVED")
    total_pct="0.00"
    if [ "$TOTAL_BYTES_BEFORE" -gt 0 ]; then
        total_pct=$(awk "BEGIN {printf \"%.2f\", ($TOTAL_BYTES_SAVED / $TOTAL_BYTES_BEFORE) * 100}")
    fi
    
    echo ""
    echo "========================================"
    echo " Finished."
    printf " Files:       %d (Encoded: %d, Skipped: %d, Failed: %d)\n" "$STATS_TOTAL" "$STATS_ENCODED" "$STATS_SKIPPED" "$STATS_FAILED"
    if [ "$STATS_ENCODED" -gt 0 ]; then
        printf " Size:        %s -> %s\n" "$h_before" "$h_after"
        printf " Space Saved: %s (%s MB / %s GB, %s%%)\n" "$h_saved" "$mb" "$gb" "$total_pct"
    fi
    printf " Time:        %s\n" "$dur_str"
    if [ "$CFG_HTML" == "true" ]; then echo " Report:      $r_path"; fi
    echo "========================================"
}

# --- 8. ENTRY POINT ---

check_dependencies

# Arg Parsing
FORCE_MENU=false
SAVE_PROFILE_NAME=""
HAS_TARGET_DIR=false
if [ $# -eq 0 ]; then FORCE_MENU=true; fi

while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--help) usage ;;
        --menu) FORCE_MENU=true; shift ;;
        -r|--res) CFG_RES="$2"; shift 2 ;;
        -c|--codec) CFG_CODEC="$2"; shift 2 ;;
        --no-hw) CFG_HW="cpu"; shift ;;
        --reprobe-hw) CFG_REPROBE_HW="true"; shift ;;
        --downmix) CFG_AUDIO="downmix"; shift ;;
        --no-recursive) CFG_RECURSIVE="false"; shift ;;
        --html) CFG_HTML="true"; shift ;;
        --debug) CFG_DEBUG="true"; shift ;;
        -k|--keep) CFG_OVERWRITE="false"; shift ;;
        -s|--subs) CFG_SUBS="true"; shift ;;
        -p|--profile)
            load_profile "$2" || exit 1
            shift 2
            ;;
        --save-profile)
            SAVE_PROFILE_NAME="$2"
            shift 2
            ;;
        --list-profiles)
            list_profiles
            exit 0
            ;;
        --delete-profile)
            delete_profile "$2" || exit 1
            echo "Deleted profile '$2'."
            exit 0
            ;;
        *) 
           if [ -d "$1" ]; then CFG_DIR=$(realpath "$1"); HAS_TARGET_DIR=true; shift
           elif [[ "$1" =~ ^[0-9]+$ ]]; then CFG_CRF="$1"; shift
           else shift; fi 
           ;;
    esac
done

if [ -n "$SAVE_PROFILE_NAME" ]; then
    save_profile "$SAVE_PROFILE_NAME" || exit 1
    echo "Saved profile '$SAVE_PROFILE_NAME' to $PROFILE_DIR/${SAVE_PROFILE_NAME}.profile"
    if [ "$HAS_TARGET_DIR" == "false" ] && [ "$FORCE_MENU" == "false" ]; then
        exit 0
    fi
fi

if [ "$FORCE_MENU" == "true" ]; then
    show_menu
fi

run_batch