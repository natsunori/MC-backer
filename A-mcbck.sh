#!/bin/bash

clear

SOURCE="/home/server/hosting/mc/world"
DEST="/home/server/smb/ext-strg/mc-backups"
SESSION_NAME="mc"

spinner() {
  local pid="$1"
  local spin='/\\'
  local i=0

  while kill -0 "$pid" 2>/dev/null; do
    i=$(( (i + 1) % 2 ))
    printf "\r     [%s]" "${spin:$i:1}"
    sleep 0.1
  done

  printf "\r"
}

run_check() {
  local label="$1"
  shift

  echo "$label"
  ( "$@" ) &
  local check_pid=$!
  spinner "$check_pid"
  wait "$check_pid"
}

human_bytes() {
  local bytes="$1"
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec-i --suffix=B "$bytes"
  else
    echo "${bytes}B"
  fi
}

format_duration() {
  local total="$1"
  local hours=$((total / 3600))
  local mins=$(((total % 3600) / 60))
  local secs=$((total % 60))
  printf "%02d:%02d:%02d" "$hours" "$mins" "$secs"
}

screen_session_ready() {
  command -v screen >/dev/null 2>&1 || return 1
  screen -list | grep -q "[.]${SESSION_NAME}[[:space:]]"
}

announce_backup_start() {
  if ! command -v screen >/dev/null 2>&1; then
    echo "     WARN: screen not found; skipping in-game announcement"
    return
  fi

  if screen_session_ready; then
    screen -S "$SESSION_NAME" -p 0 -X stuff "say Backup in progress. Expect degredation of server performance...."$'\r'
  else
    echo "     WARN: screen session '$SESSION_NAME' not found; skipping chat announcement"
  fi
}

announce_backup_done() {
  local duration="$1"
  local percent="$2"
  local original="$3"
  local compressed="$4"

  if ! command -v screen >/dev/null 2>&1; then
    return
  fi

  if screen_session_ready; then
    screen -S "$SESSION_NAME" -p 0 -X stuff "say Backup complete in ${duration}. Compression: ${percent}% of original (${compressed} from ${original})."$'\r'
  fi
}

echo "======================================="
echo "                MCBS"
echo "======================================="
echo ""

# --- SANITY CHECKS (with small delay) ---
run_check "[1/4] Checking source folder..." sleep 1.8
if [ -d "$SOURCE" ]; then
  echo "     OK: Source exists"
else
  echo "     FAIL: Source missing -> $SOURCE"
  exit 1
fi

echo ""
run_check "[2/4] Checking SMB mount..." sleep 1.8
if mountpoint -q "/home/server/smb/ext-strg"; then
  echo "     OK: SMB is mounted"
else
  echo "     FAIL: SMB not mounted"
  exit 1
fi

echo ""
run_check "[3/4] Checking destination folder..." sleep 1.8
if [ -d "$DEST" ]; then
  echo "     OK: Destination exists"
else
  echo "     WARN: Destination missing, creating..."
  mkdir -p "$DEST"
  sleep 0.3
  echo "     OK: Created destination"
fi

echo ""
run_check "[4/4] Checking server screen session..." sleep 1.8
if ! command -v screen >/dev/null 2>&1; then
  echo "     WARN: screen not found; chat announce disabled"
elif screen_session_ready; then
  echo "     OK: screen session '$SESSION_NAME' is active"
  echo "     INFO: Chat announce available"
  echo -n "     Executing ["
    for i in {1..30}; do
      echo -n "#"
      sleep 0.1
    done
    echo "] Sent"
    echo ""
else
  echo "     WARN: screen session '$SESSION_NAME' not found; chat announce disabled"
fi

echo ""
echo "======================================="
echo "Starting backup sequence..."
echo "======================================="
echo ""

XZ_LEVEL="-6"
XZ_THREADS="-T0"
echo "Using xz preset: $XZ_LEVEL"
echo ""

# --- QUICK LOADING BAR ---
echo -n "Initialising backup ["

for i in {1..30}; do
  echo -n "#"
  sleep 0.08
done

echo "] Done"
echo ""

# --- BACKUP ---
DATE=$(date +"%Y-%m-%d_%H-%M-%S")
ARCHIVE="$DEST/ATM9_$DATE.tar.xz"

SIZE=$(du -sb "$SOURCE" | awk '{print $1}')

echo "Creating archive:"
echo " -> $ARCHIVE"
echo ""

announce_backup_start
echo ""

BACKUP_START_EPOCH=$(date +%s)
tar --warning=no-file-changed --warning=no-file-removed -cf - -C "$(dirname "$SOURCE")" "$(basename "$SOURCE")" \
  | taskset -c 3 pv -s "$SIZE" -i 1 \
  | xz "$XZ_LEVEL" "$XZ_THREADS" \
  > "$ARCHIVE"
BACKUP_END_EPOCH=$(date +%s)
BACKUP_DURATION_SECS=$((BACKUP_END_EPOCH - BACKUP_START_EPOCH))
BACKUP_DURATION_FMT=$(format_duration "$BACKUP_DURATION_SECS")

ARCHIVE_SIZE=$(du -sb "$ARCHIVE" | awk '{print $1}')
SAVED=$((SIZE - ARCHIVE_SIZE))
RATIO=$(awk -v src="$SIZE" -v dst="$ARCHIVE_SIZE" 'BEGIN { if (src > 0) printf "%.2f", (dst/src)*100; else print "0.00" }')
ORIGINAL_HUMAN=$(human_bytes "$SIZE")
COMPRESSED_HUMAN=$(human_bytes "$ARCHIVE_SIZE")

announce_backup_done "$BACKUP_DURATION_FMT" "$RATIO" "$ORIGINAL_HUMAN" "$COMPRESSED_HUMAN"

echo ""
echo "======================================="
echo " BACKUP COMPLETE ✓"
echo "======================================="
echo " File Out At: $ARCHIVE"
echo " Time taken:      $BACKUP_DURATION_FMT"
echo " ==========Compression Stats==========="
echo " Original size:   $ORIGINAL_HUMAN"
echo " Compressed size: $COMPRESSED_HUMAN"
echo " Space saved:     $(human_bytes "$SAVED")"
echo " Compression:     $RATIO% of original"
echo "======================================="