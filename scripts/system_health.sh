#!/usr/bin/env bash
#
# system_health.sh - one-shot health snapshot for a Linux server.
#
# Collects CPU, memory, disk (every real mounted filesystem), load average and
# the top 5 processes by memory; compares them with thresholds; appends one
# timestamped line to a log file (with size-based rotation); exits with a
# monitoring-friendly code. Run `system_health.sh --help` for usage.
#
# Exit codes (Nagios/Icinga plugin convention):
#   0 OK        every metric below its warning threshold
#   1 WARNING   at least one metric at/above its warning threshold
#   2 CRITICAL  at least one metric at/above its critical threshold
#   3 UNKNOWN   bad arguments, missing tools, or another run holds the lock
#
# Requires: bash 4+, GNU coreutils (df, nproc), procps (ps), awk.
# Optional: gzip (compress rotated logs), flock (prevent overlapping runs),
#           curl (webhook notifications).

set -euo pipefail
shopt -s inherit_errexit  # command substitutions inherit set -e (bash 4.4+)

readonly VERSION="1.0.0"
readonly SCRIPT_NAME="${0##*/}"

readonly EXIT_OK=0
readonly EXIT_WARNING=1
readonly EXIT_CRITICAL=2
readonly EXIT_UNKNOWN=3

# ------------------------------------------------------------------ defaults
CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
CPU_CRIT=""   # empty = derived from the warning value (see derive_critical)
MEM_CRIT=""
DISK_CRIT=""

LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_BYTES=$((1024 * 1024)) # rotate once the log passes 1 MiB
KEEP_LOGS=5                    # rotated files to keep (health_log.txt.1.gz ...)
CPU_SAMPLE_SECONDS=1
OUTPUT_JSON=false
QUIET=false
WRITE_LOG=true
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}"

# Pseudo and virtual filesystems that are never "disk usage" in the operational sense.
readonly EXCLUDED_FS_TYPES=(tmpfs devtmpfs squashfs overlay efivarfs ramfs iso9660 nsfs)

# ------------------------------------------------------------------- helpers
usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [options]

Collect a health snapshot of this server, append it to a log file and exit with
0 (OK), 1 (WARNING), 2 (CRITICAL) or 3 (UNKNOWN).

Thresholds (percent, 1-100). A metric at or above the warning value prints
[WARNING]; at or above the critical value prints [CRITICAL].
  --cpu N            CPU usage warning threshold          (default: ${CPU_WARN})
  --mem N            memory usage warning threshold       (default: ${MEM_WARN})
  --disk N           disk usage warning threshold, applied
                     to every mounted filesystem          (default: ${DISK_WARN})
  --cpu-crit N       CPU critical threshold               (default: halfway from --cpu to 100)
  --mem-crit N       memory critical threshold            (default: halfway from --mem to 100)
  --disk-crit N      disk critical threshold              (default: halfway from --disk to 100)

Output:
  --json             print the report as JSON and log a JSON line
  --log-file PATH    log file to append to                (default: ${LOG_FILE})
  --no-log           do not write the log file
  --max-log-size N   rotate the log once it exceeds N bytes (default: ${MAX_LOG_BYTES})
  --keep N           rotated log files to keep            (default: ${KEEP_LOGS})
  -q, --quiet        print only [WARNING]/[CRITICAL] lines (exit code unchanged)
  --sample N         seconds to sample CPU usage over     (default: ${CPU_SAMPLE_SECONDS})

Other:
  -h, --help         show this help and exit
  -V, --version      show the version and exit

Environment:
  HEALTH_LOG_FILE      default for --log-file
  HEALTH_WEBHOOK_URL   Slack or Discord incoming-webhook URL; when set, a message
                       is posted whenever the status is WARNING or CRITICAL

Examples:
  ${SCRIPT_NAME}
  ${SCRIPT_NAME} --disk 80 --cpu 90 --mem 85
  ${SCRIPT_NAME} --json --log-file /var/log/system-health/health_log.txt
EOF
}

