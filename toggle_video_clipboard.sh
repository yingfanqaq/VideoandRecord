#!/usr/bin/env bash
# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Toggle Region Video Record To Clipboard
# @raycast.mode compact
# Optional parameters:
# @raycast.packageName Capture Tools
# @raycast.description Start/stop selected-region screen recording and copy output file to clipboard

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${HOME}/Library/Caches/raycast-recorder"
if ! mkdir -p "$STATE_DIR" 2>/dev/null || [[ ! -w "$STATE_DIR" ]]; then
  STATE_DIR="/tmp/raycast-recorder-${USER:-user}"
  mkdir -p "$STATE_DIR"
fi

OUTPUT_DIR="${HOME}/Movies/RaycastRecordings"
if ! mkdir -p "$OUTPUT_DIR" 2>/dev/null; then
  OUTPUT_DIR="/tmp/raycast-recordings-${USER:-user}"
  mkdir -p "$OUTPUT_DIR"
fi

PID_FILE="${STATE_DIR}/video.pid"
OUT_FILE="${STATE_DIR}/video.out"
FINAL_FILE="${STATE_DIR}/video.final"
LOG_FILE="${STATE_DIR}/video.log"
CROP_FILE="${STATE_DIR}/video.crop"
BACKEND_FILE="${STATE_DIR}/video.backend"
SELECTOR_SRC="${SCRIPT_DIR}/select_region.swift"
SELECTOR_BIN="${STATE_DIR}/select_region_bin"
DELETE_AFTER_COPY_SECONDS="${DELETE_AFTER_COPY_SECONDS:-30}"

copy_file_to_clipboard() {
  local file_path="$1"
  osascript -e 'on run argv' \
    -e 'set targetFile to POSIX file (item 1 of argv)' \
    -e 'set the clipboard to targetFile' \
    -e 'end run' "$file_path" >/dev/null
}

cleanup_copied_file() {
  local file_path="$1"
  local delay="${DELETE_AFTER_COPY_SECONDS}"
  if [[ ! "$delay" =~ ^[0-9]+$ ]]; then
    return 0
  fi
  if [[ "$delay" -eq 0 ]]; then
    rm -f "$file_path" 2>/dev/null || true
    return 0
  fi
  (
    sleep "$delay"
    rm -f "$file_path" 2>/dev/null || true
  ) >/dev/null 2>&1 &
}

is_running() {
  local pid="$1"
  kill -0 "$pid" 2>/dev/null
}

wait_for_exit() {
  local pid="$1"
  local try_count=0
  while is_running "$pid"; do
    sleep 0.05
    try_count=$((try_count + 1))
    if [[ "$try_count" -ge 240 ]]; then
      return 1
    fi
  done
  return 0
}

wait_for_pid_with_limit() {
  local pid="$1"
  local limit="$2"
  local try_count=0
  while is_running "$pid"; do
    sleep 0.1
    try_count=$((try_count + 1))
    if [[ "$try_count" -ge "$limit" ]]; then
      return 1
    fi
  done
  return 0
}

wait_for_file_nonempty_with_limit() {
  local file_path="$1"
  local limit="$2"
  local try_count=0
  while true; do
    if [[ -s "$file_path" ]]; then
      return 0
    fi
    try_count=$((try_count + 1))
    if [[ "$try_count" -ge "$limit" ]]; then
      return 1
    fi
    sleep 0.1
  done
}

terminate_pid_gracefully() {
  local pid="$1"
  if ! is_running "$pid"; then
    return 0
  fi

  kill -INT "$pid" 2>/dev/null || true
  if wait_for_pid_with_limit "$pid" 30; then
    return 0
  fi

  kill -TERM "$pid" 2>/dev/null || true
  if wait_for_pid_with_limit "$pid" 20; then
    return 0
  fi

  kill -KILL "$pid" 2>/dev/null || true
  wait_for_pid_with_limit "$pid" 10 || true
  return 0
}

terminate_pid_soft() {
  local pid="$1"
  if ! is_running "$pid"; then
    return 0
  fi

  kill -INT "$pid" 2>/dev/null || true
  if wait_for_pid_with_limit "$pid" 20; then
    return 0
  fi

  kill -TERM "$pid" 2>/dev/null || true
  wait_for_pid_with_limit "$pid" 30 || true
  return 0
}

list_screencapture_pids() {
  pgrep -x screencapture 2>/dev/null | sort -n || true
}

