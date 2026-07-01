#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="/home/server/smb/ext-strg/mc-backups"
LTA_DIR="$BACKUP_DIR/LTA"
LOG_DIR="$SCRIPT_DIR/logs"
OUT_DIR="$SCRIPT_DIR/web"
LANI_SCRIPT="$SCRIPT_DIR/lani.sh"
LANI_PAGE_NAME="latest-log-notables.html"
PORT="8088"
SERVE=0
MAX_ROWS=80

usage() {
  cat <<'EOF'
Usage: web-dashboard.sh [options]

Options:
  --backup-dir <path>   Backup directory (default: /home/server/smb/ext-strg/mc-backups)
  --log-dir <path>      Log directory (default: <script_dir>/logs)
  --out-dir <path>      Output web directory (default: <script_dir>/web)
  --port <n>            Port for --serve mode (default: 8088)
  --max-rows <n>        Max rows per table (default: 80)
  --serve               Serve static files after generating
  -h, --help            Show this help

Read-only dashboard: no action controls or write endpoints.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup-dir)
      BACKUP_DIR="$2"
      shift 2
      ;;
    --log-dir)
      LOG_DIR="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --port)
      PORT="$2"
      shift 2
      ;;
    --max-rows)
      MAX_ROWS="$2"
      shift 2
      ;;
    --serve)
      SERVE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if ! [[ "$MAX_ROWS" =~ ^[0-9]+$ ]]; then
  echo "--max-rows must be numeric" >&2
  exit 1
fi

html_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&#39;/g"
}

human_bytes() {
  local bytes="$1"
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec-i --suffix=B "$bytes"
  else
    echo "${bytes}B"
  fi
}

sum_sizes() {
  awk '{s+=$1} END {print s+0}'
}

count_matching_files() {
  local dir="$1"
  local pattern="$2"
  if [[ -d "$dir" ]]; then
    { find "$dir" -maxdepth 1 -type f -name "$pattern" 2>/dev/null || true; } | wc -l | tr -d ' '
  else
    echo "0"
  fi
}

sum_matching_file_sizes() {
  local dir="$1"
  local pattern="$2"
  if [[ -d "$dir" ]]; then
    { find "$dir" -maxdepth 1 -type f -name "$pattern" -printf '%s\n' 2>/dev/null || true; } | sum_sizes
  else
    echo "0"
  fi
}

safe_date() {
  local ts="$1"
  date -d "@$ts" +"%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "n/a"
}

parse_orc_mode() {
  local base="$1"
  if [[ "$base" =~ ^orc_(plan|apply)_ ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    echo "unknown"
  fi
}

parse_orc_exit() {
  local log_file="$1"
  local ec
  ec="$(grep -E '__WRAPPER_EXIT_CODE=' "$log_file" 2>/dev/null | tail -n 1 | awk -F= '{print $2}')"
  if [[ -z "$ec" ]]; then
    echo "?"
  else
    echo "$ec"
  fi
}

parse_orc_epoch() {
  local path="$1"
  local base ts d t
  base="$(basename "$path")"
  if [[ "$base" =~ ^orc_(plan|apply)_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})\.log$ ]]; then
    ts="${BASH_REMATCH[2]}"
    d="${ts:0:10}"
    t="${ts:11:8}"
    t="${t//-/:}"
    date -d "$d $t" +%s 2>/dev/null || date -r "$path" +%s 2>/dev/null || echo ""
  else
    date -r "$path" +%s 2>/dev/null || echo ""
  fi
}

mkdir -p "$OUT_DIR"

if [[ -f "$LANI_SCRIPT" ]]; then
  # Keep log-analyzer output refreshed alongside the main dashboard.
  bash "$LANI_SCRIPT" --out-dir "$OUT_DIR" >/dev/null 2>&1 || true
fi

now_epoch="$(date +%s)"
now_human="$(safe_date "$now_epoch")"

backup_count="$(count_matching_files "$BACKUP_DIR" 'ATM9_*.tar.xz')"
lta_count="$(count_matching_files "$LTA_DIR" 'ATM9_*.tar.xz')"
orc_log_count="$(count_matching_files "$LOG_DIR" 'orc_*.log')"
backup_log_count="$(count_matching_files "$LOG_DIR" 'mcbck_*.log')"

backup_bytes="$(sum_matching_file_sizes "$BACKUP_DIR" 'ATM9_*.tar.xz')"
lta_bytes="$(sum_matching_file_sizes "$LTA_DIR" 'ATM9_*.tar.xz')"
backup_bytes_h="$(human_bytes "$backup_bytes")"
lta_bytes_h="$(human_bytes "$lta_bytes")"

