#!/bin/bash

# xhisper v1.0
# Dictate anywhere in Linux. Transcription at your cursor.
# - Transcription via Mistral Voxtral

# Configuration (see default_xhisperrc or ~/.config/xhisper/xhisperrc):
# - silence-threshold : max volume in dB to consider silent (e.g., -50)
# - silence-percentage : percentage of recording that must be silent (e.g., 95)
# - non-ascii-initial-delay : sleep after first non-ASCII paste (seconds)
# - non-ascii-default-delay : sleep after subsequent non-ASCII pastes (seconds)

# Requirements:
# - pipewire, pipewire-utils (audio)
# - wl-clipboard (Wayland) or xclip (X11) for clipboard
# - jq, curl, ffmpeg (processing)
# - make to build, sudo make install to install

[ -f "$HOME/.env" ] && source "$HOME/.env"

# Parse command-line arguments
LOCAL_MODE=0
WRAP_KEY=""
for arg in "$@"; do
  case "$arg" in
    --local)
      LOCAL_MODE=1
      ;;
    --log)
      _logfile="${XDG_STATE_HOME:-$HOME/.local/state}/xhisper/xhisper.log"
      if [ -f "$_logfile" ]; then
        cat "$_logfile"
      else
        echo "No log file found at $_logfile" >&2
      fi
      exit 0
      ;;
    --leftalt|--rightalt|--leftctrl|--rightctrl|--leftshift|--rightshift|--super)
      if [ -n "$WRAP_KEY" ]; then
        echo "Error: Multiple wrap keys not yet supported" >&2
        exit 1
      fi
      WRAP_KEY="${arg#--}"
      ;;
    *)
      echo "Error: Unknown option '$arg'" >&2
      echo "Usage: xhisper [--local] [--log] [--leftalt|--rightalt|--leftctrl|--rightctrl|--leftshift|--rightshift|--super]" >&2
      exit 1
      ;;
  esac
done

# Set binary paths based on local mode
if [ "$LOCAL_MODE" -eq 1 ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  XHISPERTOOL="$SCRIPT_DIR/xhispertool"
  XHISPERTOOLD="$SCRIPT_DIR/xhispertoold"
else
  XHISPERTOOL="xhispertool"
  XHISPERTOOLD="xhispertoold"
fi

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/xhisper"
mkdir -p "$STATE_DIR"

RECORDING="$RUNTIME_DIR/xhisper.wav"
LOGFILE="$STATE_DIR/xhisper.log"
PROCESS_PATTERN="pw-record.*$RECORDING"

# Default configuration
silence_threshold=-50
silence_percentage=95
non_ascii_initial_delay=0.1
non_ascii_default_delay=0.025

CONFIG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/xhisper/xhisperrc"

if [ -f "$CONFIG_FILE" ]; then
  while IFS=: read -r key value || [ -n "$key" ]; do
    # Skip comments and empty lines
    [[ "$key" =~ ^[[:space:]]*# ]] && continue
    [[ -z "$key" ]] && continue

    # Trim whitespace and quotes
    key=$(echo "$key" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    value=$(echo "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//')

    case "$key" in
      silence-threshold) silence_threshold="$value" ;;
      silence-percentage) silence_percentage="$value" ;;
      non-ascii-initial-delay) non_ascii_initial_delay="$value" ;;
      non-ascii-default-delay) non_ascii_default_delay="$value" ;;
    esac
  done < "$CONFIG_FILE"

  # Validate numeric config values
  for _var in silence_threshold silence_percentage non_ascii_initial_delay non_ascii_default_delay; do
    if ! [[ "${!_var}" =~ ^-?[0-9]*\.?[0-9]+$ ]]; then
      echo "Warning: Invalid $_var in config, using default" >&2
      case "$_var" in
        silence_threshold) silence_threshold=-50 ;;
        silence_percentage) silence_percentage=95 ;;
        non_ascii_initial_delay) non_ascii_initial_delay=0.1 ;;
        non_ascii_default_delay) non_ascii_default_delay=0.025 ;;
      esac
    fi
  done
fi

# Restart daemon if binary was replaced (e.g., after recompilation)
_pid=$(pgrep -x xhispertoold)
if [ -n "$_pid" ] && readlink /proc/$_pid/exe 2>/dev/null | grep -q '(deleted)'; then
    kill "$_pid" 2>/dev/null
    sleep 0.5
fi

# Auto-start daemon if not running
if ! pgrep -x xhispertoold > /dev/null; then
    "$XHISPERTOOLD" 2>> "$STATE_DIR/xhispertoold.log" &
    sleep 1  # Give daemon time to start

    # Verify daemon started successfully
    if ! pgrep -x xhispertoold > /dev/null; then
        echo "Error: Failed to start xhispertoold daemon" >&2
        echo "Check $STATE_DIR/xhispertoold.log for details" >&2
        exit 1
    fi
fi

# Check if xhispertool is available
if ! command -v "$XHISPERTOOL" &> /dev/null; then
    echo "Error: xhispertool not found" >&2
    echo "Please either:" >&2
    echo "  - Run 'sudo make install' to install system-wide" >&2
    echo "  - Run 'xhisper --local' from the build directory" >&2
    exit 1
fi

# Detect clipboard tool
if command -v wl-copy &> /dev/null; then
    CLIP_COPY="wl-copy"
    CLIP_PASTE="wl-paste"
