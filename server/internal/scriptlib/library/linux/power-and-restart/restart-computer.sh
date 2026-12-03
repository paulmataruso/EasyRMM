#!/usr/bin/env bash
# Schedules a restart of the computer after a delay, with a message to the users who are signed in.
#
# EasyRMM built-in script linux.power.restart. Changes the computer: it restarts after the delay; a restart or
# shutdown that was scheduled before is replaced. With --dry-run it only says what it would do.
# Exit code 0: the restart is scheduled (or would be). Exit code 1: the system refused to schedule it.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

delay=1
message=""
dry_run="no"
while [ $# -gt 0 ]; do
    case "$1" in
        --delay-minutes)
            delay="${2:-}"
            shift 2 || { echo "The option --delay-minutes needs a value." >&2; exit 2; }
            ;;
        --message)
            [ $# -ge 2 ] || { echo "The option --message needs a value." >&2; exit 2; }
            message="$2"
            shift 2
            ;;
        --dry-run)
            dry_run="yes"
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$delay" in
    '' | *[!0-9]*) echo "--delay-minutes must be a whole number from 0 to 1440." >&2; exit 2 ;;
esac
if [ "${#delay}" -gt 5 ] || [ "$((10#$delay))" -gt 1440 ]; then
    echo "--delay-minutes must be a whole number from 0 to 1440." >&2
    exit 2
fi
delay=$((10#$delay))
# The message is shown on the users' terminals: plain text of a sensible length, nothing else.
case "$message" in
    *[!\ -~]*)
        echo "--message may hold plain ASCII text only (no line breaks, no accents)." >&2
        exit 2
        ;;
esac
if [ "${#message}" -gt 200 ]; then
    echo "--message is too long: at most 200 characters." >&2
    exit 2
fi

if ! command -v shutdown >/dev/null 2>&1; then
    echo "Result: this computer has no shutdown command, so the restart cannot be scheduled; nothing was changed."
    exit 1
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

# The people who will be told: the users with a session, as systemd-logind knows them.
signed_in=""
if command -v loginctl >/dev/null 2>&1; then
    for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{ print $1 }'); do
        info=$(loginctl show-session "$id" -p Name -p Class -p State 2>/dev/null) || continue
        case "$info" in
            *Class=user*) ;;
            *) continue ;;
        esac
        case "$info" in
            *State=closing*) continue ;;
        esac
        user=$(printf '%s\n' "$info" | sed -n 's/^Name=//p')
        case ", $signed_in, " in
            *", $user, "*) ;;
            *) signed_in="${signed_in:+$signed_in, }$user" ;;
        esac
    done
fi

when=$(date -d "+$delay minutes" '+%Y-%m-%d %H:%M %Z')
in_minutes="in $delay minutes"
[ "$delay" -ne 1 ] || in_minutes="in 1 minute"
[ "$delay" -ne 0 ] || in_minutes="at once"
if [ -z "$message" ]; then
    message="This computer restarts at $(date -d "+$delay minutes" '+%H:%M') for maintenance. Please save your work."
fi
read_schedule
previous_mode=$scheduled_mode
previous_at=$scheduled_at

echo "== Restart =="
printf '%-22s %s\n' "Restart at:" "$when ($in_minutes)"
printf '%-22s %s\n' "Message to users:" "$message"
printf '%-22s %s\n' "Signed in now:" "${signed_in:-nobody}"
if [ -n "$previous_mode" ]; then
    printf '%-22s %s\n' "Scheduled before:" "$previous_mode at ${previous_at:-an unknown time}; this is replaced"
fi
echo "The system shows the message on the terminals of the users who are signed in: at once when the restart is less"
echo "than 15 minutes away, otherwise as it comes near (hourly, then more often, then every minute)."
echo

if [ "$dry_run" = "yes" ]; then
    echo "Result: nothing was changed (dry run): the computer would restart at $when."
    exit 0
fi

# The delay and the message are arguments of their own; "--" keeps a message that starts with a dash from being
# read as an option.
if ! answer=$(shutdown -r -- "+$delay" "$message" 2>&1); then
    printf '%s\n' "$answer" | head -n 5
    echo
    echo "Result: the system refused to schedule the restart; nothing was changed."
    exit 1
fi
[ -z "$answer" ] || printf '%s\n\n' "$(printf '%s\n' "$answer" | head -n 5)"

if [ "$delay" -eq 0 ]; then
    echo "Result: the computer is restarting now."
    exit 0
fi
# Proof that it is scheduled, where systemd keeps the schedule.
read_schedule
if [ -e /run/systemd/shutdown/scheduled ] && [ "$scheduled_mode" != "reboot" ]; then
    echo "Result: the restart was asked for, but what the system has scheduled is \"${scheduled_mode:-nothing}\"; look at it by hand."
    exit 1
fi
if [ -n "$scheduled_at" ]; then
    echo "Result: the computer restarts at $scheduled_at ($in_minutes); the script that cancels a pending restart undoes this."
else
    echo "Result: the computer restarts at $when ($in_minutes), as the shutdown command accepted; the script that cancels a pending restart undoes this."
fi
exit 0