latest_backup_file="$(ls -1t "$BACKUP_DIR"/ATM9_*.tar.xz 2>/dev/null | head -n 1 || true)"
latest_orc_log="$(ls -1t "$LOG_DIR"/orc_*.log 2>/dev/null | head -n 1 || true)"

latest_backup_name="n/a"
latest_backup_time="n/a"
latest_backup_size_h="n/a"
if [[ -n "$latest_backup_file" ]]; then
  latest_backup_name="$(basename "$latest_backup_file")"
  latest_backup_epoch="$(date -r "$latest_backup_file" +%s 2>/dev/null || echo "$now_epoch")"
  latest_backup_time="$(safe_date "$latest_backup_epoch")"
  latest_backup_size="$(stat -c '%s' "$latest_backup_file" 2>/dev/null || echo 0)"
  latest_backup_size_h="$(human_bytes "$latest_backup_size")"
fi

latest_orc_name="n/a"
latest_orc_time="n/a"
latest_orc_mode="n/a"
latest_orc_status="UNKNOWN"
if [[ -n "$latest_orc_log" ]]; then
  latest_orc_name="$(basename "$latest_orc_log")"
  latest_orc_epoch="$(date -r "$latest_orc_log" +%s 2>/dev/null || echo "$now_epoch")"
  latest_orc_time="$(safe_date "$latest_orc_epoch")"
  latest_orc_mode="$(parse_orc_mode "$latest_orc_name")"
  latest_orc_ec="$(parse_orc_exit "$latest_orc_log")"
  if [[ "$latest_orc_ec" == "0" ]]; then
    latest_orc_status="OK"
  elif [[ "$latest_orc_ec" == "?" ]]; then
    latest_orc_status="UNKNOWN"
  else
    latest_orc_status="FAIL($latest_orc_ec)"
  fi
fi

latest_orc_css="warn"
if [[ "$latest_orc_status" == OK ]]; then
  latest_orc_css="ok"
elif [[ "$latest_orc_status" == FAIL* ]]; then
  latest_orc_css="bad"
fi

orc_rows_file="$OUT_DIR/.orc_rows.tmp"
backup_rows_file="$OUT_DIR/.backup_rows.tmp"
lta_rows_file="$OUT_DIR/.lta_rows.tmp"
timeline_dots_file="$OUT_DIR/.timeline_dots.tmp"
timeline_empty_file="$OUT_DIR/.timeline_empty.tmp"
timeline_axis_file="$OUT_DIR/.timeline_axis.tmp"

: > "$orc_rows_file"
: > "$backup_rows_file"
: > "$lta_rows_file"
: > "$timeline_dots_file"
: > "$timeline_empty_file"
: > "$timeline_axis_file"

orc_total_ok=0
orc_total_fail=0
orc_total_unknown=0
orc_plan_runs=0
orc_apply_runs=0
orc_lta_plan_total=0
orc_lta_exec_total=0
orc_del_plan_total=0
orc_del_exec_total=0

declare -a t_epochs=()
declare -a t_modes=()
declare -a t_statuses=()
declare -a t_lta_plan=()
declare -a t_lta_exec=()
declare -a t_del_plan=()
declare -a t_del_exec=()
declare -a t_logs=()