elif command -v xclip &> /dev/null; then
    CLIP_COPY() { xclip -selection clipboard; }
    CLIP_PASTE() { xclip -o -selection clipboard; }
else
    echo "Error: No clipboard tool found. Install wl-clipboard or xclip." >&2
    exit 1
fi

# Save clipboard content to restore after transcription
SAVED_CLIPBOARD=$($CLIP_PASTE 2>/dev/null || true)
trap 'echo -n "$SAVED_CLIPBOARD" | $CLIP_COPY 2>/dev/null' EXIT

press_wrap_key() {
  if [ -n "$WRAP_KEY" ]; then
    "$XHISPERTOOL" "$WRAP_KEY"
  fi
}

paste() {
  local text="$1"
  press_wrap_key

  # Fast path: all ASCII printable — single IPC call
  if [[ "$text" =~ ^[\ -~]*$ ]]; then
    "$XHISPERTOOL" string "$text"
  else
    # Mixed content: batch ASCII runs, clipboard for Unicode
    local ascii_run=""
    for ((i=0; i<${#text}; i++)); do
      local char="${text:$i:1}"
      local ascii=$(printf '%d' "'$char")

      if [[ $ascii -ge 32 && $ascii -le 126 ]]; then
        ascii_run+="$char"
      else
        if [ -n "$ascii_run" ]; then
          "$XHISPERTOOL" string "$ascii_run"
          ascii_run=""
        fi
        echo -n "$char" | $CLIP_COPY
        "$XHISPERTOOL" paste
        [ "$i" -eq 0 ] && sleep "$non_ascii_initial_delay" || sleep "$non_ascii_default_delay"
      fi
    done
    if [ -n "$ascii_run" ]; then
      "$XHISPERTOOL" string "$ascii_run"
    fi
  fi

  press_wrap_key
}

delete_n_chars() {
  local n="$1"
  for ((i=0; i<n; i++)); do
    "$XHISPERTOOL" backspace
  done
}

STATUS_TEXT=""
MSG_RECORDING="(recording...)"

show_status() {
  STATUS_TEXT="$1"
  paste "$STATUS_TEXT"
}

clear_status() {
  if [ -n "$STATUS_TEXT" ]; then
    delete_n_chars ${#STATUS_TEXT}
    STATUS_TEXT=""
  fi
}

get_duration() {
  local recording="$1"
  ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$recording" 2>/dev/null || echo "0"
}

is_silent() {
  local recording="$1"

  # Use ffmpeg volumedetect to get mean and max volume
  local vol_stats=$(ffmpeg -i "$recording" -af "volumedetect" -f null /dev/null 2>&1 | grep -E "mean_volume|max_volume")
  local max_vol=$(echo "$vol_stats" | grep "max_volume" | awk '{print $5}')

  # If max volume is below threshold, consider it silent
  # Note: ffmpeg reports in dB, negative values (e.g., -50 dB is quiet)
  if [ -n "$max_vol" ]; then
    local is_quiet=$(echo "$max_vol < $silence_threshold" | bc -l)
    [ "$is_quiet" -eq 1 ] && return 0
  fi

  return 1
}

logging_end_and_write_to_logfile() {
  local title="$1"
  local result="$2"
  local logging_start="$3"

  local logging_end=$(date +%s%N)
  local time=$(echo "scale=3; ($logging_end - $logging_start) / 1000000000" | bc)

  echo "=== $title ===" >> "$LOGFILE"
  echo "Result: [$result]" >> "$LOGFILE"
  echo "Time: ${time}s" >> "$LOGFILE"
}

transcribe() {
  local recording="$1"
  local logging_start=$(date +%s%N)

  local raw_response=$(curl -s -X POST "https://api.mistral.ai/v1/audio/transcriptions" \
    -H "Authorization: Bearer $MISTRAL_API_KEY" \
    -H "Content-Type: multipart/form-data" \
    -F "file=@$recording" \
    -F "model=voxtral-mini-latest")

  local transcription=$(echo "$raw_response" | jq -r '.text // empty' | sed 's/^ //')

  logging_end_and_write_to_logfile "Transcription" "$transcription" "$logging_start"

  if [ -z "$transcription" ]; then
    echo "Raw API response: $raw_response" >> "$LOGFILE"
  fi

  echo "$transcription"
}

# Main

# Find recording process, if so then kill
if pgrep -f "$PROCESS_PATTERN" > /dev/null; then
  pkill -f "$PROCESS_PATTERN"; sleep 0.2 # Buffer for flush
  STATUS_TEXT="$MSG_RECORDING"
  clear_status

  # Check if recording is silent
  if is_silent "$RECORDING"; then
    show_status "(no sound detected)"
    sleep 0.6
    clear_status
    rm -f "$RECORDING"
    exit 0
  fi

  show_status "(transcribing...)"
  TRANSCRIPTION=$(transcribe "$RECORDING")
  clear_status

  if [ -z "$TRANSCRIPTION" ]; then
    show_status "(transcription failed)"
    sleep 1
    clear_status
  else
    paste "$TRANSCRIPTION"
  fi

  rm -f "$RECORDING"
else
  # No recording running, so start
  sleep 0.2
  show_status "$MSG_RECORDING"
  pw-record --channels=1 --rate=16000 "$RECORDING"
fi
