#!/usr/bin/env bash

set -euo pipefail

if command -v whiptail >/dev/null 2>&1; then
	UI="whiptail"
elif command -v dialog >/dev/null 2>&1; then
	UI="dialog"
else
	UI="none"
fi

APP_TITLE="MCBC"
APP_BACKTITLE="Wrapper for backup + orchestrator"
REFRESH_SECONDS=1

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$SCRIPT_DIR/A-mcbck.sh"
ORC_SCRIPT="$SCRIPT_DIR/orc.sh"
WEB_DASH_SCRIPT="$SCRIPT_DIR/web-dashboard.sh"
LOG_DIR="$SCRIPT_DIR/logs"
WEB_OUT_DIR="$SCRIPT_DIR/web"
WEB_DASH_PORT="${WEB_DASH_PORT:-8088}"
WEB_SERVER_MATCH="python3 -m http.server $WEB_DASH_PORT --directory $WEB_OUT_DIR"

WEB_SERVER_STARTED_BY_GUI=0
WEB_SERVER_PID=""

mkdir -p "$LOG_DIR"

term_rows() {
	tput lines 2>/dev/null || echo 24
}

term_cols() {
	tput cols 2>/dev/null || echo 80
}

box_height() {
	local rows
	rows="$(term_rows)"
	if (( rows < 20 )); then
		echo 14
	else
		echo 20
	fi
}

box_width() {
	local cols
	cols="$(term_cols)"
	if (( cols < 90 )); then
		echo 72
	else
		echo 90
	fi
}

show_msg() {
	local title="$1"
	local text="$2"
	local h
	local w
	h="$(box_height)"
	w="$(box_width)"

	case "$UI" in
		whiptail)
			whiptail --backtitle "$APP_BACKTITLE" --title "$title" --msgbox "$text" "$h" "$w"
			;;
		dialog)
			dialog --clear --stdout --title "$title" --msgbox "$text" "$h" "$w"
			;;
		none)
			printf "\n==============================================================\n"
			printf "%s\n" "$title"
			printf "==============================================================\n"
			printf "%b\n\n" "$text"
			;;
	esac
}

confirm() {
	local title="$1"
	local text="$2"

	case "$UI" in
		whiptail)
			whiptail --backtitle "$APP_BACKTITLE" --title "$title" --yesno "$text" 12 70
			;;
		dialog)
			dialog --clear --stdout --title "$title" --yesno "$text" 12 70
			;;
		none)
			printf "\n[%s]\n%s [y/N]: " "$title" "$text"
			read -r yn
			[[ "${yn:-}" =~ ^[Yy]$ ]]
			;;
	esac
}

require_backup_script() {
	if [[ ! -f "$BACKUP_SCRIPT" ]]; then
		show_msg "Missing Script" "A-mcbck.sh was not found next to gui.sh.\n\nExpected: $BACKUP_SCRIPT"
		return 1
	fi
	return 0
}

require_orc_script() {
	if [[ ! -f "$ORC_SCRIPT" ]]; then
		show_msg "Missing Script" "orc.sh was not found next to gui.sh.\n\nExpected: $ORC_SCRIPT"
		return 1
	fi
	return 0
}

require_web_dashboard_script() {
	if [[ ! -f "$WEB_DASH_SCRIPT" ]]; then
		return 1
	fi
	return 0
}

web_server_running() {
	pgrep -f "$WEB_SERVER_MATCH" >/dev/null 2>&1
}

start_web_dashboard_server() {
	if ! require_web_dashboard_script; then
		return 0
	fi

	if web_server_running; then
		return 0
	fi

	mkdir -p "$LOG_DIR"
	nohup bash "$WEB_DASH_SCRIPT" --serve --port "$WEB_DASH_PORT" >"$LOG_DIR/web-dashboard-server.log" 2>&1 &
	WEB_SERVER_PID="$!"
	WEB_SERVER_STARTED_BY_GUI=1
}

stop_web_dashboard_server() {
	if [[ -n "$WEB_SERVER_PID" ]] && kill -0 "$WEB_SERVER_PID" 2>/dev/null; then
		kill "$WEB_SERVER_PID" 2>/dev/null || true
	fi

	# Also stop any matching python http.server child that may outlive the wrapper script.
	while IFS= read -r pid; do
		if [[ -n "$pid" ]] && [[ "$pid" =~ ^[0-9]+$ ]]; then
			kill "$pid" 2>/dev/null || true
		fi
	done < <(pgrep -f "$WEB_SERVER_MATCH" 2>/dev/null || true)
}

on_gui_exit() {
	stop_web_dashboard_server
}

latest_log() {
	ls -1t "$LOG_DIR"/mcbck_*.log 2>/dev/null | head -n 1 || true
}

latest_orc_log() {
	ls -1t "$LOG_DIR"/orc_*.log 2>/dev/null | head -n 1 || true
}

orc_log_epoch() {
	local log_path="$1"
	local base mode ts date_part time_part
	base="$(basename "$log_path")"

	if [[ "$base" =~ ^orc_(plan|apply)_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})\.log$ ]]; then
		mode="${BASH_REMATCH[1]}"
		ts="${BASH_REMATCH[2]}"
		date_part="${ts:0:10}"
		time_part="${ts:11:8}"
		time_part="${time_part//-/:}"
		date -d "$date_part $time_part" +%s 2>/dev/null || date -r "$log_path" +%s 2>/dev/null || echo ""
		return
	fi

	date -r "$log_path" +%s 2>/dev/null || echo ""
}

