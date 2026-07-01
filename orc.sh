#!/usr/bin/env bash

set -euo pipefail

BACKUP_DIR="/home/server/smb/ext-strg/mc-backups"
LTA_DIR="${BACKUP_DIR}/LTA"
PATTERN="ATM9_*.tar.xz"

# Safety first: default is dry-run. Pass --apply to make changes.
DRY_RUN=1

# Tiered retention policy (7-4-12):
# - Keep 1 per day for recent N days
# - Keep 1 per week for next N weeks
# - Keep 1 per month for next N months
DAILY_KEEP_DAYS=7
WEEKLY_KEEP_WEEKS=4
MONTHLY_KEEP_MONTHS=12

usage() {
	cat <<'EOF'
Usage: orc.sh [options]

Options:
  --apply                    Execute copy/delete actions (default is dry-run)
  --backup-dir <path>        Backup directory (default: /home/server/smb/ext-strg/mc-backups)
  --lta-dir <path>           Long-term archive directory (default: <backup-dir>/LTA)
  --pattern <glob>           Backup filename pattern (default: ATM9_*.tar.xz)
	--daily-keep <days>        Keep 1 backup/day for recent days (default: 7)
	--weekly-keep <weeks>      Keep 1 backup/week for following weeks (default: 4)
	--monthly-keep <months>    Keep 1 backup/month for following months (default: 12)
  -h, --help                 Show this help

Tiered retention policy (7-4-12 by default):
	- Recent window: keep 1 newest backup per day for 7 days
	- Next window:   keep 1 newest backup per ISO week for 4 weeks
	- Long window:   keep 1 newest backup per month for 12 months

LTA promotion policy:
	- Weekly and monthly tier backups are moved to LTA
	- Promoted backups are removed from primary backup dir
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--apply)
			DRY_RUN=0
			shift
			;;
		--backup-dir)
			BACKUP_DIR="$2"
			shift 2
			;;
		--lta-dir)
			LTA_DIR="$2"
			shift 2
			;;
		--pattern)
			PATTERN="$2"
			shift 2
			;;
		--daily-keep)
			DAILY_KEEP_DAYS="$2"
			shift 2
			;;
		--weekly-keep)
			WEEKLY_KEEP_WEEKS="$2"
			shift 2
			;;
		--monthly-keep)
			MONTHLY_KEEP_MONTHS="$2"
			shift 2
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

if [[ ! -d "$BACKUP_DIR" ]]; then
	echo "Backup directory not found: $BACKUP_DIR" >&2
	exit 1
fi

if ! [[ "$DAILY_KEEP_DAYS" =~ ^[0-9]+$ ]]; then
	echo "daily-keep must be an integer" >&2
	exit 1
fi

if ! [[ "$WEEKLY_KEEP_WEEKS" =~ ^[0-9]+$ ]]; then
	echo "weekly-keep must be an integer" >&2
	exit 1
fi

if ! [[ "$MONTHLY_KEEP_MONTHS" =~ ^[0-9]+$ ]]; then
	echo "monthly-keep must be an integer" >&2
	exit 1
fi

name_to_epoch() {
	local file_name="$1"
	if [[ "$file_name" =~ ^ATM9_([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2}-[0-9]{2}-[0-9]{2})\.tar\.xz$ ]]; then
		local dpart="${BASH_REMATCH[1]}"
		local tpart="${BASH_REMATCH[2]}"
		date -d "${dpart} ${tpart//-/":"}" +%s 2>/dev/null || echo ""
	else
		echo ""
	fi
}

promote_to_lta() {
	local src="$1"
	local base
	local dst
	base="$(basename "$src")"
	dst="$LTA_DIR/$base"

	if [[ -e "$dst" ]]; then
		echo "LTA-EXISTS  $dst"
		return 0
	fi

	if (( DRY_RUN == 1 )); then
		echo "LTA-PLAN    $src -> $dst"
		return 0
	fi

	mkdir -p "$LTA_DIR"

	# Prefer hard link when on same filesystem; fallback to copy otherwise.
	if ln "$src" "$dst" 2>/dev/null; then
		echo "LTA-LINK    $src -> $dst"
	else
		cp -p "$src" "$dst"
		echo "LTA-COPY    $src -> $dst"
	fi
}

delete_backup() {
	local path="$1"
	if (( DRY_RUN == 1 )); then
		echo "DEL-PLAN    $path"
	else
		rm -f -- "$path"
		echo "DELETED     $path"
	fi
}

declare -a FILES=()
declare -a EPOCHS=()

while IFS= read -r -d '' f; do
	b="$(basename "$f")"
	e="$(name_to_epoch "$b")"
	if [[ -n "$e" ]]; then
		FILES+=("$f")
		EPOCHS+=("$e")
	fi
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "$PATTERN" -print0 | sort -z)

count="${#FILES[@]}"
if (( count == 0 )); then
	echo "No backups found in $BACKUP_DIR with pattern $PATTERN"
	exit 0
fi