probe_screencapture_display_size() {
  local idx="$1"
  local tmp_png dims
  tmp_png="${STATE_DIR}/probe_display_${idx}_$$.png"
  rm -f "$tmp_png" 2>/dev/null || true

  screencapture -x "-D${idx}" "$tmp_png" >/dev/null 2>&1 || {
    rm -f "$tmp_png" 2>/dev/null || true
    return 1
  }
  if [[ ! -f "$tmp_png" ]]; then
    return 1
  fi

  dims="$(sips -g pixelWidth -g pixelHeight "$tmp_png" 2>/dev/null | awk '
    /pixelWidth:/ {w=$2}
    /pixelHeight:/ {h=$2}
    END { if (w && h) print w " " h }
  ')"
  rm -f "$tmp_png" 2>/dev/null || true

  if [[ -z "$dims" ]]; then
    return 1
  fi
  echo "$dims"
}

resolve_screencapture_display_index_by_size() {
  local preferred_idx="$1"
  local target_w="$2"
  local target_h="$3"
  local max_idx idx dims w h

  if [[ "${VIDEO_RESOLVE_DISPLAY_BY_SIZE:-1}" == "0" ]]; then
    echo "$preferred_idx"
    return 0
  fi
  if [[ ! "$target_w" =~ ^[0-9]+$ || ! "$target_h" =~ ^[0-9]+$ ]]; then
    echo "$preferred_idx"
    return 0
  fi

  max_idx="${VIDEO_DISPLAY_PROBE_MAX_INDEX:-6}"
  if [[ ! "$max_idx" =~ ^[0-9]+$ || "$max_idx" -lt 1 ]]; then
    max_idx=6
  fi

  if [[ "$preferred_idx" =~ ^[0-9]+$ ]]; then
    dims="$(probe_screencapture_display_size "$preferred_idx" || true)"
    if [[ -n "$dims" ]]; then
      read -r w h <<<"$dims"
      if [[ "$w" == "$target_w" && "$h" == "$target_h" ]]; then
        echo "$preferred_idx"
        return 0
      fi
    fi
  fi

  for ((idx = 1; idx <= max_idx; idx++)); do
    if [[ "$preferred_idx" =~ ^[0-9]+$ && "$idx" -eq "$preferred_idx" ]]; then
      continue
    fi
    dims="$(probe_screencapture_display_size "$idx" || true)"
    if [[ -z "$dims" ]]; then
      continue
    fi
    read -r w h <<<"$dims"
    if [[ "$w" == "$target_w" && "$h" == "$target_h" ]]; then
      echo "$idx"
      return 0
    fi
  done

  echo "$preferred_idx"
}

find_new_screencapture_pid() {
  local before="$1"
  local after pid new_pid
  after="$(list_screencapture_pids)"
  if [[ -z "$after" ]]; then
    return 0
  fi
  if [[ -z "$before" ]]; then
    echo "$after" | tail -n 1
    return 0
  fi

  new_pid=""
  while IFS= read -r pid; do
    [[ -z "$pid" ]] && continue
    if ! grep -qx "$pid" <<<"$before"; then
      new_pid="$pid"
    fi
  done <<<"$after"
  if [[ -n "$new_pid" ]]; then
    echo "$new_pid"
  fi
}

clear_crop_metadata() {
  rm -f "$CROP_FILE" 2>/dev/null || true
}

clear_backend_metadata() {
  rm -f "$BACKEND_FILE" 2>/dev/null || true
}

clear_final_metadata() {
  rm -f "$FINAL_FILE" 2>/dev/null || true
}

write_crop_metadata() {
  local out_path="$1"
  local crop_x="$2"
  local crop_y="$3"
  local crop_w="$4"
  local crop_h="$5"
  printf '%s\t%s\t%s\t%s\t%s\n' "$out_path" "$crop_x" "$crop_y" "$crop_w" "$crop_h" >"$CROP_FILE"
}

read_crop_metadata() {
  local out_path="$1"
  local meta_out crop_x crop_y crop_w crop_h
  [[ -f "$CROP_FILE" ]] || return 1
  IFS=$'\t' read -r meta_out crop_x crop_y crop_w crop_h <"$CROP_FILE" || return 1
  [[ "$meta_out" == "$out_path" ]] || return 1
  [[ "$crop_x" =~ ^[0-9]+$ ]] || return 1
  [[ "$crop_y" =~ ^[0-9]+$ ]] || return 1
  [[ "$crop_w" =~ ^[0-9]+$ ]] || return 1
  [[ "$crop_h" =~ ^[0-9]+$ ]] || return 1
  echo "$crop_x $crop_y $crop_w $crop_h"
}

