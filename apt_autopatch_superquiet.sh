#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Manuel Drescher
# https://github.com/ManuelDrescher/apt_autopatch

# Exit on error, undefined vars, pipe failures
set -euo pipefail

# --- COLORS & SYMBOLS (ANSI-C quoting avoids echo -e and printf SC2059) ---
C_ACCENT=$'\033[1;36m'   # Bold cyan (borders, steps, accents)
C_BOLD=$'\033[1;37m'     # Bold white (titles, counts)
C_DIM=$'\033[2;37m'      # Dim gray (dividers, secondary info)
C_OK=$'\033[1;32m'       # Bold green (success)
C_WARN=$'\033[1;33m'     # Bold yellow (notices, prompts)
C_ERR=$'\033[1;31m'      # Bold red (errors, reboot)
C_RESET=$'\033[0m'

ICON_OK="✔"
ICON_ERR="✖"
ICON_WARN="⚠"
ICON_ARROW="▸"

TMP_LOG=$(mktemp "${TMPDIR:-/tmp}/apt_autopatch_XXXXXX.log")
TMP_MARKER=$(mktemp "${TMPDIR:-/tmp}/apt_autopatch_marker_XXXXXX")
CMD_PID=""
declare -a CONFIG_DIST_FILES=()
declare -a HELD_PKGS=()
declare -a RELEASEINFO_CHANGES=()
HELD_COUNT=0
HELD_LIST=""