while IFS= read -r log_path; do
  base="$(basename "$log_path")"
  mode="$(parse_orc_mode "$base")"
  ec="$(parse_orc_exit "$log_path")"
  ts="$(parse_orc_epoch "$log_path")"
  if ! [[ "$ts" =~ ^[0-9]+$ ]]; then
    ts="$now_epoch"
  fi
  when="$(safe_date "$ts")"
  age_min="$(((now_epoch - ts) / 60))"

  if [[ "$ec" == "0" ]]; then
    status="OK"
    cls="ok"
    ((orc_total_ok+=1))
  elif [[ "$ec" == "?" ]]; then
    status="UNKNOWN"
    cls="warn"
    ((orc_total_unknown+=1))
  else
    status="FAIL($ec)"
    cls="bad"
    ((orc_total_fail+=1))
  fi

  if [[ "$mode" == "plan" ]]; then
    ((orc_plan_runs+=1))
  elif [[ "$mode" == "apply" ]]; then
    ((orc_apply_runs+=1))
  fi

  lta_plan="$(grep -Ec '^LTA-PLAN[[:space:]]' "$log_path" 2>/dev/null || true)"
  lta_exec="$(grep -Ec '^LTA-(COPY|LINK|EXISTS)[[:space:]]' "$log_path" 2>/dev/null || true)"
  del_plan="$(grep -Ec '^DEL-PLAN[[:space:]]' "$log_path" 2>/dev/null || true)"
  del_exec="$(grep -Ec '^DELETED[[:space:]]' "$log_path" 2>/dev/null || true)"

  [[ "$lta_plan" =~ ^[0-9]+$ ]] || lta_plan=0
  [[ "$lta_exec" =~ ^[0-9]+$ ]] || lta_exec=0
  [[ "$del_plan" =~ ^[0-9]+$ ]] || del_plan=0
  [[ "$del_exec" =~ ^[0-9]+$ ]] || del_exec=0

  orc_lta_plan_total=$((orc_lta_plan_total + lta_plan))
  orc_lta_exec_total=$((orc_lta_exec_total + lta_exec))
  orc_del_plan_total=$((orc_del_plan_total + del_plan))
  orc_del_exec_total=$((orc_del_exec_total + del_exec))

  t_epochs+=("$ts")
  t_modes+=("$mode")
  t_statuses+=("$status")
  t_lta_plan+=("$lta_plan")
  t_lta_exec+=("$lta_exec")
  t_del_plan+=("$del_plan")
  t_del_exec+=("$del_exec")
  t_logs+=("$base")

  printf '<tr><td>%s</td><td>%s</td><td class="%s">%s</td><td>%sm</td><td>%s/%s</td><td>%s/%s</td><td>%s</td></tr>\n' \
    "$(printf '%s' "$when" | html_escape)" \
    "$(printf '%s' "${mode^^}" | html_escape)" \
    "$cls" \
    "$(printf '%s' "$status" | html_escape)" \
    "$(printf '%s' "$age_min" | html_escape)" \
    "$(printf '%s' "$lta_plan" | html_escape)" \
    "$(printf '%s' "$lta_exec" | html_escape)" \
    "$(printf '%s' "$del_plan" | html_escape)" \
    "$(printf '%s' "$del_exec" | html_escape)" \
    "$(printf '%s' "$base" | html_escape)" >> "$orc_rows_file"
done < <(ls -1tr "$LOG_DIR"/orc_*.log 2>/dev/null | tail -n "$MAX_ROWS" || true)

while IFS= read -r bkp; do
  bbase="$(basename "$bkp")"
  bts="$(date -r "$bkp" +%s 2>/dev/null || echo "$now_epoch")"
  bwhen="$(safe_date "$bts")"
  bsize="$(stat -c '%s' "$bkp" 2>/dev/null || echo 0)"
  bsize_h="$(human_bytes "$bsize")"
  printf '<tr><td>%s</td><td>%s</td><td>%s</td></tr>\n' \
    "$(printf '%s' "$bwhen" | html_escape)" \
    "$(printf '%s' "$bsize_h" | html_escape)" \
    "$(printf '%s' "$bbase" | html_escape)" >> "$backup_rows_file"
done < <(ls -1t "$BACKUP_DIR"/ATM9_*.tar.xz 2>/dev/null | head -n "$MAX_ROWS" || true)

while IFS= read -r lta; do
  lbase="$(basename "$lta")"
  lts="$(date -r "$lta" +%s 2>/dev/null || echo "$now_epoch")"
  lwhen="$(safe_date "$lts")"
  lsize="$(stat -c '%s' "$lta" 2>/dev/null || echo 0)"
  lsize_h="$(human_bytes "$lsize")"
  printf '<tr><td>%s</td><td>%s</td><td>%s</td></tr>\n' \
    "$(printf '%s' "$lwhen" | html_escape)" \
    "$(printf '%s' "$lsize_h" | html_escape)" \
    "$(printf '%s' "$lbase" | html_escape)" >> "$lta_rows_file"
done < <(ls -1t "$LTA_DIR"/ATM9_*.tar.xz 2>/dev/null | head -n "$MAX_ROWS" || true)

