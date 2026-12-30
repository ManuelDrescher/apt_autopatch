#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Manuel Drescher
# https://github.com/ManuelDrescher/apt_autopatch

# Exit on error, undefined vars, pipe failures
set -euo pipefail

# --- COLORS & SYMBOLS (ANSI-C quoting avoids echo -e and printf SC2059) ---
C_ACCENT=$'\033[1;36m'   # Bold cyan (borders, steps, accents)
C_BOLD=$'\033[1;37m'     # Bold white (titles, package names)
C_DIM=$'\033[2;37m'      # Dim gray (dividers, secondary info)
C_OK=$'\033[1;32m'       # Bold green (success, new version)
C_WARN=$'\033[1;33m'     # Bold yellow (notices, prompts, upgrade)
C_ERR=$'\033[1;31m'      # Bold red (errors, old version, reboot)
C_RESET=$'\033[0m'

ICON_OK="✔"
ICON_ERR="✖"
ICON_WARN="⚠"
ICON_ARROW="▸"

TMP_CL_DIR=$(mktemp -d "${TMPDIR:-/tmp}/apt_changelogs_XXXXXX")
PROGRESS_PID=""
declare -a RELEASEINFO_CHANGES=()

cleanup() {
    if [ -n "$PROGRESS_PID" ]; then
        kill "$PROGRESS_PID" 2>/dev/null || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
        printf '\r\033[K\n'
    fi
    tput cnorm 2>/dev/null || true
    if [ -n "${TMP_CL_DIR:-}" ] && [ -d "$TMP_CL_DIR" ]; then
        rm -rf -- "${TMP_CL_DIR:?}"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- ENVIRONMENT & PRIVILEGE ESCALATION ---
# Ensure sbin directories are in PATH (e.g., after 'su' without '-')
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

if ! command -v apt >/dev/null 2>&1; then
    printf '\n  %s%s '\''apt'\'' not found. This script is intended for Debian/Debian-based systems.%s\n\n' \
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

start_progress_bar() {
    local MSG="$1"
    local TOTAL="$2"
    local WATCH_DIR="$3"
    if [ "$TOTAL" -le 0 ]; then
        TOTAL=1
    fi
    tput civis 2>/dev/null || true
    (
        set +eu
        shopt -s nullglob
        local FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
        local BAR_WIDTH=24
        local i=0
        while true; do
            local FILES=("$WATCH_DIR"/*)
            local DONE=${#FILES[@]}
            if [ "$DONE" -gt "$TOTAL" ]; then
                DONE="$TOTAL"
            fi
            local PCT=$(( DONE * 100 / TOTAL ))
            local FILLED=$(( DONE * BAR_WIDTH / TOTAL ))
            local EMPTY=$(( BAR_WIDTH - FILLED ))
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
            printf '\r\033[K  %s%s%s %s  %s[%s%s%s%s%s]%s %s%3d%%%s %s(%d/%d)%s' \
                "$C_ACCENT" "${FRAMES[$i]}" "$C_RESET" "$MSG" \
                "$C_DIM" "$C_RESET" "$C_OK" "$BAR_FILL" "$C_DIM" "$BAR_EMPTY" "$C_RESET" \
                "$C_BOLD" "$PCT" "$C_RESET" "$C_DIM" "$DONE" "$TOTAL" "$C_RESET"
            i=$(( (i + 1) % ${#FRAMES[@]} ))
            sleep 0.1
        done
    ) &
    PROGRESS_PID=$!
}

stop_progress_bar() {
    if [ -n "$PROGRESS_PID" ]; then
        kill "$PROGRESS_PID" 2>/dev/null || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
    fi
    printf '\r\033[K'
    tput cnorm 2>/dev/null || true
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
printf '%s│%s  %sSYSTEM AUTO-PATCH & MAINTENANCE%s                                     %s│%s\n' "$C_ACCENT" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_ACCENT" "$C_RESET"
printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_ACCENT" "$C_RESET"
printf '  %sHost:%s      %s%s%s  %s(%s%s%s)%s\n' "$C_DIM" "$C_RESET" "$C_BOLD" "$HOST_DISPLAY" "$C_RESET" "$C_DIM" "$C_RESET" "$PRIV_LABEL" "$C_DIM" "$C_RESET"
printf '  %sSystem:%s    %s %s(%s)%s\n' "$C_DIM" "$C_RESET" "$OS_PRETTY" "$C_DIM" "$KERNEL_VER" "$C_RESET"
printf '  %sUptime:%s    %s\n' "$C_DIM" "$C_RESET" "$UPTIME_STR"
printf '  %sDisk (/):%s  %s  %s(%s free of %s)%s\n\n' "$C_DIM" "$C_RESET" "$DISK_BAR" "$C_DIM" "$DISK_FREE" "$DISK_TOTAL" "$C_RESET"

if ! read -r -p "  ${C_WARN}${ICON_ARROW}${C_RESET} Automatically update and clean the system now? ${C_BOLD}[Y/n]${C_RESET}: " START_CONF; then
    printf '\n  %sOperation canceled.%s\n\n' "$C_DIM" "$C_RESET"
    exit 0
fi
if [[ -n "$START_CONF" && ! "$START_CONF" =~ ^[Yy]$ ]]; then
    printf '\n  %sOperation canceled.%s\n\n' "$C_DIM" "$C_RESET"
    exit 0
fi

# Start runtime measurement after user confirms
SECONDS=0

# Validate root privileges upfront before starting maintenance
if [ "$PRIV_CMD" = "sudo" ]; then
    if ! sudo -v; then
        printf '\n  %s%s Insufficient privileges: unable to obtain sudo permissions.%s\n' "$C_ERR" "$ICON_ERR" "$C_RESET"
        printf '  %sPlease run this script as root or with a user that has sudo access.%s\n\n' "$C_DIM" "$C_RESET"
        exit 1
    fi
elif [ "$PRIV_CMD" = "doas" ]; then
    if ! doas true; then
        printf '\n  %s%s Insufficient privileges: unable to obtain doas permissions.%s\n' "$C_ERR" "$ICON_ERR" "$C_RESET"
        printf '  %sPlease run this script as root or with a user that has doas access.%s\n\n' "$C_DIM" "$C_RESET"
        exit 1
    fi
fi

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
# STEP 1: UPDATE PACKAGE LISTS
# ==============================================================================
print_step 1 5 "Updating package lists (apt update)"
UPDATE_LOG="$TMP_CL_DIR/apt_update.log"
if run_root env LC_ALL=C apt-get -o DPkg::Lock::Timeout=60 update 2>&1 | tee "$UPDATE_LOG"; then
    mapfile -t RELEASEINFO_CHANGES < <(parse_releaseinfo_changes "$UPDATE_LOG")
else
    mapfile -t RELEASEINFO_CHANGES < <(parse_releaseinfo_changes "$UPDATE_LOG")
    if [ "${#RELEASEINFO_CHANGES[@]}" -gt 0 ]; then
        printf '\n  %s%s%s Repository metadata changed – accepting change automatically...\n\n' \
            "$C_WARN" "$ICON_WARN" "$C_RESET"
        run_root env LC_ALL=C apt-get -o DPkg::Lock::Timeout=60 update --allow-releaseinfo-change
    else
        exit 1
    fi
fi
rm -f -- "$UPDATE_LOG"

# ==============================================================================
# STEP 2: ANALYZE AVAILABLE UPDATES & CHANGELOGS
# ==============================================================================
print_step 2 5 "Analyzing available package updates"

if ! RAW_UPGRADES=$(LC_ALL=C apt list --upgradeable 2>/dev/null); then
    printf '  %s%s Failed to query upgradeable packages.%s\n\n' "$C_ERR" "$ICON_ERR" "$C_RESET"
    exit 1
fi

# Detect packages held back (apt-mark hold / dependencies) or deferred due to phasing
declare -a HELD_PKGS=()
declare -A IS_HELD=()
HELD_COUNT=0
HELD_LIST=""
if command -v apt-get >/dev/null 2>&1; then
    SIM_OUT=$(LC_ALL=C apt-get -s dist-upgrade 2>/dev/null || true)
    mapfile -t HELD_PKGS < <(
        printf '%s\n' "$SIM_OUT" | awk '
            /^The following (packages have been kept back|upgrades have been deferred due to phasing):/ { in_held = 1; next }
            in_held && /^  / {
                for (i = 1; i <= NF; i++) {
                    if ($i != "") print $i
                }
                next
            }
            in_held { in_held = 0 }
        ' | sort -u
    )
    for H_PKG in "${HELD_PKGS[@]}"; do
        IS_HELD["$H_PKG"]=1
    done
    HELD_COUNT=${#HELD_PKGS[@]}
    if [ "$HELD_COUNT" -eq 0 ]; then
        NOT_UPGRADED=$(printf '%s\n' "$SIM_OUT" | awk '/not upgraded\./ { for (i = 1; i <= NF; i++) if ($i == "not" && $(i + 1) == "upgraded.") print $(i - 1) }' | tail -n 1)
        if [[ "${NOT_UPGRADED:-}" =~ ^[0-9]+$ ]] && [ "$NOT_UPGRADED" -gt 0 ]; then
            HELD_COUNT="$NOT_UPGRADED"
        fi
    fi
    if [ "${#HELD_PKGS[@]}" -gt 0 ]; then
        HELD_LIST=$(printf '%s\n' "${HELD_PKGS[@]}" | paste -sd ',' - | sed 's/,/, /g')
    fi
fi

mapfile -t ALL_UPGRADE_LINES < <(
    printf '%s\n' "$RAW_UPGRADES" | awk '
        /\[upgradable from: / && NF >= 3 {
            split($1, p, "/")
            pkg = p[1]
            new_ver = $2
            arch = $3
            old_ver = "unknown"
            if (match($0, /\[upgradable from: [^]]+\]/)) {
                old_ver = substr($0, RSTART + 18, RLENGTH - 19)
            }
            if (pkg ~ /^[a-z0-9][a-z0-9.+:-]*$/) {
                print pkg "|" arch "|" old_ver "|" new_ver
            }
        }
    ' | sort -u
)

# Exclude held-back / phased packages so only actually installable updates are shown as ready
declare -a UPGRADE_LINES=()
for ENTRY in "${ALL_UPGRADE_LINES[@]}"; do
    IFS='|' read -r P_NAME P_ARCH _ _ <<< "$ENTRY"
    if [ -n "${IS_HELD[$P_NAME]:-}" ] || [ -n "${IS_HELD[${P_NAME}:${P_ARCH}]:-}" ]; then
        continue
    fi
    UPGRADE_LINES+=("$ENTRY")
done

TOTAL_PKGS=${#UPGRADE_LINES[@]}

if [ "$TOTAL_PKGS" -gt 0 ]; then
    # Track duplicate package names (multi-arch) and build deduplicated array
    declare -A PKG_COUNT
    declare -a UNIQUE_PKGS=()
    for ENTRY in "${UPGRADE_LINES[@]}"; do
        IFS='|' read -r P_NAME _ _ _ <<< "$ENTRY"
        if [ -z "${PKG_COUNT[$P_NAME]:-}" ]; then
            PKG_COUNT["$P_NAME"]=1
            UNIQUE_PKGS+=("$P_NAME")
        else
            PKG_COUNT["$P_NAME"]=$(( PKG_COUNT["$P_NAME"] + 1 ))
        fi
    done
    TOTAL_UNIQUE=${#UNIQUE_PKGS[@]}

    # 1. Fetch all package descriptions in a single apt-cache call
    declare -A PKG_DESC
    while IFS='|' read -r P_NAME P_DESC; do
        if [ -n "$P_NAME" ] && [ -z "${PKG_DESC[$P_NAME]:-}" ]; then
            PKG_DESC["$P_NAME"]="$P_DESC"
        fi
    done < <(
        LC_ALL=C apt-cache show -- "${UNIQUE_PKGS[@]}" 2>/dev/null | awk '
            /^Package: / { pkg = substr($0, 10) }
            /^Description(-en)?: / {
                if (pkg != "") {
                    desc = $0
                    sub(/^Description(-en)?: /, "", desc)
                    print pkg "|" desc
                    pkg = ""
                }
            }
        '
    )

    # 2. Fetch changelogs in parallel (8 workers, 10s timeout) with live progress bar
    start_progress_bar "Fetching changelogs" "$TOTAL_UNIQUE" "$TMP_CL_DIR"
    export TMP_CL_DIR
    # shellcheck disable=SC2016 # Intentional: variables expand inside child bash -c
    printf '%s\0' "${UNIQUE_PKGS[@]}" | xargs -0 -r -n 1 -P 8 bash -c '
        PKG="$1"
        FILE_KEY="${PKG//:/_}"
        CL_TEXT=$(timeout 10 apt-get changelog -- "$PKG" 2>/dev/null | sed -e "/^ -- /q" | grep -E "^[[:space:]]+\*" | head -n 6 || true)
        if [ -n "$CL_TEXT" ]; then
            printf "%s\n" "$CL_TEXT" > "$TMP_CL_DIR/$FILE_KEY"
        else
            printf "  * No changelog details available (e.g., third-party repo).\n" > "$TMP_CL_DIR/$FILE_KEY"
        fi
    ' _
    stop_progress_bar

    printf '  %s%s%s %s%d package(s)%s ready for upgrade:\n\n' \
        "$C_OK" "$ICON_OK" "$C_RESET" "$C_BOLD" "$TOTAL_PKGS" "$C_RESET"

    # 3. Display formatted package cards
    IDX=1
    for ENTRY in "${UPGRADE_LINES[@]}"; do
        IFS='|' read -r PKG ARCH OLD_VER NEW_VER <<< "$ENTRY"
        DESC="${PKG_DESC[$PKG]:-No description available.}"
        # Strip raw ESC/CR characters from external metadata to prevent terminal injection
        DESC="${DESC//$'\033'/}"
        DESC="${DESC//$'\r'/}"
        PKG_LABEL="$PKG"
        if [ "${PKG_COUNT[$PKG]:-1}" -gt 1 ]; then
            PKG_LABEL="${PKG} (${ARCH})"
        fi
        FILE_KEY="${PKG//:/_}"

        printf '  %s┌─ [%d/%d]%s %s%s%s  %s(%s%s%s%s %s→%s %s%s%s%s)%s\n' \
            "$C_ACCENT" "$IDX" "$TOTAL_PKGS" "$C_RESET" "$C_BOLD" "$PKG_LABEL" "$C_RESET" \
            "$C_DIM" "$C_RESET" "$C_ERR" "$OLD_VER" "$C_RESET" "$C_DIM" "$C_RESET" \
            "$C_OK" "$NEW_VER" "$C_RESET" "$C_DIM" "$C_RESET"
        printf '  %s│%s  %sPurpose:%s %s\n' "$C_ACCENT" "$C_RESET" "$C_DIM" "$C_RESET" "$DESC"
        printf '  %s│%s  %sChanges:%s\n' "$C_ACCENT" "$C_RESET" "$C_DIM" "$C_RESET"
        if [ -f "$TMP_CL_DIR/$FILE_KEY" ]; then
            while IFS= read -r CL_LINE; do
                CL_LINE="${CL_LINE//$'\033'/}"
                CL_LINE="${CL_LINE//$'\r'/}"
                printf '  %s│%s  %s\n' "$C_ACCENT" "$C_RESET" "$CL_LINE"
            done < "$TMP_CL_DIR/$FILE_KEY"
        fi
        printf '  %s└────────────────────────────────────────────────────────────────────%s\n' "$C_ACCENT" "$C_RESET"
        IDX=$((IDX + 1))
    done

    if [ "$HELD_COUNT" -gt 0 ]; then
        printf '\n  %s%s%s %s%d package(s)%s held back / deferred (phasing or hold — will not be upgraded):\n' \
            "$C_WARN" "$ICON_WARN" "$C_RESET" "$C_BOLD" "$HELD_COUNT" "$C_RESET"
        if [ -n "$HELD_LIST" ]; then
            printf '    %s%s%s\n' "$C_DIM" "$HELD_LIST" "$C_RESET"
        fi
    fi

    printf '\n'
    if ! read -r -n 1 -s -p "  ${C_WARN}${ICON_ARROW}${C_RESET} Press any key to start the upgrade ${C_DIM}(CTRL+C to cancel)${C_RESET}..."; then
        printf '\n\n  %sOperation canceled.%s\n\n' "$C_DIM" "$C_RESET"
        exit 0
    fi
    printf '\n'

    # ==========================================================================
    # STEP 3: UPGRADE SYSTEM
    # ==========================================================================
    print_step 3 5 "Upgrading system (apt full-upgrade)"
    run_root apt -o DPkg::Lock::Timeout=60 full-upgrade

    # ==========================================================================
    # STEP 4: CLEAN UP SYSTEM
    # ==========================================================================
    print_step 4 5 "Removing unused packages & cleaning cache"
    run_root apt -o DPkg::Lock::Timeout=60 --purge autoremove
    run_root apt clean
else
    if [ "$HELD_COUNT" -gt 0 ]; then
        printf '  %s%s%s No installable updates right now – %s%d package(s)%s held back / deferred (phasing or hold).\n' \
            "$C_WARN" "$ICON_WARN" "$C_RESET" "$C_BOLD" "$HELD_COUNT" "$C_RESET"
        if [ -n "$HELD_LIST" ]; then
            printf '    %s%s%s\n' "$C_DIM" "$HELD_LIST" "$C_RESET"
        fi
    else
        printf '  %s%s System is already up to date – no package updates available.%s\n' "$C_OK" "$ICON_OK" "$C_RESET"
    fi
fi

# ==============================================================================
# STEP 5: OPTIMIZE FILE SYSTEM (SSD TRIM)
# ==============================================================================
print_step 5 5 "Optimizing file system (fstrim)"
if command -v fstrim >/dev/null 2>&1; then
    run_root fstrim -av || printf '  %sfstrim skipped (not supported on this file system/container).%s\n' "$C_DIM" "$C_RESET"
else
    printf '  %sfstrim skipped (not installed on this system).%s\n' "$C_DIM" "$C_RESET"
fi

# ==============================================================================
# COMPLETION SUMMARY & REBOOT CHECK
# ==============================================================================
DURATION_STR=$(format_duration "$SECONDS")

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
