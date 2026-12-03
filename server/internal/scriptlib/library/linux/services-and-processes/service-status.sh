#!/usr/bin/env bash
# Shows one service's state: running or not, enabled or not, its main process, since when, restarts, memory and its last log lines.
#
# EasyRMM built-in script linux.services.status. Read-only.
# Exit code 0: the service is known (whatever its state). Exit code 1: no unit of that name is known, or this
# computer does not use systemd. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

name=""
while [ $# -gt 0 ]; do
    case "$1" in
        --name)
            [ $# -ge 2 ] || { echo "The option --name needs a value." >&2; exit 2; }
            name="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
if [ -z "$name" ]; then
    echo "The option --name is required: the service to look at, such as ssh or nginx.service." >&2
    exit 2
fi
# A unit's name is made of letters, digits and : - _ . \ @, and nothing else. It is handed to systemctl as an
# argument of its own, never as part of a command line.
case "$name" in
    -* | *[!A-Za-z0-9:_.@\\-]*)
        echo "--name is not a unit's name: letters, digits and : - _ . \\ @ only, not starting with a dash." >&2
        exit 2
        ;;
esac
if [ "${#name}" -gt 255 ]; then
    echo "--name is too long: a unit's name has at most 255 characters." >&2
    exit 2
fi
# Without a kind (.service, .timer, .socket, ...) a service is meant.
case "$name" in
    *.service | *.socket | *.timer | *.target | *.mount | *.automount | *.path | *.slice | *.scope | *.swap | *.device) unit=$name ;;
    *) unit="$name.service" ;;
esac

if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
    echo "Result: this computer does not use systemd, so this script cannot say anything about \"$name\"."
    exit 1
fi

properties=$(systemctl show "$unit" -p Id -p Names -p Description -p LoadState -p ActiveState -p SubState -p UnitFileState \
    -p MainPID -p ActiveEnterTimestamp -p InactiveEnterTimestamp -p NRestarts -p MemoryCurrent -p TasksCurrent -p Result \
    -p ExecMainStatus -p FragmentPath -p TriggeredBy -p Type 2>/dev/null)
property() { printf '%s\n' "$properties" | sed -n "s/^$1=//p" | head -n 1; }

load=$(property LoadState)
if [ -z "$properties" ] || [ "$load" = "not-found" ]; then
    echo "No unit named $unit is known to systemd on this computer."
    # Names that hold the text asked for, to help with a slip.
    near=$(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null | awk -v text="${name%.service}" 'index(tolower($1), tolower(text)) { print $1 }' | head -n 10 | paste -sd' ' -)
    [ -z "$near" ] || echo "Services with \"${name%.service}\" in their name: $near"
    echo
    echo "Result: there is no unit named $unit."
    exit 1
fi

id=$(property Id)
active=$(property ActiveState)
sub=$(property SubState)
enabled=$(property UnitFileState)
pid=$(property MainPID)
restarts=$(property NRestarts)
memory=$(property MemoryCurrent)
result=$(property Result)
status=$(property ExecMainStatus)
# Timestamps read "Wed 2026-12-02 08:59:24 UTC".
since_active=$(property ActiveEnterTimestamp | awk 'NF >= 3 { print $2, $3, $4 }')
since_inactive=$(property InactiveEnterTimestamp | awk 'NF >= 3 { print $2, $3, $4 }')

[ "$load" != "masked" ] || enabled="masked"
case "$enabled" in
    enabled | enabled-runtime) starts="yes ($enabled)" ;;
    disabled) starts="no (disabled)" ;;
    static) starts="only when something else needs it (static)" ;;
    masked | masked-runtime) starts="no: it is masked, so it cannot be started at all" ;;
    '') starts="unknown" ;;
    *) starts="$enabled" ;;
esac

echo "== $id =="
printf '%-26s %s\n' "Description:" "$(property Description)"
[ "$id" = "$unit" ] || printf '%-26s %s\n' "Asked for as:" "$unit (another name of the same unit)"
printf '%-26s %s\n' "State:" "$active ($sub)"
case "$active" in
    active | reloading)
        printf '%-26s %s\n' "Since:" "${since_active:-unknown}"
        ;;
    *)
        printf '%-26s %s\n' "Since:" "${since_inactive:-not known (it has not run since the computer started, or systemd has forgotten it)}"
        case "$result" in
            '' | success) ;;
            *) printf '%-26s %s\n' "How it ended:" "$result${status:+, exit status $status}" ;;
        esac
        ;;
esac
printf '%-26s %s\n' "Starts with the computer:" "$starts"
if [ -n "$pid" ] && [ "$pid" != "0" ]; then
    # The program's name only: a command line can hold passwords.
    program=$(readlink "/proc/$pid/exe" 2>/dev/null) || program=$(ps -o comm= -p "$pid" 2>/dev/null)
    printf '%-26s %s\n' "Main process:" "$pid (${program:-gone})"
else
    printf '%-26s %s\n' "Main process:" "none"
fi
case "$restarts" in
    '') ;;
    *) printf '%-26s %s\n' "Restarted by systemd:" "$restarts times since it was last started by hand or at startup" ;;
esac
case "$memory" in
    '' | *[!0-9]* | 18446744073709551615) printf '%-26s %s\n' "Memory:" "not counted" ;;
    *) printf '%-26s %s\n' "Memory:" "$(awk -v bytes="$memory" 'BEGIN { printf "%.1f MiB", bytes / 1048576 }')" ;;
esac
tasks=$(property TasksCurrent)
case "$tasks" in
    '' | *[!0-9]* | 18446744073709551615) ;;
    *) printf '%-26s %s\n' "Processes and threads:" "$tasks" ;;
esac
triggered=$(property TriggeredBy)
[ -z "$triggered" ] || printf '%-26s %s\n' "Started by:" "$triggered"
printf '%-26s %s\n' "Defined in:" "$(property FragmentPath)"
echo

echo "== Its last 15 log lines =="
lines=$(journalctl --no-pager -q -o short-iso -n 15 -u "$id" 2>/dev/null | awk '{ $2 = ""; sub(/  /, " "); print }' | cut -c 1-300)
if [ -n "$lines" ]; then
    printf '%s\n' "$lines"
else
    echo "None in the journal."
fi
echo

case "$active" in
    active) echo "Result: $id is running ($sub) since ${since_active:-an unknown time}; starts with the computer: ${enabled:-unknown}." ;;
    failed) echo "Result: $id has FAILED (${result:-unknown}${status:+, exit status $status}) on ${since_inactive:-an unknown time}; starts with the computer: ${enabled:-unknown}." ;;
    inactive) echo "Result: $id is not running; starts with the computer: ${enabled:-unknown}." ;;
    *) echo "Result: $id is $active ($sub); starts with the computer: ${enabled:-unknown}." ;;
esac
exit 0
