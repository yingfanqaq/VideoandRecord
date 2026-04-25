#!/usr/bin/env bash
# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Toggle Audio Record To Clipboard
# @raycast.mode compact
# Optional parameters:
# @raycast.packageName Capture Tools
# @raycast.description Start/stop microphone recording and copy output file to clipboard

set -euo pipefail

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

PID_FILE="${STATE_DIR}/audio.pid"
OUT_FILE="${STATE_DIR}/audio.out"
FINAL_FILE="${STATE_DIR}/audio.final"
BACKEND_FILE="${STATE_DIR}/audio.backend"
CODEC_FILE="${STATE_DIR}/audio.codec"
FILTER_FILE="${STATE_DIR}/audio.filter"
CHANNELS_FILE="${STATE_DIR}/audio.channels"
SAMPLE_RATE_FILE="${STATE_DIR}/audio.sample_rate"
LOG_FILE="${STATE_DIR}/audio.log"
AUDIO_DEVICES_CACHE="${STATE_DIR}/audio_devices.txt"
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
    if [[ "$try_count" -ge 200 ]]; then
      return 1
    fi
  done
  return 0
}

list_screencapture_pids() {
  pgrep -x screencapture 2>/dev/null | sort -n || true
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

launch_screencapture_with_tracking() {
  local out_path="$1"
  shift
  local -a cmd_args=( "$@" )
  local before_pids pid rebound_pid rc

  before_pids="$(list_screencapture_pids)"
  screencapture "${cmd_args[@]}" "$out_path" >>"$LOG_FILE" 2>&1 &
  pid=$!

  sleep 0.35
  if ! is_running "$pid"; then
    rebound_pid="$(find_new_screencapture_pid "$before_pids")"
    if [[ -n "$rebound_pid" ]] && is_running "$rebound_pid"; then
      pid="$rebound_pid"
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

  echo "$pid"
}

clear_state_metadata() {
  rm -f \
    "$PID_FILE" \
    "$OUT_FILE" \
    "$FINAL_FILE" \
    "$BACKEND_FILE" \
    "$CODEC_FILE" \
    "$FILTER_FILE" \
    "$CHANNELS_FILE" \
    "$SAMPLE_RATE_FILE" 2>/dev/null || true
}

list_audio_devices() {
  ffmpeg -f avfoundation -list_devices true -i "" 2>&1 | awk '
    /AVFoundation audio devices:/ {in_audio=1; next}
    in_audio && /\[[0-9]+\]/ {
      idx=$0
      name=$0
      sub(/.*\[/, "", idx)
      sub(/\].*/, "", idx)
      sub(/.*\][[:space:]]*/, "", name)
      print idx "\t" name
    }
  ' || true
}

choose_audio_device_index() {
  local source first_idx idx
  source="${AUDIO_SOURCE:-mic}"

  list_audio_devices >"$AUDIO_DEVICES_CACHE"
  first_idx="$(awk 'NF {print $1; exit}' "$AUDIO_DEVICES_CACHE" 2>/dev/null || true)"

  if [[ "$source" == "system" ]]; then
    idx="$(awk 'tolower($0) ~ /(blackhole|loopback|soundflower|ishowu)/ {print $1; exit}' "$AUDIO_DEVICES_CACHE" 2>/dev/null || true)"
    if [[ -n "$idx" ]]; then
      echo "$idx"
      return 0
    fi
  fi

  # Default to microphone-like devices first.
  idx="$(awk 'tolower($0) ~ /(mic|microphone|麦克风|内建麦克风|built-in)/ {print $1; exit}' "$AUDIO_DEVICES_CACHE" 2>/dev/null || true)"
  if [[ -n "$idx" ]]; then
    echo "$idx"
    return 0
  fi

  if [[ -n "${first_idx}" ]]; then
    echo "$first_idx"
  fi
}

audio_device_name_by_index() {
  local idx="$1"
  awk -F '\t' -v i="$idx" '$1 == i {print $2; exit}' "$AUDIO_DEVICES_CACHE" 2>/dev/null || true
}