die() {
  printf '%s: %s\n' "${SCRIPT_NAME}" "$*" >&2
  exit "${EXIT_UNKNOWN}"
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || die "required command not found: ${cmd}"
  done
}

# is_percent VALUE -> succeeds for integers 1..100
is_percent() {
  [[ "$1" =~ ^[0-9]+$ ]] && (("$1" >= 1 && "$1" <= 100))
}

is_positive_int() {
  [[ "$1" =~ ^[0-9]+$ ]] && (("$1" >= 1))
}

# need_value OPTION ARGC -> fail if an option is missing its value
need_value() {
  (($2 >= 2)) || die "option $1 requires a value (see --help)"
}

# Halfway between the warning value and 100%, e.g. 80 -> 90, 85 -> 92.
derive_critical() {
  echo $(($1 + (100 - $1) / 2))
}

# float_ge A B -> succeeds when A >= B (bash only does integer arithmetic)
float_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "${s}"
}

# ------------------------------------------------------------ argument parsing
parse_args() {
  while (($# > 0)); do
    case "$1" in
      --cpu) need_value "$1" $#; CPU_WARN="$2"; shift 2 ;;
      --mem) need_value "$1" $#; MEM_WARN="$2"; shift 2 ;;
      --disk) need_value "$1" $#; DISK_WARN="$2"; shift 2 ;;
      --cpu-crit) need_value "$1" $#; CPU_CRIT="$2"; shift 2 ;;
      --mem-crit) need_value "$1" $#; MEM_CRIT="$2"; shift 2 ;;
      --disk-crit) need_value "$1" $#; DISK_CRIT="$2"; shift 2 ;;
      --json) OUTPUT_JSON=true; shift ;;
      --log-file) need_value "$1" $#; LOG_FILE="$2"; shift 2 ;;
      --no-log) WRITE_LOG=false; shift ;;
      --max-log-size) need_value "$1" $#; MAX_LOG_BYTES="$2"; shift 2 ;;
      --keep) need_value "$1" $#; KEEP_LOGS="$2"; shift 2 ;;
      --sample) need_value "$1" $#; CPU_SAMPLE_SECONDS="$2"; shift 2 ;;
      -q | --quiet) QUIET=true; shift ;;
      -h | --help) usage; exit "${EXIT_OK}" ;;
      -V | --version) printf '%s %s\n' "${SCRIPT_NAME}" "${VERSION}"; exit "${EXIT_OK}" ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
  done

  # Validate warning values before deriving anything from them: arithmetic on
  # an unchecked string like "abc" would be evaluated as a variable name.
  local name value
  for name in CPU_WARN MEM_WARN DISK_WARN; do
    value="${!name}"
    is_percent "${value}" || die "${name} must be an integer between 1 and 100, got '${value}'"
  done

  CPU_CRIT="${CPU_CRIT:-$(derive_critical "${CPU_WARN}")}"
  MEM_CRIT="${MEM_CRIT:-$(derive_critical "${MEM_WARN}")}"
  DISK_CRIT="${DISK_CRIT:-$(derive_critical "${DISK_WARN}")}"

  for name in CPU_CRIT MEM_CRIT DISK_CRIT; do
    value="${!name}"
    is_percent "${value}" || die "${name} must be an integer between 1 and 100, got '${value}'"
  done
  ((CPU_WARN <= CPU_CRIT)) || die "--cpu (${CPU_WARN}) must not exceed --cpu-crit (${CPU_CRIT})"
  ((MEM_WARN <= MEM_CRIT)) || die "--mem (${MEM_WARN}) must not exceed --mem-crit (${MEM_CRIT})"
  ((DISK_WARN <= DISK_CRIT)) || die "--disk (${DISK_WARN}) must not exceed --disk-crit (${DISK_CRIT})"

  is_positive_int "${MAX_LOG_BYTES}" || die "--max-log-size must be a positive integer"
  is_positive_int "${KEEP_LOGS}" || die "--keep must be a positive integer"
  is_positive_int "${CPU_SAMPLE_SECONDS}" || die "--sample must be a positive integer"
}