orc_log_mode() {
	local log_path="$1"
	local base
	base="$(basename "$log_path")"
	if [[ "$base" =~ ^orc_(plan|apply)_ ]]; then
		echo "${BASH_REMATCH[1]}"
	else
		echo "unknown"
	fi
}

orc_log_exit_code() {
	local log_path="$1"
	local ec
	ec="$(grep -E '__WRAPPER_EXIT_CODE=' "$log_path" 2>/dev/null | tail -n 1 | awk -F= '{print $2}')"
	if [[ -z "$ec" ]]; then
		echo "?"
	else
		echo "$ec"
	fi
}

orc_log_action_counts() {
	local log_path="$1"
	local lta_plan lta_exec del_plan del_exec

	lta_plan="$(grep -Ec '^LTA-PLAN[[:space:]]' "$log_path" 2>/dev/null || true)"
	lta_exec="$(grep -Ec '^LTA-(COPY|LINK|EXISTS)[[:space:]]' "$log_path" 2>/dev/null || true)"
	del_plan="$(grep -Ec '^DEL-PLAN[[:space:]]' "$log_path" 2>/dev/null || true)"
	del_exec="$(grep -Ec '^DELETED[[:space:]]' "$log_path" 2>/dev/null || true)"

	echo "$lta_plan $lta_exec $del_plan $del_exec"
}

epoch_to_ts() {
	local epoch="$1"
	date -d "@$epoch" +"%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "n/a"
}