build_audio_filter() {
  local gain="$1"
  local legacy_denoise="${AUDIO_DENOISE:-0}"
  local noise_profile="${AUDIO_NOISE_PROFILE:-}"
  local extra_filter="${AUDIO_EXTRA_FILTER:-}"
  local -a parts=()

  if [[ -z "$noise_profile" ]]; then
    if [[ "$legacy_denoise" == "1" ]]; then
      noise_profile="mild"
    else
      noise_profile="none"
    fi
  fi

  if [[ "${gain}" != "1.0" && "${gain}" != "1" ]]; then
    parts+=( "volume=${gain}" )
  fi

  case "$noise_profile" in
    mild)
      # Mild profile: reduce constant hiss with low aggressiveness.
      parts+=( "highpass=f=70" "afftdn=nr=8:nf=-40:tn=1" )
      ;;
    strong)
      # Strong profile: stronger denoise for obvious electrical noise, with more detail loss.
      parts+=( "highpass=f=80" "afftdn=nr=14:nf=-35:tn=1" )
      ;;
    hum)
      # Targeted for low-frequency electrical hum (50/60Hz and harmonics).
      parts+=( "highpass=f=70" "afftdn=nr=6:nf=-42:tn=1" "equalizer=f=50:t=q:w=1:g=-14" "equalizer=f=60:t=q:w=1:g=-14" "equalizer=f=120:t=q:w=1:g=-10" "equalizer=f=180:t=q:w=1:g=-8" )
      ;;
    none|*)
      ;;
  esac
  if [[ -n "$extra_filter" ]]; then
    parts+=( "$extra_filter" )
  fi

  if [[ "${#parts[@]}" -gt 0 ]]; then
    (IFS=,; echo "${parts[*]}")
  else
    echo ""
  fi
}

resolve_audio_backend() {
  local requested backend
  requested="${AUDIO_BACKEND:-screencapture}"
  backend="$(echo "$requested" | tr '[:upper:]' '[:lower:]')"

  case "$backend" in
    screencapture|screen|system)
      if [[ -n "${AUDIO_DEVICE_INDEX:-}" || "${AUDIO_SOURCE:-mic}" == "system" ]]; then
        echo "ffmpeg"
      else
        echo "screencapture"
      fi
      ;;
    auto)
      if [[ -n "${AUDIO_DEVICE_INDEX:-}" || "${AUDIO_SOURCE:-mic}" == "system" ]]; then
        echo "ffmpeg"
      else
        echo "screencapture"
      fi
      ;;
    ffmpeg|avfoundation)
      echo "ffmpeg"
      ;;
    *)
      echo "ffmpeg"
      ;;
  esac
}

extract_audio_from_screencapture() {
  local raw_path="$1"
  local final_path="$2"
  local audio_codec="$3"
  local audio_filter="$4"
  local channels="$5"
  local sample_rate="$6"
  local rc=0
  local -a ffmpeg_args

  ffmpeg_args=(
    -hide_banner -loglevel error -y
    -i "$raw_path"
    -vn
  )
  if [[ -n "$channels" ]]; then
    ffmpeg_args+=( -ac "$channels" )
  fi
  if [[ -n "$sample_rate" ]]; then
    ffmpeg_args+=( -ar "$sample_rate" )
  fi
  if [[ -n "$audio_filter" ]]; then
    ffmpeg_args+=( -af "$audio_filter" )
  fi

  if [[ "$audio_codec" == "aac" && -z "$channels" && -z "$sample_rate" && -z "$audio_filter" ]]; then
    set +e
    ffmpeg "${ffmpeg_args[@]}" -c:a copy "$final_path" >>"$LOG_FILE" 2>&1
    rc=$?
    set -e
    if [[ "$rc" -eq 0 && -s "$final_path" ]]; then
      echo "audio_extract_mode=copy" >>"$LOG_FILE"
      return 0
    fi
    rm -f "$final_path" 2>/dev/null || true
    echo "audio_extract_copy_failed=$rc" >>"$LOG_FILE"
  fi

  case "$audio_codec" in
    aac)
      ffmpeg "${ffmpeg_args[@]}" -c:a aac -b:a 320k "$final_path" >>"$LOG_FILE" 2>&1
      ;;
    pcm|wav)
      ffmpeg "${ffmpeg_args[@]}" -c:a pcm_s24le "$final_path" >>"$LOG_FILE" 2>&1
      ;;
    alac|*)
      ffmpeg "${ffmpeg_args[@]}" -c:a alac "$final_path" >>"$LOG_FILE" 2>&1
      ;;
  esac
  echo "audio_extract_mode=transcode" >>"$LOG_FILE"
}