apply_crop_postprocess() {
  local out_path="$1"
  local crop crop_x crop_y crop_w crop_h tmp_out rc
  crop="$(read_crop_metadata "$out_path" || true)"
  [[ -n "$crop" ]] || return 0
  read -r crop_x crop_y crop_w crop_h <<<"$crop"

  if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "crop_skipped=ffmpeg_missing" >>"$LOG_FILE"
    clear_crop_metadata
    return 0
  fi

  tmp_out="${out_path%.*}_cropped_tmp.mov"
  set +e
  ffmpeg -hide_banner -loglevel error -y \
    -i "$out_path" \
    -vf "crop=${crop_w}:${crop_h}:${crop_x}:${crop_y}" \
    -c:v libx264 -preset veryfast -crf "${VIDEO_CROP_CRF:-18}" \
    -c:a copy \
    "$tmp_out" >>"$LOG_FILE" 2>&1
  rc=$?
  set -e

  if [[ "$rc" -eq 0 && -f "$tmp_out" ]]; then
    mv -f "$tmp_out" "$out_path"
    echo "crop_applied=${crop_w}x${crop_h}+${crop_x}+${crop_y}" >>"$LOG_FILE"
    clear_crop_metadata
  else
    rm -f "$tmp_out" 2>/dev/null || true
    echo "crop_failed_exit_code=${rc}" >>"$LOG_FILE"
  fi
}

finalize_ffmpeg_backend_output() {
  local raw_path="$1"
  local final_path="$2"
  local crop crop_x crop_y crop_w crop_h tmp_out rc
  local -a vf_args

  if [[ ! -f "$raw_path" ]]; then
    # Stopping and container flush can race; wait briefly for raw file.
    wait_for_file_nonempty_with_limit "$raw_path" "${VIDEO_FFMPEG_FINALIZE_WAIT_TICKS:-50}" || true
  fi
  if [[ ! -f "$raw_path" ]]; then
    echo "ffmpeg_finalize_missing_raw=${raw_path}" >>"$LOG_FILE"
    return 1
  fi

  if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "ffmpeg_finalize_missing_ffmpeg=1" >>"$LOG_FILE"
    return 1
  fi

  crop="$(read_crop_metadata "$raw_path" || true)"
  vf_args=()
  if [[ -n "$crop" ]]; then
    read -r crop_x crop_y crop_w crop_h <<<"$crop"
    vf_args=( -vf "crop=${crop_w}:${crop_h}:${crop_x}:${crop_y}" )
  fi

  tmp_out="${final_path%.*}_final_tmp.mov"
  set +e
  ffmpeg -hide_banner -loglevel error -y \
    -i "$raw_path" \
    "${vf_args[@]}" \
    -c:v libx264 -preset "${VIDEO_FINAL_PRESET:-veryfast}" -crf "${VIDEO_FINAL_CRF:-18}" \
    -pix_fmt yuv420p \
    -an \
    "$tmp_out" >>"$LOG_FILE" 2>&1
  rc=$?
  set -e

  if [[ "$rc" -ne 0 || ! -f "$tmp_out" ]]; then
    rm -f "$tmp_out" 2>/dev/null || true
    echo "ffmpeg_finalize_exit_code=${rc}" >>"$LOG_FILE"
    return 1
  fi

  mv -f "$tmp_out" "$final_path"
  rm -f "$raw_path" 2>/dev/null || true
  clear_crop_metadata
  echo "ffmpeg_finalize_ok=1" >>"$LOG_FILE"
  return 0
}

clamp_region_to_display() {
  local lx="$1"
  local ly="$2"
  local lw="$3"
  local lh="$4"
  local sw="$5"
  local sh="$6"
  local max_w max_h

  if [[ "$lx" -lt 0 ]]; then lx=0; fi
  if [[ "$ly" -lt 0 ]]; then ly=0; fi
  if [[ "$sw" -lt 1 ]]; then sw=1; fi
  if [[ "$sh" -lt 1 ]]; then sh=1; fi

  if [[ "$lx" -ge "$sw" ]]; then lx=$((sw - 1)); fi
  if [[ "$ly" -ge "$sh" ]]; then ly=$((sh - 1)); fi

  max_w=$((sw - lx))
  max_h=$((sh - ly))
  if [[ "$max_w" -lt 1 ]]; then max_w=1; fi
  if [[ "$max_h" -lt 1 ]]; then max_h=1; fi

  if [[ "$lw" -gt "$max_w" ]]; then lw="$max_w"; fi
  if [[ "$lh" -gt "$max_h" ]]; then lh="$max_h"; fi
  if [[ "$lw" -lt 2 ]]; then lw=2; fi
  if [[ "$lh" -lt 2 ]]; then lh=2; fi

  # Avoid exact-edge values that can sporadically fail on some setups.
  if [[ $((lx + lw)) -ge "$sw" && "$lw" -gt 2 ]]; then
    lw=$((lw - 1))
  fi
  if [[ $((ly + lh)) -ge "$sh" && "$lh" -gt 2 ]]; then
    lh=$((lh - 1))
  fi

  echo "$lx $ly $lw $lh"
}