timeline_count="${#t_epochs[@]}"
if (( timeline_count > 0 )); then
  t_min="${t_epochs[0]}"
  t_max="${t_epochs[0]}"
  for ((i=1; i<timeline_count; i++)); do
    (( t_epochs[i] < t_min )) && t_min="${t_epochs[i]}"
    (( t_epochs[i] > t_max )) && t_max="${t_epochs[i]}"
  done
  t_span=$((t_max - t_min))
  if (( t_span <= 0 )); then t_span=1; fi

  for ((i=0; i<timeline_count; i++)); do
    left=$(( ( (t_epochs[i] - t_min) * 1000 ) / t_span ))
    if (( left < 80 )); then
      left=80
    elif (( left > 920 )); then
      left=920
    fi
    left_pct="$(awk -v v="$left" 'BEGIN { printf "%.1f", v/10 }')"
    mode_cls="plan"
    if [[ "${t_modes[$i]}" == "apply" ]]; then mode_cls="apply"; fi
    status_cls="ok"
    if [[ "${t_statuses[$i]}" == UNKNOWN ]]; then
      status_cls="warn"
    elif [[ "${t_statuses[$i]}" == FAIL* ]]; then
      status_cls="bad"
    fi
    row_offset=$((i % 3))
    top_px=$((10 + (row_offset * 96)))
    mode_label="${t_modes[$i]}"
    if [[ "$mode_label" == "plan" ]]; then
      mode_label="PLAN"
    elif [[ "$mode_label" == "apply" ]]; then
      mode_label="APPLY"
    else
      mode_label="OTHER"
    fi
    time_label="$(safe_date "${t_epochs[$i]}")"
    printf '<article class="event %s %s" style="left:%s%%;top:%spx">\n' "$mode_cls" "$status_cls" "$left_pct" "$top_px" >> "$timeline_dots_file"
    printf '  <div class="event-pin"></div>\n' >> "$timeline_dots_file"
    printf '  <div class="event-card">\n' >> "$timeline_dots_file"
    printf '    <div class="event-head">%s <span>%s</span></div>\n' "$(printf '%s' "$mode_label" | html_escape)" "$(printf '%s' "${t_statuses[$i]}" | html_escape)" >> "$timeline_dots_file"
    printf '    <div class="event-time">%s</div>\n' "$(printf '%s' "$time_label" | html_escape)" >> "$timeline_dots_file"
    printf '    <div class="event-meta">LTA %s/%s · DEL %s/%s</div>\n' \
      "$(printf '%s' "${t_lta_plan[$i]}" | html_escape)" \
      "$(printf '%s' "${t_lta_exec[$i]}" | html_escape)" \
      "$(printf '%s' "${t_del_plan[$i]}" | html_escape)" \
      "$(printf '%s' "${t_del_exec[$i]}" | html_escape)" >> "$timeline_dots_file"
    printf '    <div class="event-log">%s</div>\n' "$(printf '%s' "${t_logs[$i]}" | html_escape)" >> "$timeline_dots_file"
    printf '  </div>\n' >> "$timeline_dots_file"
    printf '</article>\n' >> "$timeline_dots_file"
  done
  axis_start="$(safe_date "$t_min")"
  axis_end="$(safe_date "$t_max")"
  printf '<div class="axis-start">%s</div><div class="axis-end">%s</div>' \
    "$(printf '%s' "$axis_start" | html_escape)" \
    "$(printf '%s' "$axis_end" | html_escape)" > "$timeline_axis_file"
  echo "" > "$timeline_empty_file"
else
  echo '<div class="note">No orchestrator runs available in selected logs.</div>' > "$timeline_empty_file"
  echo '' > "$timeline_axis_file"
fi

orc_rows_html="$(cat "$orc_rows_file")"
backup_rows_html="$(cat "$backup_rows_file")"
lta_rows_html="$(cat "$lta_rows_file")"
timeline_dots_html="$(cat "$timeline_dots_file")"
timeline_empty_html="$(cat "$timeline_empty_file")"
timeline_axis_html="$(cat "$timeline_axis_file")"

rm -f "$orc_rows_file" "$backup_rows_file" "$lta_rows_file" "$timeline_dots_file"
rm -f "$timeline_empty_file"
rm -f "$timeline_axis_file"

if (( orc_log_count > 0 )); then
  orc_success_pct=$(( (orc_total_ok * 100) / orc_log_count ))
else
  orc_success_pct=0
fi