view_orc_timeline() {
	local had_errexit=0
	if [[ $- == *e* ]]; then
		had_errexit=1
		set +e
	fi

	local -a logs=()
	local -a epochs=()
	local -a modes=()
	local -a ecs=()
	local -a labels=()
	local -a lta_plan_arr=()
	local -a lta_exec_arr=()
	local -a del_plan_arr=()
	local -a del_exec_arr=()
	local -a density=()
	local i count min_epoch max_epoch span width out_file pane_width
	local axis_line plan_line apply_line density_line
	local plan_ok=0 plan_fail=0 apply_ok=0 apply_fail=0 unknown=0
	local total_ok total_fail success_pct now_epoch
	local start_label end_label span_human
	local mid_epoch q1_epoch q3_epoch
	local total_lta_plan=0 total_lta_exec=0 total_del_plan=0 total_del_exec=0
	local density_chars=" .:-=+*#%@"

	while IFS= read -r f; do
		logs+=("$f")
	done < <(ls -1tr "$LOG_DIR"/orc_*.log 2>/dev/null || true)

	count="${#logs[@]}"
	if (( count == 0 )); then
		show_msg "Orchestrator Timeline" "No orchestrator logs found yet."
		return
	fi

	now_epoch="$(date +%s)"

	for ((i=0; i<count; i++)); do
		local c1 c2 c3 c4 epoch_v
		epoch_v="$(orc_log_epoch "${logs[$i]}")"
		if ! [[ "$epoch_v" =~ ^[0-9]+$ ]]; then
			epoch_v="$(date -r "${logs[$i]}" +%s 2>/dev/null || echo "$now_epoch")"
		fi
		if ! [[ "$epoch_v" =~ ^[0-9]+$ ]]; then
			epoch_v="$now_epoch"
		fi
		epochs+=("$epoch_v")
		modes+=("$(orc_log_mode "${logs[$i]}")")
		ecs+=("$(orc_log_exit_code "${logs[$i]}")")
		labels+=("$(date -d "@${epochs[$i]}" +"%m-%d %H:%M:%S" 2>/dev/null || echo "n/a")")
		if ! read -r c1 c2 c3 c4 < <(orc_log_action_counts "${logs[$i]}"); then
			c1=0
			c2=0
			c3=0
			c4=0
		fi
		[[ "$c1" =~ ^[0-9]+$ ]] || c1=0
		[[ "$c2" =~ ^[0-9]+$ ]] || c2=0
		[[ "$c3" =~ ^[0-9]+$ ]] || c3=0
		[[ "$c4" =~ ^[0-9]+$ ]] || c4=0
		lta_plan_arr+=("$c1")
		lta_exec_arr+=("$c2")
		del_plan_arr+=("$c3")
		del_exec_arr+=("$c4")
		((total_lta_plan+=c1))
		((total_lta_exec+=c2))
		((total_del_plan+=c3))
		((total_del_exec+=c4))
	done

	min_epoch="${epochs[0]}"
	max_epoch="${epochs[0]}"
	if ! [[ "$min_epoch" =~ ^[0-9]+$ ]]; then
		min_epoch="$now_epoch"
	fi
	if ! [[ "$max_epoch" =~ ^[0-9]+$ ]]; then
		max_epoch="$now_epoch"
	fi
	for ((i=1; i<count; i++)); do
		if [[ "${epochs[$i]}" =~ ^[0-9]+$ ]]; then
			(( epochs[i] < min_epoch )) && min_epoch="${epochs[$i]}"
			(( epochs[i] > max_epoch )) && max_epoch="${epochs[$i]}"
		fi
	done

	span=$((max_epoch - min_epoch))
	if [[ "$UI" == "none" ]]; then
		pane_width="$(term_cols)"
	else
		pane_width="$(box_width)"
	fi
	width=$((pane_width - 20))
	if (( width < 26 )); then width=26; fi
	if (( width > 72 )); then width=72; fi

	axis_line="$(repeat_char '-' "$width")"
	plan_line="$(repeat_char ' ' "$width")"
	apply_line="$(repeat_char ' ' "$width")"
	density_line="$(repeat_char ' ' "$width")"

	for ((i=0; i<width; i++)); do
		density+=(0)
	done

	# Add time rail markers for readability.
	for marker in 0 $((width / 4)) $((width / 2)) $(((3 * width) / 4)) $((width - 1)); do
		axis_line="${axis_line:0:$marker}|${axis_line:$((marker + 1))}"
	done

	for ((i=0; i<count; i++)); do
		local pos ch lane_current
		if (( span == 0 )); then
			pos=$(( (i * (width - 1)) / (count > 1 ? (count - 1) : 1) ))
		else
			pos=$(( ( (epochs[i] - min_epoch) * (width - 1) ) / span ))
		fi

		if (( pos < 0 )); then pos=0; fi
		if (( pos >= width )); then pos=$((width - 1)); fi

		density[$pos]=$((density[$pos] + 1))

		if [[ "${modes[$i]}" == "plan" ]]; then
			if [[ "${ecs[$i]}" == "0" ]]; then
				ch="p"
				((plan_ok+=1))
			elif [[ "${ecs[$i]}" == "?" ]]; then
				ch="?"
				((unknown+=1))
			else
				ch="P"
				((plan_fail+=1))
			fi

			lane_current="${plan_line:$pos:1}"
			if [[ "$lane_current" != " " ]]; then ch="*"; fi
			plan_line="${plan_line:0:$pos}${ch}${plan_line:$((pos + 1))}"
		elif [[ "${modes[$i]}" == "apply" ]]; then
			if [[ "${ecs[$i]}" == "0" ]]; then
				ch="a"
				((apply_ok+=1))
			elif [[ "${ecs[$i]}" == "?" ]]; then
				ch="?"
				((unknown+=1))
			else
				ch="A"
				((apply_fail+=1))
			fi

			lane_current="${apply_line:$pos:1}"
			if [[ "$lane_current" != " " ]]; then ch="*"; fi
			apply_line="${apply_line:0:$pos}${ch}${apply_line:$((pos + 1))}"
		else
			((unknown+=1))
		fi
	done

	for ((i=0; i<width; i++)); do
		local c idx
		c="${density[$i]}"
		if (( c > 9 )); then
			idx=9
		else
			idx=$c
		fi
		density_line="${density_line:0:$i}${density_chars:$idx:1}${density_line:$((i + 1))}"
	done

	total_ok=$((plan_ok + apply_ok))
	total_fail=$((plan_fail + apply_fail))
	if (( count > 0 )); then
		success_pct=$(( (total_ok * 100) / count ))
	else
		success_pct=0
	fi

	start_label="$(date -d "@$min_epoch" +"%Y-%m-%d %H:%M:%S" 2>/dev/null || echo n/a)"
	end_label="$(date -d "@$max_epoch" +"%Y-%m-%d %H:%M:%S" 2>/dev/null || echo n/a)"
	mid_epoch=$((min_epoch + (span / 2)))
	q1_epoch=$((min_epoch + (span / 4)))
	q3_epoch=$((min_epoch + ((span * 3) / 4)))
	if (( span < 60 )); then
		span_human="${span}s"
	elif (( span < 3600 )); then
		span_human="$((span / 60))m"
	elif (( span < 86400 )); then
		span_human="$((span / 3600))h"
	else
		span_human="$((span / 86400))d"
	fi

	out_file="$(mktemp 2>/dev/null || echo "${LOG_DIR}/orc_timeline.$$")"
	{
		echo "ORCHESTRATOR COMMAND TIMELINE :: FULL AUDIT VIEW"
		echo "================================================="
		echo "Start      : $start_label"
		echo "End        : $end_label"
		echo "Span       : $span_human"
		echo "Total Logs : $count"
		echo "Health     : OK=$total_ok  FAIL=$total_fail  UNKNOWN=$unknown"
		echo "Success    : $success_pct%"
		echo "Plan       : ok=$plan_ok  fail=$plan_fail"
		echo "Apply      : ok=$apply_ok  fail=$apply_fail"
		echo "Actions    : LTA(plan=$total_lta_plan exec=$total_lta_exec)  DEL(plan=$total_del_plan exec=$total_del_exec)"
		echo ""
		echo "TIME    |$axis_line|"
		echo "PLAN    |$plan_line|"
		echo "APPLY   |$apply_line|"
		echo "DENSITY |$density_line|"
		echo "Markers : T0=$(epoch_to_ts "$min_epoch")"
		echo "          T25=$(epoch_to_ts "$q1_epoch")"
		echo "          T50=$(epoch_to_ts "$mid_epoch")"
		echo "          T75=$(epoch_to_ts "$q3_epoch")"
		echo "          T100=$(epoch_to_ts "$max_epoch")"
		echo ""
		echo "Legend: p=plan ok, P=plan fail, a=apply ok, A=apply fail, *=slot collision, ?=unknown"
		echo "Density: brighter symbol means more events in that time slice"
		echo ""
		echo "Recent Entries (newest first)"
		echo "------------------------------------------------------------------------------------------------"
		printf "%-19s  %-6s  %-10s  %-8s  %-14s  %-14s  %s\n" "When" "Mode" "Status" "Age" "LTA(plan/exec)" "DEL(plan/exec)" "File"
		echo "------------------------------------------------------------------------------------------------"
		for ((i=count-1; i>=0; i--)); do
			local mode_u status age_m lta_pair del_pair
			mode_u="${modes[$i]^^}"
			if [[ "${ecs[$i]}" == "0" ]]; then
				status="OK"
			elif [[ "${ecs[$i]}" == "?" ]]; then
				status="UNKNOWN"
			else
				status="FAIL(${ecs[$i]})"
			fi
			if [[ "${epochs[$i]}" =~ ^[0-9]+$ ]]; then
				age_m="$(((now_epoch - epochs[i]) / 60))m"
			else
				age_m="n/a"
			fi
			lta_pair="${lta_plan_arr[$i]}/${lta_exec_arr[$i]}"
			del_pair="${del_plan_arr[$i]}/${del_exec_arr[$i]}"
			printf "%-19s  %-6s  %-10s  %-8s  %-14s  %-14s  %s\n" "${labels[$i]}" "$mode_u" "$status" "$age_m" "$lta_pair" "$del_pair" "$(basename "${logs[$i]}")"
			if (( count - i >= 30 )); then
				break
			fi
		done
	} > "$out_file"

	case "$UI" in
		whiptail)
			whiptail --backtitle "$APP_BACKTITLE" --title "Orchestrator Timeline" --scrolltext --textbox "$out_file" "$(box_height)" "$(box_width)" || true
			;;
		dialog)
			dialog --clear --stdout --title "Orchestrator Timeline" --textbox "$out_file" "$(box_height)" "$(box_width)" || true
			;;
		none)
			clear
			cat "$out_file"
			echo ""
			read -r -p "Press Enter to return..." _
			;;
	esac

	rm -f "$out_file" || true

	if (( had_errexit == 1 )); then
		set -e
	fi

	return 0
}