echo "==============================================="
echo " Backup Orchestrator"
echo "==============================================="
echo "Mode       : $([[ "$DRY_RUN" -eq 1 ]] && echo DRY-RUN || echo APPLY)"
echo "Backup Dir : $BACKUP_DIR"
echo "LTA Dir    : $LTA_DIR"
echo "Backups    : $count"
echo "Policy     : ${DAILY_KEEP_DAYS} daily, ${WEEKLY_KEEP_WEEKS} weekly, ${MONTHLY_KEEP_MONTHS} monthly"
echo ""

declare -a KEEP=()
declare -a PROMOTE=()
for ((i=0; i<count; i++)); do
	KEEP+=(0)
	PROMOTE+=(0)
done

now_epoch="$(date +%s)"

# Tier selection pass (newest -> oldest):
# 1) Keep newest per day for DAILY_KEEP_DAYS
# 2) Promote newest per ISO week for next WEEKLY_KEEP_WEEKS
# 3) Promote newest per month for next MONTHLY_KEEP_MONTHS
declare -A DAY_SEEN=()
declare -A WEEK_SEEN=()
declare -A MONTH_SEEN=()

daily_selected=0
weekly_selected=0
monthly_selected=0

daily_window_sec=$((DAILY_KEEP_DAYS * 24 * 3600))
weekly_window_sec=$((WEEKLY_KEEP_WEEKS * 7 * 24 * 3600))

for ((i=count-1; i>=0; i--)); do
	epoch="${EPOCHS[$i]}"
	age_sec=$((now_epoch - epoch))
	day_key="$(date -d "@$epoch" +%Y-%m-%d)"
	week_key="$(date -d "@$epoch" +%G-W%V)"
	month_key="$(date -d "@$epoch" +%Y-%m)"

	# Tier 1: recent daily copies.
	if (( age_sec <= daily_window_sec )) && (( daily_selected < DAILY_KEEP_DAYS )); then
		if [[ -z "${DAY_SEEN[$day_key]+x}" ]]; then
			KEEP[$i]=1
			DAY_SEEN[$day_key]=1
			((daily_selected+=1))
			continue
		fi
	fi

	# Tier 2: weekly copies after daily window.
	if (( age_sec > daily_window_sec )) && (( age_sec <= daily_window_sec + weekly_window_sec )) && (( weekly_selected < WEEKLY_KEEP_WEEKS )); then
		if [[ -z "${WEEK_SEEN[$week_key]+x}" ]]; then
			PROMOTE[$i]=1
			WEEK_SEEN[$week_key]=1
			((weekly_selected+=1))
			continue
		fi
	fi

	# Tier 3: monthly copies after weekly window.
	if (( age_sec > daily_window_sec + weekly_window_sec )) && (( monthly_selected < MONTHLY_KEEP_MONTHS )); then
		if [[ -z "${MONTH_SEEN[$month_key]+x}" ]]; then
			PROMOTE[$i]=1
			MONTH_SEEN[$month_key]=1
			((monthly_selected+=1))
			continue
		fi
	fi
done

echo "Decision Plan"
echo "-------------"
printf "%-24s | %-6s | %-7s | %-8s\n" "Backup" "KEEP" "PROMOTE" "ACTION"
printf "%-24s-+-%-6s-+-%-7s-+-%-8s\n" "------------------------" "------" "-------" "--------"

plan_delete=0
plan_keep=0
plan_promote=0

for ((i=0; i<count; i++)); do
	name="$(basename "${FILES[$i]}")"
	keep_flag="${KEEP[$i]}"
	promo_flag="${PROMOTE[$i]}"
	action="KEEP"

	if (( promo_flag == 1 )); then
		((plan_promote+=1))
		action="MOVE-LTA"
		((plan_delete+=1))
		printf "%-24s | %-6s | %-7s | %-8s\n" "$name" "$keep_flag" "$promo_flag" "$action"
		continue
	fi

	if (( keep_flag == 1 )); then
		((plan_keep+=1))
	else
		action="DELETE"
		((plan_delete+=1))
	fi

	printf "%-24s | %-6s | %-7s | %-8s\n" "$name" "$keep_flag" "$promo_flag" "$action"
done

echo ""
echo "Summary"
echo "-------"
echo "Keep    : $plan_keep"
echo "Delete  : $plan_delete"
echo "Promote : $plan_promote"
echo "Tiers   : daily=$daily_selected weekly=$weekly_selected monthly=$monthly_selected"
echo ""

echo "Executing"
echo "---------"

# Promote first, then remove source to avoid LTA duplicate in primary storage.
for ((i=0; i<count; i++)); do
	if (( PROMOTE[$i] == 1 )); then
		promote_to_lta "${FILES[$i]}"
		delete_backup "${FILES[$i]}"
	fi
done

for ((i=0; i<count; i++)); do
	if (( KEEP[$i] == 0 && PROMOTE[$i] == 0 )); then
		delete_backup "${FILES[$i]}"
	fi
done

echo ""
if (( DRY_RUN == 1 )); then
	echo "Dry-run complete. Re-run with --apply to make changes."
else
	echo "Apply complete."
fi
