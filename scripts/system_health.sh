#!/usr/bin/env bash
#
# system_health.sh - one-shot health check for a Linux server.
#
# CPU, memory, every mounted filesystem, load average and the top 5 processes
# by memory. Appends one timestamped entry to the log file, optionally prints
# JSON for a monitoring agent, and exits 0 (ok), 1 (warning) or 2 (critical).
set -euo pipefail

readonly VERSION="1.0.0"
readonly LOG_MAX_BYTES=$((1024 * 1024))
readonly LOG_KEEP=5

LOG_FILE="${LOG_FILE:-health_log.txt}"
DISK_THRESHOLD=80
CPU_THRESHOLD=90
MEM_THRESHOLD=85
OUTPUT="text"
QUIET=0

usage() {
  cat <<'EOF'
system_health.sh - report CPU, memory, disk, load and top processes.

Usage: system_health.sh [options]

Options:
  --json            print JSON instead of text
  --disk <percent>  disk usage warning threshold (default 80)
  --cpu <percent>   CPU usage warning threshold (default 90)
  --mem <percent>   memory usage warning threshold (default 85)
  --log <path>      log file to append to (default health_log.txt)
  -q, --quiet       write the log entry but nothing to stdout
  -h, --help        show this help and exit 0
  -v, --version     print the version and exit 0

Exit codes:
  0  every value below its threshold
  1  at least one value at or above its threshold
  2  at least one value 10 points past its threshold, or 95 percent or higher

Cron (every 5 minutes, quiet, log to /var/log):
  */5 * * * * /usr/local/bin/system_health.sh --log /var/log/system_health.txt -q
EOF
}

die() {
  echo "[ERROR] $*" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --json) OUTPUT="json" ;;
    --disk) DISK_THRESHOLD="${2:?--disk needs a value}"; shift ;;
    --cpu) CPU_THRESHOLD="${2:?--cpu needs a value}"; shift ;;
    --mem) MEM_THRESHOLD="${2:?--mem needs a value}"; shift ;;
    --log) LOG_FILE="${2:?--log needs a path}"; shift ;;
    -q | --quiet) QUIET=1 ;;
    -v | --version)
      echo "system_health.sh ${VERSION}"
      exit 0
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "[ERROR] unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

for name in DISK_THRESHOLD CPU_THRESHOLD MEM_THRESHOLD; do
  value="${!name}"
  [[ "${value}" =~ ^[0-9]+$ ]] || die "${name} must be an integer between 1 and 100, got '${value}'"
  ((value >= 1 && value <= 100)) || die "${name} must be between 1 and 100, got '${value}'"
done

cpu_usage() {
  local first second
  first="$(awk '/^cpu /{print $2+$3+$4, $5+$6+$7+$8}' /proc/stat)"
  sleep 1
  second="$(awk '/^cpu /{print $2+$3+$4, $5+$6+$7+$8}' /proc/stat)"
  awk -v a="${first}" -v b="${second}" 'BEGIN {
    split(a, x, " "); split(b, y, " ")
    busy = y[1] - x[1]
    idle = y[2] - x[2]
    total = busy + idle
    if (total <= 0) { printf "0.0"; exit }
    printf "%.1f", 100 * busy / total
  }'
}

mem_usage() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END {
    if (t == 0) { printf "0.0"; exit }
    printf "%.1f", 100 * (t - a) / t
  }' /proc/meminfo
}

load_average() {
  awk '{print $1 " " $2 " " $3}' /proc/loadavg
}

# mountpoint<tab>used_percent<tab>used<tab>available, one line per filesystem
disk_usage() {
  df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null |
    awk 'NR>1 {
      gsub("%", "", $5)
      printf "%s\t%s\t%s\t%s\n", $6, $5, $3, $4
    }'
}

# pid<tab>mem_percent<tab>command, five heaviest by resident memory
top_memory() {
  ps -eo pid,pmem,rss,comm --sort=-rss --no-headers 2>/dev/null |
    awk 'NR<=5 { printf "%s\t%s\t%s\n", $1, $2, $4 }'
}

level_for() { # value threshold -> ok|warning|critical
  awk -v v="$1" -v t="$2" 'BEGIN {
    critical = t + 10
    if (critical > 95) critical = 95
    if (v >= critical) print "critical"
    else if (v >= t) print "warning"
    else print "ok"
  }'
}

severity_rank() {
  case "$1" in
    critical) echo 2 ;;
    warning) echo 1 ;;
    ok) echo 0 ;;
    *) echo 3 ;;
  esac
}

max_level() { # two levels in, highest out
  if (($(severity_rank "$1") >= $(severity_rank "$2"))); then
    echo "$1"
  else
    echo "$2"
  fi
}

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

rotate_log() {
  local size i
  [[ -f "${LOG_FILE}" ]] || return 0
  size="$(wc -c <"${LOG_FILE}" | tr -d ' ')"
  ((size >= LOG_MAX_BYTES)) || return 0
  for ((i = LOG_KEEP - 1; i >= 1; i--)); do
    if [[ -f "${LOG_FILE}.${i}" ]]; then
      mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
    fi
  done
  mv -f "${LOG_FILE}" "${LOG_FILE}.1"
}

rotate_log

TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HOST="$(hostname)"
CPU="$(cpu_usage)"
MEM="$(mem_usage)"
LOAD="$(load_average)"
DISKS="$(disk_usage)"
PROCS="$(top_memory)"

CPU_LEVEL="$(level_for "${CPU}" "${CPU_THRESHOLD}")"
MEM_LEVEL="$(level_for "${MEM}" "${MEM_THRESHOLD}")"

DISK_LEVEL="ok"
while IFS=$'\t' read -r mountpoint percent _used _avail; do
  [[ -z "${mountpoint}" ]] && continue
  DISK_LEVEL="$(max_level "${DISK_LEVEL}" "$(level_for "${percent}" "${DISK_THRESHOLD}")")"
done <<<"${DISKS}"

OVERALL="$(max_level "${CPU_LEVEL}" "${MEM_LEVEL}")"
OVERALL="$(max_level "${OVERALL}" "${DISK_LEVEL}")"

WARNINGS=()
if [[ "${CPU_LEVEL}" != "ok" ]]; then
  WARNINGS+=("[WARNING] cpu usage ${CPU}% is at or above ${CPU_THRESHOLD}%")
fi
if [[ "${MEM_LEVEL}" != "ok" ]]; then
  WARNINGS+=("[WARNING] memory usage ${MEM}% is at or above ${MEM_THRESHOLD}%")
fi
while IFS=$'\t' read -r mountpoint percent _used _avail; do
  [[ -z "${mountpoint}" ]] && continue
  if [[ "$(level_for "${percent}" "${DISK_THRESHOLD}")" != "ok" ]]; then
    WARNINGS+=("[WARNING] disk ${mountpoint} is ${percent}% used, threshold ${DISK_THRESHOLD}%")
  fi
done <<<"${DISKS}"

case "${OVERALL}" in
  ok) EXIT_CODE=0 ;;
  warning) EXIT_CODE=1 ;;
  *) EXIT_CODE=2 ;;
esac

if [[ "${OUTPUT}" == "json" ]]; then
  FILES_JSON=""
  while IFS=$'\t' read -r mountpoint percent used avail; do
    [[ -z "${mountpoint}" ]] && continue
    [[ -n "${FILES_JSON}" ]] && FILES_JSON+=","
    FILES_JSON+="{\"mount\":\"$(json_escape "${mountpoint}")\",\"used_percent\":${percent},\"used\":\"${used}\",\"available\":\"${avail}\"}"
  done <<<"${DISKS}"

  PROCS_JSON=""
  while IFS=$'\t' read -r pid pmem comm; do
    [[ -z "${pid}" ]] && continue
    [[ -n "${PROCS_JSON}" ]] && PROCS_JSON+=","
    PROCS_JSON+="{\"pid\":${pid},\"mem_percent\":${pmem},\"comm\":\"$(json_escape "${comm}")\"}"
  done <<<"${PROCS}"

  WARN_JSON=""
  for warning in "${WARNINGS[@]}"; do
    [[ -n "${WARN_JSON}" ]] && WARN_JSON+=","
    WARN_JSON+="\"$(json_escape "${warning}")\""
  done

  LOAD_JSON="$(printf '%s' "${LOAD}" | awk '{printf "%s,%s,%s", $1, $2, $3}')"

  ENTRY="{\"timestamp\":\"${TIMESTAMP}\",\"host\":\"$(json_escape "${HOST}")\",\"cpu_percent\":${CPU},\"cpu_threshold\":${CPU_THRESHOLD},\"memory_percent\":${MEM},\"memory_threshold\":${MEM_THRESHOLD},\"load_average\":[${LOAD_JSON}],\"filesystems\":[${FILES_JSON}],\"top_memory\":[${PROCS_JSON}],\"warnings\":[${WARN_JSON}],\"status\":\"${OVERALL}\"}"
  printf '%s\n' "${ENTRY}" >>"${LOG_FILE}"
  ((QUIET)) || printf '%s\n' "${ENTRY}"
else
  ENTRY="${TIMESTAMP} host=${HOST} cpu=${CPU}% mem=${MEM}% load=${LOAD} status=${OVERALL}"
  printf '%s\n' "${ENTRY}" >>"${LOG_FILE}"
  if ((QUIET == 0)); then
    echo "${TIMESTAMP} host=${HOST} status=${OVERALL}"
    printf '  cpu    : %s%% (threshold %s%%)\n' "${CPU}" "${CPU_THRESHOLD}"
    printf '  memory : %s%% (threshold %s%%)\n' "${MEM}" "${MEM_THRESHOLD}"
    printf '  load   : %s\n' "${LOAD}"
    while IFS=$'\t' read -r mountpoint percent used avail; do
      [[ -z "${mountpoint}" ]] && continue
      printf '  disk   : %-20s %s%% used (%s free of %s)\n' "${mountpoint}" "${percent}" "${avail}" "${used}"
    done <<<"${DISKS}"
    while IFS=$'\t' read -r pid pmem comm; do
      [[ -z "${pid}" ]] && continue
      printf '  top    : pid %-7s %-5s %s%%\n' "${pid}" "${pmem}" "${comm}"
    done <<<"${PROCS}"
    for warning in "${WARNINGS[@]}"; do
      printf '%s\n' "${warning}"
    done
  fi
fi

exit "${EXIT_CODE}"