view_orc_timeline_safe() {
	if ! view_orc_timeline; then
		show_msg "Timeline Error" "Timeline rendering failed. Check orchestrator logs for malformed entries."
	fi
	return 0
}

repeat_char() {
	local char="$1"
	local count="$2"
	printf '%*s' "$count" '' | tr ' ' "$char"
}

supports_color() {
	[[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]
}

set_colors() {
	if supports_color; then
		C_RESET=$'\033[0m'
		C_DIM=$'\033[2m'
		C_BOLD=$'\033[1m'
		C_CYAN=$'\033[36m'
		C_GREEN=$'\033[32m'
		C_YELLOW=$'\033[33m'
		C_RED=$'\033[31m'
		C_BLUE=$'\033[34m'
	else
		C_RESET=''
		C_DIM=''
		C_BOLD=''
		C_CYAN=''
		C_GREEN=''
		C_YELLOW=''
		C_RED=''
		C_BLUE=''
	fi
}

severity_color() {
	local sev="$1"
	case "$sev" in
		OK) printf "%b" "$C_GREEN" ;;
		WARN) printf "%b" "$C_YELLOW" ;;
		CRIT) printf "%b" "$C_RED" ;;
		*) printf "%b" "$C_CYAN" ;;
	esac
}

percent_to_severity() {
	local p="$1"
	if [[ "$p" =~ ^[0-9]+$ ]]; then
		if (( p >= 90 )); then
			echo "CRIT"
		elif (( p >= 75 )); then
			echo "WARN"
		else
			echo "OK"
		fi
	else
		echo "NA"
	fi
}

make_gauge() {
	local label="$1"
	local percent="$2"
	local width="$3"

	if ! [[ "$percent" =~ ^[0-9]+$ ]]; then
		printf "%-14s [%-${width}s] %s" "$label" "n/a" "n/a"
		return
	fi

	if (( percent > 100 )); then
		percent=100
	fi

	local filled=$((percent * width / 100))
	local empty=$((width - filled))
	local sev
	local clr
	sev="$(percent_to_severity "$percent")"
	clr="$(severity_color "$sev")"

	printf "%-14s [%b%s%b%s] %3s%% (%s)" \
		"$label" \
		"$clr" "$(repeat_char '#' "$filled")" "$C_RESET" "$(repeat_char '-' "$empty")" \
		"$percent" "$sev"
}

extract_percent_from_df() {
	local path="$1"
	df -P "$path" 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}'
}

memory_percent() {
	free 2>/dev/null | awk '/^Mem:/ { if ($2 > 0) printf "%d", ($3*100)/$2; else print "" }'
}

backup_age_minutes() {
	local log_file="$1"
	if [[ -z "$log_file" ]]; then
		echo ""
		return
	fi
	local now_epoch
	local log_epoch
	now_epoch="$(date +%s)"
	log_epoch="$(date -r "$log_file" +%s 2>/dev/null || echo "")"
	if [[ -z "$log_epoch" ]]; then
		echo ""
	else
		echo $(((now_epoch - log_epoch) / 60))
	fi
}

age_to_severity() {
	local minutes="$1"
	if ! [[ "$minutes" =~ ^[0-9]+$ ]]; then
		echo "NA"
	elif (( minutes >= 1440 )); then
		echo "CRIT"
	elif (( minutes >= 360 )); then
		echo "WARN"
	else
		echo "OK"
	fi
}

summary_from_log() {
	local log_file="$1"
	if [[ -z "$log_file" ]]; then
		echo "No log summary yet"
		return
	fi
	grep -E "Compression:|Time taken:|BACKUP COMPLETE" "$log_file" 2>/dev/null | tail -n 1 || echo "No summary line found"
}