list_ffmpeg_video_devices() {
  ffmpeg -f avfoundation -list_devices true -i "" 2>&1 | awk '
    /AVFoundation video devices:/ {in_video=1; next}
    /AVFoundation audio devices:/ {in_video=0}
    in_video && /\[[0-9]+\]/ {
      idx=$0
      name=$0
      sub(/.*\[/, "", idx)
      sub(/\].*/, "", idx)
      sub(/.*\][[:space:]]*/, "", name)
      print idx "\t" name
    }
  ' || true
}

choose_ffmpeg_video_device() {
  local target_display="$1"
  local devices idx

  if [[ -n "${VIDEO_FFMPEG_DEVICE_INDEX:-}" ]]; then
    echo "${VIDEO_FFMPEG_DEVICE_INDEX}"
    return 0
  fi

  devices="$(list_ffmpeg_video_devices)"
  if [[ -z "$devices" ]]; then
    return 1
  fi

  {
    echo "ffmpeg_video_devices_begin"
    echo "$devices"
    echo "ffmpeg_video_devices_end"
  } >>"$LOG_FILE"

  if [[ "$target_display" =~ ^[0-9]+$ ]]; then
    idx="$(awk -F '\t' -v d="$target_display" 'tolower($2) ~ ("capture screen " (d-1)) {print $1; exit}' <<<"$devices" || true)"
    if [[ -n "$idx" ]]; then
      echo "$idx"
      return 0
    fi
  fi

  idx="$(awk -F '\t' 'tolower($2) ~ /capture screen/ {print $1; exit}' <<<"$devices" || true)"
  if [[ -n "$idx" ]]; then
    echo "$idx"
    return 0
  fi

  idx="$(awk -F '\t' 'NF {print $1; exit}' <<<"$devices" || true)"
  if [[ -n "$idx" ]]; then
    echo "$idx"
    return 0
  fi

  return 1
}

choose_ffmpeg_video_devices() {
  local target_display="$1"
  local devices idx
  local -a ordered all_capture all_devices
  local seen existing allow_non_screen

  if [[ -n "${VIDEO_FFMPEG_DEVICE_INDEX:-}" ]]; then
    echo "${VIDEO_FFMPEG_DEVICE_INDEX}"
    return 0
  fi

  devices="$(list_ffmpeg_video_devices)"
  if [[ -z "$devices" ]]; then
    return 1
  fi

  {
    echo "ffmpeg_video_devices_begin"
    echo "$devices"
    echo "ffmpeg_video_devices_end"
  } >>"$LOG_FILE"

  if [[ "$target_display" =~ ^[0-9]+$ ]]; then
    idx="$(awk -F '\t' -v d="$target_display" 'tolower($2) ~ ("capture screen " (d-1)) {print $1; exit}' <<<"$devices" || true)"
    if [[ -n "$idx" ]]; then
      ordered+=( "$idx" )
    fi
  fi

  while IFS= read -r idx; do
    [[ -n "$idx" ]] && all_capture+=( "$idx" )
  done < <(awk -F '\t' 'tolower($2) ~ /capture screen/ {print $1}' <<<"$devices")

  allow_non_screen="${VIDEO_ALLOW_NON_SCREEN_DEVICES:-0}"
  if [[ "$allow_non_screen" == "1" ]]; then
    while IFS= read -r idx; do
      [[ -n "$idx" ]] && all_devices+=( "$idx" )
    done < <(awk -F '\t' 'NF {print $1}' <<<"$devices")
  fi

  for idx in "${all_capture[@]}" "${all_devices[@]}"; do
    seen=0
    for existing in "${ordered[@]:-}"; do
      if [[ "$existing" == "$idx" ]]; then
        seen=1
        break
      fi
    done
    if [[ "$seen" -eq 0 ]]; then
      ordered+=( "$idx" )
    fi
  done

  echo "ffmpeg_allow_non_screen_devices=${allow_non_screen}" >>"$LOG_FILE"

  if [[ "${#ordered[@]}" -eq 0 ]]; then
    return 1
  fi

  printf '%s\n' "${ordered[@]}"
}

