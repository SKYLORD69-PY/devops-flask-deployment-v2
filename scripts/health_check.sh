#!/usr/bin/env bash
#
# health_check.sh - check disk, memory, CPU and the app's /health endpoint.
#
# Every check is written to the log with a timestamp and a level:
#   INFO  value below the warning threshold
#   WARN  value >= warning threshold
#   CRIT  value >= critical threshold, or the app does not answer correctly
#
# Exit code: 0 = all OK, 1 = at least one WARN, 2 = at least one CRIT,
#            3 = usage or configuration error.
#
# Settings come from /etc/devops-app/monitor.conf. Any setting can be overridden
# from the environment for a quick test, e.g.:   DISK_WARN=1 ./health_check.sh

set -uo pipefail

readonly SCRIPT_NAME="${0##*/}"

# ---------------------------------------------------------------------------
# Defaults < config file < environment
# ---------------------------------------------------------------------------
readonly OVERRIDABLE=(HEALTH_URL CURL_INSECURE CURL_TIMEOUT DISK_PATH DISK_WARN DISK_CRIT
                      MEM_WARN MEM_CRIT CPU_WARN CPU_CRIT CPU_SAMPLE_SECONDS LOG_FILE)
declare -A from_env=()
for v in "${OVERRIDABLE[@]}"; do
    if [[ -n "${!v+x}" ]]; then from_env[$v]="${!v}"; fi
done

HEALTH_URL="https://127.0.0.1/health"
CURL_INSECURE=1          # 1 = accept the self-signed certificate
CURL_TIMEOUT=5
DISK_PATH="/"
DISK_WARN=80; DISK_CRIT=90
MEM_WARN=80;  MEM_CRIT=90
CPU_WARN=80;  CPU_CRIT=90
CPU_SAMPLE_SECONDS=1
LOG_FILE="/var/log/devops-app/monitor.log"
CONFIG_FILE="${MONITOR_CONFIG:-/etc/devops-app/monitor.conf}"
QUIET=0