extract_a_var() {
	local var_name="$1"
	if [[ ! -f "$BACKUP_SCRIPT" ]]; then
		echo ""
		return
	fi
	sed -n "s|^${var_name}=\"\(.*\)\"$|\1|p" "$BACKUP_SCRIPT" | head -n 1
}

backup_running() {
	pgrep -f "[Aa]-mcbck.sh|/A-mcbck.sh" >/dev/null 2>&1
}

last_backup_result() {
	local log_file
	log_file="$(latest_log)"

	if [[ -z "$log_file" ]]; then
		echo "NO_DATA"
		return
	fi

	if grep -q "__WRAPPER_EXIT_CODE=0" "$log_file"; then
		echo "OK"
		return
	fi

	if grep -Eq "__WRAPPER_EXIT_CODE=[1-9][0-9]*" "$log_file"; then
		echo "FAIL"
		return
	fi

	echo "UNKNOWN"
}

render_scada() {
	local tick="$1"
	local now host up load mem root_disk src_path dest_path dest_disk log_file log_count last_time last_result run_state
	local root_pct dest_pct mem_pct root_sev dest_sev mem_sev age_mins age_sev
	local pulse_chars pulse pulse_color colw
	now="$(date +"%Y-%m-%d %H:%M:%S")"
	host="$(hostname 2>/dev/null || echo n/a)"
	up="$(uptime -p 2>/dev/null || echo n/a)"
	load="$(awk '{print $1" "$2" "$3}' /proc/loadavg 2>/dev/null || echo n/a)"
	mem="$(free -h 2>/dev/null | awk '/^Mem:/ {print $3" / "$2" ("$7" avail)"}' || echo n/a)"
	root_disk="$(df -h / 2>/dev/null | awk 'NR==2 {print $3" / "$2" ("$5")"}' || echo n/a)"
	root_pct="$(extract_percent_from_df / 2>/dev/null || echo "")"
	mem_pct="$(memory_percent 2>/dev/null || echo "")"
	src_path="$(extract_a_var SOURCE)"
	dest_path="$(extract_a_var DEST)"
	log_file="$(latest_log)"
	log_count="$(find "$LOG_DIR" -maxdepth 1 -type f -name 'mcbck_*.log' 2>/dev/null | wc -l | tr -d ' ')"
	last_result="$(last_backup_result)"

	if [[ -n "$dest_path" && -e "$dest_path" ]]; then
		dest_disk="$(df -h "$dest_path" 2>/dev/null | awk 'NR==2 {print $3" / "$2" ("$5")"}' || echo n/a)"
		dest_pct="$(extract_percent_from_df "$dest_path" 2>/dev/null || echo "")"
	else
		dest_disk="n/a"
		dest_pct=""
	fi

	if [[ -n "$log_file" ]]; then
		last_time="$(date -r "$log_file" +"%Y-%m-%d %H:%M:%S" 2>/dev/null || echo n/a)"
	else
		last_time="n/a"
	fi

	if backup_running; then
		run_state="RUNNING"
	else
		run_state="IDLE"
	fi

	root_sev="$(percent_to_severity "$root_pct")"
	dest_sev="$(percent_to_severity "$dest_pct")"
	mem_sev="$(percent_to_severity "$mem_pct")"
	age_mins="$(backup_age_minutes "$log_file")"
	age_sev="$(age_to_severity "$age_mins")"

	pulse_chars='|/-+'
	pulse="${pulse_chars:$((tick % 4)):1}"
	if [[ "$run_state" == "RUNNING" ]]; then
		pulse_color="$C_GREEN"
	else
		pulse_color="$C_CYAN"
	fi

	colw="$(term_cols)"
	if (( colw < 80 )); then
		colw=80
	fi

	tput cup 0 0 2>/dev/null || printf '\033[H'
	tput ed 2>/dev/null || printf '\033[J'
	echo "${C_CYAN}$(repeat_char '=' "$colw")${C_RESET}"
	printf "%b MC BACKUP SCADA :: LIVE PANEL %b%s%b\n" "$C_BOLD" "$C_RESET" "$pulse_color" "$pulse"
	echo "${C_CYAN}$(repeat_char '=' "$colw")${C_RESET}"
	printf " %bTime%b            : %s\n" "$C_DIM" "$C_RESET" "$now"
	printf " %bHost%b            : %s\n" "$C_DIM" "$C_RESET" "$host"
	printf " %bUptime%b          : %s\n" "$C_DIM" "$C_RESET" "$up"
	printf " %bLoad (1/5/15)%b   : %s\n" "$C_DIM" "$C_RESET" "$load"
	printf " %bMemory%b          : %s\n" "$C_DIM" "$C_RESET" "$mem"
	printf " %bRoot Disk%b       : %s\n" "$C_DIM" "$C_RESET" "$root_disk"
	echo ""
	printf " %bProcess State%b   : %b%s%b\n" "$C_DIM" "$C_RESET" "$(severity_color "${run_state/RUNNING/OK}")" "$run_state" "$C_RESET"
	printf " %bLast Result%b     : %b%s%b\n" "$C_DIM" "$C_RESET" "$(severity_color "${last_result/FAIL/CRIT}")" "$last_result" "$C_RESET"
	printf " %bLast Run Time%b   : %s\n" "$C_DIM" "$C_RESET" "$last_time"
	if [[ "$age_mins" =~ ^[0-9]+$ ]]; then
		printf " %bBackup Age%b      : %b%sm%b (%s)\n" "$C_DIM" "$C_RESET" "$(severity_color "$age_sev")" "$age_mins" "$C_RESET" "$age_sev"
	else
		printf " %bBackup Age%b      : n/a\n" "$C_DIM" "$C_RESET"
	fi
	printf " %bLog Count%b       : %s\n" "$C_DIM" "$C_RESET" "$log_count"
	printf " %bLatest Log%b      : %s\n" "$C_DIM" "$C_RESET" "${log_file:-n/a}"
	echo ""
	printf " %bBackup Source%b   : %s\n" "$C_DIM" "$C_RESET" "${src_path:-n/a}"
	printf " %bBackup Target%b   : %s\n" "$C_DIM" "$C_RESET" "${dest_path:-n/a}"
	printf " %bTarget FS Usage%b : %s\n" "$C_DIM" "$C_RESET" "$dest_disk"
	echo ""
	echo " ${C_BLUE}KPI Gauges${C_RESET}"
	echo " $(make_gauge "Root Disk" "$root_pct" 34)"
	echo " $(make_gauge "Target Disk" "$dest_pct" 34)"
	echo " $(make_gauge "Memory" "$mem_pct" 34)"
	echo ""
	printf " %bAlarm Matrix%b : ROOT=%b%s%b  TARGET=%b%s%b  MEM=%b%s%b  AGE=%b%s%b\n" \
		"$C_DIM" "$C_RESET" \
		"$(severity_color "$root_sev")" "$root_sev" "$C_RESET" \
		"$(severity_color "$dest_sev")" "$dest_sev" "$C_RESET" \
		"$(severity_color "$mem_sev")" "$mem_sev" "$C_RESET" \
		"$(severity_color "$age_sev")" "$age_sev" "$C_RESET"
	echo ""
	echo " ${C_BLUE}Last Backup Snapshot${C_RESET}"
	echo " $(summary_from_log "$log_file")"
	echo ""
	echo "${C_CYAN}$(repeat_char '-' "$colw")${C_RESET}"
	echo " Controls: [q] Return menu  [r] Refresh now  [b] Run backup now  [o] Orchestrator dry-run"
}