start_ffmpeg_fallback() {
  local out_path="$1"
  local display_id="$2"
  local local_x="$3"
  local local_y="$4"
  local width="$5"
  local height="$6"
  local max_seconds="$7"
  local ffmpeg_device pid raw_out
  local pixel_formats pixel_format
  local -a ffmpeg_args ffmpeg_devices

  if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "ffmpeg_fallback_unavailable=ffmpeg_missing" >>"$LOG_FILE"
    return 1
  fi

  while IFS= read -r ffmpeg_device; do
    [[ -n "$ffmpeg_device" ]] && ffmpeg_devices+=( "$ffmpeg_device" )
  done < <(choose_ffmpeg_video_devices "$display_id" || true)
  if [[ "${#ffmpeg_devices[@]}" -eq 0 ]]; then
    echo "ffmpeg_fallback_unavailable=no_video_device" >>"$LOG_FILE"
    return 1
  fi

  pixel_formats="${VIDEO_FFMPEG_INPUT_PIXEL_FORMATS:-nv12,bgr0,uyvy422,yuyv422,0rgb}"
  raw_out="${out_path%.*}_raw.mkv"
  rm -f "$raw_out" 2>/dev/null || true
  {
    echo "ffmpeg_fallback=1"
    echo "ffmpeg_devices=${ffmpeg_devices[*]}"
    echo "ffmpeg_pixel_formats=${pixel_formats}"
    echo "ffmpeg_raw_output=${raw_out}"
  } >>"$LOG_FILE"

  IFS=',' read -r -a _pf_list <<<"$pixel_formats"
  for ffmpeg_device in "${ffmpeg_devices[@]}"; do
    for pixel_format in "${_pf_list[@]}"; do
      [[ -z "$pixel_format" ]] && continue
      ffmpeg_args=(
        -hide_banner -loglevel error
        -y
        -f avfoundation
        -framerate "${VIDEO_FPS:-30}"
        -capture_cursor 1
        -pixel_format "$pixel_format"
        -i "${ffmpeg_device}:none"
      )
      if [[ "$max_seconds" -gt 0 ]]; then
        ffmpeg_args+=( -t "$max_seconds" )
      fi
      ffmpeg_args+=(
        -c:v libx264
        -preset "${VIDEO_FFMPEG_PRESET:-veryfast}"
        -crf "${VIDEO_FFMPEG_CRF:-18}"
        -pix_fmt yuv420p
        -f matroska
        "$raw_out"
      )

      echo "ffmpeg_command[device=${ffmpeg_device},pixel=${pixel_format}]=ffmpeg ${ffmpeg_args[*]}" >>"$LOG_FILE"

      nohup ffmpeg "${ffmpeg_args[@]}" >>"$LOG_FILE" 2>&1 </dev/null &
      pid=$!
      echo "$pid" >"$PID_FILE"
      echo "$raw_out" >"$OUT_FILE"
      echo "$out_path" >"$FINAL_FILE"
      echo "ffmpeg" >"$BACKEND_FILE"

      if wait_for_file_nonempty_with_limit "$raw_out" "${VIDEO_FFMPEG_STARTUP_TICKS:-80}" && is_running "$pid"; then
        echo "ffmpeg_selected_device=${ffmpeg_device}" >>"$LOG_FILE"
        echo "ffmpeg_pixel_format_selected=${pixel_format}" >>"$LOG_FILE"
        write_crop_metadata "$raw_out" "$local_x" "$local_y" "$width" "$height"
        return 0
      fi
      echo "ffmpeg_startup_no_output[device=${ffmpeg_device},pixel=${pixel_format}]=1" >>"$LOG_FILE"

      if is_running "$pid"; then
        terminate_pid_soft "$pid"
      fi
      echo "ffmpeg_probe_failed[device=${ffmpeg_device},pixel=${pixel_format}]=1" >>"$LOG_FILE"
      rm -f "$PID_FILE" "$OUT_FILE" "$FINAL_FILE"
      clear_backend_metadata
    done
  done

  rm -f "$raw_out" 2>/dev/null || true
  clear_crop_metadata
  clear_final_metadata
  return 1
}

launch_screencapture_with_tracking() {
  local out_path="$1"
  shift
  local -a cmd_args=( "$@" )
  local before_pids pid rebound_pid rc

  before_pids="$(list_screencapture_pids)"
  screencapture "${cmd_args[@]}" "$out_path" >>"$LOG_FILE" 2>&1 &
  pid=$!

  echo "$pid" >"$PID_FILE"
  echo "$out_path" >"$OUT_FILE"
  echo "$out_path" >"$FINAL_FILE"
  echo "screencapture" >"$BACKEND_FILE"

  sleep 0.35
  if ! is_running "$pid"; then
    rebound_pid="$(find_new_screencapture_pid "$before_pids")"
    if [[ -n "$rebound_pid" ]] && is_running "$rebound_pid"; then
      pid="$rebound_pid"
      echo "$pid" >"$PID_FILE"
      echo "rebound_pid=$pid" >>"$LOG_FILE"
    fi
  fi

  if ! is_running "$pid"; then
    set +e
    wait "$pid"
    rc=$?
    set -e
    echo "screencapture_exit_code=${rc}" >>"$LOG_FILE"
    return 1
  fi

  return 0
}