usage() {
    cat <<USAGE
Usage: ${SCRIPT_NAME} [-q|--quiet] [-c|--config FILE] [-h|--help]

  -q, --quiet        write to the log file only (used by cron)
  -c, --config FILE  read settings from FILE (default: ${CONFIG_FILE})
  -h, --help         show this help
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -q|--quiet)  QUIET=1; shift ;;
        -c|--config) [[ $# -ge 2 ]] || { echo "${SCRIPT_NAME}: --config needs a file" >&2; exit 3; }
                     CONFIG_FILE="$2"; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "${SCRIPT_NAME}: unknown option: $1" >&2; usage >&2; exit 3 ;;
    esac
done

if [[ -r "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
elif [[ -e "$CONFIG_FILE" ]]; then
    echo "${SCRIPT_NAME}: cannot read ${CONFIG_FILE}" >&2; exit 3
fi
for v in "${!from_env[@]}"; do printf -v "$v" '%s' "${from_env[$v]}"; done

# ---------------------------------------------------------------------------
# Validation and prerequisites
# ---------------------------------------------------------------------------
die() { echo "${SCRIPT_NAME}: $*" >&2; exit 3; }

for cmd in curl awk df date; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: ${cmd}"
done
for v in DISK_WARN DISK_CRIT MEM_WARN MEM_CRIT CPU_WARN CPU_CRIT; do
    [[ "${!v}" =~ ^[0-9]+$ && "${!v}" -le 100 ]] || die "${v} must be an integer 0-100 (got '${!v}')"
done
for pair in DISK MEM CPU; do
    w="${pair}_WARN"; c="${pair}_CRIT"
    (( ${!w} <= ${!c} )) || die "${w} (${!w}) must not be higher than ${c} (${!c})"
done
for v in CURL_TIMEOUT CPU_SAMPLE_SECONDS; do
    [[ "${!v}" =~ ^[0-9]+$ && "${!v}" -ge 1 ]] || die "${v} must be a positive integer (got '${!v}')"
done
[[ -d "$DISK_PATH" ]] || die "DISK_PATH does not exist: ${DISK_PATH}"
[[ -r /proc/meminfo && -r /proc/stat ]] || die "/proc/meminfo and /proc/stat are required (Linux only)"

# Only one instance at a time (a slow run must not pile up behind cron)
exec 9>"/tmp/devops-health-check.$(id -u).lock"
if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
    echo "${SCRIPT_NAME}: previous run still active, exiting" >&2
    exit 0
fi

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
LOG_WRITABLE=1
if ! { mkdir -p "$(dirname "$LOG_FILE")" && touch "$LOG_FILE"; } 2>/dev/null; then
    LOG_WRITABLE=0
    echo "${SCRIPT_NAME}: cannot write ${LOG_FILE}, logging to the terminal only" >&2
fi

emit() {   # emit LEVEL message...
    local level="$1"; shift
    local line
    line="$(printf '%s %-4s %s' "$(date --iso-8601=seconds)" "$level" "$*")"
    [[ $LOG_WRITABLE -eq 1 ]] && printf '%s\n' "$line" >> "$LOG_FILE"
    if [[ $QUIET -eq 0 || $LOG_WRITABLE -eq 0 ]]; then printf '%s\n' "$line"; fi
}

SEVERITY=0   # 0 OK, 1 WARN, 2 CRIT
judge() {    # judge NAME VALUE WARN CRIT UNIT
    local name="$1" value="$2" warn="$3" crit="$4" unit="$5"
    if   (( value >= crit )); then emit CRIT "${name} ${value}${unit} >= critical threshold ${crit}${unit}"; (( SEVERITY < 2 )) && SEVERITY=2
    elif (( value >= warn )); then emit WARN "${name} ${value}${unit} >= warning threshold ${warn}${unit}"; (( SEVERITY < 1 )) && SEVERITY=1
    else                           emit INFO "${name} ${value}${unit} (warn >= ${warn}${unit}, crit >= ${crit}${unit})"
    fi
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
disk_percent() { df -P "$DISK_PATH" | awk 'NR==2 { sub(/%/, "", $5); print $5 }'; }

memory_percent() {
    awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END { if (t > 0) printf "%d", (t - a) * 100 / t; else print 0 }' /proc/meminfo
}

cpu_snapshot() { awk '/^cpu / { idle=$5+$6; total=0; for (i=2; i<=NF; i++) total+=$i; print idle, total }' /proc/stat; }

cpu_percent() {
    local idle1 total1 idle2 total2 dt di
    read -r idle1 total1 < <(cpu_snapshot)
    sleep "$CPU_SAMPLE_SECONDS"
    read -r idle2 total2 < <(cpu_snapshot)
    dt=$(( total2 - total1 )); di=$(( idle2 - idle1 ))
    if (( dt <= 0 )); then echo 0; else echo $(( (dt - di) * 100 / dt )); fi
}

APP_STATE="UP"
check_app() {
    local opts=(-sS --max-time "$CURL_TIMEOUT" -w '\n%{http_code} %{time_total}')
    [[ "$CURL_INSECURE" == "1" ]] && opts+=(-k)
    local errfile out rc body status time
    errfile="$(mktemp)"
    out="$(curl "${opts[@]}" "$HEALTH_URL" 2>"$errfile")"; rc=$?
    if (( rc != 0 )); then
        emit CRIT "app ${HEALTH_URL} unreachable (curl exit ${rc}: $(tr '\n' ' ' < "$errfile" | sed 's/ *$//'))"
        APP_STATE="DOWN"; SEVERITY=2; rm -f "$errfile"; return
    fi
    rm -f "$errfile"
    read -r status time <<< "$(tail -n1 <<< "$out")"
    body="$(sed '$d' <<< "$out")"
    if [[ "$status" != "200" ]]; then
        emit CRIT "app ${HEALTH_URL} returned HTTP ${status} (expected 200)"
        APP_STATE="DOWN"; SEVERITY=2
    elif ! grep -Eq '"status": *"ok"' <<< "$body"; then
        emit CRIT "app ${HEALTH_URL} answered HTTP 200 but the body is not status=ok"
        APP_STATE="DOWN"; SEVERITY=2
    else
        emit INFO "app ${HEALTH_URL} -> HTTP ${status} in ${time}s"
    fi
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
disk="$(disk_percent)";    [[ "$disk" =~ ^[0-9]+$ ]] || die "could not read disk usage for ${DISK_PATH}"
mem="$(memory_percent)"
cpu="$(cpu_percent)"

judge "disk (${DISK_PATH})" "$disk" "$DISK_WARN" "$DISK_CRIT" "%"
judge "memory"              "$mem"  "$MEM_WARN"  "$MEM_CRIT"  "%"
judge "cpu"                 "$cpu"  "$CPU_WARN"  "$CPU_CRIT"  "%"
check_app

case "$SEVERITY" in
    0) level=INFO; word=OK ;;
    1) level=WARN; word=WARNING ;;
    *) level=CRIT; word=CRITICAL ;;
esac
emit "$level" "summary: ${word} (disk=${disk}% mem=${mem}% cpu=${cpu}% app=${APP_STATE})"
exit "$SEVERITY"