run_backup_noninteractive_confirmed() {
	local now log_file rc

	if ! require_backup_script; then
		return
	fi

	now="$(date +"%Y-%m-%d_%H-%M-%S")"
	log_file="$LOG_DIR/mcbck_$now.log"

	clear
	echo "=============================================================="
	echo "$APP_TITLE"
	echo "=============================================================="
	echo "Running: $BACKUP_SCRIPT"
	echo "Log file: $log_file"
	echo ""

	set +e
	if command -v script >/dev/null 2>&1; then
		script -q -e -f "$log_file" -c "bash \"$BACKUP_SCRIPT\""
		rc=$?
	else
		bash "$BACKUP_SCRIPT" 2>&1 | tee "$log_file"
		rc=${PIPESTATUS[0]}
	fi
	set -e

	echo ""
	if [[ "$rc" -eq 0 ]]; then
		echo "Backup finished successfully."
	else
		echo "Backup finished with errors (exit code: $rc)."
	fi
	echo "__WRAPPER_EXIT_CODE=$rc" >> "$log_file"
	echo "Saved log: $log_file"
	read -r -p "Press Enter to return to SCADA..." _
}

run_orchestrator() {
	local mode="$1"
	local current_mode="$mode"
	local now
	local log_file
	local rc
	local cmd=()
	local cmd_str
	local commit_token

	if ! require_orc_script; then
		return
	fi

	while true; do
		cmd=(bash "$ORC_SCRIPT")
		now="$(date +"%Y-%m-%d_%H-%M-%S")"

		if [[ "$current_mode" == "apply" ]]; then
			log_file="$LOG_DIR/orc_apply_$now.log"
			cmd+=(--apply)
		else
			log_file="$LOG_DIR/orc_plan_$now.log"
		fi

		clear
		echo "=============================================================="
		echo "$APP_TITLE"
		echo "=============================================================="
		echo "Running: ${cmd[*]}"
		echo "Log file: $log_file"
		echo ""

		printf -v cmd_str '%q ' "${cmd[@]}"

		set +e
		if command -v script >/dev/null 2>&1; then
			script -q -e -f "$log_file" -c "$cmd_str"
			rc=$?
		else
			"${cmd[@]}" 2>&1 | tee "$log_file"
			rc=${PIPESTATUS[0]}
		fi
		set -e

		echo ""
		if [[ "$rc" -eq 0 ]]; then
			echo "Orchestrator completed successfully."
		else
			echo "Orchestrator completed with errors (exit code: $rc)."
		fi
		echo "__WRAPPER_EXIT_CODE=$rc" >> "$log_file"
		echo "__WRAPPER_MODE=ORC_${current_mode^^}" >> "$log_file"
		echo "Saved log: $log_file"

		if [[ "$current_mode" == "plan" && "$rc" -eq 0 ]]; then
			echo ""
			echo "Plan complete."
			echo "Type y to apply now, or press Enter to return to menu."
			read -r -p "Commit token: " commit_token
			if [[ "$commit_token" =~ ^[Yy]$ ]]; then
				current_mode="apply"
				continue
			fi
		fi

		break
	done

	read -r -p "Press Enter to return..." _
}