build_selector() {
  if [[ ! -f "$SELECTOR_SRC" ]]; then
    echo "缺少选区工具源码: $SELECTOR_SRC"
    exit 1
  fi

  if [[ ! -x "$SELECTOR_BIN" || "$SELECTOR_SRC" -nt "$SELECTOR_BIN" ]]; then
    mkdir -p /tmp/swift-module-cache /tmp/clang-module-cache
    SWIFT_MODULECACHE_PATH=/tmp/swift-module-cache \
      CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
      swiftc "$SELECTOR_SRC" -o "$SELECTOR_BIN"
  fi
}

pick_region() {
  local selection rc sel_err
  sel_err="${STATE_DIR}/select_region.log"
  set +e
  selection="$("$SELECTOR_BIN" 2>"$sel_err")"
  rc=$?
  set -e

  if [[ "$rc" -eq 2 ]]; then
    echo "已取消视频选区。"
    exit 0
  fi
  if [[ "$rc" -eq 3 ]]; then
    echo "缺少屏幕录制权限。请到 系统设置 > 隐私与安全性 > 屏幕录制，开启 Terminal 与 Raycast 后重试。"
    echo "可直接执行: open \"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture\""
    sed -n '1,40p' "$sel_err" 2>/dev/null || true
    exit 1
  fi
  if [[ "$rc" -ne 0 || -z "$selection" ]]; then
    echo "选区失败，未开始录制。详情日志: $sel_err"
    sed -n '1,80p' "$sel_err" 2>/dev/null || true
    exit 1
  fi
  echo "$selection"
}

run_self_test() {
  local selection rc sel_err compat_log
  build_selector
  echo "selector_bin=$SELECTOR_BIN"
  sel_err="${STATE_DIR}/select_region_selftest.log"
  compat_log="${STATE_DIR}/video_selftest.log"
  : >"$sel_err"
  echo "selector_ready=1"
  echo "self_test_note=现在会弹出选区蒙层，拖拽一次或按 ESC 退出"

  set +e
  selection="$("$SELECTOR_BIN" 2>"$sel_err")"
  rc=$?
  set -e

  echo "selector_exit_code=$rc"
  echo "selector_output=${selection:-}"
  echo "selector_log=$sel_err"
  if [[ "$rc" -eq 3 ]]; then
    echo "self_test_error=screen_capture_permission_denied"
    echo "self_test_hint=请开启 Terminal 与 Raycast 的屏幕录制权限后重试"
    echo "self_test_open_settings=open \"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture\""
  fi
  {
    echo "selector_exit_code=$rc"
    echo "selector_output=${selection:-}"
    echo "selector_log=$sel_err"
    if [[ "$rc" -eq 3 ]]; then
      echo "self_test_error=screen_capture_permission_denied"
      echo "self_test_hint=请开启 Terminal 与 Raycast 的屏幕录制权限后重试"
    fi
  } >"$compat_log"
}

