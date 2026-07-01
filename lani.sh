#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="/home/server/hosting/mc/logs"
LOG_FILE=""
OUT_DIR="$SCRIPT_DIR/web"
OUT_FILE=""
MAX_SCAN_LINES=15000
MAX_ITEMS=60
PAGE_TITLE="Latest Log Notables"

usage() {
	cat <<'EOF'
Usage: lani.sh [options]

Options:
	--log-dir <path>      Directory containing latest.log
												(default: /home/server/hosting/mc/logs)
	--log-file <path>     Explicit log file path (overrides --log-dir)
	--out-dir <path>      Output directory for HTML
												(default: <script_dir>/web)
	--out-file <path>     Output HTML file path
												(default: <out_dir>/latest-log-notables.html)
	--max-lines <n>       Number of latest lines to scan (default: 15000)
	--max-items <n>       Max notable rows shown (default: 60)
	--title <text>        Page title
	-h, --help            Show this help

This script extracts notable events from latest.log and outputs a compact
HTML report for the web UI. It does not dump the full log.
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--log-dir)
			LOG_DIR="$2"
			shift 2
			;;
		--log-file)
			LOG_FILE="$2"
			shift 2
			;;
		--out-dir)
			OUT_DIR="$2"
			shift 2
			;;
		--out-file)
			OUT_FILE="$2"
			shift 2
			;;
		--max-lines)
			MAX_SCAN_LINES="$2"
			shift 2
			;;
		--max-items)
			MAX_ITEMS="$2"
			shift 2
			;;
		--title)
			PAGE_TITLE="$2"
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

if ! [[ "$MAX_SCAN_LINES" =~ ^[0-9]+$ ]] || (( MAX_SCAN_LINES < 1 )); then
	echo "--max-lines must be a positive integer" >&2
	exit 1
fi

if ! [[ "$MAX_ITEMS" =~ ^[0-9]+$ ]] || (( MAX_ITEMS < 1 )); then
	echo "--max-items must be a positive integer" >&2
	exit 1
fi

if [[ -z "$LOG_FILE" ]]; then
	LOG_FILE="$LOG_DIR/latest.log"
fi

if [[ -z "$OUT_FILE" ]]; then
	OUT_FILE="$OUT_DIR/latest-log-notables.html"
fi

if [[ ! -f "$LOG_FILE" ]]; then
	echo "Log file not found: $LOG_FILE" >&2
	exit 1
fi

mkdir -p "$OUT_DIR"

tmp_rows="$(mktemp)"
trap 'rm -f "$tmp_rows"' EXIT

scanned_lines="$(tail -n "$MAX_SCAN_LINES" "$LOG_FILE" | wc -l | tr -d ' ')"

