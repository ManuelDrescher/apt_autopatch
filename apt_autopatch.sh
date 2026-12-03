#!/usr/bin/env bash

# Exit on error, undefined vars, pipe failures
set -eEuo pipefail

# --- COLORS & SYMBOLS (consistent across terminal clients) ---
C_ACCENT="\033[1;36m"   # Bold cyan (borders, steps, accents)
C_BOLD="\033[1;37m"     # Bold white (titles, package names)
C_DIM="\033[2;37m"      # Dim gray (dividers, secondary info)
C_OK="\033[1;32m"       # Bold green (success, new version)
C_WARN="\033[1;33m"     # Bold yellow (notices, prompts, upgrade)
C_ERR="\033[1;31m"      # Bold red (errors, old version, reboot)
C_RESET="\033[0m"

ICON_OK="✔"
ICON_ERR="✖"
ICON_WARN="⚠"
ICON_ARROW="▸"

TMP_CL_DIR=$(mktemp -d /tmp/apt_changelogs_XXXXXX)
PROGRESS_PID=""

cleanup() {
    if [ -n "$PROGRESS_PID" ]; then
        kill "$PROGRESS_PID" 2>/dev/null || true
    fi
    tput cnorm 2>/dev/null || true
    rm -rf "$TMP_CL_DIR"
}
trap cleanup EXIT

# --- ENVIRONMENT & PRIVILEGE ESCALATION ---
# Ensure sbin directories are in PATH (e.g., after 'su' without '-')
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

if ! command -v apt >/dev/null 2>&1; then
    echo -e "\n  ${C_ERR}${ICON_ERR} 'apt' not found. This script is intended for Debian/Debian-based systems.${C_RESET}\n"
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
    echo -e "\n  ${C_ERR}${ICON_ERR} Root privileges are required, but neither 'sudo' nor 'doas' is installed.${C_RESET}"
    echo -e "  ${C_DIM}Please run this script as root or install sudo.${C_RESET}\n"
    exit 1
fi

run_root() {
    if [ -n "$PRIV_CMD" ]; then
        "$PRIV_CMD" "$@"
    else
        "$@"
    fi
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
    echo ""
    echo -e "${C_ACCENT}━━ [${CUR}/${TOT}]${C_RESET} ${PIPS}  ${C_BOLD}${TITLE}${C_RESET}"
}

get_disk_metrics() {
    # Outputs: free_human|total_human|used_pct|avail_kb
    local H_LINE K_AVAIL
    H_LINE=$(LC_ALL=C df -Ph / | awk 'NR==2 {gsub(/%/,"",$5); print $4 "|" $2 "|" $5}')
    K_AVAIL=$(LC_ALL=C df -Pk / | awk 'NR==2 {print $4}')
    printf "%s|%s\n" "$H_LINE" "$K_AVAIL"
}

render_disk_bar() {
    local PCT="${1//[^0-9]/}"
    PCT="${PCT:-0}"
    local WIDTH="${2:-20}"
    local FILLED=$(( PCT * WIDTH / 100 ))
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
    if [ "$PCT" -ge 90 ]; then
        BAR_COLOR="$C_ERR"
    elif [ "$PCT" -ge 70 ]; then
        BAR_COLOR="$C_WARN"
    fi
    printf "${C_DIM}[${C_RESET}${BAR_COLOR}%s${C_DIM}%s]${C_RESET} ${BAR_COLOR}%d%%${C_RESET}" "$BAR_FILL" "$BAR_EMPTY" "$PCT"
}

format_duration() {
    local SECS="$1"
    local MINS=$(( SECS / 60 ))
    local REM=$(( SECS % 60 ))
    if [ "$MINS" -gt 0 ]; then
        printf "%dm %ds" "$MINS" "$REM"
    else
        printf "%ds" "$REM"
    fi
}