start_recording() {
  local ts out_path region display_id x y width height local_x local_y screen_w screen_h max_seconds video_mode video_with_audio active_display use_display resolved_display
  local selector_display_pref
  local clamped_local
  local -a base_args args audio_args retry_args fallback_args

  video_mode="${VIDEO_MODE:-region}"
  video_with_audio="${VIDEO_WITH_AUDIO:-1}"

  ts="$(date +%Y%m%d_%H%M%S)"
  out_path="${OUTPUT_DIR}/video_${ts}.mov"
  max_seconds="${VIDEO_MAX_SECONDS:-0}"
  if [[ ! "$max_seconds" =~ ^[0-9]+$ ]]; then
    max_seconds=0
  fi

  if [[ "$video_mode" == "region" ]]; then
    build_selector
    region="$(pick_region)"
    read -r display_id x y width height local_x local_y screen_w screen_h <<<"$region"

    if [[ ! "${display_id}" =~ ^[0-9]+$ || ! "${x}" =~ ^-?[0-9]+$ || ! "${y}" =~ ^-?[0-9]+$ || ! "${width}" =~ ^[0-9]+$ || ! "${height}" =~ ^[0-9]+$ ]]; then
      echo "选区参数无效: $region"
      exit 1
    fi
    if [[ -z "${local_x:-}" || -z "${local_y:-}" ]]; then
      local_x="$x"
      local_y="$y"
    fi
    if [[ -z "${screen_w:-}" || -z "${screen_h:-}" ]]; then
      screen_w=$((local_x + width))
      screen_h=$((local_y + height))
    fi
    if [[ ! "${local_x}" =~ ^[0-9]+$ || ! "${local_y}" =~ ^[0-9]+$ ]]; then
      echo "选区参数无效(local): $region"
      exit 1
    fi
    if [[ ! "${screen_w}" =~ ^[0-9]+$ || ! "${screen_h}" =~ ^[0-9]+$ ]]; then
      echo "选区参数无效(screen): $region"
      exit 1
    fi

    clamped_local="$(clamp_region_to_display "$local_x" "$local_y" "$width" "$height" "$screen_w" "$screen_h")"
    read -r local_x local_y width height <<<"$clamped_local"

    if [[ "$width" -lt 2 || "$height" -lt 2 ]]; then
      echo "选区太小，未开始录制。"
      exit 1
    fi
  fi

  use_display=0
  if [[ "$video_mode" == "region" ]]; then
    selector_display_pref="${VIDEO_USE_SELECTOR_DISPLAY:-0}"
    if [[ -n "${VIDEO_DISPLAY_INDEX:-}" ]]; then
      active_display="${VIDEO_DISPLAY_INDEX}"
      use_display=1
    elif [[ "$selector_display_pref" != "0" ]]; then
      active_display="${display_id}"
      use_display=1
    fi
    if [[ "$use_display" == "1" ]]; then
      resolved_display="$(resolve_screencapture_display_index_by_size "$active_display" "$screen_w" "$screen_h")"
      if [[ -n "$resolved_display" && "$resolved_display" =~ ^[0-9]+$ ]]; then
        active_display="$resolved_display"
      fi
    fi
  fi

  : >"$LOG_FILE"
  clear_crop_metadata
  clear_backend_metadata
  clear_final_metadata
  {
    if [[ "$video_mode" == "region" ]]; then
      echo "display_id=${display_id}"
      echo "region=${x},${y},${width},${height}"
      echo "region_local=${local_x},${local_y},${width},${height}"
      echo "screen_size=${screen_w}x${screen_h}"
      echo "video_use_display=${use_display}"
      if [[ "$use_display" == "1" ]]; then
        echo "video_display_index_selector=${display_id}"
        echo "video_display_index=${active_display}"
      fi
    else
      echo "region=system_ui"
    fi
    echo "video_mode=${video_mode}"
    echo "video_max_seconds=${max_seconds}"
    echo "video_with_audio=${video_with_audio}"
  } >>"$LOG_FILE"

  base_args=( -v -x )
  if [[ "$max_seconds" -gt 0 ]]; then
    base_args+=( "-V${max_seconds}" )
  fi

  args=( "${base_args[@]}" )
  if [[ "$video_mode" == "region" ]]; then
    if [[ "$use_display" == "1" ]]; then
      args+=( "-D${active_display}" )
      args+=( "-R${x},${y},${width},${height}" )
    else
      args+=( "-R${x},${y},${width},${height}" )
    fi
  else
    args+=( -U )
    if [[ -n "${VIDEO_DISPLAY_INDEX:-}" ]]; then
      args+=( "-D${VIDEO_DISPLAY_INDEX}" )
    fi
  fi
  audio_args=()
  if [[ -n "${VIDEO_AUDIO_DEVICE_ID:-}" ]]; then
    audio_args+=( "-G${VIDEO_AUDIO_DEVICE_ID}" )
  elif [[ "$video_with_audio" == "1" ]]; then
    audio_args+=( -g )
  fi
  args+=( "${audio_args[@]}" )

  {
    echo "command=screencapture ${args[*]} \"$out_path\""
  } >>"$LOG_FILE"

  if ! launch_screencapture_with_tracking "$out_path" "${args[@]}"; then
    if [[ "$video_mode" == "region" ]]; then
      retry_args=( "${base_args[@]}" )
      if [[ "$use_display" == "1" ]]; then
        echo "retry_without_display=1" >>"$LOG_FILE"
        retry_args+=( "-R${x},${y},${width},${height}" )
      else
        retry_args+=( "-D${display_id}" )
        echo "retry_with_selector_display=1" >>"$LOG_FILE"
        retry_args+=( "-R${x},${y},${width},${height}" )
      fi
      retry_args+=( "${audio_args[@]}" )
      {
        echo "retry_command=screencapture ${retry_args[*]} \"$out_path\""
      } >>"$LOG_FILE"
      if launch_screencapture_with_tracking "$out_path" "${retry_args[@]}"; then
        if [[ "$use_display" == "1" ]]; then
          echo "视频录制开始: $out_path (global_region=${x},${y},${width},${height})"
        else
          echo "视频录制开始: $out_path (display=${display_id} global_region=${x},${y},${width},${height})"
        fi
        exit 0
      fi

      fallback_args=( "${base_args[@]}" "-D${display_id}" )
      fallback_args+=( "${audio_args[@]}" )
      {
        echo "fallback_full_display_crop=1"
        echo "fallback_command=screencapture ${fallback_args[*]} \"$out_path\""
      } >>"$LOG_FILE"
      if launch_screencapture_with_tracking "$out_path" "${fallback_args[@]}"; then
        write_crop_metadata "$out_path" "$local_x" "$local_y" "$width" "$height"
        echo "视频录制开始: $out_path (fallback=full_display display=${display_id} crop_local=${local_x},${local_y},${width},${height})"
        exit 0
      fi

      if start_ffmpeg_fallback "$out_path" "$display_id" "$local_x" "$local_y" "$width" "$height" "$max_seconds"; then
        echo "视频录制开始: $out_path (fallback=ffmpeg display=${display_id} crop_local=${local_x},${local_y},${width},${height})"
        exit 0
      fi
    fi

    if [[ -f "$out_path" ]]; then
      apply_crop_postprocess "$out_path"
      copy_file_to_clipboard "$out_path"
      cleanup_copied_file "$out_path"
      rm -f "$PID_FILE" "$OUT_FILE" "$FINAL_FILE"
      echo "视频已完成并复制到剪切板: $out_path"
      exit 0
    fi

    rm -f "$PID_FILE" "$OUT_FILE" "$FINAL_FILE"
    clear_backend_metadata
    echo "视频录制启动失败。日志: $LOG_FILE"
    sed -n '1,120p' "$LOG_FILE" 2>/dev/null || true
    exit 1
  fi

  if [[ "$video_mode" == "region" ]]; then
    if [[ "$use_display" == "1" ]]; then
      echo "视频录制开始: $out_path (display=${active_display} global_region=${x},${y},${width},${height})"
    else
      echo "视频录制开始: $out_path (global_region=${x},${y},${width},${height})"
    fi
  else
    echo "视频录制开始: $out_path (mode=system_ui，请在系统录屏UI中选择区域并开始)"
  fi
}