start_recording() {
  local ts out_path raw_path audio_index pid audio_name audio_codec out_ext audio_gain audio_filter noise_profile audio_backend
  local -a audio_opts ffmpeg_args sc_args
  ts="$(date +%Y%m%d_%H%M%S)"
  audio_backend="$(resolve_audio_backend)"
  if [[ -n "${AUDIO_CODEC:-}" ]]; then
    audio_codec="${AUDIO_CODEC}"
  elif [[ "$audio_backend" == "screencapture" ]]; then
    audio_codec="aac"
  else
    audio_codec="alac"
  fi
  audio_gain="${AUDIO_GAIN:-1.0}"

  case "$audio_codec" in
    aac)
      out_ext="m4a"
      audio_opts=( -c:a aac -b:a 320k )
      ;;
    pcm|wav)
      out_ext="wav"
      audio_opts=( -c:a pcm_s24le )
      ;;
    alac|*)
      out_ext="m4a"
      audio_opts=( -c:a alac )
      ;;
  esac

  noise_profile="${AUDIO_NOISE_PROFILE:-}"
  if [[ -z "$noise_profile" ]]; then
    if [[ "${AUDIO_DENOISE:-0}" == "1" ]]; then
      noise_profile="mild"
    else
      noise_profile="none"
    fi
  fi
  audio_filter="$(build_audio_filter "${audio_gain}")"

  out_path="${OUTPUT_DIR}/audio_${ts}.${out_ext}"
  list_audio_devices >"$AUDIO_DEVICES_CACHE"
  audio_index="${AUDIO_DEVICE_INDEX:-$(choose_audio_device_index)}"
  audio_index="${audio_index:-0}"
  audio_name="$(audio_device_name_by_index "$audio_index")"

  if [[ -z "${audio_index}" ]]; then
    echo "未找到可用音频输入设备，录音未启动。"
    exit 1
  fi

  : >"$LOG_FILE"
  {
    echo "audio_backend=${audio_backend}"
    echo "audio_index=${audio_index}"
    echo "audio_name=${audio_name:-unknown}"
    echo "audio_source=${AUDIO_SOURCE:-mic}"
    echo "audio_codec=${audio_codec}"
    echo "audio_gain=${audio_gain}"
    echo "audio_denoise=${AUDIO_DENOISE:-0}"
    echo "audio_noise_profile=${noise_profile}"
    echo "audio_extra_filter=${AUDIO_EXTRA_FILTER:-}"
    echo "audio_channels=${AUDIO_CHANNELS:-default}"
    echo "audio_sample_rate=${AUDIO_SAMPLE_RATE:-default}"
  } >>"$LOG_FILE"

  echo "$audio_codec" >"$CODEC_FILE"
  printf '%s' "$audio_filter" >"$FILTER_FILE"
  printf '%s' "${AUDIO_CHANNELS:-}" >"$CHANNELS_FILE"
  printf '%s' "${AUDIO_SAMPLE_RATE:-}" >"$SAMPLE_RATE_FILE"
  echo "$audio_backend" >"$BACKEND_FILE"
  echo "$out_path" >"$FINAL_FILE"

  if [[ "$audio_backend" == "screencapture" ]]; then
    raw_path="${OUTPUT_DIR}/audio_${ts}_raw.mov"
    sc_args=( -v -x -g )
    if ! pid="$(launch_screencapture_with_tracking "$raw_path" "${sc_args[@]}")"; then
      clear_state_metadata
      echo "录音启动失败。日志: $LOG_FILE"
      exit 1
    fi
    echo "$raw_path" >"$OUT_FILE"
  else
    ffmpeg_args=(
      -hide_banner -loglevel error
      -f avfoundation -thread_queue_size 1024 -i ":${audio_index}"
    )
    if [[ -n "${AUDIO_CHANNELS:-}" ]]; then
      ffmpeg_args+=( -ac "${AUDIO_CHANNELS}" )
    fi
    if [[ -n "${AUDIO_SAMPLE_RATE:-}" ]]; then
      ffmpeg_args+=( -ar "${AUDIO_SAMPLE_RATE}" )
    fi
    if [[ -n "${audio_filter}" ]]; then
      ffmpeg_args+=( -af "${audio_filter}" )
    fi
    ffmpeg_args+=( "${audio_opts[@]}" "$out_path" )

    nohup ffmpeg "${ffmpeg_args[@]}" >>"$LOG_FILE" 2>&1 </dev/null &
    pid=$!
    echo "$out_path" >"$OUT_FILE"

    sleep 0.25
    if ! is_running "$pid"; then
      clear_state_metadata
      echo "录音启动失败。日志: $LOG_FILE"
      exit 1
    fi
  fi
  echo "$pid" >"$PID_FILE"

  if [[ "$audio_backend" == "screencapture" ]]; then
    echo "录音开始: $out_path (backend=screencapture 默认输入)"
  else
    echo "录音开始: $out_path (backend=ffmpeg device=$audio_index ${audio_name:-unknown})"
  fi
}