format_kb_delta() {
    local DIFF_KB="$1"
    if [ "$DIFF_KB" -eq 0 ]; then
        printf "${C_DIM}unchanged${C_RESET}"
        return
    fi
    local ABS_KB="$DIFF_KB"
    local SIGN="+"
    local LABEL="freed"
    local COLOR="$C_OK"
    if [ "$DIFF_KB" -lt 0 ]; then
        ABS_KB=$(( -DIFF_KB ))
        SIGN="-"
        LABEL="used"
        COLOR="$C_WARN"
    fi
    local HUMAN
    if [ "$ABS_KB" -ge 1048576 ]; then
        HUMAN=$(awk -v kb="$ABS_KB" 'BEGIN {printf "%.2f GB", kb/1048576}')
    elif [ "$ABS_KB" -ge 1024 ]; then
        HUMAN=$(awk -v kb="$ABS_KB" 'BEGIN {printf "%.1f MB", kb/1024}')
    else
        HUMAN="${ABS_KB} KB"
    fi
    printf "${COLOR}%s%s %s${C_RESET}" "$SIGN" "$HUMAN" "$LABEL"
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
            printf "\r\033[K  ${C_ACCENT}%s${C_RESET} %s  ${C_DIM}[${C_RESET}${C_OK}%s${C_DIM}%s]${C_RESET} ${C_BOLD}%3d%%${C_RESET} ${C_DIM}(%d/%d)${C_RESET}" \
                "${FRAMES[$i]}" "$MSG" "$BAR_FILL" "$BAR_EMPTY" "$PCT" "$DONE" "$TOTAL"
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
    printf "\r\033[K"
    tput cnorm 2>/dev/null || true
}

# ==============================================================================
# START HEADER & SYSTEM OVERVIEW
# ==============================================================================
clear 2>/dev/null || true
OS_PRETTY=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || echo "Linux")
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

IFS='|' read -r DISK_FREE_BEFORE DISK_TOTAL_BEFORE DISK_PCT_BEFORE DISK_AVAIL_BEFORE_KB <<< "$(get_disk_metrics)"
DISK_AVAIL_BEFORE_KB="${DISK_AVAIL_BEFORE_KB:-0}"
DISK_BAR_BEFORE=$(render_disk_bar "$DISK_PCT_BEFORE" 20)

echo ""
echo -e "${C_ACCENT}╭──────────────────────────────────────────────────────────────────────╮${C_RESET}"
echo -e "${C_ACCENT}│${C_RESET}  ${C_BOLD}SYSTEM AUTO-PATCH & MAINTENANCE${C_RESET}                                     ${C_ACCENT}│${C_RESET}"
echo -e "${C_ACCENT}╰──────────────────────────────────────────────────────────────────────╯${C_RESET}"
echo -e "  ${C_DIM}Host:${C_RESET}      ${C_BOLD}${HOSTNAME}${C_RESET}  ${C_DIM}(${C_RESET}${PRIV_LABEL}${C_DIM})${C_RESET}"
echo -e "  ${C_DIM}System:${C_RESET}    ${OS_PRETTY} ${C_DIM}(${KERNEL_VER})${C_RESET}"
echo -e "  ${C_DIM}Uptime:${C_RESET}    ${UPTIME_STR}"
echo -e "  ${C_DIM}Disk (/):${C_RESET}  ${DISK_BAR_BEFORE}  ${C_DIM}(${DISK_FREE_BEFORE} free of ${DISK_TOTAL_BEFORE})${C_RESET}"
echo ""

read -r -p "$(echo -e "  ${C_WARN}${ICON_ARROW}${C_RESET} Automatically update and clean the system now? ${C_BOLD}[Y/n]${C_RESET}: ")" START_CONF
if [[ -n "$START_CONF" && ! "$START_CONF" =~ ^[Yy]$ ]]; then
    echo -e "\n  ${C_DIM}Operation canceled.${C_RESET}\n"
    exit 0
fi

# Start runtime measurement after user confirms
SECONDS=0