# ---------------------------------------------------------------- collectors
# CPU usage over a short sample, from two reads of the aggregate line in /proc/stat:
#   busy% = 1 - delta(idle + iowait) / delta(total)
collect_cpu() {
  local _cpu user nice system idle iowait irq softirq steal _rest
  read -r _cpu user nice system idle iowait irq softirq steal _rest </proc/stat
  local total1=$((user + nice + system + idle + iowait + irq + softirq + steal))
  local idle1=$((idle + iowait))

  sleep "${CPU_SAMPLE_SECONDS}"

  read -r _cpu user nice system idle iowait irq softirq steal _rest </proc/stat
  local total2=$((user + nice + system + idle + iowait + irq + softirq + steal))
  local idle2=$((idle + iowait))

  awk -v dt=$((total2 - total1)) -v di=$((idle2 - idle1)) \
    'BEGIN { if (dt <= 0) { print "0.0" } else { printf "%.1f", (1 - di / dt) * 100 } }'
}

# Memory usage = 1 - MemAvailable / MemTotal. MemAvailable (kernel >= 3.14)
# counts reclaimable cache, so a full page cache does not look like pressure.
collect_mem() {
  awk '
    /^MemTotal:/     { total = $2 }
    /^MemAvailable:/ { avail = $2 }
    END {
      if (total == 0) { exit 1 }
      printf "%.1f %d %d\n", (1 - avail / total) * 100, (total - avail) / 1024, total / 1024
    }' /proc/meminfo
}

collect_load() {
  local l1 l5 l15 _rest
  read -r l1 l5 l15 _rest </proc/loadavg
  printf '%s %s %s\n' "${l1}" "${l5}" "${l15}"
}

# One line per real filesystem: "<use%> <mountpoint> <fstype> <size_kb> <used_kb>"
collect_disks() {
  local -a exclude=()
  local t
  for t in "${EXCLUDED_FS_TYPES[@]}"; do exclude+=("-x" "${t}"); done
  # -P: POSIX output (one line per fs), -T: type column, -k: 1K blocks.
  # `|| true`: df exits non-zero if one mount is unreadable, but still prints the rest.
  df -P -T -k "${exclude[@]}" 2>/dev/null | awk 'NR > 1 && $3 > 0 {
    gsub("%", "", $6); print $6, $7, $2, $3, $4
  }' || true
}

# Top 5 processes by memory: "<pid> <%mem> <rss_kb> <command>"
collect_top_processes() {
  local out
  # Capture first, then trim: piping ps into head would SIGPIPE ps under pipefail.
  out="$(ps -eo pid=,%mem=,rss=,comm= --sort=-%mem)"
  head -n 5 <<<"${out}" | awk '{ printf "%s %s %s %s\n", $1, $2, $3, $4 }'
}

# --------------------------------------------------------------- evaluation
STATUS=${EXIT_OK}
declare -a ALERTS=()

# check VALUE WARN CRIT LABEL
check() {
  local value="$1" warn="$2" crit="$3" label="$4"
  if float_ge "${value}" "${crit}"; then
    ALERTS+=("[CRITICAL] ${label} is ${value}% (critical threshold ${crit}%)")
    STATUS=${EXIT_CRITICAL}
  elif float_ge "${value}" "${warn}"; then
    ALERTS+=("[WARNING] ${label} is ${value}% (warning threshold ${warn}%)")
    ((STATUS == EXIT_CRITICAL)) || STATUS=${EXIT_WARNING}
  fi
}

status_name() {
  case "$1" in
    "${EXIT_OK}") echo OK ;;
    "${EXIT_WARNING}") echo WARNING ;;
    "${EXIT_CRITICAL}") echo CRITICAL ;;
    *) echo UNKNOWN ;;
  esac
}