view_latest_orc_log() {
	local log_file
	log_file="$(latest_orc_log)"

	if [[ -z "$log_file" ]]; then
		show_msg "No Orchestrator Logs" "No orchestrator logs found yet. Run an orchestrator action first."
		return
	fi

	case "$UI" in
		whiptail)
			whiptail --backtitle "$APP_BACKTITLE" --title "Latest Orchestrator Log" --scrolltext --textbox "$log_file" "$(box_height)" "$(box_width)"
			;;
		dialog)
			dialog --clear --stdout --title "Latest Orchestrator Log" --textbox "$log_file" "$(box_height)" "$(box_width)"
			;;
		none)
			clear
			echo "Latest orchestrator log: $log_file"
			echo ""
			tail -n 120 "$log_file"
			echo ""
			read -r -p "Press Enter to return..." _
			;;
	esac
}

scada_loop() {
	local key
	local tick=0

	tput smcup 2>/dev/null || true
	tput civis 2>/dev/null || true

	while true; do
		render_scada "$tick"
		tick=$((tick + 1))
		if read -r -s -n 1 -t "$REFRESH_SECONDS" key; then
			case "$key" in
				q|Q) break ;;
				r|R) ;;
				b|B)
					tput cnorm 2>/dev/null || true
					if confirm "Run Backup" "Start A-mcbck.sh now?"; then
						run_backup_noninteractive_confirmed
					fi
					tput civis 2>/dev/null || true
					;;
				o|O)
					tput cnorm 2>/dev/null || true
					run_orchestrator "plan"
					tput civis 2>/dev/null || true
					;;
			esac
		fi
	done

	tput cnorm 2>/dev/null || true
	tput rmcup 2>/dev/null || true
}

run_backup() {
	local now
	local log_file
	now="$(date +"%Y-%m-%d_%H-%M-%S")"
	log_file="$LOG_DIR/mcbck_$now.log"

	if ! require_backup_script; then
		return
	fi

	if ! confirm "Run Backup" "Start A-mcbck.sh now?\n\nOutput will be saved to:\n$log_file"; then
		return
	fi

	clear
	echo "=============================================================="
	echo "$APP_TITLE"
	echo "=============================================================="
	echo "Running: $BACKUP_SCRIPT"
	echo "Log file: $log_file"
	echo ""

	set +e
	local rc
	if command -v script >/dev/null 2>&1; then
		# Run in a pseudo-terminal so tools like pv keep their live progress UI.
		script -q -e -f "$log_file" -c "bash \"$BACKUP_SCRIPT\""
		rc=$?
	else
		# Fallback when script(1) is unavailable.
		bash "$BACKUP_SCRIPT" 2>&1 | tee "$log_file"
		rc=${PIPESTATUS[0]}
	fi
	set -e

	echo ""
	if [[ "$rc" -eq 0 ]]; then
		echo "Backup finished successfully."
	else
		echo "Backup finished with errors (exit code: $rc)."
	fi
	echo "__WRAPPER_EXIT_CODE=$rc" >> "$log_file"
	echo "Saved log: $log_file"
	read -r -p "Press Enter to return to menu..." _
}

view_latest_log() {
	local log_file
	log_file="$(latest_log)"

	if [[ -z "$log_file" ]]; then
		show_msg "No Logs" "No backup logs found yet. Run a backup first."
		return
	fi

	case "$UI" in
		whiptail)
			whiptail --backtitle "$APP_BACKTITLE" --title "Latest Log" --scrolltext --textbox "$log_file" "$(box_height)" "$(box_width)"
			;;
		dialog)
			dialog --clear --stdout --title "Latest Log" --textbox "$log_file" "$(box_height)" "$(box_width)"
			;;
		none)
			clear
			echo "Latest log: $log_file"
			echo ""
			tail -n 80 "$log_file"
			echo ""
			read -r -p "Press Enter to return..." _
			;;
	esac
}

show_about() {
	show_msg "About" "This console wraps A-mcbck.sh and orc.sh.\n\nBackup: create world archives.\nOrchestrator: retention + LTA moves.\n\nNo backup/archive logic is embedded in this UI; scripts are executed as-is."
}

backup_menu() {
	while true; do
		local choice
		case "$UI" in
			whiptail)
				choice=$(whiptail --backtitle "$APP_BACKTITLE" --title "$APP_TITLE - Backups" --menu "Backup Actions" 14 72 6 \
					"run" "Run A-mcbck.sh now" \
					"logs" "View Latest Backup Log" \
					"back" "Return to Main Menu" \
					3>&1 1>&2 2>&3) || choice="back"
				;;
			dialog)
				choice=$(dialog --clear --stdout --title "$APP_TITLE - Backups" --menu "Backup Actions" 14 72 6 \
					"run" "Run A-mcbck.sh now" \
					"logs" "View Latest Backup Log" \
					"back" "Return to Main Menu") || choice="back"
				;;
			none)
				echo ""
				echo "Backup Actions"
				echo "1) Run backup"
				echo "2) View latest backup log"
				echo "3) Back"
				read -r -p "Select [1-3]: " raw
				case "$raw" in
					1) choice="run" ;;
					2) choice="logs" ;;
					*) choice="back" ;;
				esac
				;;
		esac

		choice="${choice,,}"

		case "$choice" in
			run) run_backup ;;
			logs) view_latest_log ;;
			back) break ;;
			*) show_msg "Error" "Unknown option: $choice" ;;
		esac
	done
}