stop_recording() {
  local pid out_path final_path backend audio_codec audio_filter audio_channels audio_sample_rate
  pid="$(cat "$PID_FILE")"
  out_path="$(cat "$OUT_FILE")"
  final_path="$(cat "$FINAL_FILE" 2>/dev/null || echo "$out_path")"
  backend="$(cat "$BACKEND_FILE" 2>/dev/null || echo "ffmpeg")"
  audio_codec="$(cat "$CODEC_FILE" 2>/dev/null || echo "alac")"
  audio_filter="$(cat "$FILTER_FILE" 2>/dev/null || true)"
  audio_channels="$(cat "$CHANNELS_FILE" 2>/dev/null || true)"
  audio_sample_rate="$(cat "$SAMPLE_RATE_FILE" 2>/dev/null || true)"

  if [[ "$backend" == "screencapture" ]]; then
    if is_running "$pid"; then
      kill -INT "$pid" 2>/dev/null || true
      if ! wait_for_exit "$pid"; then
        kill -TERM "$pid" 2>/dev/null || true
      fi
    else
      killall -INT screencapture 2>/dev/null || true
      sleep 0.3
    fi
  else
    kill -INT "$pid" 2>/dev/null || true
    if ! wait_for_exit "$pid"; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  fi

  if [[ "$backend" == "screencapture" ]]; then
    if [[ ! -f "$out_path" ]]; then
      sleep 0.2
    fi
    if [[ ! -f "$out_path" ]]; then
      clear_state_metadata
      echo "录音结束，但没有检测到原始录屏文件。日志: $LOG_FILE"
      exit 1
    fi
    if ! extract_audio_from_screencapture "$out_path" "$final_path" "$audio_codec" "$audio_filter" "$audio_channels" "$audio_sample_rate"; then
      rm -f "$out_path" 2>/dev/null || true
      clear_state_metadata
      echo "录音结束，但音频提取失败。日志: $LOG_FILE"
      exit 1
    fi
    rm -f "$out_path" 2>/dev/null || true
    out_path="$final_path"
  fi

  clear_state_metadata

  if [[ -f "$out_path" ]]; then
    copy_file_to_clipboard "$out_path"
    cleanup_copied_file "$out_path"
    echo "录音结束，已复制到剪切板: $out_path"
  else
    echo "录音结束，但没有检测到输出文件。日志: $LOG_FILE"
    exit 1
  fi
}

if [[ "${1:-}" == "--list-devices" ]]; then
  echo "可用音频输入设备(index name):"
  list_audio_devices
  exit 0
fi

if [[ -f "$PID_FILE" ]]; then
  existing_backend="$(cat "$BACKEND_FILE" 2>/dev/null || echo "ffmpeg")"
  existing_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [[ -n "${existing_pid}" ]] && is_running "$existing_pid"; then
    stop_recording
    exit 0
  fi
  existing_out="$(cat "$OUT_FILE" 2>/dev/null || true)"
  existing_final="$(cat "$FINAL_FILE" 2>/dev/null || echo "$existing_out")"
  existing_codec="$(cat "$CODEC_FILE" 2>/dev/null || echo "alac")"
  existing_filter="$(cat "$FILTER_FILE" 2>/dev/null || true)"
  existing_channels="$(cat "$CHANNELS_FILE" 2>/dev/null || true)"
  existing_sample_rate="$(cat "$SAMPLE_RATE_FILE" 2>/dev/null || true)"
  if [[ -n "${existing_out}" && -f "${existing_out}" ]]; then
    if [[ "$existing_backend" == "screencapture" ]]; then
      if ! extract_audio_from_screencapture "$existing_out" "$existing_final" "$existing_codec" "$existing_filter" "$existing_channels" "$existing_sample_rate"; then
        rm -f "$existing_out" 2>/dev/null || true
        clear_state_metadata
        echo "检测到上次录音（screencapture）已结束，但音频提取失败。日志: $LOG_FILE"
        exit 1
      fi
      rm -f "$existing_out" 2>/dev/null || true
      existing_out="$existing_final"
    fi
    copy_file_to_clipboard "$existing_out"
    cleanup_copied_file "$existing_out"
    clear_state_metadata
    echo "检测到上次录音已结束，已复制到剪切板: $existing_out"
    exit 0
  fi
  clear_state_metadata
fi

start_recording