# ------------------------------------------------------------- log rotation
# Size-based: health_log.txt -> .1.gz -> .2.gz ... -> .KEEP.gz (oldest dropped).
rotate_log() {
  local file="$1" size i
  [[ -f "${file}" ]] || return 0
  size=$(wc -c <"${file}")
  ((size > MAX_LOG_BYTES)) || return 0

  local ext=""
  command -v gzip >/dev/null 2>&1 && ext=".gz"

  rm -f "${file}.${KEEP_LOGS}${ext}"
  for ((i = KEEP_LOGS - 1; i >= 1; i--)); do
    if [[ -f "${file}.${i}${ext}" ]]; then
      mv -f "${file}.${i}${ext}" "${file}.$((i + 1))${ext}"
    fi
  done
  mv -f "${file}" "${file}.1"
  if [[ -n "${ext}" ]]; then gzip -f "${file}.1"; fi
}

# ---------------------------------------------------------------- notifier
notify_webhook() {
  local summary="$1" payload
  [[ -n "${WEBHOOK_URL}" ]] || return 0
  if ! command -v curl >/dev/null 2>&1; then
    printf '%s: HEALTH_WEBHOOK_URL is set but curl is not installed\n' "${SCRIPT_NAME}" >&2
    return 0
  fi
  summary="$(json_escape "${summary}")"
  # `content` is read by Discord, `text` by Slack; each ignores the other.
  payload="{\"content\":\"${summary}\",\"text\":\"${summary}\"}"
  if ! curl -fsS --max-time 5 -H 'Content-Type: application/json' -d "${payload}" "${WEBHOOK_URL}" >/dev/null; then
    printf '%s: webhook notification failed\n' "${SCRIPT_NAME}" >&2
  fi
}