stop_recording() {
  local pid out_path final_path backend
  pid="$(cat "$PID_FILE")"
  out_path="$(cat "$OUT_FILE")"
  final_path="$(cat "$FINAL_FILE" 2>/dev/null || echo "$out_path")"
  backend="$(cat "$BACKEND_FILE" 2>/dev/null || echo "screencapture")"

  if [[ "$backend" == "ffmpeg" ]]; then
    terminate_pid_gracefully "$pid"
  else
    if is_running "$pid"; then
      terminate_pid_gracefully "$pid"
    else
      killall -INT screencapture 2>/dev/null || true
      sleep 0.3
    fi
  fi

  rm -f "$PID_FILE" "$OUT_FILE" "$FINAL_FILE"
  clear_backend_metadata

  if [[ "$backend" == "ffmpeg" ]]; then
    if ! finalize_ffmpeg_backend_output "$out_path" "$final_path"; then
      echo "视频录制结束，但 ffmpeg 输出整理失败。日志: $LOG_FILE"
      exit 1
    fi
    out_path="$final_path"
  fi

  if [[ -f "$out_path" ]]; then
    if [[ "$backend" != "ffmpeg" ]]; then
      apply_crop_postprocess "$out_path"
    fi
    copy_file_to_clipboard "$out_path"
    cleanup_copied_file "$out_path"
    echo "视频录制结束，已复制到剪切板: $out_path"
  else
    clear_crop_metadata
    echo "视频录制结束，但没有检测到输出文件。日志: $LOG_FILE"
    exit 1
  fi
}

if [[ "${1:-}" == "--self-test" ]]; then
  run_self_test
  exit 0
fi

if [[ -f "$PID_FILE" ]]; then
  existing_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [[ -n "${existing_pid}" ]] && is_running "$existing_pid"; then
    stop_recording
    exit 0
  fi
  existing_out="$(cat "$OUT_FILE" 2>/dev/null || true)"
  existing_final="$(cat "$FINAL_FILE" 2>/dev/null || echo "$existing_out")"
  existing_backend="$(cat "$BACKEND_FILE" 2>/dev/null || echo "screencapture")"
  if [[ -n "${existing_out}" && -f "${existing_out}" ]]; then
    if [[ "$existing_backend" == "ffmpeg" ]]; then
      if ! finalize_ffmpeg_backend_output "$existing_out" "$existing_final"; then
        echo "检测到上次 ffmpeg 录制，但输出整理失败。日志: $LOG_FILE"
        exit 1
      fi
      existing_out="$existing_final"
    else
      apply_crop_postprocess "$existing_out"
    fi
    copy_file_to_clipboard "$existing_out"
    cleanup_copied_file "$existing_out"
    rm -f "$PID_FILE" "$OUT_FILE" "$FINAL_FILE"
    clear_backend_metadata
    echo "检测到上次视频已结束，已复制到剪切板: $existing_out"
    exit 0
  fi
  clear_crop_metadata
  clear_backend_metadata
  clear_final_metadata
  rm -f "$PID_FILE" "$OUT_FILE" "$FINAL_FILE"
fi

start_recording