orchestrator_menu() {
	while true; do
		local choice
		case "$UI" in
			whiptail)
				choice=$(whiptail --backtitle "$APP_BACKTITLE" --title "$APP_TITLE - Orchestrator" --menu "Orchestrator Actions" 15 76 7 \
					"plan" "Clean up backups" \
					"timeline" "View Orchestrator Timeline" \
					"logs" "View Latest Orchestrator Log" \
					"back" "Return to Main Menu" \
					3>&1 1>&2 2>&3) || choice="back"
				;;
			dialog)
				choice=$(dialog --clear --stdout --title "$APP_TITLE - Orchestrator" --menu "Orchestrator Actions" 15 76 7 \
					"plan" "Dry-run Plan (can commit with y)" \
					"timeline" "View Orchestrator Timeline" \
					"logs" "View Latest Orchestrator Log" \
					"back" "Return to Main Menu") || choice="back"
				;;
			none)
				echo ""
				echo "Orchestrator Actions"
				echo "1) Dry-run plan"
				echo "2) View Orchestrator Timeline"
				echo "3) View latest orchestrator log"
				echo "4) Back"
				read -r -p "Select [1-4]: " raw
				case "$raw" in
					1) choice="plan" ;;
					2) choice="timeline" ;;
					3) choice="logs" ;;
					*) choice="back" ;;
				esac
				;;
		esac

		choice="${choice,,}"

		case "$choice" in
			plan) run_orchestrator "plan" ;;
			timeline) view_orc_timeline_safe ;;
			logs) view_latest_orc_log ;;
			back) break ;;
			*) show_msg "Error" "Unknown option: $choice" ;;
		esac
	done
}

logs_menu() {
	while true; do
		local choice
		case "$UI" in
			whiptail)
				choice=$(whiptail --backtitle "$APP_BACKTITLE" --title "$APP_TITLE - Logs" --menu "Log Views" 14 74 6 \
					"backup" "Latest Backup Log" \
					"orc" "Latest Orchestrator Log" \
					"timeline" "Orchestrator Timeline" \
					"back" "Return to Main Menu" \
					3>&1 1>&2 2>&3) || choice="back"
				;;
			dialog)
				choice=$(dialog --clear --stdout --title "$APP_TITLE - Logs" --menu "Log Views" 14 74 6 \
					"backup" "Latest Backup Log" \
					"orc" "Latest Orchestrator Log" \
					"timeline" "Orchestrator Timeline" \
					"back" "Return to Main Menu") || choice="back"
				;;
			none)
				echo ""
				echo "Log Views"
				echo "1) Latest backup log"
				echo "2) Latest orchestrator log"
				echo "3) Orchestrator timeline"
				echo "4) Back"
				read -r -p "Select [1-4]: " raw
				case "$raw" in
					1) choice="backup" ;;
					2) choice="orc" ;;
					3) choice="timeline" ;;
					*) choice="back" ;;
				esac
				;;
		esac

		choice="${choice,,}"

		case "$choice" in
			backup) view_latest_log ;;
			orc) view_latest_orc_log ;;
			timeline) view_orc_timeline_safe ;;
			back) break ;;
			*) show_msg "Error" "Unknown option: $choice" ;;
		esac
	done
}

menu_loop() {
	while true; do
		local choice

		case "$UI" in
			whiptail)
				choice=$(whiptail --backtitle "$APP_BACKTITLE" --title "$APP_TITLE" --menu "Choose a section" 16 74 8 \
					"monitor" "Open SCADA Live Panel" \
					"backup" "Backup Actions" \
					"orchestrator" "Retention and LTA Actions" \
					"logs" "View Logs" \
					"about" "About This Console" \
					"quit" "Exit" \
					3>&1 1>&2 2>&3) || choice="quit"
				;;
			dialog)
				choice=$(dialog --clear --stdout --title "$APP_TITLE" --menu "Choose a section" 16 74 8 \
					"monitor" "Open SCADA Live Panel" \
					"backup" "Backup Actions" \
					"orchestrator" "Retention and LTA Actions" \
					"logs" "View Logs" \
					"about" "About This Console" \
					"quit" "Exit") || choice="quit"
				;;
			none)
				echo ""
				echo "=============================================================="
				echo "$APP_TITLE"
				echo "=============================================================="
				echo "1) Monitoring"
				echo "2) Backup"
				echo "3) Orchestrator"
				echo "4) Logs"
				echo "5) About"
				echo "6) Quit"
				read -r -p "Select [1-6]: " raw
				case "$raw" in
					1) choice="monitor" ;;
					2) choice="backup" ;;
					3) choice="orchestrator" ;;
					4) choice="logs" ;;
					5) choice="about" ;;
					*) choice="quit" ;;
				esac
				;;
		esac

		choice="${choice,,}"

		case "$choice" in
			monitor) scada_loop ;;
			backup) backup_menu ;;
			orchestrator) orchestrator_menu ;;
			logs) logs_menu ;;
			about) show_about ;;
			quit) exit 0 ;;
			*) show_msg "Error" "Unknown option: $choice" ;;
		esac
	done
}

if [[ "$UI" == "none" ]]; then
	echo "Tip: install whiptail for a nicer terminal UI: sudo apt install -y whiptail"
fi

set_colors
trap on_gui_exit EXIT INT TERM
start_web_dashboard_server
menu_loop