# Validate root privileges upfront before starting maintenance
if [ "$PRIV_CMD" = "sudo" ]; then
    if ! sudo -v; then
        echo -e "\n  ${C_ERR}${ICON_ERR} Insufficient privileges: unable to obtain sudo permissions.${C_RESET}"
        echo -e "  ${C_DIM}Please run this script as root or with a user that has sudo access.${C_RESET}\n"
        exit 1
    fi
elif [ "$PRIV_CMD" = "doas" ]; then
    if ! doas true; then
        echo -e "\n  ${C_ERR}${ICON_ERR} Insufficient privileges: unable to obtain doas permissions.${C_RESET}"
        echo -e "  ${C_DIM}Please run this script as root or with a user that has doas access.${C_RESET}\n"
        exit 1
    fi
fi

# Wait if another apt/dpkg process holds a lock (animated spinner + live timer)
if pgrep -x 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1; then
    LOCK_START=$SECONDS
    LOCK_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    LOCK_IDX=0
    tput civis 2>/dev/null || true
    echo ""
    while pgrep -x 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1; do
        for _ in 1 2 3 4 5; do
            LOCK_ELAPSED=$(( SECONDS - LOCK_START ))
            printf "\r\033[K  ${C_WARN}%s${C_RESET} Background package manager active – waiting for lock... ${C_DIM}(%ds)${C_RESET}" \
                "${LOCK_FRAMES[$LOCK_IDX]}" "$LOCK_ELAPSED"
            LOCK_IDX=$(( (LOCK_IDX + 1) % ${#LOCK_FRAMES[@]} ))
            sleep 0.2
        done
    done
    LOCK_ELAPSED=$(( SECONDS - LOCK_START ))
    printf "\r\033[K  ${C_OK}${ICON_OK}${C_RESET} Package manager lock released ${C_DIM}(waited %ds)${C_RESET}\n" "$LOCK_ELAPSED"
    tput cnorm 2>/dev/null || true
fi

# ==============================================================================
# STEP 1: UPDATE PACKAGE LISTS
# ==============================================================================
print_step 1 5 "Updating package lists (apt update)"
run_root apt update

# ==============================================================================
# STEP 2: ANALYZE AVAILABLE UPDATES & CHANGELOGS
# ==============================================================================
print_step 2 5 "Analyzing available package updates"

mapfile -t UPGRADE_LINES < <(
    LC_ALL=C apt list --upgradeable 2>/dev/null | awk '
        NR > 1 && NF > 0 {
            split($1, p, "/")
            pkg = p[1]
            new_ver = $2
            old_ver = "unknown"
            if (match($0, /\[upgradable from: [^]]+\]/)) {
                old_ver = substr($0, RSTART + 18, RLENGTH - 19)
            }
            print pkg "|" old_ver "|" new_ver
        }
    ' | sort
)

TOTAL_PKGS=${#UPGRADE_LINES[@]}

if [ "$TOTAL_PKGS" -gt 0 ]; then
    PKG_NAMES=$(printf '%s\n' "${UPGRADE_LINES[@]}" | cut -d'|' -f1)

    # 1. Fetch all package descriptions in a single apt-cache call
    declare -A PKG_DESC
    while IFS='|' read -r P_NAME P_DESC; do
        if [ -n "$P_NAME" ] && [ -z "${PKG_DESC[$P_NAME]:-}" ]; then
            PKG_DESC["$P_NAME"]="$P_DESC"
        fi
    done < <(
        LC_ALL=C apt-cache show $PKG_NAMES 2>/dev/null | awk '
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
    start_progress_bar "Fetching changelogs" "$TOTAL_PKGS" "$TMP_CL_DIR"
    export TMP_CL_DIR
    printf '%s\n' $PKG_NAMES | xargs -r -n 1 -P 8 bash -c '
        PKG="$1"
        CL_TEXT=$(timeout 10 apt-get changelog "$PKG" 2>/dev/null | sed -e "/^ -- /q" | grep -E "^[[:space:]]+\*" | head -n 6 || true)
        if [ -n "$CL_TEXT" ]; then
            printf "%s\n" "$CL_TEXT" > "$TMP_CL_DIR/$PKG"
        else
            echo "  * No changelog details available (e.g., third-party repo)." > "$TMP_CL_DIR/$PKG"
        fi
    ' _
    stop_progress_bar

    echo -e "  ${C_OK}${ICON_OK}${C_RESET} ${C_BOLD}${TOTAL_PKGS} package(s)${C_RESET} ready for upgrade:\n"

    # 3. Display formatted package cards
    IDX=1
    for ENTRY in "${UPGRADE_LINES[@]}"; do
        IFS='|' read -r PKG OLD_VER NEW_VER <<< "$ENTRY"
        DESC="${PKG_DESC[$PKG]:-No description available.}"

        echo -e "  ${C_ACCENT}┌─ [${IDX}/${TOTAL_PKGS}]${C_RESET} ${C_BOLD}${PKG}${C_RESET}  ${C_DIM}(${C_RESET}${C_ERR}${OLD_VER}${C_RESET} ${C_DIM}→${C_RESET} ${C_OK}${NEW_VER}${C_RESET}${C_DIM})${C_RESET}"
        echo -e "  ${C_ACCENT}│${C_RESET}  ${C_DIM}Purpose:${C_RESET} ${DESC}"
        echo -e "  ${C_ACCENT}│${C_RESET}  ${C_DIM}Changes:${C_RESET}"
        if [ -f "$TMP_CL_DIR/$PKG" ]; then
            while IFS= read -r CL_LINE; do
                echo -e "  ${C_ACCENT}│${C_RESET}  ${CL_LINE}"
            done < "$TMP_CL_DIR/$PKG"
        fi
        echo -e "  ${C_ACCENT}└────────────────────────────────────────────────────────────────────${C_RESET}"
        IDX=$((IDX + 1))
    done

    echo ""
    read -r -n 1 -s -p "$(echo -e "  ${C_WARN}${ICON_ARROW}${C_RESET} Press any key to start the upgrade ${C_DIM}(CTRL+C to cancel)${C_RESET}...")"
    echo ""

    # ==========================================================================
    # STEP 3: UPGRADE SYSTEM
    # ==========================================================================
    print_step 3 5 "Upgrading system (apt full-upgrade)"
    run_root apt full-upgrade

    # ==========================================================================
    # STEP 4: CLEAN UP SYSTEM
    # ==========================================================================
    print_step 4 5 "Removing unused packages & cleaning cache"
    run_root apt --purge autoremove && run_root apt clean
else
    echo -e "  ${C_OK}${ICON_OK} System is already up to date – no package updates available.${C_RESET}"
fi

# ==============================================================================
# STEP 5: OPTIMIZE FILE SYSTEM (SSD TRIM)
# ==============================================================================
print_step 5 5 "Optimizing file system (fstrim)"
if command -v fstrim >/dev/null 2>&1; then
    run_root fstrim -av || echo -e "  ${C_DIM}fstrim skipped (not supported on this file system/container).${C_RESET}"
else
    echo -e "  ${C_DIM}fstrim skipped (not installed on this system).${C_RESET}"
fi

# ==============================================================================
# COMPLETION SUMMARY & REBOOT CHECK
# ==============================================================================
DURATION_STR=$(format_duration "$SECONDS")
IFS='|' read -r DISK_FREE_AFTER DISK_TOTAL_AFTER DISK_PCT_AFTER DISK_AVAIL_AFTER_KB <<< "$(get_disk_metrics)"
DISK_AVAIL_AFTER_KB="${DISK_AVAIL_AFTER_KB:-0}"
DISK_DIFF_KB=$(( DISK_AVAIL_AFTER_KB - DISK_AVAIL_BEFORE_KB ))
DISK_DELTA_STR=$(format_kb_delta "$DISK_DIFF_KB")
DISK_BAR_AFTER=$(render_disk_bar "$DISK_PCT_AFTER" 20)

print_summary_stats() {
    echo -e "  ${C_DIM}Duration:${C_RESET}  ${C_BOLD}${DURATION_STR}${C_RESET}   ${C_DIM}│   Packages:${C_RESET} ${C_BOLD}${TOTAL_PKGS}${C_RESET}"
    echo -e "  ${C_DIM}Disk (/):${C_RESET}  ${DISK_BAR_AFTER}  ${C_DIM}(${DISK_FREE_AFTER} free, ${C_RESET}${DISK_DELTA_STR}${C_DIM})${C_RESET}"
}

echo ""
if [ -f /var/run/reboot-required ]; then
    echo -e "${C_ERR}╭──────────────────────────────────────────────────────────────────────╮${C_RESET}"
    echo -e "${C_ERR}│  ${ICON_WARN}  FINISHED — SYSTEM REBOOT REQUIRED                                │${C_RESET}"
    echo -e "${C_ERR}╰──────────────────────────────────────────────────────────────────────╯${C_RESET}"
    print_summary_stats
    if [ -f /var/run/reboot-required.pkgs ]; then
        TRIGGERS=$(sort -u /var/run/reboot-required.pkgs | paste -sd ', ' -)
        echo -e "  ${C_WARN}Triggers:${C_RESET}  ${TRIGGERS}"
    fi
    echo ""

    while true; do
        read -r -p "$(echo -e "  ${C_WARN}${ICON_ARROW}${C_RESET} Reboot: ${C_BOLD}[N]${C_RESET} Now  |  ${C_BOLD}[T]${C_RESET} Time (HH:MM)  |  ${C_BOLD}[A]${C_RESET} Abort: ")" choice
        case "$choice" in
            [Nn])
                echo ""
                tput civis 2>/dev/null || true
                for SEC in 3 2 1; do
                    printf "\r\033[K  ${C_WARN}${ICON_WARN}${C_RESET} System rebooting in ${C_BOLD}%d${C_RESET}... ${C_DIM}(CTRL+C to cancel)${C_RESET}" "$SEC"
                    sleep 1
                done
                printf "\r\033[K  ${C_OK}${ICON_OK}${C_RESET} System is rebooting now...\n\n"
                tput cnorm 2>/dev/null || true
                run_root shutdown -r now
                break
                ;;
            [Tt])
                read -r -p "$(echo -e "  ${C_ACCENT}${ICON_ARROW}${C_RESET} Desired reboot time ${C_DIM}(HH:MM)${C_RESET}: ")" time
                if [[ "$time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                    echo ""
                    run_root shutdown -r "$time"
                    echo -e "  ${C_OK}${ICON_OK} Reboot scheduled for ${C_BOLD}${time}${C_RESET}${C_OK}.${C_RESET}\n"
                    sleep 1
                    break
                else
                    echo -e "  ${C_ERR}${ICON_ERR} Invalid time format '$time'. Please enter HH:MM (00:00 - 23:59).${C_RESET}"
                fi
                ;;
            [Aa])
                echo -e "\n  ${C_WARN}${ICON_WARN} Reboot postponed. Please reboot manually soon.${C_RESET}\n"
                exit 0
                ;;
            *)
                echo -e "  ${C_ERR}${ICON_ERR} Invalid input. Please choose N, T, or A.${C_RESET}"
                ;;
        esac
    done
else
    echo -e "${C_OK}╭──────────────────────────────────────────────────────────────────────╮${C_RESET}"
    if [ "$TOTAL_PKGS" -eq 0 ]; then
        echo -e "${C_OK}│  ${ICON_OK}  FINISHED — NO UPDATES AVAILABLE, NOTHING TO DO                   │${C_RESET}"
    else
        echo -e "${C_OK}│  ${ICON_OK}  FINISHED — NO REBOOT REQUIRED                                    │${C_RESET}"
    fi
    echo -e "${C_OK}╰──────────────────────────────────────────────────────────────────────╯${C_RESET}"
    print_summary_stats
    echo ""
fi