# Group repeated signals and keep only high-value events.
tail -n "$MAX_SCAN_LINES" "$LOG_FILE" | awk '
	BEGIN {
		IGNORECASE = 1
	}
	{
		line = $0
		category = ""
		severity = ""

		if (line ~ /(fatal|exception|stack trace|crash report|outofmemory|segmentation fault|\[error\]|\berror\b|could not|failed to|cannot )/) {
			category = "Errors"
			severity = "critical"
		} else if (line ~ /(\[warn\]|\bwarn(ing)?\b|can.t keep up|mismatch|timed out|slow|overflow)/) {
			category = "Warnings"
			severity = "warning"
		} else if (line ~ /(joined the game|left the game|lost connection|logged in with entity id|disconnect)/) {
			category = "Player Activity"
			severity = "info"
		} else if (line ~ /(was slain|was shot|fell from|drowned|blew up|tried to swim in lava|burned to death|starved to death|froze to death)/) {
			category = "Player Deaths"
			severity = "info"
		} else if (line ~ /(starting minecraft server|done \([0-9.]+s\)|saving chunks|save-all|stopping server|preparing level|forceload|dimension)/) {
			category = "Server Lifecycle"
			severity = "info"
		}

		if (category == "") {
			next
		}

		ts = "n/a"
		if (match(line, /^\[[0-9]{2}:[0-9]{2}:[0-9]{2}\]/)) {
			ts = substr(line, 2, 8)
		}

		msg = line
		sub(/^\[[0-9]{2}:[0-9]{2}:[0-9]{2}\][[:space:]]+\[[^]]+\]:[[:space:]]*/, "", msg)
		gsub(/^[[:space:]]+|[[:space:]]+$/, "", msg)
		if (msg == "") {
			msg = line
		}

		norm = tolower(msg)
		gsub(/[0-9]+/, "#", norm)
		gsub(/[[:space:]]+/, " ", norm)

		key = severity "|" category "|" norm
		count[key]++
		last_seen[key] = ts
		last_msg[key] = msg
		sev[key] = severity
		cat[key] = category

		if (!(key in first_seen)) {
			first_seen[key] = ts
		}
	}
	END {
		for (k in count) {
			msg = last_msg[k]
			if (length(msg) > 170) {
				msg = substr(msg, 1, 167) "..."
			}
			printf "%s\t%s\t%d\t%s\t%s\t%s\n", sev[k], cat[k], count[k], first_seen[k], last_seen[k], msg
		}
	}
' | sort -t $'\t' -k1,1r -k3,3nr -k5,5r | head -n "$MAX_ITEMS" > "$tmp_rows"

total_groups="$(wc -l < "$tmp_rows" | tr -d ' ')"
crit_count="$(awk -F '\t' '$1=="critical"{c++} END{print c+0}' "$tmp_rows")"
warn_count="$(awk -F '\t' '$1=="warning"{c++} END{print c+0}' "$tmp_rows")"
info_count="$(awk -F '\t' '$1=="info"{c++} END{print c+0}' "$tmp_rows")"

generated_at="$(date +"%Y-%m-%d %H:%M:%S")"