# --------------------------------------------------------------------- main
main() {
  parse_args "$@"
  require_cmd awk df ps sleep head wc nproc
  [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] || die "/proc is not readable (Linux only)"

  local ts host cores cpu mem_pct mem_used_mb mem_total_mb load1 load5 load15
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  host="$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)"
  cores="$(nproc)"

  cpu="$(collect_cpu)"
  read -r mem_pct mem_used_mb mem_total_mb <<<"$(collect_mem)"
  read -r load1 load5 load15 <<<"$(collect_load)"

  local -a disks=() procs=()
  mapfile -t disks < <(collect_disks)
  mapfile -t procs < <(collect_top_processes)

  check "${cpu}" "${CPU_WARN}" "${CPU_CRIT}" "CPU usage"
  check "${mem_pct}" "${MEM_WARN}" "${MEM_CRIT}" "Memory usage"
  local line pct mount fstype size_kb used_kb
  for line in "${disks[@]}"; do
    read -r pct mount fstype size_kb used_kb <<<"${line}"
    check "${pct}" "${DISK_WARN}" "${DISK_CRIT}" "Disk usage on ${mount}"
  done

  local status
  status="$(status_name "${STATUS}")"

  # ---- build the report in both formats
  local disks_json="" disks_text="" procs_json="" procs_text="" pid pmem rss comm sep=""
  for line in "${disks[@]}"; do
    read -r pct mount fstype size_kb used_kb <<<"${line}"
    disks_json+="${sep}{\"mount\":\"$(json_escape "${mount}")\",\"fstype\":\"${fstype}\",\"used_percent\":${pct},\"size_kb\":${size_kb},\"used_kb\":${used_kb}}"
    disks_text+="${sep:+,}${mount}:${pct}%"
    sep=","
  done
  sep=""
  for line in "${procs[@]}"; do
    read -r pid pmem rss comm <<<"${line}"
    procs_json+="${sep}{\"pid\":${pid},\"command\":\"$(json_escape "${comm}")\",\"mem_percent\":${pmem},\"rss_kb\":${rss}}"
    procs_text+="${sep:+,}${comm}(${pid}):${pmem}%"
    sep=","
  done
  local alerts_json="" a
  sep=""
  for a in "${ALERTS[@]}"; do
    alerts_json+="${sep}\"$(json_escape "${a}")\""
    sep=","
  done

  local json
  json="{\"timestamp\":\"${ts}\",\"host\":\"$(json_escape "${host}")\",\"status\":\"${status}\",\"exit_code\":${STATUS},"
  json+="\"cpu\":{\"used_percent\":${cpu},\"cores\":${cores},\"warn\":${CPU_WARN},\"crit\":${CPU_CRIT}},"
  json+="\"memory\":{\"used_percent\":${mem_pct},\"used_mb\":${mem_used_mb},\"total_mb\":${mem_total_mb},\"warn\":${MEM_WARN},\"crit\":${MEM_CRIT}},"
  json+="\"load\":{\"1m\":${load1},\"5m\":${load5},\"15m\":${load15}},"
  json+="\"disks\":[${disks_json}],\"disk_thresholds\":{\"warn\":${DISK_WARN},\"crit\":${DISK_CRIT}},"
  json+="\"top_processes_by_memory\":[${procs_json}],\"alerts\":[${alerts_json}]}"

  local log_line="${ts} host=${host} status=${status} cpu=${cpu}% mem=${mem_pct}% load=${load1}/${load5}/${load15} disks=${disks_text} top_mem=${procs_text}"

  # ---- stdout
  if [[ "${OUTPUT_JSON}" == true ]]; then
    printf '%s\n' "${json}"
  elif [[ "${QUIET}" != true ]]; then
    printf 'System health on %s at %s: %s\n\n' "${host}" "${ts}" "${status}"
    printf '  %-14s %6s%%   (warn %s%%, crit %s%%)\n' "CPU" "${cpu}" "${CPU_WARN}" "${CPU_CRIT}"
    printf '  %-14s %6s%%   (%s / %s MB, warn %s%%, crit %s%%)\n' "Memory" "${mem_pct}" "${mem_used_mb}" "${mem_total_mb}" "${MEM_WARN}" "${MEM_CRIT}"
    printf '  %-14s %s / %s / %s   (1m / 5m / 15m, %s cores)\n\n' "Load average" "${load1}" "${load5}" "${load15}" "${cores}"
    printf '  Disk usage (warn %s%%, crit %s%%)\n' "${DISK_WARN}" "${DISK_CRIT}"
    for line in "${disks[@]}"; do
      read -r pct mount fstype size_kb used_kb <<<"${line}"
      printf '    %-30s %-8s %5s%%  of %s MB\n' "${mount}" "${fstype}" "${pct}" "$((size_kb / 1024))"
    done
    printf '\n  Top 5 processes by memory\n'
    printf '    %-8s %-6s %10s  %s\n' PID MEM% RSS_KB COMMAND
    for line in "${procs[@]}"; do
      read -r pid pmem rss comm <<<"${line}"
      printf '    %-8s %-6s %10s  %s\n' "${pid}" "${pmem}" "${rss}" "${comm}"
    done
    printf '\n'
  fi
  # Alerts go to stderr in JSON mode so stdout stays parseable.
  for a in "${ALERTS[@]}"; do
    if [[ "${OUTPUT_JSON}" == true ]]; then printf '%s\n' "${a}" >&2; else printf '%s\n' "${a}"; fi
  done

  # ---- log file (rotation first, so the new entry lands in a fresh file)
  if [[ "${WRITE_LOG}" == true ]]; then
    local log_dir
    log_dir="$(dirname -- "${LOG_FILE}")"
    mkdir -p -- "${log_dir}" || die "cannot create log directory ${log_dir}"
    if command -v flock >/dev/null 2>&1; then
      # Overlapping runs (slow disk, cron + manual run) must not interleave or double-rotate.
      exec 9>>"${LOG_FILE}.lock"
      flock -w 10 9 || die "another run holds ${LOG_FILE}.lock"
    fi
    rotate_log "${LOG_FILE}"
    if [[ "${OUTPUT_JSON}" == true ]]; then
      printf '%s\n' "${json}" >>"${LOG_FILE}"
    else
      printf '%s\n' "${log_line}" >>"${LOG_FILE}"
    fi
  fi

  if ((STATUS != EXIT_OK)); then
    local IFS=$'\n'
    notify_webhook "${status} on ${host}: ${ALERTS[*]}"
  fi

  exit "${STATUS}"
}

main "$@"