cat > "$OUT_DIR/index.html" <<EOF
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <meta http-equiv="refresh" content="30" />
  <title>MC Backup Command Center (Read Only)</title>
  <style>
    :root {
      --bg: #0b1220;
      --panel: #121c2f;
      --panel2: #18233b;
      --text: #e9eef8;
      --muted: #9eb1cf;
      --ok: #37d67a;
      --warn: #ffc857;
      --bad: #ff6b6b;
      --line: #263652;
      --accent: #65b7ff;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: "Segoe UI", "Trebuchet MS", sans-serif;
      background: radial-gradient(1200px 500px at 20% -10%, #1d3155 0%, var(--bg) 50%), var(--bg);
      color: var(--text);
    }
    .shell {
      display: grid;
      grid-template-columns: 230px 1fr;
      min-height: 100vh;
    }
    .nav {
      border-right: 1px solid var(--line);
      background: linear-gradient(180deg, #0f1830, #0c1428);
      padding: 18px 14px;
    }
    .logo { font-weight: 800; letter-spacing: .08em; margin-bottom: 4px; }
    .small { color: var(--muted); font-size: .8rem; margin-bottom: 16px; }
    .nav-btn {
      width: 100%;
      margin-bottom: 8px;
      border: 1px solid var(--line);
      background: #131f37;
      color: #d9e6ff;
      border-radius: 8px;
      padding: 10px;
      text-align: left;
      cursor: pointer;
      font-size: .92rem;
    }
    .nav-btn.active { border-color: var(--accent); box-shadow: 0 0 0 1px rgba(101,183,255,.3) inset; }
    .wrap { max-width: 1280px; margin: 0; padding: 24px; }
    .view { display: none; }
    .view.active { display: block; }
    h1 { margin: 0 0 6px; letter-spacing: 0.06em; font-size: 1.7rem; }
    .sub { color: var(--muted); margin-bottom: 18px; }
    .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 12px; margin-bottom: 14px; }
    .card {
      background: linear-gradient(180deg, var(--panel2), var(--panel));
      border: 1px solid var(--line);
      border-radius: 10px;
      padding: 12px;
      box-shadow: inset 0 1px 0 rgba(255,255,255,0.03);
    }
    .k { color: var(--muted); font-size: 0.78rem; text-transform: uppercase; letter-spacing: .05em; }
    .v { font-size: 1.2rem; margin-top: 6px; font-weight: 700; }
    .ok { color: var(--ok); }
    .warn { color: var(--warn); }
    .bad { color: var(--bad); }
    .table-wrap {
      margin-top: 12px;
      border: 1px solid var(--line);
      border-radius: 10px;
      overflow: auto;
      background: var(--panel);
    }
    table { border-collapse: collapse; width: 100%; min-width: 920px; }
    th, td {
      border-bottom: 1px solid var(--line);
      padding: 9px 10px;
      text-align: left;
      font-size: 0.9rem;
      white-space: nowrap;
    }
    th { background: #1b2b48; color: #d7e4fb; position: sticky; top: 0; z-index: 1; }
    tr:hover td { background: #1a2740; }
    .note { margin-top: 10px; color: var(--muted); font-size: 0.82rem; }
    .readonly {
      display: inline-block;
      padding: 4px 8px;
      border: 1px solid var(--accent);
      color: var(--accent);
      border-radius: 999px;
      font-size: 0.75rem;
      margin-left: 8px;
      vertical-align: middle;
    }
    .subtabs { display: flex; gap: 8px; margin: 8px 0 12px; flex-wrap: wrap; }
    .subtab {
      border: 1px solid var(--line);
      border-radius: 8px;
      background: #13213a;
      color: #e0ebff;
      padding: 8px 10px;
      cursor: pointer;
      font-size: .86rem;
    }
    .subtab.active { border-color: var(--accent); }
    .subview { display: none; }
    .subview.active { display: block; }
    .timeline {
      margin-top: 8px;
      border: 1px solid var(--line);
      border-radius: 10px;
      padding: 14px 14px 18px;
      background: #111d33;
    }
    .track {
      position: relative;
      height: 360px;
      border-radius: 8px;
      border: 1px solid var(--line);
      background:
        linear-gradient(90deg, rgba(255,255,255,.03), rgba(255,255,255,0)),
        repeating-linear-gradient(90deg, rgba(255,255,255,.07) 0, rgba(255,255,255,.07) 1px, transparent 1px, transparent 10%);
      overflow: auto;
      margin-top: 8px;
      padding: 10px 18px;
    }
    .track::before {
      content: '';
      position: absolute;
      left: 0;
      right: 0;
      top: 50%;
      height: 2px;
      background: rgba(101,183,255,.28);
      transform: translateY(-1px);
    }
    .event {
      position: absolute;
      transform: translateX(-50%);
      width: 190px;
    }
    .event-pin {
      width: 10px;
      height: 10px;
      border-radius: 50%;
      border: 2px solid rgba(11,18,32,.9);
      margin: 0 auto;
      box-shadow: 0 0 0 2px rgba(255,255,255,.05);
    }
    .event-card {
      margin-top: 6px;
      border: 1px solid var(--line);
      background: linear-gradient(180deg, #162544, #13213a);
      border-radius: 8px;
      padding: 7px;
      font-size: .74rem;
      line-height: 1.25;
      overflow: visible;
      white-space: normal;
      word-break: break-word;
    }
    .event-head {
      font-weight: 700;
      letter-spacing: .04em;
      color: #d9e6ff;
      display: flex;
      justify-content: space-between;
      gap: 8px;
    }
    .event-head span { font-weight: 600; }
    .event-time { color: #a8bbdb; margin-top: 3px; }
    .event-meta { color: #8fb0db; margin-top: 3px; }
    .event-log { color: #93a2bc; margin-top: 3px; }
    .event.ok .event-pin { background: var(--ok); }
    .event.warn .event-pin { background: var(--warn); }
    .event.bad .event-pin { background: var(--bad); }
    .event.plan .event-card { border-color: rgba(101,183,255,.35); }
    .event.apply .event-card { border-color: rgba(55,214,122,.35); }
    .axis {
      margin-top: 8px;
      display: flex;
      justify-content: space-between;
      gap: 16px;
      color: var(--muted);
      font-size: .78rem;
    }
    .legend { margin-top: 8px; color: var(--muted); font-size: .82rem; }
    .ext-link {
      display: inline-block;
      margin-top: 8px;
      padding: 8px 12px;
      border: 1px solid var(--line);
      border-radius: 8px;
      color: #d9e6ff;
      text-decoration: none;
      background: #13213a;
    }
    .ext-link:hover { border-color: var(--accent); }
    .embed-wrap {
      margin-top: 12px;
      border: 1px solid var(--line);
      border-radius: 10px;
      overflow: hidden;
      background: var(--panel);
    }
    .embed-frame {
      width: 100%;
      height: 72vh;
      min-height: 520px;
      border: 0;
      background: #0f1726;
    }
    @media (max-width: 980px) {
      .shell { grid-template-columns: 1fr; }
      .nav { border-right: none; border-bottom: 1px solid var(--line); }
      .track { height: 420px; padding: 8px 12px; }
      .event { width: 165px; }
      .embed-frame { min-height: 440px; }
    }
  </style>
</head>
<body>
  <div class="shell">
    <aside class="nav">
      <div class="logo">MCBC WEB</div>
      <div class="small">Read-only command center</div>
      <button class="nav-btn active" data-view="overview">Overview</button>
      <button class="nav-btn" data-view="orchestrator">Orchestrator</button>
      <button class="nav-btn" data-view="lani">Log Notables</button>
      <button class="nav-btn" data-view="storage">Storage</button>
      <button class="nav-btn" data-view="files">Recent Files</button>
      <button class="nav-btn" data-view="about">About</button>
      <div class="small" style="margin-top:14px;">Generated: $(printf '%s' "$now_human" | html_escape)</div>
    </aside>

    <main class="wrap">
      <section id="overview" class="view active">
        <h1>MC Backup Dashboard <span class="readonly">READ ONLY</span></h1>
        <div class="sub">Auto-refresh every 30s. This interface has no action controls.</div>

        <div class="grid">
          <div class="card"><div class="k">Backups</div><div class="v">$backup_count</div></div>
          <div class="card"><div class="k">LTA Archives</div><div class="v">$lta_count</div></div>
          <div class="card"><div class="k">Orchestrator Logs</div><div class="v">$orc_log_count</div></div>
          <div class="card"><div class="k">Backup Logs</div><div class="v">$backup_log_count</div></div>
        </div>

        <div class="grid">
          <div class="card"><div class="k">Primary Storage</div><div class="v">$(printf '%s' "$backup_bytes_h" | html_escape)</div></div>
          <div class="card"><div class="k">LTA Storage</div><div class="v">$(printf '%s' "$lta_bytes_h" | html_escape)</div></div>
          <div class="card"><div class="k">Orchestrator Success</div><div class="v">$orc_success_pct%</div></div>
          <div class="card"><div class="k">Latest Backup Size</div><div class="v">$(printf '%s' "$latest_backup_size_h" | html_escape)</div></div>
        </div>

        <div class="grid">
          <div class="card">
            <div class="k">Latest Backup</div>
            <div class="v">$(printf '%s' "$latest_backup_name" | html_escape)</div>
            <div class="note">$(printf '%s' "$latest_backup_time" | html_escape)</div>
          </div>
          <div class="card">
            <div class="k">Latest Orchestrator Run</div>
            <div class="v">$(printf '%s' "${latest_orc_mode^^}" | html_escape) · <span class="$latest_orc_css">$(printf '%s' "$latest_orc_status" | html_escape)</span></div>
            <div class="note">$(printf '%s' "$latest_orc_name" | html_escape) · $(printf '%s' "$latest_orc_time" | html_escape)</div>
          </div>
        </div>
      </section>

      <section id="orchestrator" class="view">
        <h1>Orchestrator Analytics <span class="readonly">READ ONLY</span></h1>
        <div class="subtabs">
          <button class="subtab active" data-sub="orc-runs">Runs</button>
          <button class="subtab" data-sub="orc-timeline">Timeline</button>
          <button class="subtab" data-sub="orc-actions">Actions</button>
        </div>

        <div id="orc-runs" class="subview active">
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>When</th>
                  <th>Mode</th>
                  <th>Status</th>
                  <th>Age</th>
                  <th>LTA (plan/exec)</th>
                  <th>DEL (plan/exec)</th>
                  <th>Log File</th>
                </tr>
              </thead>
              <tbody>
                $orc_rows_html
              </tbody>
            </table>
          </div>
        </div>

        <div id="orc-timeline" class="subview">
          <div class="timeline">
            <div class="k">Run Timeline</div>
            <div class="track">
              $timeline_dots_html
            </div>
            <div class="axis">$timeline_axis_html</div>
            $timeline_empty_html
            <div class="legend">Cards show mode, status, timestamp, and LTA/DEL plan vs execution for each run.</div>
          </div>
        </div>

        <div id="orc-actions" class="subview">
          <div class="grid">
            <div class="card"><div class="k">Plan Runs</div><div class="v">$orc_plan_runs</div></div>
            <div class="card"><div class="k">Apply Runs</div><div class="v">$orc_apply_runs</div></div>
            <div class="card"><div class="k">LTA Planned</div><div class="v">$orc_lta_plan_total</div></div>
            <div class="card"><div class="k">LTA Executed</div><div class="v">$orc_lta_exec_total</div></div>
            <div class="card"><div class="k">Deletes Planned</div><div class="v">$orc_del_plan_total</div></div>
            <div class="card"><div class="k">Deletes Executed</div><div class="v">$orc_del_exec_total</div></div>
          </div>
        </div>
      </section>

      <section id="lani" class="view">
        <h1>Latest Log Notables <span class="readonly">READ ONLY</span></h1>
        <div class="sub">Filtered notable events from latest.log (no full-log dump).</div>
        <a class="ext-link" href="$LANI_PAGE_NAME" target="_blank" rel="noopener">Open LANI In New Tab</a>
        <div class="embed-wrap">
          <iframe class="embed-frame" src="$LANI_PAGE_NAME" title="Latest log notable events"></iframe>
        </div>
      </section>

      <section id="storage" class="view">
        <h1>Storage Breakdown <span class="readonly">READ ONLY</span></h1>
        <div class="grid">
          <div class="card"><div class="k">Primary Backup Files</div><div class="v">$backup_count</div></div>
          <div class="card"><div class="k">Primary Size</div><div class="v">$(printf '%s' "$backup_bytes_h" | html_escape)</div></div>
          <div class="card"><div class="k">LTA Files</div><div class="v">$lta_count</div></div>
          <div class="card"><div class="k">LTA Size</div><div class="v">$(printf '%s' "$lta_bytes_h" | html_escape)</div></div>
        </div>
      </section>

      <section id="files" class="view">
        <h1>Recent Files <span class="readonly">READ ONLY</span></h1>
        <div class="subtabs">
          <button class="subtab active" data-sub="files-primary">Primary Backups</button>
          <button class="subtab" data-sub="files-lta">LTA Backups</button>
        </div>

        <div id="files-primary" class="subview active">
          <div class="table-wrap">
            <table>
              <thead><tr><th>When</th><th>Size</th><th>File</th></tr></thead>
              <tbody>$backup_rows_html</tbody>
            </table>
          </div>
        </div>

        <div id="files-lta" class="subview">
          <div class="table-wrap">
            <table>
              <thead><tr><th>When</th><th>Size</th><th>File</th></tr></thead>
              <tbody>$lta_rows_html</tbody>
            </table>
          </div>
        </div>
      </section>

      <section id="about" class="view">
        <h1>About This Dashboard</h1>
        <div class="card">
          <div class="k">Mode</div>
          <div class="v">Read-Only</div>
          <div class="note">No forms, no POST endpoints, no action APIs, no script execution controls.</div>
          <div class="note">Source data: backup directory + LTA + orchestrator logs.</div>
        </div>
      </section>
    </main>
  </div>

  <script>
    const navButtons = document.querySelectorAll('.nav-btn');
    const views = document.querySelectorAll('.view');
    const STATE_KEY = 'mcbc_web_state_v1';

    function activateView(viewId) {
      navButtons.forEach(b => b.classList.remove('active'));
      views.forEach(v => v.classList.remove('active'));
      const btn = document.querySelector('.nav-btn[data-view="' + viewId + '"]');
      const target = document.getElementById(viewId);
      if (btn && target) {
        btn.classList.add('active');
        target.classList.add('active');
        return true;
      }
      return false;
    }

    function activateSubview(viewId, subId) {
      const parent = document.getElementById(viewId);
      if (!parent || !subId) return false;
      const subBtn = parent.querySelector('.subtab[data-sub="' + subId + '"]');
      const subView = parent.querySelector('#' + subId);
      if (subBtn && subView) {
        parent.querySelectorAll('.subtab').forEach(t => t.classList.remove('active'));
        parent.querySelectorAll('.subview').forEach(v => v.classList.remove('active'));
        subBtn.classList.add('active');
        subView.classList.add('active');
        return true;
      }
      return false;
    }

    function saveState(viewId, subId) {
      try {
        localStorage.setItem(STATE_KEY, JSON.stringify({ view: viewId, sub: subId || '' }));
      } catch (_) {}
    }

    function setHashState(viewId, subId) {
      if (subId) {
        location.hash = 'view=' + encodeURIComponent(viewId) + '&sub=' + encodeURIComponent(subId);
      } else {
        location.hash = 'view=' + encodeURIComponent(viewId);
      }
      saveState(viewId, subId);
    }

    function restoreStateFromHash() {
      const raw = location.hash.startsWith('#') ? location.hash.slice(1) : location.hash;
      if (!raw) return false;
      const params = new URLSearchParams(raw);
      const viewId = params.get('view');
      const subId = params.get('sub');
      if (!viewId) return false;
      if (activateView(viewId) && subId) {
        activateSubview(viewId, subId);
        saveState(viewId, subId);
        return true;
      }
      if (activateView(viewId)) {
        saveState(viewId, '');
        return true;
      }
      return false;
    }

    function restoreStateFromStorage() {
      let parsed;
      try {
        parsed = JSON.parse(localStorage.getItem(STATE_KEY) || '{}');
      } catch (_) {
        return false;
      }
      const viewId = parsed.view;
      const subId = parsed.sub;
      if (!viewId) return false;
      if (activateView(viewId) && subId) {
        activateSubview(viewId, subId);
        return true;
      }
      return activateView(viewId);
    }

    navButtons.forEach(btn => {
      btn.addEventListener('click', () => {
        const viewId = btn.dataset.view;
        if (activateView(viewId)) {
          const activeSub = document.querySelector('#' + viewId + ' .subtab.active');
          setHashState(viewId, activeSub ? activeSub.dataset.sub : '');
        }
      });
    });

    document.querySelectorAll('.subtabs').forEach(group => {
      group.querySelectorAll('.subtab').forEach(tab => {
        tab.addEventListener('click', () => {
          const parent = group.parentElement;
          const viewId = parent.id;
          const subId = tab.dataset.sub;
          if (activateSubview(viewId, subId)) {
            setHashState(viewId, subId);
          }
        });
      });
    });

    if (!restoreStateFromHash()) {
      restoreStateFromStorage();
    }
  </script>
</body>
</html>
EOF

echo "Dashboard generated: $OUT_DIR/index.html"

if (( SERVE == 1 )); then
  if command -v python3 >/dev/null 2>&1; then
    echo "Serving read-only static dashboard on http://0.0.0.0:${PORT}"
    echo "Press Ctrl+C to stop."
    python3 -m http.server "$PORT" --directory "$OUT_DIR"
  else
    echo "python3 not found; cannot serve automatically." >&2
    echo "You can still open: $OUT_DIR/index.html"
    exit 1
  fi
fi