{
	cat <<EOF
<!doctype html>
<html lang="en">
<head>
	<meta charset="utf-8" />
	<meta name="viewport" content="width=device-width, initial-scale=1" />
	<meta http-equiv="refresh" content="30" />
	<title>${PAGE_TITLE}</title>
	<style>
		:root {
			--bg: #0f1726;
			--panel: #172237;
			--panel2: #1f2c45;
			--line: #2a3c5f;
			--text: #ebf0fa;
			--muted: #9caed0;
			--critical: #ff6b6b;
			--warning: #ffc857;
			--info: #6cc4ff;
			--ok: #45d483;
		}
		* { box-sizing: border-box; }
		body {
			margin: 0;
			color: var(--text);
			font-family: "Segoe UI", "Trebuchet MS", sans-serif;
			background: radial-gradient(1100px 450px at 20% -5%, #263a5f 0%, var(--bg) 55%), var(--bg);
		}
		.wrap { max-width: 1200px; margin: 0 auto; padding: 24px 16px 28px; }
		h1 { margin: 0; font-size: 1.6rem; letter-spacing: .03em; }
		.sub { color: var(--muted); margin-top: 6px; margin-bottom: 16px; }
		.grid {
			display: grid;
			grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
			gap: 10px;
			margin-bottom: 14px;
		}
		.card {
			border: 1px solid var(--line);
			background: linear-gradient(180deg, var(--panel2), var(--panel));
			border-radius: 10px;
			padding: 11px;
		}
		.k { color: var(--muted); font-size: .75rem; text-transform: uppercase; letter-spacing: .05em; }
		.v { font-size: 1.2rem; margin-top: 5px; font-weight: 700; }
		.critical { color: var(--critical); }
		.warning { color: var(--warning); }
		.info { color: var(--info); }
		.ok { color: var(--ok); }
		.table-wrap {
			border: 1px solid var(--line);
			border-radius: 10px;
			overflow: auto;
			background: var(--panel);
		}
		table { border-collapse: collapse; width: 100%; min-width: 880px; }
		th, td {
			border-bottom: 1px solid var(--line);
			padding: 9px 10px;
			text-align: left;
			font-size: .9rem;
			vertical-align: top;
		}
		th {
			position: sticky;
			top: 0;
			background: #223253;
			color: #e1e9fa;
			z-index: 1;
		}
		tr:hover td { background: #1d2b47; }
		.pill {
			display: inline-block;
			border-radius: 999px;
			padding: 2px 8px;
			border: 1px solid var(--line);
			font-size: .75rem;
			letter-spacing: .04em;
			text-transform: uppercase;
		}
		.pill.critical { border-color: rgba(255,107,107,.55); }
		.pill.warning { border-color: rgba(255,200,87,.55); }
		.pill.info { border-color: rgba(108,196,255,.45); }
		.msg {
			max-width: 560px;
			white-space: normal;
			word-break: break-word;
			color: #d8e3f8;
		}
		.note { color: var(--muted); font-size: .82rem; margin-top: 10px; }
		.filters {
			border: 1px solid var(--line);
			border-radius: 10px;
			padding: 10px;
			background: linear-gradient(180deg, var(--panel2), var(--panel));
			margin-bottom: 12px;
		}
		.filter-row {
			display: grid;
			grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
			gap: 8px;
		}
		.filter-field { display: flex; flex-direction: column; gap: 4px; }
		.filter-field label { font-size: .74rem; color: var(--muted); text-transform: uppercase; letter-spacing: .05em; }
		.filter-field select,
		.filter-field input {
			background: #0f1a2d;
			color: var(--text);
			border: 1px solid var(--line);
			border-radius: 8px;
			padding: 8px;
			font-size: .9rem;
		}
		.filter-meta {
			margin-top: 8px;
			font-size: .82rem;
			color: var(--muted);
		}
		@media (max-width: 900px) {
			.wrap { padding: 16px 10px 18px; }
			table { min-width: 740px; }
			.msg { max-width: 430px; }
		}
	</style>
</head>
<body>
	<main class="wrap">
		<h1>${PAGE_TITLE}</h1>
		<div class="sub">Notable events extracted from latest.log. Auto-refresh every 30s.</div>

		<section class="grid">
			<article class="card"><div class="k">Scanned Lines</div><div class="v">${scanned_lines}</div></article>
			<article class="card"><div class="k">Notable Groups</div><div class="v">${total_groups}</div></article>
			<article class="card"><div class="k">Critical</div><div class="v critical">${crit_count}</div></article>
			<article class="card"><div class="k">Warnings</div><div class="v warning">${warn_count}</div></article>
			<article class="card"><div class="k">Info Signals</div><div class="v info">${info_count}</div></article>
		</section>

		<section class="filters">
			<div class="filter-row">
				<div class="filter-field">
					<label for="sevFilter">Severity</label>
					<select id="sevFilter">
						<option value="all">All</option>
						<option value="critical">Critical</option>
						<option value="warning">Warning</option>
						<option value="info">Info</option>
					</select>
				</div>
				<div class="filter-field">
					<label for="catFilter">Category</label>
					<select id="catFilter">
						<option value="all">All</option>
						<option value="Errors">Errors</option>
						<option value="Warnings">Warnings</option>
						<option value="Player Activity">Player Activity</option>
						<option value="Player Deaths">Player Deaths</option>
						<option value="Server Lifecycle">Server Lifecycle</option>
					</select>
				</div>
				<div class="filter-field">
					<label for="minCountFilter">Min Count</label>
					<input id="minCountFilter" type="number" min="1" step="1" value="1" />
				</div>
				<div class="filter-field">
					<label for="textFilter">Search Signal</label>
					<input id="textFilter" type="text" placeholder="contains text..." />
				</div>
			</div>
			<div class="filter-meta">Rows shown: <span id="rowsShown">0</span> / <span id="rowsTotal">0</span></div>
		</section>

		<section class="table-wrap">
			<table>
				<thead>
					<tr>
						<th>Severity</th>
						<th>Category</th>
						<th>Count</th>
						<th>First Seen</th>
						<th>Last Seen</th>
						<th>Signal</th>
					</tr>
				</thead>
				<tbody>
EOF

	if [[ "$total_groups" -eq 0 ]]; then
		cat <<'EOF'
					<tr>
						<td colspan="6" class="ok">No notable events found in the scanned slice of latest.log.</td>
					</tr>
EOF
	else
		while IFS=$'\t' read -r sev cat cnt first last msg; do
			sev_class="$sev"
			sev_label="$sev"
			case "$sev" in
				critical) sev_label="CRITICAL" ;;
				warning)  sev_label="WARNING" ;;
				info)     sev_label="INFO" ;;
			esac

			esc_cat="$(printf '%s' "$cat" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&#39;/g")"
			esc_msg="$(printf '%s' "$msg" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&#39;/g")"
			esc_first="$(printf '%s' "$first" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&#39;/g")"
			esc_last="$(printf '%s' "$last" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&#39;/g")"

			cat <<EOF
					<tr class="notable-row" data-sev="${sev_class}" data-cat="${esc_cat}" data-cnt="${cnt}">
						<td><span class="pill ${sev_class}">${sev_label}</span></td>
						<td>${esc_cat}</td>
						<td>${cnt}</td>
						<td>${esc_first}</td>
						<td>${esc_last}</td>
						<td class="msg">${esc_msg}</td>
					</tr>