cleanup() {
    if [ -n "$CMD_PID" ]; then
        kill "$CMD_PID" 2>/dev/null || true
        CMD_PID=""
        printf '\r\033[K\n'
    fi
    tput cnorm 2>/dev/null || true
    if [ -n "${TMP_LOG:-}" ] && [ -f "$TMP_LOG" ]; then
        rm -f -- "$TMP_LOG"
    fi
    if [ -n "${TMP_MARKER:-}" ] && [ -f "$TMP_MARKER" ]; then
        rm -f -- "$TMP_MARKER"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- ENVIRONMENT & PRIVILEGE ESCALATION ---
# Ensure sbin directories are in PATH (e.g., after 'su' without '-')
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

if ! command -v apt-get >/dev/null 2>&1; then
    printf '\n  %s%s '\''apt-get'\'' not found. This script is intended for Debian/Debian-based systems.%s\n\n' \
        "$C_ERR" "$ICON_ERR" "$C_RESET"
    exit 1
fi

if [ "$EUID" -eq 0 ]; then
    PRIV_CMD=""
    PRIV_LABEL="${C_OK}root${C_RESET}"
elif command -v sudo >/dev/null 2>&1; then
    PRIV_CMD="sudo"
    CUR_USER="${USER:-$(id -un 2>/dev/null || echo "user")}"
    PRIV_LABEL="${C_WARN}${CUR_USER} via sudo${C_RESET}"
elif command -v doas >/dev/null 2>&1; then
    PRIV_CMD="doas"
    CUR_USER="${USER:-$(id -un 2>/dev/null || echo "user")}"
    PRIV_LABEL="${C_WARN}${CUR_USER} via doas${C_RESET}"
else
    printf '\n  %s%s Root privileges are required, but neither '\''sudo'\'' nor '\''doas'\'' is installed.%s\n' \
        "$C_ERR" "$ICON_ERR" "$C_RESET"
    printf '  %sPlease run this script as root or install sudo.%s\n\n' "$C_DIM" "$C_RESET"
    exit 1
fi

run_root() {
    if [ -n "$PRIV_CMD" ]; then
        "$PRIV_CMD" "$@"
    else
        "$@"
    fi
}

# Run apt-get completely non-interactively (passes env inside sudo/doas so env_reset cannot strip it)
run_apt() {
    run_root env \
        LC_ALL=C \
        DEBIAN_FRONTEND=noninteractive \
        DEBCONF_NONINTERACTIVE_SEEN=true \
        NEEDRESTART_MODE=a \
        APT_LISTCHANGES_FRONTEND=none \
        UCF_FORCE_CONFFOLD=1 \
        apt-get \
        -o DPkg::Lock::Timeout=60 \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        "$@"
}

parse_releaseinfo_changes() {
    local LOG_FILE="$1"
    [ -f "$LOG_FILE" ] || return 0
    awk '
        BEGIN {
            q = sprintf("%c", 39)
            prefix = "Repository " q
            sep1 = q " changed its " q
            sep2 = q " value from " q
            sep3 = q " to " q
        }
        index($0, prefix) && index($0, sep1) && index($0, sep2) && index($0, sep3) {
            pos = index($0, prefix)
            rest = substr($0, pos + length(prefix))
            p1 = index(rest, sep1)
            if (!p1) next
            repo = substr(rest, 1, p1 - 1)
            rest = substr(rest, p1 + length(sep1))
            p2 = index(rest, sep2)
            if (!p2) next
            field = substr(rest, 1, p2 - 1)
            rest = substr(rest, p2 + length(sep2))
            p3 = index(rest, sep3)
            if (!p3) next
            old_val = substr(rest, 1, p3 - 1)
            rest = substr(rest, p3 + length(sep3))
            p4 = index(rest, q)
            if (!p4) next
            new_val = substr(rest, 1, p4 - 1)
            if (repo != "" && field != "") {
                print repo "|" field "|" old_val "|" new_val
            }
        }
    ' "$LOG_FILE" | sort -u
}

is_apt_locked() {
    local lock_files=()
    local f
    for f in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
        if [ -e "$f" ]; then
            lock_files+=("$f")
        fi
    done
    # Prefer host-local lock file inspection (avoids LXC false positives on Proxmox hosts)
    if [ "${#lock_files[@]}" -gt 0 ] && command -v fuser >/dev/null 2>&1; then
        if run_root fuser "${lock_files[@]}" >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi
    if command -v pgrep >/dev/null 2>&1; then
        if pgrep -x 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi
    return 1
}

# --- UI & LAYOUT HELPER FUNCTIONS ---
print_step() {
    local CUR="$1"
    local TOT="$2"
    local TITLE="$3"
    local PIPS=""
    local n
    for (( n=1; n<=TOT; n++ )); do
        if [ "$n" -lt "$CUR" ]; then
            PIPS+="${C_OK}●${C_RESET}"
        elif [ "$n" -eq "$CUR" ]; then
            PIPS+="${C_ACCENT}●${C_RESET}"
        else
            PIPS+="${C_DIM}○${C_RESET}"
        fi
    done
    printf '\n%s━━ [%s/%s]%s %s  %s%s%s\n' \
        "$C_ACCENT" "$CUR" "$TOT" "$C_RESET" "$PIPS" "$C_BOLD" "$TITLE" "$C_RESET"
}

get_disk_metrics() {
    # Outputs: free_human|total_human|used_pct
    LC_ALL=C df -Ph / | awk 'NR==2 {gsub(/%/,"",$5); print $4 "|" $2 "|" $5}'
}

render_disk_bar() {
    local PCT="${1//[^0-9]/}"
    PCT="${PCT:-0}"
    local PCT_DEC=$(( 10#$PCT ))
    local WIDTH="${2:-20}"
    local FILLED=$(( PCT_DEC * WIDTH / 100 ))
    if [ "$FILLED" -gt "$WIDTH" ]; then
        FILLED="$WIDTH"
    fi
    local EMPTY=$(( WIDTH - FILLED ))
    local BAR_FILL=""
    local BAR_EMPTY=""
    if [ "$FILLED" -gt 0 ]; then
        printf -v BAR_FILL '%*s' "$FILLED" ''
        BAR_FILL="${BAR_FILL// /█}"
    fi
    if [ "$EMPTY" -gt 0 ]; then
        printf -v BAR_EMPTY '%*s' "$EMPTY" ''
        BAR_EMPTY="${BAR_EMPTY// /░}"
    fi
    local BAR_COLOR="$C_OK"
    if [ "$PCT_DEC" -ge 90 ]; then
        BAR_COLOR="$C_ERR"
    elif [ "$PCT_DEC" -ge 70 ]; then
        BAR_COLOR="$C_WARN"
    fi
    printf '%s[%s%s%s%s%s]%s %s%d%%%s' \
        "$C_DIM" "$C_RESET" "$BAR_COLOR" "$BAR_FILL" "$C_DIM" "$BAR_EMPTY" "$C_RESET" "$BAR_COLOR" "$PCT_DEC" "$C_RESET"
}

format_duration() {
    local SECS="$1"
    local MINS=$(( SECS / 60 ))
    local REM=$(( SECS % 60 ))
    if [ "$MINS" -gt 0 ]; then
        printf '%dm %ds' "$MINS" "$REM"
    else
        printf '%ds' "$REM"
    fi
}

run_quiet() {
    local LABEL="$1"
    shift
    : > "$TMP_LOG"

    local START_SEC=$SECONDS
    local LAST_KEEPALIVE=$SECONDS
    local FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local IDX=0

    tput civis 2>/dev/null || true
    "$@" </dev/null >"$TMP_LOG" 2>&1 &
    local PID=$!
    CMD_PID="$PID"

    while kill -0 "$PID" 2>/dev/null; do
        local ELAPSED=$(( SECONDS - START_SEC ))
        printf '\r\033[K  %s%s%s %s %s(%s)%s' \
            "$C_ACCENT" "${FRAMES[$IDX]}" "$C_RESET" "$LABEL" \
            "$C_DIM" "$(format_duration "$ELAPSED")" "$C_RESET"
        IDX=$(( (IDX + 1) % ${#FRAMES[@]} ))
        if [ "$PRIV_CMD" = "sudo" ] && [ $(( SECONDS - LAST_KEEPALIVE )) -ge 60 ]; then
            sudo -n -v >/dev/null 2>&1 || true
            LAST_KEEPALIVE=$SECONDS
        fi
        sleep 0.15
    done

    local RC=0
    wait "$PID" || RC=$?
    CMD_PID=""
    printf '\r\033[K'
    tput cnorm 2>/dev/null || true

    return "$RC"
}

show_error_log() {
    local MSG="$1"
    printf '  %s%s %s%s\n' "$C_ERR" "$ICON_ERR" "$MSG" "$C_RESET"
    if [ -s "$TMP_LOG" ]; then
        printf '  %s─── Output (last 25 lines) ───%s\n' "$C_DIM" "$C_RESET"
        tail -n 25 "$TMP_LOG" | tr -d '\r' | sed 's/^/  /'
        printf '  %s──────────────────────────────%s\n' "$C_DIM" "$C_RESET"
    fi
    printf '\n'
}

# ==============================================================================
# START HEADER & SYSTEM OVERVIEW
# ==============================================================================
clear 2>/dev/null || true
HOST_DISPLAY="${HOSTNAME:-$(hostname 2>/dev/null || echo "unknown")}"
OS_PRETTY=$(awk '/^PRETTY_NAME=/{sub(/^PRETTY_NAME=/, ""); gsub(/^"|"$/, ""); print; exit}' /etc/os-release 2>/dev/null || true)
OS_PRETTY="${OS_PRETTY:-Linux}"
KERNEL_VER=$(uname -r)
UPTIME_STR=$(awk '{
    d = int($1 / 86400)
    h = int(($1 % 86400) / 3600)
    m = int(($1 % 3600) / 60)
    out = ""
    if (d > 0) out = out d "d "
    if (h > 0 || d > 0) out = out h "h "
    out = out m "m"
    print out
}' /proc/uptime 2>/dev/null || echo "unknown")

DISK_FREE="unknown"
DISK_TOTAL="unknown"
DISK_PCT="0"
if DISK_METRICS=$(get_disk_metrics 2>/dev/null) && [ -n "$DISK_METRICS" ]; then
    IFS='|' read -r DISK_FREE DISK_TOTAL DISK_PCT <<< "$DISK_METRICS"
fi
DISK_BAR=$(render_disk_bar "$DISK_PCT" 20)

printf '\n'
printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_ACCENT" "$C_RESET"
printf '%s│%s  %sSYSTEM AUTO-PATCH & MAINTENANCE — SUPERQUIET%s                        %s│%s\n' "$C_ACCENT" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_ACCENT" "$C_RESET"
printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_ACCENT" "$C_RESET"
printf '  %sHost:%s      %s%s%s  %s(%s%s%s)%s\n' "$C_DIM" "$C_RESET" "$C_BOLD" "$HOST_DISPLAY" "$C_RESET" "$C_DIM" "$C_RESET" "$PRIV_LABEL" "$C_DIM" "$C_RESET"
printf '  %sSystem:%s    %s %s(%s)%s\n' "$C_DIM" "$C_RESET" "$OS_PRETTY" "$C_DIM" "$KERNEL_VER" "$C_RESET"
printf '  %sUptime:%s    %s\n' "$C_DIM" "$C_RESET" "$UPTIME_STR"
printf '  %sDisk (/):%s  %s  %s(%s free of %s)%s\n' "$C_DIM" "$C_RESET" "$DISK_BAR" "$C_DIM" "$DISK_FREE" "$DISK_TOTAL" "$C_RESET"

# Validate root privileges upfront before starting maintenance
if [ "$PRIV_CMD" = "sudo" ]; then
    printf '\n'
    if ! sudo -v; then
        printf '\n  %s%s Insufficient privileges: unable to obtain sudo permissions.%s\n' "$C_ERR" "$ICON_ERR" "$C_RESET"
        printf '  %sPlease run this script as root or with a user that has sudo access.%s\n\n' "$C_DIM" "$C_RESET"
        exit 1
    fi
elif [ "$PRIV_CMD" = "doas" ]; then
    printf '\n'
    if ! doas true; then
        printf '\n  %s%s Insufficient privileges: unable to obtain doas permissions.%s\n' "$C_ERR" "$ICON_ERR" "$C_RESET"
        printf '  %sPlease run this script as root or with a user that has doas access.%s\n\n' "$C_DIM" "$C_RESET"
        exit 1
    fi
fi

# Start runtime measurement after privilege check
SECONDS=0

# Wait if another apt/dpkg process holds a lock (animated spinner + live timer)
if is_apt_locked; then
    LOCK_START=$SECONDS
    LOCK_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    LOCK_IDX=0
    tput civis 2>/dev/null || true
    printf '\n'
    while is_apt_locked; do
        for _ in 1 2 3 4 5; do
            LOCK_ELAPSED=$(( SECONDS - LOCK_START ))
            printf '\r\033[K  %s%s%s Background package manager active – waiting for lock... %s(%ds)%s' \
                "$C_WARN" "${LOCK_FRAMES[$LOCK_IDX]}" "$C_RESET" "$C_DIM" "$LOCK_ELAPSED" "$C_RESET"
            LOCK_IDX=$(( (LOCK_IDX + 1) % ${#LOCK_FRAMES[@]} ))
            sleep 0.2
        done
    done
    LOCK_ELAPSED=$(( SECONDS - LOCK_START ))
    printf '\r\033[K  %s%s%s Package manager lock released %s(waited %ds)%s\n' \
        "$C_OK" "$ICON_OK" "$C_RESET" "$C_DIM" "$LOCK_ELAPSED" "$C_RESET"
    tput cnorm 2>/dev/null || true
fi

# ==============================================================================
# STEP 1: UPDATE PACKAGE LISTS & CHECK UPDATES
# ==============================================================================
print_step 1 4 "Updating package lists"
if run_quiet "Updating package lists..." run_apt update; then
    mapfile -t RELEASEINFO_CHANGES < <(parse_releaseinfo_changes "$TMP_LOG")
else
    mapfile -t RELEASEINFO_CHANGES < <(parse_releaseinfo_changes "$TMP_LOG")
    if [ "${#RELEASEINFO_CHANGES[@]}" -gt 0 ]; then
        if ! run_quiet "Accepting repository metadata update..." run_apt update --allow-releaseinfo-change; then
            show_error_log "Failed to update package lists (apt-get update --allow-releaseinfo-change)."
            exit 1
        fi
    else
        show_error_log "Failed to update package lists (apt-get update)."
        exit 1
    fi
fi

if [ "${#RELEASEINFO_CHANGES[@]}" -gt 0 ]; then
    printf '  %s%s%s Repository metadata change accepted automatically %s(see summary)%s\n' \
        "$C_WARN" "$ICON_WARN" "$C_RESET" "$C_DIM" "$C_RESET"
fi

if ! LC_ALL=C apt-get -s dist-upgrade >"$TMP_LOG" 2>&1; then
    show_error_log "Failed to query upgradeable packages."
    exit 1
fi
TOTAL_PKGS=$(awk '/^Inst / { c++ } END { print c + 0 }' "$TMP_LOG")

# Detect packages held back (apt-mark hold / dependencies) or deferred due to phasing
mapfile -t HELD_PKGS < <(
    awk '
        /^The following (packages have been kept back|upgrades have been deferred due to phasing):/ { in_held = 1; next }
        in_held && /^  / {
            for (i = 1; i <= NF; i++) {
                if ($i != "") print $i
            }
            next
        }
        in_held { in_held = 0 }
    ' "$TMP_LOG" | sort -u
)
HELD_COUNT=${#HELD_PKGS[@]}
if [ "$HELD_COUNT" -eq 0 ]; then
    NOT_UPGRADED=$(awk '/not upgraded\./ { for (i = 1; i <= NF; i++) if ($i == "not" && $(i + 1) == "upgraded.") print $(i - 1) }' "$TMP_LOG" | tail -n 1)
    if [[ "${NOT_UPGRADED:-}" =~ ^[0-9]+$ ]] && [ "$NOT_UPGRADED" -gt 0 ]; then
        HELD_COUNT="$NOT_UPGRADED"
    fi
fi
if [ "${#HELD_PKGS[@]}" -gt 0 ]; then
    HELD_LIST=$(printf '%s\n' "${HELD_PKGS[@]}" | paste -sd ',' - | sed 's/,/, /g')
fi

if [ "$TOTAL_PKGS" -gt 0 ]; then
    if [ "$HELD_COUNT" -gt 0 ]; then
        printf '  %s%s%s Package lists updated %s(%s%d package(s)%s%s available, %s%d held back/phased%s%s)%s\n' \
            "$C_OK" "$ICON_OK" "$C_RESET" "$C_DIM" "$C_BOLD" "$TOTAL_PKGS" "$C_RESET" "$C_DIM" \
            "$C_WARN" "$HELD_COUNT" "$C_RESET" "$C_DIM" "$C_RESET"
    else
        printf '  %s%s%s Package lists updated %s(%s%d package(s)%s%s available)%s\n' \
            "$C_OK" "$ICON_OK" "$C_RESET" "$C_DIM" "$C_BOLD" "$TOTAL_PKGS" "$C_RESET" "$C_DIM" "$C_RESET"
    fi

    # ==========================================================================
    # STEP 2: UPGRADE SYSTEM
    # ==========================================================================
    print_step 2 4 "Upgrading system"
    touch "$TMP_MARKER"
    if ! run_quiet "Upgrading ${TOTAL_PKGS} package(s)..." run_apt -y dist-upgrade; then
        show_error_log "System upgrade (apt-get dist-upgrade) failed."
        exit 1
    fi

    # Detect new .dpkg-dist / .ucf-dist files created during this upgrade
    mapfile -t CONFIG_DIST_FILES < <(
        run_root find /etc -type f \( -name '*.dpkg-dist' -o -name '*.ucf-dist' \) -cnewer "$TMP_MARKER" 2>/dev/null | sort -u
    )

    if [ "${#CONFIG_DIST_FILES[@]}" -gt 0 ]; then
        printf '  %s%s%s %s%d package(s)%s upgraded %s(%d config file(s) kept — see notice below)%s\n' \
            "$C_OK" "$ICON_OK" "$C_RESET" "$C_BOLD" "$TOTAL_PKGS" "$C_RESET" \
            "$C_WARN" "${#CONFIG_DIST_FILES[@]}" "$C_RESET"
    else
        printf '  %s%s%s %s%d package(s)%s upgraded.\n' \
            "$C_OK" "$ICON_OK" "$C_RESET" "$C_BOLD" "$TOTAL_PKGS" "$C_RESET"
    fi

    # ==========================================================================
    # STEP 3: CLEAN UP SYSTEM
    # ==========================================================================
    print_step 3 4 "Removing unused packages & cleaning cache"
    if ! run_quiet "Removing unused packages..." run_apt -y --purge autoremove; then
        show_error_log "Package cleanup (autoremove) failed."
        exit 1
    fi
    if ! run_quiet "Cleaning package cache..." run_apt clean; then
        show_error_log "Cache cleanup (apt-get clean) failed."
        exit 1
    fi
    printf '  %s%s%s Unused packages removed & cache cleaned.\n' "$C_OK" "$ICON_OK" "$C_RESET"
else
    if [ "$HELD_COUNT" -gt 0 ]; then
        printf '  %s%s%s No installable updates right now – %s%d package(s)%s held back / deferred (phasing or hold).\n' \
            "$C_WARN" "$ICON_WARN" "$C_RESET" "$C_BOLD" "$HELD_COUNT" "$C_RESET"
        if [ -n "$HELD_LIST" ]; then
            printf '    %s%s%s\n' "$C_DIM" "$HELD_LIST" "$C_RESET"
        fi
    else
        printf '  %s%s%s System is already up to date – no package updates available.\n' "$C_OK" "$ICON_OK" "$C_RESET"
    fi
fi

# ==============================================================================
# STEP 4: OPTIMIZE FILE SYSTEM (SSD TRIM)
# ==============================================================================
print_step 4 4 "Optimizing file system (fstrim)"
if command -v fstrim >/dev/null 2>&1; then
    if run_quiet "Trimming file systems..." run_root fstrim -a; then
        printf '  %s%s%s File system trimmed.\n' "$C_OK" "$ICON_OK" "$C_RESET"
    else
        printf '  %sfstrim skipped (not supported on this file system/container).%s\n' "$C_DIM" "$C_RESET"
    fi
else
    printf '  %sfstrim skipped (not installed on this system).%s\n' "$C_DIM" "$C_RESET"
fi

# ==============================================================================
# COMPLETION SUMMARY, CONFIG NOTICE & REBOOT CHECK
# ==============================================================================
DURATION_STR=$(format_duration "$SECONDS")

# If updates shipped newer default configs while keeping local files, require acknowledgement first
if [ "${#CONFIG_DIST_FILES[@]}" -gt 0 ]; then
    printf '\n'
    printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_WARN" "$C_RESET"
    printf '%s│  %s  CONFIG UPDATES — LOCAL FILES KEPT, NEW VERSIONS SAVED            │%s\n' "$C_WARN" "$ICON_WARN" "$C_RESET"
    printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_WARN" "$C_RESET"
    printf '  Updates contained newer default configs. Your local files were %sNOT%s\n' "$C_BOLD" "$C_RESET"
    printf '  overwritten — compare and merge changes manually if needed:\n\n'
    for DIST_FILE in "${CONFIG_DIST_FILES[@]}"; do
        SAFE_DIST="${DIST_FILE//$'\033'/}"
        SAFE_DIST="${SAFE_DIST//$'\r'/}"
        ORIG_FILE="${SAFE_DIST%.dpkg-dist}"
        ORIG_FILE="${ORIG_FILE%.ucf-dist}"
        printf '  %s•%s %sKept (active):%s  %s%s%s\n' \
            "$C_WARN" "$C_RESET" "$C_DIM" "$C_RESET" "$C_BOLD" "$ORIG_FILE" "$C_RESET"
        printf '    %sNew (review):%s   %s%s%s\n' \
            "$C_DIM" "$C_RESET" "$C_WARN" "$SAFE_DIST" "$C_RESET"
        printf '    %sCompare:%s        %sdiff -u %q %q%s\n\n' \
            "$C_DIM" "$C_RESET" "$C_DIM" "$ORIG_FILE" "$SAFE_DIST" "$C_RESET"
    done
    if ! read -r -p "  ${C_WARN}${ICON_ARROW}${C_RESET} Press ${C_BOLD}[Enter]${C_RESET} to confirm you have noted the config changes... "; then
        printf '\n'
    fi
fi

print_summary_stats() {
    printf '  %sDuration:%s  %s%s%s   %s│   Packages:%s %s%d%s\n' \
        "$C_DIM" "$C_RESET" "$C_BOLD" "$DURATION_STR" "$C_RESET" \
        "$C_DIM" "$C_RESET" "$C_BOLD" "$TOTAL_PKGS" "$C_RESET"
    if [ "$HELD_COUNT" -gt 0 ]; then
        if [ -n "$HELD_LIST" ]; then
            printf '  %sHeld back:%s %s%d%s %s(%s)%s\n' \
                "$C_WARN" "$C_RESET" "$C_BOLD" "$HELD_COUNT" "$C_RESET" "$C_DIM" "$HELD_LIST" "$C_RESET"
        else
            printf '  %sHeld back:%s %s%d package(s)%s %s(held or deferred due to phasing)%s\n' \
                "$C_WARN" "$C_RESET" "$C_BOLD" "$HELD_COUNT" "$C_RESET" "$C_DIM" "$C_RESET"
        fi
    fi
}

print_releaseinfo_notice() {
    if [ "${#RELEASEINFO_CHANGES[@]}" -gt 0 ]; then
        printf '\n  %s%s%s %sRepository metadata updated automatically:%s\n' \
            "$C_WARN" "$ICON_WARN" "$C_RESET" "$C_BOLD" "$C_RESET"
        local ENTRY REPO FIELD OLD_VAL NEW_VAL
        for ENTRY in "${RELEASEINFO_CHANGES[@]}"; do
            IFS='|' read -r REPO FIELD OLD_VAL NEW_VAL <<< "$ENTRY"
            REPO="${REPO//$'\033'/}"; REPO="${REPO//$'\r'/}"
            FIELD="${FIELD//$'\033'/}"; FIELD="${FIELD//$'\r'/}"
            OLD_VAL="${OLD_VAL//$'\033'/}"; OLD_VAL="${OLD_VAL//$'\r'/}"
            NEW_VAL="${NEW_VAL//$'\033'/}"; NEW_VAL="${NEW_VAL//$'\r'/}"
            printf '     %s•%s %s: %s %s'\''%s'\''%s → %s'\''%s'\''%s\n' \
                "$C_WARN" "$C_RESET" "$REPO" "$FIELD" \
                "$C_DIM" "$OLD_VAL" "$C_RESET" "$C_OK" "$NEW_VAL" "$C_RESET"
        done
    fi
}

printf '\n'
if [ -f /var/run/reboot-required ]; then
    printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_ERR" "$C_RESET"
    printf '%s│  %s  FINISHED — SYSTEM REBOOT REQUIRED                                │%s\n' "$C_ERR" "$ICON_WARN" "$C_RESET"
    printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_ERR" "$C_RESET"
    print_summary_stats
    if [ -f /var/run/reboot-required.pkgs ]; then
        TRIGGERS=$(sort -u /var/run/reboot-required.pkgs | paste -sd ',' - | sed 's/,/, /g')
        printf '  %sTriggers:%s  %s\n' "$C_WARN" "$C_RESET" "$TRIGGERS"
    fi
    print_releaseinfo_notice
    printf '\n'

    while true; do
        if ! read -r -p "  ${C_WARN}${ICON_ARROW}${C_RESET} Reboot: ${C_BOLD}[N]${C_RESET} Now  |  ${C_BOLD}[T]${C_RESET} Time (HH:MM)  |  ${C_BOLD}[A]${C_RESET} Abort: " choice; then
            printf '\n  %s%s Reboot postponed. Please reboot manually soon.%s\n\n' "$C_WARN" "$ICON_WARN" "$C_RESET"
            exit 0
        fi
        case "$choice" in
            [Nn])
                printf '\n'
                tput civis 2>/dev/null || true
                for SEC in 3 2 1; do
                    printf '\r\033[K  %s%s%s System rebooting in %s%d%s... %s(CTRL+C to cancel)%s' \
                        "$C_WARN" "$ICON_WARN" "$C_RESET" "$C_BOLD" "$SEC" "$C_RESET" "$C_DIM" "$C_RESET"
                    sleep 1
                done
                printf '\r\033[K  %s%s%s System is rebooting now...\n\n' "$C_OK" "$ICON_OK" "$C_RESET"
                tput cnorm 2>/dev/null || true
                if command -v shutdown >/dev/null 2>&1; then
                    run_root shutdown -r now
                elif command -v systemctl >/dev/null 2>&1; then
                    run_root systemctl reboot
                else
                    printf '  %s%s Neither '\''shutdown'\'' nor '\''systemctl'\'' found. Please reboot manually.%s\n\n' \
                        "$C_ERR" "$ICON_ERR" "$C_RESET"
                    exit 1
                fi
                break
                ;;
            [Tt])
                if ! command -v shutdown >/dev/null 2>&1; then
                    printf '  %s%s '\''shutdown'\'' command not found; scheduled reboot is unavailable.%s\n' \
                        "$C_ERR" "$ICON_ERR" "$C_RESET"
                    continue
                fi
                if ! read -r -p "  ${C_ACCENT}${ICON_ARROW}${C_RESET} Desired reboot time ${C_DIM}(HH:MM)${C_RESET}: " time; then
                    printf '\n  %s%s Reboot postponed. Please reboot manually soon.%s\n\n' "$C_WARN" "$ICON_WARN" "$C_RESET"
                    exit 0
                fi
                if [[ "$time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                    printf '\n'
                    run_root shutdown -r "$time"
                    printf '  %s%s Reboot scheduled for %s%s%s%s.%s\n\n' \
                        "$C_OK" "$ICON_OK" "$C_BOLD" "$time" "$C_RESET" "$C_OK" "$C_RESET"
                    sleep 1
                    break
                else
                    printf '  %s%s Invalid time format '\''%s'\''. Please enter HH:MM (00:00 - 23:59).%s\n' \
                        "$C_ERR" "$ICON_ERR" "$time" "$C_RESET"
                fi
                ;;
            [Aa])
                printf '\n  %s%s Reboot postponed. Please reboot manually soon.%s\n\n' "$C_WARN" "$ICON_WARN" "$C_RESET"
                exit 0
                ;;
            *)
                printf '  %s%s Invalid input. Please choose N, T, or A.%s\n' "$C_ERR" "$ICON_ERR" "$C_RESET"
                ;;
        esac
    done
else
    if [ "$TOTAL_PKGS" -eq 0 ] && [ "$HELD_COUNT" -gt 0 ]; then
        printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_WARN" "$C_RESET"
        printf '%s│  %s  FINISHED — NO INSTALLABLE UPDATES (HELD BACK / PHASED)           │%s\n' "$C_WARN" "$ICON_WARN" "$C_RESET"
        printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_WARN" "$C_RESET"
    elif [ "$TOTAL_PKGS" -eq 0 ]; then
        printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_OK" "$C_RESET"
        printf '%s│  %s  FINISHED — NO UPDATES AVAILABLE, NOTHING TO DO                   │%s\n' "$C_OK" "$ICON_OK" "$C_RESET"
        printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_OK" "$C_RESET"
    else
        printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_OK" "$C_RESET"
        printf '%s│  %s  FINISHED — NO REBOOT REQUIRED                                    │%s\n' "$C_OK" "$ICON_OK" "$C_RESET"
        printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_OK" "$C_RESET"
    fi
    print_summary_stats
    print_releaseinfo_notice
    printf '\n'
fi
