#!/usr/bin/env bash
# Cancels a restart or shutdown that is scheduled and has not begun yet.
#
# EasyRMM built-in script linux.power.cancel-restart. Changes the computer: the scheduled restart or shutdown is
# called off and the users who are signed in are told; nothing else is touched.
# Exit code 0: it was cancelled, or nothing was scheduled. Exit code 1: one is scheduled and could not be cancelled.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

# What systemd has scheduled: sets scheduled_mode (reboot, poweroff, halt) and scheduled_at, both "" when nothing is.
read_schedule() {
    local file=/run/systemd/shutdown/scheduled usec
    scheduled_mode=""
    scheduled_at=""
    [ -r "$file" ] || return 0
    scheduled_mode=$(sed -n 's/^MODE=//p' "$file" | head -n 1)
    usec=$(sed -n 's/^USEC=//p' "$file" | head -n 1)
    case "$usec" in
        '' | *[!0-9]*) return 0 ;;
    esac
    scheduled_at=$(date -d "@$((usec / 1000000))" '+%Y-%m-%d %H:%M %Z')
}

# Says a mode in words.
in_words() {
    case "$1" in
        reboot) echo "restart" ;;
        poweroff) echo "shutdown" ;;
        halt) echo "halt" ;;
        *) echo "shutdown ($1)" ;;
    esac
}

if [ -d /run/systemd/system ]; then
    # systemd keeps what is scheduled in a file of its own while it waits.
    read_schedule
    if [ ! -e /run/systemd/shutdown/scheduled ] || [ -z "$scheduled_mode" ]; then
        echo "Result: no restart or shutdown is scheduled; nothing was changed."
        exit 0
    fi
    what=$(in_words "$scheduled_mode")
    scheduled_before=$scheduled_at
    echo "Scheduled: a $what at ${scheduled_at:-an unknown time}."
    answer=$(shutdown -c 2>&1)
    code=$?
    [ -z "$answer" ] || printf '%s\n' "$answer" | head -n 5
    echo
    read_schedule
    if [ "$code" -ne 0 ] || [ -n "$scheduled_mode" ]; then
        echo "Result: the $what scheduled for ${scheduled_at:-an unknown time} could NOT be cancelled; it is still scheduled."
        exit 1
    fi
    echo "Result: the $what that was scheduled for ${scheduled_before:-an unknown time} was cancelled; the system tells the users who are signed in."
    exit 0
fi

# Without systemd, a scheduled shutdown is a waiting "shutdown" process.
if ! command -v shutdown >/dev/null 2>&1 || ! pgrep -x shutdown >/dev/null 2>&1; then
    echo "Result: no restart or shutdown is scheduled; nothing was changed."
    exit 0
fi
if answer=$(shutdown -c 2>&1); then
    [ -z "$answer" ] || printf '%s\n\n' "$answer"
    echo "Result: the scheduled restart or shutdown was cancelled."
    exit 0
fi
printf '%s\n\n' "$answer"
echo "Result: the scheduled restart or shutdown could NOT be cancelled."
exit 1