EOF
		done < "$tmp_rows"
	fi

	cat <<EOF
				</tbody>
			</table>
		</section>

		<div class="note">Generated: ${generated_at} | Source: ${LOG_FILE} | Max lines scanned: ${MAX_SCAN_LINES}</div>
	</main>
	<script>
		(function() {
			const sevFilter = document.getElementById('sevFilter');
			const catFilter = document.getElementById('catFilter');
			const minCountFilter = document.getElementById('minCountFilter');
			const textFilter = document.getElementById('textFilter');
			const rowsShown = document.getElementById('rowsShown');
			const rowsTotal = document.getElementById('rowsTotal');
			const rows = Array.from(document.querySelectorAll('tr.notable-row'));

			function applyFilters() {
				const sev = sevFilter ? sevFilter.value : 'all';
				const cat = catFilter ? catFilter.value : 'all';
				const minCnt = Math.max(1, parseInt((minCountFilter && minCountFilter.value) || '1', 10) || 1);
				const txt = ((textFilter && textFilter.value) || '').toLowerCase().trim();

				let visible = 0;
				for (const row of rows) {
					const rowSev = row.dataset.sev || '';
					const rowCat = row.dataset.cat || '';
					const rowCnt = parseInt(row.dataset.cnt || '0', 10) || 0;
					const rowText = row.textContent.toLowerCase();

					const sevOk = (sev === 'all' || rowSev === sev);
					const catOk = (cat === 'all' || rowCat === cat);
					const cntOk = (rowCnt >= minCnt);
					const txtOk = (txt === '' || rowText.includes(txt));

					const show = sevOk && catOk && cntOk && txtOk;
					row.style.display = show ? '' : 'none';
					if (show) visible++;
				}

				if (rowsShown) rowsShown.textContent = String(visible);
				if (rowsTotal) rowsTotal.textContent = String(rows.length);
			}

			if (sevFilter) sevFilter.addEventListener('change', applyFilters);
			if (catFilter) catFilter.addEventListener('change', applyFilters);
			if (minCountFilter) minCountFilter.addEventListener('input', applyFilters);
			if (textFilter) textFilter.addEventListener('input', applyFilters);

			applyFilters();
		})();
	</script>
</body>
</html>
EOF
} > "$OUT_FILE"

echo "Wrote notable summary to: $OUT_FILE"
